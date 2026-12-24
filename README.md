# YuanGrid / YuanRDMA

English | [简体中文](README.zh.md)

<p align="center">
  <img src="docs/logo/YuanRDMA.png" alt="YuanRDMA" width="880">
</p>

<p align="center">
  <img src="https://img.shields.io/badge/ARCH-X86__64%20%7C%20ARM__64-612B9B?style=flat-square&labelColor=B48B2E" alt="ARCH X86_64 | ARM64">
  <img src="https://img.shields.io/badge/ETHERNET-400G-612B9B?style=flat-square&labelColor=B48B2E" alt="ETHERNET 400G">
  <img src="https://img.shields.io/badge/PORT-1x400G%20%7C%20200G%20%7C%20100G%20%7C%2040G-612B9B?style=flat-square&labelColor=B48B2E" alt="PORT 1x400G | 200G | 100G | 40G">
  <img src="https://img.shields.io/badge/PCIE-GEN5%20X16-612B9B?style=flat-square&labelColor=B48B2E" alt="PCIE GEN5 X16">
  <img src="https://img.shields.io/badge/FPGA-AGILEX%207%20I-612B9B?style=flat-square&labelColor=B48B2E" alt="FPGA AGILEX 7 I">
</p>

<p align="center">
  <img src="https://img.shields.io/badge/RDMA-ROCEv2%20RC%20%7C%20UD-612B9B?style=flat-square&labelColor=B48B2E" alt="RDMA RoCEv2 RC | UD">
  <img src="https://img.shields.io/badge/UBUNTU-22.04-612B9B?style=flat-square&labelColor=B48B2E" alt="UBUNTU 22.04">
  <img src="https://img.shields.io/badge/RDMA--CORE-v66-612B9B?style=flat-square&labelColor=B48B2E" alt="RDMA-CORE v66">
  <img src="https://img.shields.io/badge/CUDA-12.4-612B9B?style=flat-square&labelColor=B48B2E" alt="CUDA 12.4">
  <img src="https://img.shields.io/badge/NCCL-2.22.3-612B9B?style=flat-square&labelColor=B48B2E" alt="NCCL 2.22.3">
  <img src="https://img.shields.io/badge/QUARTUS%20PRIME-26.1.1-612B9B?style=flat-square&labelColor=B48B2E" alt="QUARTUS PRIME 26.1.1">
</p>

YuanRDMA is the FPGA-based 400G RoCEv2 RDMA SmartNIC from [YuanGrid](http://www.yuangrid.com), shipped as the **YuanNIC** product line. The RDMA transport engine is native to the FPGA, and the card presents itself to the host as a standard Ethernet NIC plus a standard RDMA device: ordinary Ethernet on the wire, standard `libibverbs` / `rdma-core` provider on the RDMA side, unmodified upstream perftest, and bidirectional interoperability with NVIDIA ConnectX-7 NICs on the same network.

**In one line:** one QP transmits at 353 Gb/s (88.3% of 400GbE line rate) and RDMA write latency is 2.67–2.70 µs, measured against a ConnectX-7 on a direct 400GbE link. Firmware `R26.12.06-B0171`, upstream perftest, MTU 1024 — the conditions and the full table are in [section 6](#6-performance). Nothing here needs a patch to perftest, rdma-core or NCCL.

The software stack follows the standard kernel path: `yuannic.ko` registers the ports as Ethernet devices and `yuanrdma.ko` plugs into `ib_core`, so applications reach verbs through rdma-core. Ethernet traffic and RDMA share one card, and the RoCE data plane runs on the card without passing through the host protocol stack.

At the hardware level YuanNIC brings link timing optimization and protocol offload to high-speed interconnect: wire-rate packet processing, ultra-low transport latency, 400G optical ports, programmable offload, PFC lossless networking and DCQCN congestion control. The 400G port can be configured as 1x400G / 1x200G / 1x100G / 1x40G, so one card serves both a full-speed spine and an existing slower network or test bench.

On the host side both **X86_64** and **ARM_64** are supported. RTL, firmware build, kernel drivers, the user-space provider and the on-board test tooling form one complete hardware and software stack.

> This is the YuanNIC open-source project, releasing RTL, driver and tool sources under Apache-2.0.

## What is open, and what you need

Being explicit about the boundary saves everyone a round trip. The short version: the RTL is source you can read and change, the host software stack builds from this repository, and you need a card plus a Quartus licence to produce firmware and to get line-rate numbers.

| What | Status | What you need |
| --- | --- | --- |
| RDMA / RoCEv2 transport RTL, MAC glue, register map | Open, in this repository | Nothing — it is source |
| Kernel drivers (`yuannic.ko`, `yuanrdma.ko`) | Open | Ubuntu 22.04 kernel 5.15 headers matching `uname -r` |
| rdma-core provider (`libyuanrdma`) and `yuancli` / `ynictrl` | Open | rdma-core v66, built from this tree |
| Test tooling (`roce_perf_test.sh`, `roce_func_test.sh`, `flash_and_init.sh`) | Open | A card for the on-board parts |
| Firmware image (`.sof` / `.rpd` / `.jic`) | **Built, not prebuilt** | Quartus Prime Pro 26.1.1 **and** a licence to the Altera IP the build instantiates |
| Partner-licensed RTL and board reference designs | **Not distributed** | Covered in section 12; licence headers are kept in place |
| A card to run on | **Hardware required** | YuanNIC-NH400-A or YuanNIC-NH400-C. The line-rate numbers need a card |

If you want a card to evaluate rather than buy, say so — see [section 11](#11-contributing). We loan evaluation cards under a short agreement, and a one-page write-up of the results, good or bad, is part of the deal.

## Contents

- [What is open, and what you need](#what-is-open-and-what-you-need)
- [1 Ecosystem](#1-ecosystem)
- [2 Application Scenarios and Customers](#2-application-scenarios-and-customers)
- [3 Architecture](#3-architecture)
  - [3.1 On-card data path](#31-on-card-data-path)
  - [3.2 Communication control path](#32-communication-control-path)
- [4 Key Features](#4-key-features)
  - [4.1 RDMA line-rate transport](#41-rdma-line-rate-transport)
  - [4.2 Intelligent acceleration](#42-intelligent-acceleration)
  - [4.3 Continuous evolution](#43-continuous-evolution)
  - [4.4 Interfaces and software](#44-interfaces-and-software)
- [5 Resource Scale](#5-resource-scale)
- [6 Performance](#6-performance)
- [7 Supported Hardware](#7-supported-hardware)
- [8 Software Environment](#8-software-environment)
- [9 Quick Start](#9-quick-start)
- [10 Key Capabilities and Roadmap](#10-key-capabilities-and-roadmap)
  - [10.1 Key capabilities](#101-key-capabilities)
  - [10.2 Broader workload coverage](#102-broader-workload-coverage)
  - [10.3 800G (2027 target)](#103-800g-2027-target)
  - [10.4 Known issues](#104-known-issues)
- [11 Contributing](#11-contributing)
- [12 License](#12-license)

## 1 Ecosystem

YuanRDMA is developed in the open, and we want it to grow through collaboration. Research institutes, universities, equipment vendors, AI computing centres and test/certification bodies are all in scope: where hardware is needed we provide cards and a test environment, and where realism is needed participants bring their own workloads and tune against them with us. Protocol extensions and validation of new mechanisms, congestion control and lossless-Ethernet tuning, driver and user-space stack improvements, interoperability testing and fault reproduction, documentation and teaching material are all worth investing in together — issues found, requirements raised and data produced all flow back into this open line of development.

Organisations and individuals interested in taking part are welcome to email [sales@yuangrid.com](mailto:sales@yuangrid.com) — see [section 11](#11-contributing) for who to contact about what, and for the reply time you can expect.

## 2 Application Scenarios and Customers

1. **Operators building their own AI clusters → the interconnect layer of training and inference clusters → standard verbs plus programmable congestion control.** Multi-node communication in large-model training (AllReduce / AllGather / ReduceScatter) is bulk GPU-memory movement, and the variable that decides a cluster's effective compute. YuanNIC speaks standard verbs, so NCCL's built-in IB verbs plugin runs unmodified; multiple QPs in parallel push the transmit direction to 88% of line rate, while PFC lossless plus DCQCN hold collective bandwidth deterministic across a shared Ethernet fabric. Once a cluster passes a hundred GPUs, congestion parameters and retransmission behaviour have to follow its scale — programmability is what turns the network from an unpredictable bottleneck into a plannable extension of compute.

2. **Distributed and object storage vendors → NVMe-oF front ends and the data plane of KV / object stores → low latency plus MR capacity.** RDMA Read / Write bypass the kernel stack, with a single write at roughly 2.7 µs; 128 QPs and up to 512 MiB per MR carry NVMe-oF front ends and the data plane of distributed KV / object stores. Workloads that repeatedly write one large buffer to a remote node — KVCache offload, parameter servers — are exactly the shape Write with Immediate plus asynchronous completion was built for. The boundary between storage and compute is redrawn: remote memory costs almost as little to reach as local memory.

3. **Inference service providers → KV-cache transfer between nodes under prefill/decode disaggregation → direct GPU-memory access with no staging copies.** GPUDirect RDMA (dma-buf MR registration) carries data straight to GPU memory without staging through host memory, removing two copies when KV cache moves between nodes; IBGDA lets the GPU ring the doorbell itself, lifting the CPU off the submission path. GPUDirect RDMA is validated on board (perftest and NCCL send and receive GPU memory directly), and IBGDA on-board validation is in progress — communication moving from "the CPU does it on our behalf" to "the device does it itself" is the precondition for inference clusters at ten-thousand-GPU scale.

4. **Network equipment and test-instrument vendors → a 400G peer NIC and interop test cases → fully configurable lossless-Ethernet parameters.** A single 400GbE port, per-priority PFC gating and register-configurable ECN + DCQCN let the card act as a switch's peer NIC under PFC / ECN and reproduce real behaviour, or stand in a 400G test instrument's port position; dropping to 200G / 100G / 40G plugs it into existing environments directly. In fabrics at hyperscale, stability comes down to the determinism of every parameter on the lossless path — and determinism can only be verified when those parameters can be read and changed.

5. **Research institutes and universities → a platform for protocol research and teaching → a fully open stack, with changes verified on real hardware.** RTL, drivers and provider all live in this repository; changing a protocol field, a congestion algorithm or a retransmission policy means rebuilding firmware, with no NIC project to build from scratch. The card stays programmable instead of fixed at manufacture, so it can carry a new mechanism and be measured at 400G — exactly what RDMA, congestion-control and FPGA networking research needs.

## 3 Architecture

### 3.1 On-card data path

Only WQE submission and CQE collection cross PCIe — data-plane packets enter and leave through the F-tile MAC and are assembled and parsed inside the engine, never touching the host software stack.

![YuanNIC on-card data path](docs/image/on-card-datapath-en.png)

From the wire up: 400G QSFP-112 through the F-tile Ethernet Hard IP (MAC + PCS + RS-FEC); traffic management handles priority queues, the PFC gate and RX classification (RoCE UDP 4791 to the engine, everything else to netdev); the RoCEv2 transport engine does TX assembly and RX parsing, PSN and retransmission, ICRC generation and checking, and DCQCN's RP rate limiting and CNP generation; the host interface maintains the doorbell, QPC / CQC tables, MR / MTT translation cache and CQ / EQ; the DMA layer ties both sides together with AXI MCDMA's BAM (CSR / doorbell), BAS (engine-initiated WQE fetch and CQE write-back) and MCDMA (netdev). Port rate only affects the MAC and link-layer configuration — engine and software stack stay the same.

### 3.2 Communication control path

The full path of one RDMA operation, from application submission to usable data on the peer. Three control paths coexist and share the same verbs semantics and completion queue, so applications never distinguish them: regular verbs (the CPU builds and submits the WQE), IBGDA (the GPU rings the doorbell itself) and GPUDirect RDMA (data moves directly between GPU memory and the NIC, with no CPU staging).

![YuanNIC control and data paths](docs/image/control-path-en.png)

1. The application calls `ibv_post_send`, builds a WQE in host memory, writes it to the SQ and rings the doorbell (BAR2 UAR page, WC-mapped).
2. The NIC DMA-fetches the WQE, checks `lkey / rkey` against the QPC and translates through the MTT to a physical address.
3. The engine assembles the packet — BTH / RETH / AETH / DETH + payload + ICRC — and admits it according to the PFC gate and the DCQCN token bucket.
4. The packet crosses the 400GbE link (or 200 / 100 / 40GbE); the peer orders it by PSN, writes the payload to memory and returns ACK / NAK in hardware; under congestion the switch marks ECN and the peer returns CNP.
5. On completion the NIC writes the CQE back to host memory; the application polls the CQ and returns the buffer by `wr_id`.
6. For RDMA Write the peer's memory is written by the NIC itself, with no peer CPU involvement; for Send the CQE is produced only after the NIC has written the payload into the RQ buffer.
7. With GPUs: after a `dma-buf` MR registration the data goes straight to device memory, and IBGDA lets the GPU ring the doorbell, taking the CPU off the submission path.

## 4 Key Features

### 4.1 RDMA line-rate transport

- **Native stack**: RoCEv2 RC / UD in RTL; assembly and parsing happen on the card, off the host software stack.
- **RC semantics**: Write / Write with Immediate / Read / Send / Send with Immediate; PSN, ACK / NAK, Go-back-N retransmission and timeouts, and ICRC all in hardware. NAK and retransmission follow the IBTA specification: one NAK-Sequence per PSN gap, with NAK-Sequence, implied NAK and timeouts sharing `retry_count`; verified against ConnectX-7.
- **UD semantics**: Send / Send with Immediate (with DETH); the CQE reports the source QPN.
- **Single-QP line rate**: one QP transmits at 353 Gb/s (88% of line rate), on par with 4 QPs — the transmit direction is now capped by port bandwidth. `QP_NUM` defaults to 128, scalable to 4096.
- **On-card loopback**: when the destination QP is on the same card, packets loop back inside the card without touching the wire; local-destination request admission keeps WRITE / SEND lossless, at 264 Gb/s for one QP and 375 Gb/s for 4 QPs. READ is throttled per chunk by loopback credit at the responder and is lossless on its own (207 Gb/s for one QP, 378 Gb/s for 4 QPs); when it runs concurrently with wire traffic the loopback FIFO can still overflow and drop frames (see [10.4](#104-known-issues)).
- **Two connection setups**: RoCE CM (CM MADs over QP1 / GSI, the standard `rdma_cm` route), or TCP-based exchange (NCCL and perftest trade QP information over verbs, no CM needed).
- **QPN window**: QPNs sit in a base-aligned contiguous window; `FORCE_MAX_QP` / `FORCE_QPN_BASE` stay in sync between software and RTL.
- **PFC lossless**: per-priority transmit admission per IEEE 802.1Qbb, PFC frames handled by the F-tile hard MAC.
- **Receive steering**: RoCE data frames and MAC Control (PAUSE / PFC) frames are filtered on the card before the netdev path, so a saturated RoCE link leaves netdev receive and its interrupts untouched.
- **DCQCN**: full RP / NP / CNP across every QP, all parameters register-configurable.
- **Run-time tuning**: PFC priorities, DSCP, ECN thresholds, DCQCN rates and timers readable and writable online, no firmware rebuild.
- **Multi-rate port**: 1x400G / 1x200G / 1x100G / 1x40G selected by firmware build; the verbs interface and the software stack above it stay unchanged.

### 4.2 Intelligent acceleration

- **Offload points**: MAC classification and timestamping, traffic-management shaping, RoCE assembly and retransmission, DMA movement and write-back all move to hardware as needed.
- **Protocol offload**: TCP / UDP / RoCEv2 assembly and parsing, ICRC checking and checksum in hardware.
- **Policy steering**: classify on five-tuple, DSCP, VLAN or custom fields and route to the RDMA engine, netdev or drop.
- **Congestion and reliability offload**: PFC gating, ECN marking, DCQCN rate limiting, loss detection and retransmission, independent of kernel timers.
- **Programmability**: protocol fields, congestion algorithms, retransmission policy and shaping parameters open at RTL and register level; a policy change is a firmware rebuild.
- **Visibility**: `yuancli` for PFC / DSCP / ECN / DCQCN configuration, register and counter diagnostics and hang snapshots; `ynictrl` for NIC management.

### 4.3 Continuous evolution

- **Online firmware upgrade**: images are written to the configuration device over on-board Active Serial x4 (outputs `.sof` / `.rpd` / `.jic`). After the write the link re-enumerates and the drivers reload while the host OS keeps running — one script chains flash → re-enumerate → load drivers → configure network → self-check.
- **Version rollback**: images are identified by version and card model (`YN400GA7B027A` for NH400-A, `YN400GA7B041C` for NH400-C) and multiple versions coexist, so rolling back is flashing the previous image. Upgrades touch only the configuration device and install nothing into the host system.
- **Layered upgrades**: firmware, kernel drivers (built against `uname -r`), and the user-space provider evolve separately, so changing one does not disturb the others; with parameters readable and writable at run time, tuning needs no firmware rebuild and upgrading needs no OS reinstall.
- **Diagnosable**: `yuancli` and `ynictrl` read registers and counters and export hang snapshots; together with perftest, `roce_perf_test.sh` regression runs and hardware-side packet capture, a fault can be traced from symptom to register state instead of guessed at.
- **Interoperable with upper-layer software**: `rdma_cm`, NCCL and perftest keep their existing paths, while `yuancli` / `ynictrl` and the control plane expose read and drive access upward, so monitoring and policy fit into existing operations tooling.
- **Verifiable changes**: RTL, drivers and provider share one repository, so a change to protocol fields, a congestion algorithm, retransmission policy or queue shaping is one rebuild away from firmware and an on-board regression run against ConnectX-7.

### 4.4 Interfaces and software

- **Host interface**: PCIe Gen5 x16 (R-tile) + AXI MCDMA; doorbell, WQE fetch and CQE write-back are all hardware.
- **Kernel drivers**: `yuannic.ko` for netdev, `yuanrdma.ko` into `ib_core` for the RDMA device.
- **Provider**: `libyuanrdma` built from the same rdma-core v66 tree, isolated from the system DOCA stack.

## 5 Resource Scale

Queues, tables and memory translation are consolidated below; the figures follow parameterized configuration such as `QP_NUM` and can change with firmware.

<table width="100%" style="width:100%;border:0;border-collapse:collapse">
<tr><td style="border:0;padding:0">

<table width="100%" style="width:100%">
<tr><th style="width:48%">Item</th><th style="width:52%">Specification</th></tr>
<tr><td style="width:48%">QPs</td><td style="width:52%">128 by default, scalable to 4096 (<code>QP_NUM</code>)</td></tr>
<tr><td style="width:48%">CQs</td><td style="width:52%">64</td></tr>
<tr><td style="width:48%">SQ / RQ depth</td><td style="width:52%">4096</td></tr>
<tr><td style="width:48%">CQ depth</td><td style="width:52%">up to 32768</td></tr>
<tr><td style="width:48%">Connection setup</td><td style="width:52%">CM MADs over QP1 / GSI</td></tr>
<tr><td style="width:48%">MTT entries</td><td style="width:52%">131072</td></tr>
<tr><td style="width:48%">Max per MR</td><td style="width:52%">512 MiB</td></tr>
<tr><td style="width:48%">Checking and translation</td><td style="width:52%"><code>lkey / rkey</code> checks and the address-translation cache in hardware</td></tr>
<tr><td style="width:48%">GPU memory access</td><td style="width:52%"><code>dma-buf</code> MR registration (<code>ibv_reg_dmabuf_mr</code>, kernel ≥ 5.12); validated on board with perftest and NCCL</td></tr>
</table>

</td></tr>
</table>

## 6 Performance

Setup: YuanNIC-NH400-C (PCIe Gen5 x16), peer NVIDIA ConnectX-7 (PCIe Gen5 x16), both hosts Intel Xeon servers, 400GbE direct link, IB MTU 1024, upstream perftest. Bandwidth cases use 1 MiB messages, 30 s each; latency cases use 2 B messages, 5000 iterations each, and the tables list perftest's typical (median) values. Figures from image `R26.12.06-B0171-20261223-1X400G`.

<table width="100%" style="width:100%;border:0;border-collapse:collapse">
<tr><td style="border:0;padding:0">

<table width="100%" style="width:100%">
<tr><th style="width:26%">Case</th><th style="width:37%">YuanNIC as client</th><th style="width:37%">YuanNIC as server</th></tr>
<tr><td style="width:26%"><code>ib_write_bw</code> (1 QP)</td><td style="width:37%"><strong>353.1 Gb/s (88.3%)</strong></td><td style="width:37%">264.3 Gb/s (66.1%)</td></tr>
<tr><td style="width:26%"><code>ib_read_bw</code> (1 QP)</td><td style="width:37%">206.8 Gb/s (51.7%)</td><td style="width:37%">85.9 Gb/s (21.5%)</td></tr>
<tr><td style="width:26%"><code>ib_send_bw</code> (1 QP)</td><td style="width:37%"><strong>353.0 Gb/s (88.3%)</strong></td><td style="width:37%">264.0 Gb/s (66.0%)</td></tr>
<tr><td style="width:26%"><code>ib_write_bw</code> (4 QP)</td><td style="width:37%"><strong>353.1 Gb/s (88.3%)</strong></td><td style="width:37%"><strong>370.1 Gb/s (92.5%)</strong></td></tr>
<tr><td style="width:26%"><code>ib_read_bw</code> (4 QP)</td><td style="width:37%"><strong>370.3 Gb/s (92.6%)</strong></td><td style="width:37%"><strong>327.7 Gb/s (81.9%)</strong></td></tr>
</table>

</td></tr>
</table>

Percentages are of the 400 Gb/s line rate. With MTU 1024 the payload ceiling of a 400GbE port is about 370 Gb/s. A single QP transmits at 353 Gb/s, on par with 4 QPs, so the transmit direction is capped by port bandwidth. In the receive direction, with 4 QPs `ib_write_bw` with YuanNIC as server reaches 370 Gb/s and `ib_read_bw` with YuanNIC as client reaches 370 Gb/s, also at the port ceiling; a single QP receives (write / send with YuanNIC as server) at about 264 Gb/s. Single-QP RDMA Read reaches 207 Gb/s with YuanNIC as client and about 86 Gb/s as server, and remains the weak spot for single-QP workloads.

Latency (2 B messages, one-way, typical / p99):

<table width="100%" style="width:100%;border:0;border-collapse:collapse">
<tr><td style="border:0;padding:0">

<table width="100%" style="width:100%">
<tr><th style="width:26%">Case</th><th style="width:37%">YuanNIC as client</th><th style="width:37%">YuanNIC as server</th></tr>
<tr><td style="width:26%"><code>ib_write_lat</code></td><td style="width:37%"><strong>2.67 / 2.88 µs</strong></td><td style="width:37%"><strong>2.70 / 2.89 µs</strong></td></tr>
<tr><td style="width:26%"><code>ib_read_lat</code></td><td style="width:37%">4.51 / 4.75 µs</td><td style="width:37%">3.07 / 3.28 µs</td></tr>
<tr><td style="width:26%"><code>ib_send_lat</code></td><td style="width:37%">2.90 / 3.09 µs</td><td style="width:37%">2.91 / 3.06 µs</td></tr>
</table>

</td></tr>
</table>

Write latency is 2.67–2.70 µs on both ends and send latency 2.90–2.91 µs; read latency is 4.51 µs as client and 3.07 µs as server. p99 runs about 0.2 µs above typical. Latency is sensitive to the host CPU's power state: the tables were measured on idle hosts, and when other cores on the host are busy and the CPU stays out of deep power-saving states, typical drops by about 0.3–0.7 µs. Each figure is the median of 4 runs; compare regressions across versions by the typical of repeated runs under the same host conditions.

## 7 Supported Hardware

<table width="100%" style="width:100%;border:0;border-collapse:collapse">
<tr>
<td width="62%" valign="top" style="border:0;padding:0">

<table width="100%" style="width:100%">
<tr><th style="width:48%">Item</th><th style="width:52%">Specification</th></tr>
<tr><td style="width:48%">Model</td><td style="width:52%">YuanNIC-NH400-A / YuanNIC-NH400-C</td></tr>
<tr><td style="width:48%">FPGA device</td><td style="width:52%">Agilex 7 I <code>AGIB027</code> (NH400-A) / <code>AGIB041</code> (NH400-C)</td></tr>
<tr><td style="width:48%">Network port</td><td style="width:52%">1 × 400G QSFP-112 (F-tile 4x112)</td></tr>
<tr><td style="width:48%">Port modes</td><td style="width:52%">1x400G / 1x200G / 1x100G / 1x40G on the same cage, set by firmware</td></tr>
<tr><td style="width:48%">Host interface</td><td style="width:52%">PCIe Gen5 x16 (R-tile)</td></tr>
<tr><td style="width:48%">Core clock</td><td style="width:52%">RoCE engine at 250 MHz</td></tr>
<tr><td style="width:48%">Configuration</td><td style="width:52%">Active Serial x4</td></tr>
<tr><td style="width:48%">Card model</td><td style="width:52%"><code>YN400GA7B027A</code> (NH400-A) / <code>YN400GA7B041C</code> (NH400-C)</td></tr>
</table>

</td>
<td width="38%" valign="middle" align="center" style="border:0;padding:0">
  <img src="docs/image/YuanNIC-NH400.png" alt="YuanNIC-NH400" width="300">
</td>
</tr>
</table>

The port mode is chosen at firmware build time and takes effect after link negotiation; switching rate changes only MAC and link-layer configuration, leaving the verbs interface and the software stack untouched. Interoperability is validated against NVIDIA ConnectX-7. PCIe Gen5 x16 keeps the host-side bandwidth roughly at parity with 400GbE line rate, so the host interface does not become the first bottleneck.

## 8 Software Environment

<table width="100%" style="width:100%;border:0;border-collapse:collapse">
<tr><td style="border:0;padding:0">

<table width="100%" style="width:100%">
<tr><th style="width:22%"><strong>Item</strong></th><th style="width:18%"><strong>Version</strong></th><th style="width:60%"><strong>Notes</strong></th></tr>
<tr><td style="width:22%">OS</td><td style="width:18%">Ubuntu 22.04, kernel <code>5.15.0-203-generic</code></td><td style="width:60%">X86_64 and ARM_64; on-board validation was done on X86_64, and driver vermagic must match <code>uname -r</code></td></tr>
<tr><td style="width:22%">Host architecture</td><td style="width:18%">X86_64, ARM_64</td><td style="width:60%">Drivers, provider and tooling all have build paths on both</td></tr>
<tr><td style="width:22%">RDMA user space</td><td style="width:18%">rdma-core v66 (built from this repository, PABI 65)</td><td style="width:60%">Provider is built against the same rdma-core tree; no stable external ABI, so it must be rebuilt per architecture</td></tr>
<tr><td style="width:22%">System RDMA stack</td><td style="width:18%">DOCA 3.5.0</td><td style="width:60%">Coexists in isolation, no uninstall needed</td></tr>
<tr><td style="width:22%">CUDA</td><td style="width:18%">12.4</td><td style="width:60%">Only needed for NCCL / GPUDirect RDMA (T4 = sm_75, <code>NVCC_GENCODE=compute_75,sm_75</code>)</td></tr>
<tr><td style="width:22%">NCCL</td><td style="width:18%">2.22.3</td><td style="width:60%">Built from source; verified compatible with the 2.19.3–2.22.3 range</td></tr>
<tr><td style="width:22%">nccl-tests</td><td style="width:18%">v2.21.1</td><td style="width:60%">Test suite matching the NCCL 2.21 / 2.22 API; two-node <code>all_reduce_perf</code></td></tr>
<tr><td style="width:22%">Compilers</td><td style="width:18%">gcc 11 / g++ 11</td><td style="width:60%">Ubuntu 22.04 default; the <code>5.15</code> kernel is built with it, so <code>code/kernel</code> builds with a plain <code>make</code></td></tr>
<tr><td style="width:22%">Build tools</td><td style="width:18%">cmake, ninja, make, autoconf/flex/bison</td><td style="width:60%">cmake + ninja for rdma-core and the provider, autotools for perftest</td></tr>
<tr><td style="width:22%">FPGA toolchain</td><td style="width:18%">Quartus Prime Pro 26.1.1</td><td style="width:60%">Used only to produce firmware</td></tr>
</table>

</td></tr>
</table>

## 9 Quick Start

### 9.1 Prepare the environment

- Ubuntu 22.04 on an X86_64 or ARM_64 host; Quartus Prime Pro **26.1.1** (only needed to build firmware)
- Check system dependencies with `./deploy/yuanrdma_install.sh --check` and install missing ones with `sudo ./deploy/yuanrdma_install.sh`; see [INSTALL.md](INSTALL.md) (Chinese).
  The user package `YuanNIC_User_Package` also ships the installation guide (`INSTALL.md` at the package root) and this script (`tools/yuanrdma_install.sh`),
  so after unpacking you can run `./tools/yuanrdma_install.sh --check` inside the package directory

### 9.2 Flash, load drivers and test

```bash
cd deploy                                  # from the repository root
./flash_and_init.sh --flash <image>        # flash → PCIe re-enumerate → load drivers → configure network → self-check
./flash_and_init.sh                        # no flashing; just bring drivers and network back up
ibv_devinfo -d yuanrdma0                   # expect PORT_ACTIVE
./roce_perf_test.sh --label <image>        # full bidirectional perftest suite against ConnectX-7
```

Step-by-step instructions for JTAG flashing, online firmware upgrade, MAC/SN provisioning and the perftest baseline
(test topology, configuration of both servers, how to run the tests, how to read the results, reference values) are in the
[YuanNIC-NH400 user manual](docs/manual/YuanNIC-NH400网卡使用手册.pdf) (Chinese; also available as [docx](docs/manual/YuanNIC-NH400网卡使用手册.docx)).
The board resource and pinout manuals (Chinese) are [YuanNIC-400G-A](docs/manual/YuanNIC-400G-A板卡资源和引脚手册.xlsx) for NH400-A (FPGA resources, full pinout, configuration flash) and [YuanNIC-400G-C](docs/manual/YuanNIC-400G-C板卡资源和引脚手册.xlsx) for NH400-C (board overview, FPGA resources, full pinout, JTAG wiring).

## 10 Key Capabilities and Roadmap

### 10.1 Key capabilities

`[x]` marks what is done; `[ ]` marks work in progress or planned.

- **RDMA transport (RoCEv2)**
  - [x] RC: Write / Write with Immediate / Read / Send / Send with Immediate, with PSN, ACK / NAK, retransmission and ICRC all in hardware
  - [x] UD: Send / Send with Immediate (with DETH), validated on board
  - [x] Retransmission per the IBTA specification: one NAK-Sequence per PSN gap; NAK-Sequence, implied NAK and timeouts share `retry_count`; verified against ConnectX-7
  - [x] Lossless on-card loopback for WRITE / SEND: 264 Gb/s for one QP, 375 Gb/s for 4 QPs
  - [x] Resources: 128 QPs (scalable to 4096) / 64 CQs / 131072 MTT entries / 512 MiB per MR
  - [x] Lossless on-card loopback for RDMA Read on its own: 207 Gb/s for one QP, 378 Gb/s for 4 QPs (per-chunk credit at the responder)
  - [ ] Lossless on-card loopback for RDMA Read under concurrent wire traffic: the loopback FIFO can still overflow and recovery falls back to retransmission
- **Performance**
  - [x] One QP transmits at 353 Gb/s (88% of line rate), on par with 4 QPs; the transmit direction is capped by port bandwidth
  - [x] Receive with 4 QPs reaches the port ceiling: 370 Gb/s `ib_write_bw` with YuanNIC as server, 370 Gb/s `ib_read_bw` with YuanNIC as client
  - [x] Latency (typical): write 2.67–2.70 µs, send 2.90–2.91 µs
  - [x] RoCE engine at 250 MHz with timing fully closed
  - [ ] Faster single-QP RDMA Read (about 207 Gb/s as client, about 86 Gb/s as server) and single-QP receive (about 264 Gb/s)
- **perftest**
  - [x] Unmodified upstream perftest: `ib_write_bw` / `ib_read_bw` / `ib_send_bw` and the matching latency tests, in both directions
  - [x] Multiple QPs (`-q`), UD (`-c UD`), `rdma_cm` connection setup (`-R`), GPU memory (`--use_cuda_dmabuf`)
  - [x] One-command test scripts: `roce_perf_test.sh` (six RC tests × both directions, with automatic diagnostics on failure) and `roce_func_test.sh` (multi-QP, UD, CM interop, on-card loopback, NCCL, GPUDirect)
- **Connection setup and interop**
  - [x] Standard rdma-core (v66) provider and verbs interface; applications need no changes
  - [x] RoCE CM: `rping`, `ucmatose` (including multiple connections), `rdma_server` / `rdma_client`, UD `udaddy` and perftest `-R` all pass in both directions
  - [x] On-card loopback CM: client and server on the same card can connect and exchange data through `rdma_cm`
  - [x] Bidirectional interop with NVIDIA ConnectX-7
- **NCCL collectives**
  - [x] NCCL's built-in IB verbs plugin runs unmodified (`NCCL_IB_HCA=yuanrdma0`)
  - [x] Six collective types across two nodes (AllReduce / AllGather / ReduceScatter / Broadcast / AllToAll / SendRecv) over RoCE, with all data checks passing
  - [x] Compatible with NCCL 2.19.3–2.22.3
  - [ ] A collective communication library: multi-QP dispatch, congestion feedback and retransmission consolidated into reusable primitives, so upper layers no longer manage QP parallelism
- **GPUDirect RDMA**
  - [x] `dma-buf` MR registration (`ibv_reg_dmabuf_mr`), kernel 5.12 and later
  - [x] perftest sends and receives GPU memory directly: write / read / send, in both directions
  - [x] NCCL with local GDRDMA: the NIC reads and writes GPU memory directly, with all six collective types passing data checks
- **Cross-node KV-Cache transfer**
  - [x] The required primitives: RDMA Write / Write with Immediate / Read straight into GPU memory (`dma-buf`), 512 MiB per MR, 128 concurrent QPs
  - [ ] Integration with KV Cache transfer frameworks for prefill/decode disaggregated inference, validated on board
- **Lossless networking and congestion control**
  - [x] Per-priority PFC gating (IEEE 802.1Qbb) and 802.3x PAUSE
  - [x] RoCE data frames and PAUSE / PFC frames filtered on the card, kept off the netdev path
  - [x] DCQCN (RP / NP / CNP) across all 128 QPs, every parameter register-tunable at run time
- **Ports, platforms and operations**
  - [x] 1x400G / 1x200G / 1x100G / 1x40G port modes
  - [x] PCIe Gen5 x16; software stack on both X86_64 and ARM_64
  - [x] `yuancli` (configuration, counters, hang snapshots), `ynictrl` (online firmware upgrade), `show_gids`, `ibstat`

### 10.2 Broader workload coverage

Building on what works today — the standard verbs interface, RoCE CM, six NCCL collective types, GPUDirect RDMA (`dma-buf`), 128 QPs and PFC / DCQCN — we will take the card from two-node validation to real AI workloads:

- **AI training**: scale NCCL from two nodes to many nodes and GPUs, covering data / tensor / pipeline parallelism and MoE expert parallelism (AllToAll-heavy); validate PFC and DCQCN at scale on shared Ethernet fabrics to hold collective bandwidth in large clusters.
- **AI inference**: for prefill/decode disaggregated serving (for example vLLM and SGLang), write the KV Cache produced on prefill nodes straight into decode-node GPU memory over GPUDirect RDMA, with no host-memory staging; integrate with mainstream KV Cache transfer layers (for example Mooncake Transfer Engine and NIXL) so inference frameworks need not care which NIC they run on.
- **KV-Cache pooling and tiered storage**: long contexts and multi-turn conversations push the KV Cache far beyond one GPU's memory; with RDMA Read / Write and large MRs, offload it to remote CPU memory pools or NVMe-oF storage and pull it back into GPU memory on demand, trading network bandwidth for GPU memory capacity.
- **NCCL and collectives**: keep up with new NCCL releases, add multiple QPs per connection and GPUDirect on both ends; together with the collective library planned in 10.1, optimize hot collectives such as AllReduce and AllToAll; and broaden the interop matrix across NIC and switch vendors.

### 10.3 800G (2027 target)

Architecture research and implementation for the next interconnect generation: timing closure at twice the link bandwidth, cache and scheduling overhead at larger QP scales, and the corresponding software stack.

### 10.4 Known issues

Published rather than buried — these are the things we know are not right yet. If any of them matters to your workload, tell us; the issues with the most outside interest get worked first.

| Issue | Current behaviour | Where it stands |
| --- | --- | --- |
| Single-QP RDMA Read | 206.8 Gb/s as client, 85.9 Gb/s as server (51.7% / 21.5% of line rate). At 4 QPs, read reaches 370.3 (client) / 327.7 (server). | The weakest single-QP path. Read is request-gated at the responder; the batching and pipelining work is on the roadmap. Multi-QP workloads are unaffected. |
| Single-QP receive | About 264 Gb/s (66% of line rate) with one QP, versus 370.3 Gb/s at 4 QPs. | Receive scaling is per-QP, so it is a batching limit rather than a port limit. |
| On-card loopback RDMA Read with concurrent wire traffic | Loopback READ on its own is lossless, but when it runs alongside wire traffic the loopback FIFO can overflow and frames are dropped, recovered by retransmission. | Known limit; the credit scheme currently applies per chunk at the responder only. |
| Multi-node NCCL | Validated on two nodes only. Six collective types pass data checks. | Not yet validated at cluster scale. We are actively looking for multi-node test partners — this is the main reason we loan evaluation cards. |
| IBGDA | GPU ringing the doorbell itself; on-board validation in progress. | Not claimed as supported yet. Use the CPU doorbell path. |
| KV Cache transfer frameworks (NIXL, Mooncake) | The primitives are in place — RDMA Write / Write with Immediate / Read into GPU memory via `dma-buf`, 512 MiB per MR, 128 QPs. Framework integration is not. | On the roadmap; see 10.2. |
| Operating system coverage | On-board validation is on Ubuntu 22.04, kernel 5.15. Other distributions are untested. | Driver builds against `uname -r`; reports from other distributions are welcome and are a good issue to open. |
| Firmware build | Requires Quartus Prime Pro 26.1.1 and an Altera IP licence. | There is no prebuilt image in this repository; see "What is open, and what you need". |

## 11 Contributing

YuanRDMA aims to be an open, learnable and extensible RDMA NIC platform: RTL, drivers, provider and test tooling live in this repository, and the card is measured on real 400G hardware rather than in a datasheet. We want to lower the bar for high-performance networking research and engineering, so that questions about protocol mechanics, congestion control and transport reliability get answered on hardware you can run.

Ways in, roughly in order of how much they help:

- **Bug reports and interop reports.** Something did not work against your switch, your NIC, your distribution, your workload. Open an issue with the template that fits — the environment and the exact commands matter more than a tidy write-up.
- **Reproduction attempts.** Re-run section 6 on your own hardware and tell us what you got. A result that differs is more useful to us than one that matches, as long as the conditions are written down.
- **Evaluation hardware.** If you are at a university, a national lab or a research group and want to work on congestion control, retransmission or transport architecture, we loan cards. The deal is a short agreement, 30–60 days, and a one-page write-up of what you found — negative results included. Ask us for the terms.
- **Upstream work.** Our own engineers work in rdma-core, DPDK and the NCCL ecosystem; patches and interop reports go there rather than staying in this repository. If you are doing similar work, we would rather coordinate than duplicate it.
- **Teaching material.** The RTL is used as course material. If you want to build a lab around it, ask — we will help.

Please read [CONTRIBUTING.md](CONTRIBUTING.md) before opening a pull request, and use the issue templates for bugs, interop reports and evaluation requests. After any RTL change, at minimum run synthesis and timing analysis. Do not commit Quartus outputs (`qdb/`, `dni/`, `output_files/`).

**Contact.** [sales@yuangrid.com](mailto:sales@yuangrid.com) for evaluation cards, pricing and commercial enquiries. [hfli@yuangrid.com](mailto:hfli@yuangrid.com) for technical discussion. We are in China (UTC+8) and reply to email within two business days; if a thread goes quiet for longer than that, assume it was missed and send it again. We are happy to move to a call or to Slack Connect once there is something concrete to talk about. GitHub issues and Discussions are read by the engineers who write the RTL.

## 12 License

Third-party open-source projects under `code/github/` follow their own licenses. RTL and reference designs derived from partners in the board projects are subject to their license terms, keep their original license headers, and are not redistributed. Everything else is copyright YuanGrid.

If you use YuanRDMA in academic work, see [CITATION.cff](CITATION.cff) for how to cite it.
