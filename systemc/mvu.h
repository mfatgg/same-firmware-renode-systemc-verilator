// MVU: loosely timed SystemC TLM-2.0 model of the matrix-vector unit (spec/mvu.md).
//
// target_socket:    register access from the CPU (offsets relative to the base)
// initiator_socket: the unit's own DMA reads and writes into system memory
#pragma once

#include <cstdint>

#include <systemc>
#include <tlm>
#include <tlm_utils/simple_initiator_socket.h>
#include <tlm_utils/simple_target_socket.h>

class Mvu : public sc_core::sc_module {
  // Needed by SC_THREAD outside SC_CTOR on SystemC 2.3.x (3.0 no longer needs it).
  typedef Mvu SC_CURRENT_USER_MODULE;

public:
  static constexpr uint32_t kId = 0x4D565501u;
  static constexpr uint32_t kBusy = 1u, kDone = 2u, kErr = 4u;
  // Estimated cost per bus word and per row, in clock cycles (for CYCLES only).
  static constexpr uint32_t kCyclesPerWord = 2u, kCyclesPerRow = 1u;

  tlm_utils::simple_target_socket<Mvu> target_socket;
  tlm_utils::simple_initiator_socket<Mvu> initiator_socket;

  Mvu(sc_core::sc_module_name name,
      sc_core::sc_time clock_period = sc_core::sc_time(10, sc_core::SC_NS));

  uint32_t status() const { return status_; }

private:
  void b_transport(tlm::tlm_generic_payload &trans, sc_core::sc_time &delay);
  uint32_t read_reg(uint32_t offset) const;
  void write_reg(uint32_t offset, uint32_t value);
  void run();
  bool bus_read32(uint32_t addr, uint32_t &value, sc_core::sc_time &delay);
  bool bus_write32(uint32_t addr, uint32_t value, sc_core::sc_time &delay);

  sc_core::sc_time clock_period_;
  sc_core::sc_event start_event_;
  uint32_t mat_addr_ = 0, vec_addr_ = 0, dst_addr_ = 0, dim_ = 0;
  uint32_t status_ = 0, cycles_ = 0;
};

// Pure compute part, shared with the standalone test: one row dot product.
int32_t mvu_dot(const uint32_t row_words[2], const uint32_t vec_words[2], unsigned cols);
