// The MVU model as a Renode peripheral: Renode starts this process (see
// renode/soc.resc) and connects over TCP through renode_bridge, the SystemC side
// of Renode's SystemCPeripheral. Register accesses arrive on the bridge's
// initiator socket; the MVU's DMA goes out through the bridge's target socket
// onto Renode's system bus.
#include <systemc>

#include "mvu.h"
#include "renode_bridge.h"

int sc_main(int argc, char **argv) {
  if (argc < 3) {
    return 2;
  }
  renode_bridge bridge("bridge", argv[1], argv[2]);
  Mvu mvu("mvu");
  bridge.initiator_socket(mvu.target_socket);
  bridge.target_socket(mvu.initiator_socket);
  sc_core::sc_start();
  return 0;
}
