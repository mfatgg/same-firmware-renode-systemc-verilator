#include "mvu.h"

#include <cstring>

namespace {

int8_t byte_of(const uint32_t words[2], unsigned i) {
  return static_cast<int8_t>((words[i / 4] >> (8 * (i % 4))) & 0xFFu);
}

bool dims_ok(unsigned rows, unsigned cols) {
  return rows >= 1 && rows <= 8 && cols >= 1 && cols <= 8;
}

}  // namespace

int32_t mvu_dot(const uint32_t row_words[2], const uint32_t vec_words[2], unsigned cols) {
  int32_t acc = 0;
  for (unsigned c = 0; c < cols; ++c) {
#ifdef MVU_PLANTED_BUG  // negative control: vector treated as unsigned
    acc += static_cast<int32_t>(byte_of(row_words, c)) * static_cast<uint8_t>(byte_of(vec_words, c));
#else
    acc += static_cast<int32_t>(byte_of(row_words, c)) * byte_of(vec_words, c);
#endif
  }
  return acc;
}

std::vector<std::pair<uint32_t, unsigned>> mvu_split_bursts(uint32_t addr, unsigned n) {
  std::vector<std::pair<uint32_t, unsigned>> out;
  while (n > 0) {
    unsigned to_page = (Mvu::kPage - (addr % Mvu::kPage)) / 4;
    unsigned beats = n < Mvu::kMaxBeats ? n : Mvu::kMaxBeats;
    if (to_page < beats) beats = to_page;
    out.emplace_back(addr, beats);
    addr += 4 * beats;
    n -= beats;
  }
  return out;
}

Mvu::Mvu(sc_core::sc_module_name name, sc_core::sc_time clock_period)
    : sc_core::sc_module(name), target_socket("target_socket"),
      initiator_socket("initiator_socket"), irq("irq"), clock_period_(clock_period) {
  target_socket.register_b_transport(this, &Mvu::b_transport);
  SC_THREAD(run);
  SC_METHOD(update_irq);
  sensitive << irq_event_;
}

void Mvu::b_transport(tlm::tlm_generic_payload &trans, sc_core::sc_time &delay) {
  (void)delay;
  const uint32_t offset = static_cast<uint32_t>(trans.get_address());
  if (trans.get_data_length() != 4 || (offset & 3u) != 0 || offset > 0xFCu) {
    trans.set_response_status(tlm::TLM_ADDRESS_ERROR_RESPONSE);
    return;
  }
  uint32_t value = 0;
  if (trans.is_read()) {
    value = read_reg(offset);
    std::memcpy(trans.get_data_ptr(), &value, 4);
  } else if (trans.is_write()) {
    // 32-bit access only: a write with fewer than four byte lanes enabled is ignored
    const unsigned char *be = trans.get_byte_enable_ptr();
    const unsigned be_len = trans.get_byte_enable_length();
    bool full = true;
    for (unsigned i = 0; be != nullptr && i < 4; ++i) {
      full = full && be[i % be_len] == TLM_BYTE_ENABLED;
    }
    if (full) {
      std::memcpy(&value, trans.get_data_ptr(), 4);
      write_reg(offset, value);
    }
  }
  trans.set_response_status(tlm::TLM_OK_RESPONSE);
}

uint32_t Mvu::read_reg(uint32_t offset) const {
  switch (offset) {
  case 0x00: return kId;
  case 0x08: return status_;
  case 0x0C: return irq_en_;
  case 0x10: return desc_addr_;
  case 0x14: return err_code_;
  case 0x18: return err_addr_;
  case 0x1C: return done_count_;
  case 0x20: return cycles_;
  default: return 0;  // CTRL and reserved offsets read as 0
  }
}

void Mvu::write_reg(uint32_t offset, uint32_t value) {
  const bool busy = status_ & kBusy;
  switch (offset) {
  case 0x04:
    if ((value & 1u) && !busy) {
      status_ = kBusy;  // clears DONE, ERR, ABORTED
      err_code_ = err_addr_ = done_count_ = cycles_ = 0;
      abort_req_ = false;
      start_desc_ = desc_addr_;  // START latches DESC_ADDR (spec)
      start_event_.notify(sc_core::SC_ZERO_TIME);
    } else if ((value & 2u) && busy) {
      abort_req_ = true;  // taken at the next descriptor boundary
    }
    break;
  case 0x08: status_ &= ~(value & kEnds); break;  // write 1 to clear
  case 0x0C: irq_en_ = value & kEnds; break;
  case 0x10: desc_addr_ = value; break;
  default: break;
  }
  irq_event_.notify(sc_core::SC_ZERO_TIME);
}

void Mvu::update_irq() { irq.write((status_ & irq_en_ & kEnds) != 0); }

void Mvu::stop(uint32_t code, uint32_t addr) {
  err_code_ = code;
  err_addr_ = addr;
}

bool Mvu::dma(bool write, uint32_t addr, uint32_t *words, unsigned n, sc_core::sc_time &delay) {
  for (const auto &[a, beats] : mvu_split_bursts(addr, n)) {
    cycles_ += kCyclesPerBurst + beats * kCyclesPerWord;
    tlm::tlm_generic_payload trans;
    trans.set_command(write ? tlm::TLM_WRITE_COMMAND : tlm::TLM_READ_COMMAND);
    trans.set_address(a);
    trans.set_data_ptr(reinterpret_cast<unsigned char *>(words));
    trans.set_data_length(4 * beats);
    trans.set_streaming_width(4 * beats);
    trans.set_byte_enable_ptr(nullptr);
    trans.set_dmi_allowed(false);
    trans.set_response_status(tlm::TLM_INCOMPLETE_RESPONSE);
    initiator_socket->b_transport(trans, delay);
    delay += clock_period_ * (kCyclesPerBurst + beats * kCyclesPerWord);
    if (trans.is_response_error()) {
      err_addr_ = a;
      return false;
    }
    words += beats;
  }
  return true;
}

bool Mvu::run_descriptor(uint32_t d, uint32_t &next, sc_core::sc_time &delay) {
  if (d & 3u) {
    stop(kErrMisaligned, d);
    return false;
  }
  uint32_t w[5];
  if (!dma(false, d, w, 5, delay)) {
    err_code_ = kErrBus;  // err_addr_ set by dma()
    return false;
  }
  const uint32_t ctl = w[0], mat = w[1], vec = w[2], dst = w[3];
  next = w[4];
  const unsigned rows = ctl & 0xFu, cols = (ctl >> 8) & 0xFu;
  if (!(ctl & kOwn)) {
    stop(kErrNotOwned, d);  // the descriptor is not ours: no write-back
    return false;
  }
  uint32_t code = 0;
  if (!dims_ok(rows, cols)) {
    stop(code = kErrBadDim, d);
  } else if ((mat | vec | dst) & 3u) {
    stop(code = kErrMisaligned, (mat & 3u) ? mat : (vec & 3u) ? vec : dst);
  } else {
    uint32_t m[16], v[2], y[8];
    if (!dma(false, mat, m, 2 * rows, delay) || !dma(false, vec, v, 2, delay)) {
      code = err_code_ = kErrBus;
    } else {
      for (unsigned r = 0; r < rows; ++r) {
        y[r] = static_cast<uint32_t>(mvu_dot(&m[2 * r], v, cols));
      }
      cycles_ += rows * kCyclesPerRow;
      delay += clock_period_ * (rows * kCyclesPerRow);
      if (!dma(true, dst, y, rows, delay)) {
        code = err_code_ = kErrBus;
      }
    }
  }
  // write-back: OWN cleared, completion code in [27:24]
  uint32_t wb = (ctl & 0x0F0Fu) | (code << 24);
  if (!dma(true, d, &wb, 1, delay)) {
    err_code_ = kErrBus;
    return false;
  }
  if (code != 0) {
    return false;
  }
  ++done_count_;
  return true;
}

void Mvu::run_chain() {
  sc_core::sc_time delay = sc_core::SC_ZERO_TIME;
  uint32_t d = start_desc_, end = 0;
  while (end == 0) {
    if (abort_req_) {
      end = kAborted;
      break;
    }
    uint32_t next = 0;
    if (!run_descriptor(d, next, delay)) {
      end = kErr;
      break;
    }
#ifndef MVU_LAZY_SYNC
    // Give the time back now: other processes (the CPU's ABORT write) run here.
    sc_core::wait(delay);
    delay = sc_core::SC_ZERO_TIME;
#endif
    if (next == 0) {
      end = kDone;
    }
    d = next;
  }
  sc_core::wait(delay);
  status_ = end;  // BUSY drops with the end bit
}

void Mvu::run() {
  for (;;) {
    sc_core::wait(start_event_);
    run_chain();
    irq_event_.notify(sc_core::SC_ZERO_TIME);
  }
}
