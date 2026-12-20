// MVU v2: loosely timed SystemC TLM-2.0 model of the matrix-vector unit (spec/mvu.md).
//
// target_socket:    register access from the CPU (offsets relative to the base)
// initiator_socket: the unit's DMA. Each burst is one TLM transaction of up to 16 words
//                   that never crosses a 4 KB page, the same bursts the RTL issues.
// irq:              level interrupt, |(STATUS[3:1] & IRQ_EN[3:1]).
//
// Timing: the DMA thread accumulates the annotated delay of its transactions and
// synchronises (wait) after every descriptor, so a register write (ABORT) from the CPU
// is seen at the next descriptor boundary. Build with -DMVU_LAZY_SYNC for the
// variant that waits only once per chain: it never sees ABORT (see PROBLEMS.md).
#pragma once

#include <cstdint>
#include <utility>
#include <vector>

#include <systemc>
#include <tlm>
#include <tlm_utils/simple_initiator_socket.h>
#include <tlm_utils/simple_target_socket.h>

class Mvu : public sc_core::sc_module {
  // Needed by SC_THREAD outside SC_CTOR on SystemC 2.3.x (3.0 no longer needs it).
  typedef Mvu SC_CURRENT_USER_MODULE;

public:
  static constexpr uint32_t kId = 0x4D565502u;
  static constexpr uint32_t kBusy = 1u, kDone = 2u, kErr = 4u, kAborted = 8u;
  static constexpr uint32_t kEnds = kDone | kErr | kAborted;
  static constexpr uint32_t kErrBadDim = 1u, kErrMisaligned = 2u, kErrBus = 3u,
                            kErrNotOwned = 4u;
  static constexpr uint32_t kOwn = 0x80000000u;
  static constexpr unsigned kMaxBeats = 16u, kPage = 4096u;
  // Estimated cost in clock cycles: per bus word, per burst and per row.
  static constexpr uint32_t kCyclesPerWord = 1u, kCyclesPerBurst = 2u, kCyclesPerRow = 1u;

  tlm_utils::simple_target_socket<Mvu> target_socket;
  tlm_utils::simple_initiator_socket<Mvu> initiator_socket;
  sc_core::sc_out<bool> irq;

  Mvu(sc_core::sc_module_name name,
      sc_core::sc_time clock_period = sc_core::sc_time(10, sc_core::SC_NS));

  uint32_t status() const { return status_; }

private:
  void b_transport(tlm::tlm_generic_payload &trans, sc_core::sc_time &delay);
  uint32_t read_reg(uint32_t offset) const;
  void write_reg(uint32_t offset, uint32_t value);
  void update_irq();
  void run();
  void run_chain();
  // One descriptor. Returns false if the chain stops on an error.
  bool run_descriptor(uint32_t desc, uint32_t &next, sc_core::sc_time &delay);
  // n words at addr as bursts; false (and err_addr_ = burst start) on a bus error.
  bool dma(bool write, uint32_t addr, uint32_t *words, unsigned n, sc_core::sc_time &delay);
  void stop(uint32_t code, uint32_t addr);

  sc_core::sc_time clock_period_;
  sc_core::sc_event start_event_, irq_event_;
  uint32_t status_ = 0, irq_en_ = 0, desc_addr_ = 0, start_desc_ = 0, err_code_ = 0, err_addr_ = 0;
  uint32_t done_count_ = 0, cycles_ = 0;
  bool abort_req_ = false;
};

// Pure compute part, shared with the standalone test: one row dot product.
int32_t mvu_dot(const uint32_t row_words[2], const uint32_t vec_words[2], unsigned cols);

// Bursts for n words from addr: at most 16 beats, never across a 4 KB page.
std::vector<std::pair<uint32_t, unsigned>> mvu_split_bursts(uint32_t addr, unsigned n);

// The SoC's address decoder for the MVU's DMA (rtl/axi_window.sv): forwards
// transactions below `limit`, answers the rest with TLM_ADDRESS_ERROR_RESPONSE.
// Needed in front of Renode, which reads unmapped addresses as 0 with a warning.
class DmaWindow : public sc_core::sc_module {
public:
  tlm_utils::simple_target_socket<DmaWindow> target_socket;
  tlm_utils::simple_initiator_socket<DmaWindow> initiator_socket;

  DmaWindow(sc_core::sc_module_name name, uint32_t limit)
      : sc_core::sc_module(name), target_socket("target_socket"),
        initiator_socket("initiator_socket"), limit_(limit) {
    target_socket.register_b_transport(this, &DmaWindow::b_transport);
  }

private:
  void b_transport(tlm::tlm_generic_payload &trans, sc_core::sc_time &delay) {
    if (trans.get_address() >= limit_) {
      trans.set_response_status(tlm::TLM_ADDRESS_ERROR_RESPONSE);
      return;
    }
    initiator_socket->b_transport(trans, delay);
  }

  uint32_t limit_;
};
