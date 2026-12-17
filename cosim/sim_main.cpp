// Verilated MVU RTL as a Renode co-simulated peripheral (socket mode).
// Renode starts this executable with two ports; register accesses arrive on the
// AXI4-Lite bus, the MVU's DMA goes out on the AXI4 manager bus to Renode's sysbus.
// Pattern follows Renode's verilated samples (antmicro/renode-verilator-integration).
#include <cstdio>
#include <cstdlib>

#include <verilated.h>

#include "Vmvu_axi.h"
#include "src/buses/axi-slave.h"
#include "src/buses/axilite.h"
#include "src/renode_bus.h"

static RenodeAgent *agent = new RenodeAgent;
static Vmvu_axi *top = new Vmvu_axi;

// Renode's library never calls handleInterrupts() itself: forward IRQ changes after
// every evaluation of the model.
static void eval() {
  top->eval();
  agent->handleInterrupts();
}

static void init_agent(RenodeAgent *a) {
  AxiLite *regs = new AxiLite();
  regs->clk = &top->clock;
  regs->rst = &top->reset;
  regs->awaddr = &top->s_axil_awaddr;
  regs->awprot = &top->s_axil_awprot;
  regs->awvalid = &top->s_axil_awvalid;
  regs->awready = &top->s_axil_awready;
  regs->wdata = &top->s_axil_wdata;
  regs->wstrb = &top->s_axil_wstrb;
  regs->wvalid = &top->s_axil_wvalid;
  regs->wready = &top->s_axil_wready;
  regs->bresp = &top->s_axil_bresp;
  regs->bvalid = &top->s_axil_bvalid;
  regs->bready = &top->s_axil_bready;
  regs->araddr = &top->s_axil_araddr;
  regs->arprot = &top->s_axil_arprot;
  regs->arvalid = &top->s_axil_arvalid;
  regs->arready = &top->s_axil_arready;
  regs->rdata = &top->s_axil_rdata;
  regs->rresp = &top->s_axil_rresp;
  regs->rvalid = &top->s_axil_rvalid;
  regs->rready = &top->s_axil_rready;
  regs->evaluateModel = &eval;

  // "AxiSlave" in Renode's library = Renode is the subordinate: the RTL's
  // AXI manager reads and writes Renode's system bus through it.
  AxiSlave *dma = new AxiSlave(32, 32);
  dma->aclk = &top->clock;
  dma->aresetn = &top->reset;  // active high here, see INVERT_RESET
  dma->awid = &top->m_axi_awid;
  dma->awaddr = &top->m_axi_awaddr;
  dma->awlen = &top->m_axi_awlen;
  dma->awsize = &top->m_axi_awsize;
  dma->awburst = &top->m_axi_awburst;
  dma->awlock = &top->m_axi_awlock;
  dma->awcache = &top->m_axi_awcache;
  dma->awprot = &top->m_axi_awprot;
  dma->awqos = &top->m_axi_awqos;
  dma->awvalid = &top->m_axi_awvalid;
  dma->awready = &top->m_axi_awready;
  dma->wdata = &top->m_axi_wdata;
  dma->wstrb = &top->m_axi_wstrb;
  dma->wlast = &top->m_axi_wlast;
  dma->wvalid = &top->m_axi_wvalid;
  dma->wready = &top->m_axi_wready;
  dma->bid = &top->m_axi_bid;
  dma->bresp = &top->m_axi_bresp;
  dma->bvalid = &top->m_axi_bvalid;
  dma->bready = &top->m_axi_bready;
  dma->arid = &top->m_axi_arid;
  dma->araddr = &top->m_axi_araddr;
  dma->arlen = &top->m_axi_arlen;
  dma->arsize = &top->m_axi_arsize;
  dma->arburst = &top->m_axi_arburst;
  dma->arlock = &top->m_axi_arlock;
  dma->arcache = &top->m_axi_arcache;
  dma->arprot = &top->m_axi_arprot;
  dma->arqos = &top->m_axi_arqos;
  dma->arvalid = &top->m_axi_arvalid;
  dma->arready = &top->m_axi_arready;
  dma->rid = &top->m_axi_rid;
  dma->rdata = &top->m_axi_rdata;
  dma->rresp = &top->m_axi_rresp;
  dma->rlast = &top->m_axi_rlast;
  dma->rvalid = &top->m_axi_rvalid;
  dma->rready = &top->m_axi_rready;
  dma->evaluateModel = &eval;

  a->addBus(regs);
  a->addBus(dma);
  a->registerInterrupt(&top->irq, 0);  // GPIO 0 -> cpu@4 in renode/soc_rtl.repl
}

// Needed by the library for the native (shared library) mode.
RenodeAgent *Init() {
  agent->connectNative();
  init_agent(agent);
  return agent;
}

int main(int argc, char **argv) {
  if (argc < 3) {
    std::printf("Usage: %s receiverPort senderPort [address]\n", argv[0]);
    return 1;
  }
  const char *address = argc < 4 ? "127.0.0.1" : argv[3];
  Verilated::commandArgs(argc, argv);
  agent->connect(std::atoi(argv[1]), std::atoi(argv[2]), address);
  init_agent(agent);
  agent->simulate();
  agent->reset();
  top->final();
  return 0;
}
