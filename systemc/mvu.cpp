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

Mvu::Mvu(sc_core::sc_module_name name, sc_core::sc_time clock_period)
    : sc_core::sc_module(name), target_socket("target_socket"),
      initiator_socket("initiator_socket"), clock_period_(clock_period) {
  target_socket.register_b_transport(this, &Mvu::b_transport);
  SC_THREAD(run);
}

void Mvu::b_transport(tlm::tlm_generic_payload &trans, sc_core::sc_time &delay) {
  (void)delay;
  const uint32_t offset = static_cast<uint32_t>(trans.get_address());
  if (trans.get_data_length() != 4 || (offset & 3u) != 0 || offset > 0x1Cu) {
    trans.set_response_status(tlm::TLM_ADDRESS_ERROR_RESPONSE);
    return;
  }
  uint32_t value = 0;
  if (trans.is_read()) {
    value = read_reg(offset);
    std::memcpy(trans.get_data_ptr(), &value, 4);
  } else if (trans.is_write()) {
    std::memcpy(&value, trans.get_data_ptr(), 4);
    write_reg(offset, value);
  }
  trans.set_response_status(tlm::TLM_OK_RESPONSE);
}

uint32_t Mvu::read_reg(uint32_t offset) const {
  switch (offset) {
  case 0x00: return kId;
  case 0x08: return status_;
  case 0x0C: return mat_addr_;
  case 0x10: return vec_addr_;
  case 0x14: return dst_addr_;
  case 0x18: return dim_;
  case 0x1C: return cycles_;
  default: return 0;  // CTRL reads as 0
  }
}

void Mvu::write_reg(uint32_t offset, uint32_t value) {
  switch (offset) {
  case 0x04:
    if ((value & 1u) && !(status_ & kBusy)) {
      status_ = kBusy;  // clears DONE and ERR
      start_event_.notify(sc_core::SC_ZERO_TIME);
    }
    break;
  case 0x0C: mat_addr_ = value; break;
  case 0x10: vec_addr_ = value; break;
  case 0x14: dst_addr_ = value; break;
  case 0x18: dim_ = value & 0x0F0Fu; break;
  default: break;  // read-only registers ignore writes
  }
}

bool Mvu::bus_read32(uint32_t addr, uint32_t &value, sc_core::sc_time &delay) {
  tlm::tlm_generic_payload p;
  p.set_command(tlm::TLM_READ_COMMAND);
  p.set_address(addr);
  p.set_data_ptr(reinterpret_cast<unsigned char *>(&value));
  p.set_data_length(4);
  p.set_streaming_width(4);
  p.set_response_status(tlm::TLM_INCOMPLETE_RESPONSE);
  initiator_socket->b_transport(p, delay);
  return p.is_response_ok();
}

bool Mvu::bus_write32(uint32_t addr, uint32_t value, sc_core::sc_time &delay) {
  tlm::tlm_generic_payload p;
  p.set_command(tlm::TLM_WRITE_COMMAND);
  p.set_address(addr);
  p.set_data_ptr(reinterpret_cast<unsigned char *>(&value));
  p.set_data_length(4);
  p.set_streaming_width(4);
  p.set_response_status(tlm::TLM_INCOMPLETE_RESPONSE);
  initiator_socket->b_transport(p, delay);
  return p.is_response_ok();
}

void Mvu::run() {
  while (true) {
    sc_core::wait(start_event_);
    const unsigned rows = dim_ & 0xFu;
    const unsigned cols = (dim_ >> 8) & 0xFu;
    const bool aligned = ((mat_addr_ | vec_addr_ | dst_addr_) & 3u) == 0;
    if (!dims_ok(rows, cols) || !aligned) {
      cycles_ = 1;
      status_ = kDone | kErr;
      continue;
    }

    // Loosely timed: accumulate the annotated delay, wait once at the end.
    sc_core::sc_time delay = sc_core::SC_ZERO_TIME;
    bool ok = true;
    uint32_t vec[2] = {0, 0};
    ok &= bus_read32(vec_addr_, vec[0], delay);
    ok &= bus_read32(vec_addr_ + 4, vec[1], delay);
    for (unsigned r = 0; r < rows && ok; ++r) {
      uint32_t row[2] = {0, 0};
      ok &= bus_read32(mat_addr_ + 8 * r, row[0], delay);
      ok &= bus_read32(mat_addr_ + 8 * r + 4, row[1], delay);
      const int32_t y = mvu_dot(row, vec, cols);
      ok &= bus_write32(dst_addr_ + 4 * r, static_cast<uint32_t>(y), delay);
    }
    cycles_ = kCyclesPerWord * (2 + 3 * rows) + kCyclesPerRow * rows;
    sc_core::wait(delay + clock_period_ * cycles_);
    status_ = ok ? kDone : (kDone | kErr);
  }
}
