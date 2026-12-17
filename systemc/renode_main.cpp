// The MVU model as a Renode peripheral: Renode starts this process (see
// renode/fw.robot) and connects over TCP through renode_bridge, the SystemC side
// of Renode's SystemCPeripheral. Register accesses arrive on the bridge's
// initiator socket; the MVU's DMA goes through the DMA window (bus error at and
// above 0x10000) and the bridge's target socket onto Renode's system bus. The
// interrupt drives the bridge's GPIO 0 (-> cpu@4 in renode/soc.repl).
#include <systemc>

#include "mvu.h"
#include "renode_bridge.h"

int sc_main(int argc, char **argv) {
  if (argc < 3) {
    return 2;
  }
  renode_bridge bridge("bridge", argv[1], argv[2]);
  Mvu mvu("mvu");
  DmaWindow window("window", 0x10000u);
  sc_core::sc_signal<bool, sc_core::SC_MANY_WRITERS> irq("irq");
  bridge.initiator_socket(mvu.target_socket);
  mvu.initiator_socket(window.target_socket);
  window.initiator_socket(bridge.target_socket);
  mvu.irq(irq);
  bridge.gpio_ports_in[0](irq);
  sc_core::sc_start();
  return 0;
}
