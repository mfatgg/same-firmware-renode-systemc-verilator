// Standalone test of the MVU v2 SystemC model, without Renode.
//
// 1. Every scenario of build/mvu_scenarios.txt (spec/gen_vectors.py): initial memory,
//    the exact burst sequence (one TLM transaction per burst), end state, final memory.
// 2. Register semantics: reset values, W1C, START while busy, ABORT while idle, irq.
// 3. Abort: START, then ABORT one clock later on a chain of 8 jobs. The unit must stop
//    at a descriptor boundary (fails with -DMVU_LAZY_SYNC, see PROBLEMS.md).
// Exit code 0 only if everything passes.
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <map>
#include <sstream>
#include <string>
#include <vector>

#include <systemc>
#include <tlm>
#include <tlm_utils/simple_initiator_socket.h>
#include <tlm_utils/simple_target_socket.h>

#include "mvu.h"

using sc_core::sc_time;
using sc_core::SC_NS;

// System memory behind the DMA window: 64 KiB, bus error above, records every
// transaction (bursts never cross 4 KB, so the start address decides).
struct Memory : sc_core::sc_module {
  tlm_utils::simple_target_socket<Memory> socket;
  std::vector<uint32_t> words = std::vector<uint32_t>(0x4000, 0);
  std::vector<std::string> bursts;

  explicit Memory(sc_core::sc_module_name name) : sc_core::sc_module(name), socket("socket") {
    socket.register_b_transport(this, &Memory::b_transport);
  }

  void b_transport(tlm::tlm_generic_payload &t, sc_time &delay) {
    (void)delay;
    const uint32_t addr = static_cast<uint32_t>(t.get_address());
    const unsigned n = t.get_data_length() / 4;
    char line[64];
    std::snprintf(line, sizeof line, "%s %08x %u", t.is_write() ? "w" : "r", addr, n);
    bursts.emplace_back(line);
    if (addr >= 4 * words.size()) {  // 64 KiB window, as rtl/axi_window.sv
      t.set_response_status(tlm::TLM_ADDRESS_ERROR_RESPONSE);
      return;
    }
    auto *data = reinterpret_cast<uint32_t *>(t.get_data_ptr());
    for (unsigned i = 0; i < n; ++i) {
      if (t.is_write()) words[addr / 4 + i] = data[i];
      else data[i] = words[addr / 4 + i];
    }
    t.set_response_status(tlm::TLM_OK_RESPONSE);
  }
};

struct Scenario {
  std::string name;
  uint32_t desc = 0, status = 0, err_code = 0, err_addr = 0, done_count = 0;
  std::map<uint32_t, uint32_t> mem, expect;
  std::vector<std::string> bursts;
};

static std::vector<Scenario> load(const char *path) {
  std::vector<Scenario> out;
  std::ifstream f(path);
  std::string line;
  Scenario sc;
  while (std::getline(f, line)) {
    std::istringstream in(line);
    std::string kind;
    in >> kind;
    if (kind == "S") {
      sc = Scenario();
      in >> sc.name >> std::hex >> sc.desc;
    } else if (kind == "M" || kind == "C") {
      uint32_t a, w;
      in >> std::hex >> a >> w;
      (kind == "M" ? sc.mem : sc.expect)[a] = w;
    } else if (kind == "B") {
      std::string rw;
      uint32_t a;
      unsigned beats;
      in >> rw >> std::hex >> a >> std::dec >> beats;
      char buf[64];
      std::snprintf(buf, sizeof buf, "%s %08x %u", rw.c_str(), a, beats);
      sc.bursts.emplace_back(buf);
    } else if (kind == "E") {
      in >> std::hex >> sc.status >> std::dec >> sc.err_code >> std::hex >> sc.err_addr >>
          std::dec >> sc.done_count;
    } else if (kind == "X") {
      out.push_back(sc);
    }
  }
  return out;
}

struct Tester : sc_core::sc_module {
  typedef Tester SC_CURRENT_USER_MODULE;  // SystemC 2.3.x, see mvu.h
  tlm_utils::simple_initiator_socket<Tester> socket;
  sc_core::sc_in<bool> irq;
  Memory *mem = nullptr;
  std::vector<Scenario> scenarios;
  int errors = 0, checks = 0;

  explicit Tester(sc_core::sc_module_name name) : sc_core::sc_module(name), socket("socket"), irq("irq") {
    SC_THREAD(main);
  }

  uint32_t access(bool write, uint32_t offset, uint32_t value = 0,
                  unsigned char *byte_enable = nullptr) {
    tlm::tlm_generic_payload t;
    if (byte_enable != nullptr) {
      t.set_byte_enable_ptr(byte_enable);
      t.set_byte_enable_length(4);
    }
    sc_time delay = sc_core::SC_ZERO_TIME;
    t.set_command(write ? tlm::TLM_WRITE_COMMAND : tlm::TLM_READ_COMMAND);
    t.set_address(offset);
    t.set_data_ptr(reinterpret_cast<unsigned char *>(&value));
    t.set_data_length(4);
    t.set_streaming_width(4);
    t.set_response_status(tlm::TLM_INCOMPLETE_RESPONSE);
    socket->b_transport(t, delay);
    sc_core::wait(sc_time(10, SC_NS));  // one CPU bus cycle
    return value;
  }
  uint32_t rd(uint32_t off) { return access(false, off); }
  void wr(uint32_t off, uint32_t v) { access(true, off, v); }

  void check(bool ok, const std::string &what) {
    ++checks;
    if (!ok) {
      ++errors;
      if (errors <= 20) std::printf("FAIL: %s\n", what.c_str());
    }
  }

  uint32_t wait_idle() {
    uint32_t st;
    int n = 0;
    while (((st = rd(0x08)) & Mvu::kBusy) && n++ < 1000000) {
    }
    return st;
  }

  void run_scenario(const Scenario &sc) {
    std::fill(mem->words.begin(), mem->words.end(), 0);
    for (auto &[a, w] : sc.mem) mem->words[a / 4] = w;
    mem->bursts.clear();
    wr(0x10, sc.desc);
    wr(0x04, 1);
    uint32_t st = wait_idle();
    const std::string n = sc.name + ": ";
    check((st & Mvu::kEnds) == (sc.status & Mvu::kEnds), n + "STATUS");
    check(rd(0x14) == sc.err_code, n + "ERR_CODE");
    check(rd(0x18) == sc.err_addr, n + "ERR_ADDR");
    check(rd(0x1C) == sc.done_count, n + "DONE_COUNT");
    check(mem->bursts == sc.bursts, n + "burst sequence");
    std::map<uint32_t, uint32_t> got;
    for (uint32_t i = 0; i < mem->words.size(); ++i)
      if (mem->words[i] != 0) got[4 * i] = mem->words[i];
    std::map<uint32_t, uint32_t> want;
    for (auto &[a, w] : sc.expect)
      if (w != 0) want[a] = w;
    check(got == want, n + "final memory");
    wr(0x08, Mvu::kEnds);
  }

  void register_tests() {
    check(rd(0x00) == Mvu::kId, "ID");
    bool zero = true;
    for (uint32_t off = 0x04; off <= 0x24; off += 4) zero &= rd(off) == 0;
    check(zero, "reset values");
    // one 1x1 job: desc 0x100, mat 0x200, vec 0x210, dst 0x220
    std::fill(mem->words.begin(), mem->words.end(), 0);
    mem->words[0x100 / 4] = 0x80000101u;
    mem->words[0x104 / 4] = 0x200;
    mem->words[0x108 / 4] = 0x210;
    mem->words[0x10C / 4] = 0x220;
    mem->words[0x200 / 4] = 3;
    mem->words[0x210 / 4] = 0xFE;  // -2
    wr(0x0C, 0xFFFFFFFFu);
    check(rd(0x0C) == Mvu::kEnds, "IRQ_EN keeps bits 1..3 only");
    wr(0x10, 0x100);
    unsigned char low_byte[4] = {TLM_BYTE_ENABLED, TLM_BYTE_DISABLED, TLM_BYTE_DISABLED,
                                 TLM_BYTE_DISABLED};
    access(true, 0x10, 0x01010101u, low_byte);
    access(true, 0x04, 0x01010101u, low_byte);
    check(rd(0x10) == 0x100 && rd(0x08) == 0, "partial writes are ignored");
    wr(0x04, 2);  // ABORT while idle: ignored
    wr(0x04, 1);
    wr(0x04, 1);  // START while busy: ignored
    check(wait_idle() == Mvu::kDone, "job ends with DONE only");
    check(mem->words[0x220 / 4] == 0xFFFFFFFAu, "result -6");
    check(irq.read(), "irq raised by DONE");
    wr(0x08, 0);
    check(rd(0x08) == Mvu::kDone, "writing 0 keeps DONE");
    wr(0x08, Mvu::kErr | Mvu::kAborted);
    check(rd(0x08) == Mvu::kDone, "writing other bits keeps DONE");
    wr(0x08, Mvu::kDone);
    check(rd(0x08) == 0, "W1C clears DONE");
    check(!irq.read(), "irq drops after W1C");
    wr(0x0C, 0);
  }

  void abort_test() {
    std::fill(mem->words.begin(), mem->words.end(), 0);
    const unsigned n = 8;
    for (unsigned k = 0; k < n; ++k) {
      uint32_t d = 0x1000 + 32 * k;
      mem->words[d / 4] = 0x80000808u;
      mem->words[d / 4 + 1] = 0x2000;
      mem->words[d / 4 + 2] = 0x2100;
      mem->words[d / 4 + 3] = 0x3000 + 32 * k;
      mem->words[d / 4 + 4] = k + 1 < n ? d + 32 : 0;
    }
    for (unsigned i = 0; i < 18; ++i) mem->words[0x2000 / 4 + i] = 0x01010101u;
    mem->words[0x2100 / 4] = mem->words[0x2104 / 4] = 0x01010101u;
    wr(0x10, 0x1000);
    wr(0x04, 1);
    wr(0x04, 2);  // one CPU bus cycle after START
    uint32_t st = wait_idle();
    uint32_t done = rd(0x1C);
    std::printf("abort test: STATUS 0x%x after %u of %u descriptors\n", st, done, n);
    check(st == Mvu::kAborted && done < n, "ABORT taken at a descriptor boundary");
    bool consistent = true;
    for (unsigned k = 0; k < n; ++k)
      consistent &= mem->words[(0x1000 + 32 * k) / 4] == (k < done ? 0x00000808u : 0x80000808u);
    check(consistent, "descriptors before the abort written back, the rest untouched");
    wr(0x08, Mvu::kEnds);
  }

  void main() {
    register_tests();
    for (const auto &sc : scenarios) run_scenario(sc);
    abort_test();
    std::printf("SystemC MVU: %zu scenarios, %d checks, %d failed\n", scenarios.size(), checks,
                errors);
    std::printf(errors == 0 ? "SystemC MVU: PASS\n" : "SystemC MVU: FAIL\n");
    sc_core::sc_stop();
  }
};

int sc_main(int argc, char **argv) {
  if (argc < 2) {
    std::fprintf(stderr, "usage: %s build/mvu_scenarios.txt\n", argv[0]);
    return 2;
  }
  Mvu mvu("mvu");
  Memory memory("memory");
  Tester tester("tester");
  sc_core::sc_signal<bool> irq("irq");
  tester.scenarios = load(argv[1]);
  tester.mem = &memory;
  tester.socket(mvu.target_socket);
  mvu.initiator_socket(memory.socket);
  mvu.irq(irq);
  tester.irq(irq);
  sc_core::sc_start();
  return tester.errors == 0 && !tester.scenarios.empty() ? 0 : 1;
}
