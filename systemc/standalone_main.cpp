// Standalone SystemC test of the MVU model: a tester drives the register socket,
// a simple memory answers the DMA socket, and every case is checked against the
// golden vectors (build/mvu_vectors.txt from spec/gen_vectors.py).
#include <cstdio>
#include <cstring>
#include <fstream>
#include <sstream>
#include <string>
#include <vector>

#include "mvu.h"

namespace {

constexpr uint32_t kMemSize = 0x10000;
constexpr uint32_t kMat = 0x1000, kVec = 0x1100, kDst = 0x1200;
constexpr uint32_t kSentinel = 0x5A5A5A5Au;

struct Case {
  unsigned rows, cols;
  int mat[64];
  int vec[8];
  int expected[8];
};

std::vector<Case> load_cases(const char *path) {
  std::vector<Case> cases;
  std::ifstream in(path);
  std::string line;
  while (std::getline(in, line)) {
    std::istringstream s(line);
    Case c{};
    s >> c.rows >> c.cols;
    for (int &v : c.mat) s >> v;
    for (int &v : c.vec) s >> v;
    for (unsigned r = 0; r < c.rows; ++r) s >> c.expected[r];
    if (s) cases.push_back(c);
  }
  return cases;
}

class Memory : public sc_core::sc_module {
public:
  tlm_utils::simple_target_socket<Memory> socket;
  std::vector<uint8_t> bytes;

  explicit Memory(sc_core::sc_module_name name)
      : sc_core::sc_module(name), socket("socket"), bytes(kMemSize, 0) {
    socket.register_b_transport(this, &Memory::b_transport);
  }

private:
  void b_transport(tlm::tlm_generic_payload &t, sc_core::sc_time &delay) {
    const uint64_t a = t.get_address();
    const unsigned n = t.get_data_length();
    if (a + n > bytes.size()) {
      t.set_response_status(tlm::TLM_ADDRESS_ERROR_RESPONSE);
      return;
    }
    if (t.is_read()) std::memcpy(t.get_data_ptr(), &bytes[a], n);
    if (t.is_write()) std::memcpy(&bytes[a], t.get_data_ptr(), n);
    delay += sc_core::sc_time(20, sc_core::SC_NS);
    t.set_response_status(tlm::TLM_OK_RESPONSE);
  }
};

class Tester : public sc_core::sc_module {
  typedef Tester SC_CURRENT_USER_MODULE;  // SystemC 2.3.x, see mvu.h

public:
  tlm_utils::simple_initiator_socket<Tester> socket;
  Memory *mem = nullptr;
  std::vector<Case> cases;
  int failures = 0, checks = 0;

  explicit Tester(sc_core::sc_module_name name) : sc_core::sc_module(name), socket("socket") {
    SC_THREAD(run);
  }

private:
  uint32_t access(bool write, uint32_t offset, uint32_t value = 0) {
    tlm::tlm_generic_payload p;
    p.set_command(write ? tlm::TLM_WRITE_COMMAND : tlm::TLM_READ_COMMAND);
    p.set_address(offset);
    p.set_data_ptr(reinterpret_cast<unsigned char *>(&value));
    p.set_data_length(4);
    p.set_streaming_width(4);
    sc_core::sc_time delay = sc_core::SC_ZERO_TIME;
    socket->b_transport(p, delay);
    sc_core::wait(delay);
    if (!p.is_response_ok()) fail("register access error");
    return value;
  }

  void fail(const char *what) {
    ++failures;
    std::printf("FAIL: %s\n", what);
  }

  void put32(uint32_t a, uint32_t v) { std::memcpy(&mem->bytes[a], &v, 4); }
  uint32_t get32(uint32_t a) const {
    uint32_t v;
    std::memcpy(&v, &mem->bytes[a], 4);
    return v;
  }

  uint32_t start_and_wait(uint32_t mat, uint32_t vec, uint32_t dst, unsigned rows, unsigned cols) {
    for (unsigned r = 0; r < 12; ++r) put32(kDst + 4 * r, kSentinel);
    access(true, 0x0C, mat);
    access(true, 0x10, vec);
    access(true, 0x14, dst);
    access(true, 0x18, (rows & 0xFu) | ((cols & 0xFu) << 8));
    access(true, 0x04, 1);
    const uint32_t busy = access(false, 0x08);
    if (rows >= 1 && rows <= 8 && cols >= 1 && cols <= 8 && ((mat | vec | dst) & 3u) == 0 &&
        busy != Mvu::kBusy)
      fail("STATUS not BUSY right after START");
    for (int i = 0; i < 100000; ++i) {
      const uint32_t st = access(false, 0x08);
      if (st & Mvu::kDone) return st;
      sc_core::wait(10, sc_core::SC_NS);
    }
    fail("timeout");
    return 0;
  }

  void run() {
    ++checks;
    if (access(false, 0x00) != Mvu::kId) fail("ID");
    for (const Case &c : cases) {
      for (unsigned i = 0; i < 64; ++i) mem->bytes[kMat + i] = static_cast<uint8_t>(c.mat[i]);
      for (unsigned i = 0; i < 8; ++i) mem->bytes[kVec + i] = static_cast<uint8_t>(c.vec[i]);
      const uint32_t st = start_and_wait(kMat, kVec, kDst, c.rows, c.cols);
      ++checks;
      bool ok = st == Mvu::kDone;
      for (unsigned r = 0; r < 12; ++r) {
        const uint32_t want = r < c.rows ? static_cast<uint32_t>(c.expected[r]) : kSentinel;
        ok &= get32(kDst + 4 * r) == want;
      }
      if (!ok) fail("case result");
    }
    // Error cases: bad dims and misaligned addresses; nothing may be written.
    const unsigned err[][5] = {{0, 4, 0, 0, 0}, {4, 0, 0, 0, 0}, {9, 4, 0, 0, 0}, {4, 9, 0, 0, 0},
                               {4, 4, 1, 0, 0}, {4, 4, 0, 2, 0}, {4, 4, 0, 0, 3}};
    for (const auto &e : err) {
      const uint32_t st = start_and_wait(kMat + e[2], kVec + e[3], kDst + e[4], e[0], e[1]);
      ++checks;
      bool ok = st == (Mvu::kDone | Mvu::kErr);
      for (unsigned r = 0; r < 12; ++r) ok &= get32(kDst + 4 * r) == kSentinel;
      if (!ok) fail("error case");
    }
    std::printf("SystemC MVU model: %d checks, %d failures, sim time %s\n", checks, failures,
                sc_core::sc_time_stamp().to_string().c_str());
    sc_core::sc_stop();
  }
};

}  // namespace

int sc_main(int argc, char **argv) {
  if (argc < 2) {
    std::fprintf(stderr, "usage: %s mvu_vectors.txt\n", argv[0]);
    return 2;
  }
  Memory mem("mem");
  Mvu mvu("mvu");
  Tester tester("tester");
  tester.mem = &mem;
  tester.cases = load_cases(argv[1]);
  tester.socket.bind(mvu.target_socket);
  mvu.initiator_socket.bind(mem.socket);
  sc_core::sc_start();
  if (tester.cases.empty()) {
    std::printf("FAIL: no vectors loaded\n");
    return 1;
  }
  return tester.failures == 0 ? 0 : 1;
}
