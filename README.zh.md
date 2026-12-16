# 垣易科技 YuanGrid / YuanRDMA

简体中文 | [English](README.md)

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

YuanRDMA 是[垣易科技](http://www.yuangrid.com)（[YuanGrid](http://www.yuangrid.com)）研发的基于 FPGA 的 400G RoCEv2 RDMA 智能网卡，产品型号为 **YuanNIC**。RDMA 传输引擎在 FPGA 中原生实现，对主机呈现为标准以太网网卡加标准 RDMA 设备：网口侧走标准以太网协议，RDMA 侧经标准 `libibverbs` / `rdma-core` provider 接入，原版 perftest 不改代码即可运行，并与 NVIDIA ConnectX-7 在同一网络内双向互通。

软件栈走标准内核路径：`yuannic.ko` 把网口注册为标准以太网设备，`yuanrdma.ko` 接入 `ib_core`，应用经 rdma-core 直接使用 verbs。以太网收发与 RDMA 共用同一块卡，RoCE 数据面在网卡内完成，不经主机协议栈。

在硬件层，YuanNIC 具备面向高速互联的链路时序优化与协议卸载能力：线速报文处理、超低传输时延、400G 高速光口、可编程协议卸载、PFC 无损网络与 DCQCN 拥塞控制。400G 端口可配置为 1x400G / 1x200G / 1x100G / 1x40G，同一块卡既能插入全速骨干，也能降速接入既有网络或测试环境。

主机侧同时支持 **X86_64** 与 **ARM_64** 两种架构，从 RTL、固件构建、内核驱动、用户态 provider 到上板测试工具链，构成一套完整的软硬件栈。

**一句话看数据：**单 QP 发送 353 Gb/s（400GbE 线速的 88.3%），写时延 2.65–2.72 µs，测试对象为直连 400GbE 的 ConnectX-7，固件 `R26.12.04-B0145`，原版 perftest，MTU 1024——测试条件与完整表格见[第 6 节](#6-性能)。perftest、rdma-core、NCCL 均不需任何补丁。

> 本仓库是 YuanNIC 的开源工程，以 Apache-2.0 协议开放 RTL、驱动与工具源码。

## 开源范围与门槛

把边界讲清楚，双方都省一轮往返。一句话概括：传输引擎的 RTL 是可读可改的源码，主机侧软件栈能在本仓库构建，而自己出固件、拿到线速数字，需要卡加 Quartus 授权。

| 内容 | 状态 | 需要什么 |
| --- | --- | --- |
| RDMA / RoCEv2 传输 RTL、MAC 衔接逻辑、寄存器映射 | 开源，在本仓库 | 无，就是源码 |
| 内核驱动（`yuannic.ko`、`yuanrdma.ko`） | 开源 | Ubuntu 22.04、与 `uname -r` 匹配的 5.15 内核头文件 |
| rdma-core provider（`libyuanrdma`）与 `yuancli` / `ynictrl` | 开源 | rdma-core v66，按本仓库的树编译 |
| 测试工具（`roce_perf_test.sh`、`roce_func_test.sh`、`flash_and_init.sh`） | 开源 | 上板部分需要一块卡 |
| 固件镜像（`.sof` / `.rpd` / `.jic`） | **构建产物，仓库不提供预编译镜像** | Quartus Prime Pro 26.1.1，**以及**镜像内实例化 Altera IP 的授权 |
| 合作方授权的 RTL 与板卡参考设计 | **不对外分发** | 见第 12 节，原有 license 头保留 |
| 实际运行的卡 | **必须有硬件** | YuanNIC-NH400-A 或 YuanNIC-NH400-C。线速数字需要有卡 |

如果希望先借卡评估而不是直接采购，请直接说明，见[第 11 节](#11-参与开发)。我们按一份简短的协议出借评估卡，对方交付一页测试结论（结果是正是负都接受）是协议的一部分。

## 目录

- [开源范围与门槛](#开源范围与门槛)
- [1 合作生态](#1-合作生态)
- [2 应用场景与客户](#2-应用场景与客户)
- [3 系统架构](#3-系统架构)
  - [3.1 板内数据通路](#31-板内数据通路)
  - [3.2 通信控制路径](#32-通信控制路径)
- [4 主要特性](#4-主要特性)
  - [4.1 RDMA 线速传输](#41-rdma-线速传输)
  - [4.2 智能加速](#42-智能加速)
  - [4.3 持续迭代](#43-持续迭代)
  - [4.4 接口软件](#44-接口软件)
- [5 资源规模](#5-资源规模)
- [6 性能](#6-性能)
- [7 支持的硬件](#7-支持的硬件)
- [8 软件环境](#8-软件环境)
- [9 快速开始](#9-快速开始)
- [10 重点功能与路线图](#10-重点功能与路线图)
  - [10.1 重点功能](#101-重点功能)
  - [10.2 扩大适配场景](#102-扩大适配场景)
  - [10.3 800G（2027 年目标）](#103-800g2027-年目标)
  - [10.4 已知问题](#104-已知问题)
- [11 参与开发](#11-参与开发)
- [12 许可证](#12-许可证)

## 1 合作生态

YuanRDMA 以开源方式推进，也希望以共建方式生长。科研院所、高等院校、设备厂商、智算中心与测评机构都在我们的合作范围内：需要硬件时我们提供板卡与测试环境，需要真实负载时由参与方带来场景一起调优。协议扩展与新机制验证、拥塞控制与无损以太调优、驱动与用户态软件栈完善、互通性测试与故障复现、文档与教学材料建设，都是可以共同投入的方向——发现的问题、提出的需求、跑出的数据，最终都回到这条开源主线上。

有意参与的单位或个人，欢迎通过邮件 hfli@yuangrid.com 或电话 / 微信 18362630238 与我们联系。

## 2 应用场景与客户

1. **自建智算集群的行业用户 → 训练与推理集群的互联层 → 标准 verbs 接口 + 可编程拥塞控制。** 大模型训练的多机通信（AllReduce / AllGather / ReduceScatter）本质是 GPU 显存之间的大批量数据搬运，也是决定集群有效算力的关键变量。YuanNIC 走标准 verbs，NCCL 自带的 IB verbs 插件零改造即可运行；多 QP 并行下发把发送方向推到线速的 88%，配合 PFC 无损与 DCQCN 拥塞控制，在共享以太交换网上守住 collective 带宽的确定性。集群越过百卡、通信在迭代时间里的占比越来越大之后，拥塞参数与重传策略必须随规模调整——可编程性让网络从"不可控的瓶颈"变成"可规划的算力延伸"。

2. **分布式存储与对象存储厂商 → NVMe-oF 前端与 KV / 对象存储数据面 → 低时延 + MR 规格。** RDMA Read / Write 绕过内核协议栈，单次写时延约 2.7 µs；128 个 QP、单 MR 最大 512 MiB，足以承载 NVMe-oF 前端与分布式 KV / 对象存储的数据面。KVCache 卸载、参数服务器这类"一块大 buffer 反复写远端"的负载，正是 Write with Immediate 加完成队列异步流水的最优形态。存储与计算的边界由此重划——远端内存的访问代价被压到接近本地。

3. **推理服务厂商 → P/D 分离架构下的 KV Cache 跨节点搬运 → 显存直连，免中转拷贝。** GPUDirect RDMA（dma-buf MR 注册）让数据不经主机内存直达显存，KV Cache 跨节点搬运省掉两次拷贝；IBGDA 让 GPU 自己写门铃发起请求，把 CPU 从每次通信的提交路径上摘除。GPUDirect RDMA 已上板验证（perftest 与 NCCL 直接收发显存），IBGDA 上板验证进行中——通信从"CPU 代劳"走向"设备自主"，这是万卡级推理集群的前置条件。

4. **网络通信设备厂商与测试仪表厂商 → 400G 对端网卡与互通用例 → 无损以太参数全可配。** 400GbE 单口、PFC 按优先级门控、ECN + DCQCN 全寄存器可配，既能作为交换机在 PFC / ECN 场景下的对端网卡复现真实行为，也能顶上 400G 测试仪表的端口位；端口降速到 200G / 100G / 40G 即可直接对接既有环境。超大规模智算网络的稳定性最终取决于无损以太链路上每一个参数的确定性——参数可读可改，才谈得上验证这份确定性。

5. **科研院所与高校 → 协议研究与教学平台 → 软硬件栈全开源，改动在真实硬件上验证。** RTL、驱动、provider 全部在本仓库，改协议字段、改拥塞算法、改重传策略只需重编固件，不必从零搭一套网卡工程；网卡出厂后仍可编程，新机制能装上去、也能在 400G 上测出来——RDMA、拥塞控制与 FPGA 网络加速的研究，正需要这样一块随时可改的基座。

## 3 系统架构

### 3.1 板内数据通路

主机侧只有 WQE 提交与 CQE 收取穿过 PCIe；数据面报文从 F-tile MAC 进出，在引擎内完成组包与解析，不经过主机软件栈。

![YuanNIC 板内数据通路](docs/image/on-card-datapath.png)

自下而上：400G QSFP-112 经 F-tile Ethernet Hard IP（MAC + PCS + RS-FEC）进出；流量管理做优先级队列、PFC 门控与 RX 分类（RoCE UDP 4791 走引擎，其余交 netdev）；RoCEv2 传输引擎负责 TX 组包与 RX 解析、PSN 与重传、ICRC 生成校验，以及 DCQCN 的 RP 限速与 CNP 生成；主机接口维护 doorbell、QPC / CQC 表、MR / MTT 翻译缓存与 CQ / EQ；DMA 层用 AXI MCDMA 的 BAM（CSR / doorbell）、BAS（引擎主动取 WQE、写 CQE）与 MCDMA（netdev）把两侧接起来。端口速率只影响 MAC 与链路层配置，引擎与软件栈不随速率变化。

### 3.2 通信控制路径

一次 RDMA 操作从应用提交到对端可用的完整路径如下。三条控制路径并存，共用同一套 verbs 语义与完成队列，应用侧无需区分：常规 verbs（CPU 构建并提交 WQE）、IBGDA（GPU 自己写门铃发起）、GPUDirect RDMA（GPU 显存与网卡之间直接搬运，不经 CPU 中转）。

![YuanNIC 控制路径与数据路径](docs/image/control-path.png)

1. 应用调用 `ibv_post_send`，在主机内存构建 WQE，写入 SQ 并敲 doorbell（BAR2 UAR 页，WC 映射）。
2. 网卡 DMA 取 WQE，按 QPC 校验 `lkey / rkey`，经 MTT 翻译成物理地址。
3. 引擎组包：BTH / RETH / AETH / DETH + payload + ICRC，按 PFC 门控与 DCQCN 令牌桶放行。
4. 报文经 400GbE（或 200 / 100 / 40GbE）发往对端；对端按 PSN 排序、落内存，硬件回 ACK / NAK；拥塞时交换机打 ECN，对端回 CNP。
5. 完成后网卡把 CQE 写回主机内存，应用轮询 CQ 取完成，按 `wr_id` 归还缓冲。
6. RDMA Write 的对端内存由网卡直接写入，对端 CPU 不参与；Send 由网卡写入 RQ 缓冲后才产生 CQE。
7. GPU 场景：显存做 `dma-buf` MR 注册后数据直达显存；IBGDA 由 GPU 侧写门铃，把 CPU 从提交路径上摘掉。

## 4 主要特性

### 4.1 RDMA 线速传输

- **协议栈原生**：RoCEv2 RC / UD 在 RTL 中实现，组包与解析在网卡内完成，数据面不过主机软件栈。
- **RC 语义**：Write / Write with Immediate / Read / Send / Send with Immediate；PSN、ACK / NAK、Go-back-N 重传与超时、ICRC 全部硬件完成。NAK 与重传按 IBTA 规范：每个 PSN 缺口只回一个 NAK-SEQ，NAK-SEQ、隐式 NAK 与超时共用 `retry_count`，与 ConnectX-7 互通验证。
- **UD 语义**：Send / Send with Immediate（带 DETH），CQE 回报源 QPN。
- **单 QP 线速**：单 QP 发送达 353 Gb/s（线速 88%），与 4 QP 持平，发送方向由端口带宽封顶；`QP_NUM` 默认 128，可扩至 4096。
- **同卡环回**：目的 QP 在同一块卡上时，报文在网卡内环回、不上线路；WRITE / SEND 由本机目的请求准入保证无损，单 QP 264 Gb/s、4 QP 375 Gb/s；READ 在应答方按环回信用逐 chunk 门控，单独运行时无损（单 QP 207 Gb/s、4 QP 378 Gb/s），与线路流量并发时环回 FIFO 仍可能溢出丢帧（见 10.1 与「已知问题」）。
- **建链两种**：RoCE CM（QP1 / GSI 交换 CM MAD，标准 `rdma_cm` 路径），或 TCP 交互建链信息（NCCL、perftest 经 verbs 自行交换，不依赖 CM）。
- **QPN 窗口**：QPN 落在基址对齐的连续窗口内，`FORCE_MAX_QP` / `FORCE_QPN_BASE` 的取值在软件与 RTL 中保持一致。
- **PFC 无损**：IEEE 802.1Qbb 按优先级发送准入，PFC 帧由 F-tile 硬核 MAC 收发。
- **收包分流**：RoCE 数据帧与 MAC Control（PAUSE / PFC）帧在网卡内挡在 netdev 之外，RoCE 满载时 netdev 收包与中断不受影响。
- **DCQCN**：RP / NP / CNP 完整实现，覆盖全部 QP，参数全寄存器可配。
- **在线可调**：PFC 优先级、DSCP、ECN 门限、DCQCN 速率与计时器在线读写，无需重编固件。
- **多速率端口**：1x400G / 1x200G / 1x100G / 1x40G 由固件配置选定，上层软件栈与 verbs 接口不变。

### 4.2 智能加速

- **卸载点**：MAC 分类与时间戳、流量管理整形、RoCE 组包与重传、DMA 搬运与写回，均可下移硬件。
- **协议卸载**：TCP / UDP / RoCEv2 组包解析、ICRC 校验、checksum 计算由硬件完成。
- **策略分流**：按五元组、DSCP、VLAN 或自定义字段分类，送 RDMA 引擎、netdev 或丢弃。
- **拥塞与可靠性卸载**：PFC 门控、ECN 标记、DCQCN 限速、丢包检测与重传，不依赖内核定时器。
- **可编程**：协议字段、拥塞算法、重传策略、整形参数在 RTL 与寄存器层开放，改策略只重编固件。
- **可观测**：`yuancli` 管 PFC / DSCP / ECN / DCQCN 参数、寄存器计数器与卡死快照；`ynictrl` 管网卡管理。

### 4.3 持续迭代

- **固件在线升级**：镜像经板载 Active Serial x4 写入配置器件（产物 `.sof` / `.rpd` / `.jic`）；升级后 PCIe 重枚举、驱动重新加载，主机操作系统不重启，一条脚本串起烧写 → 重枚举 → 加载驱动 → 配网 → 自检。
- **版本可回退**：镜像以版本号和网卡型号标识（NH400-A 为 `YN400GA7B027A`，NH400-C 为 `YN400GA7B041C`），多版本并存，回退即烧回旧镜像；升级只动配置器件，不向主机系统安装任何文件。
- **分层独立升级**：固件、内核驱动（随 `uname -r` 编译）、用户态 provider 各自独立演进，改一层不必动另两层；加上参数在线读写，调参不重编固件、升级不重装系统。
- **问题可定位**：`yuancli` 与 `ynictrl` 读取寄存器与计数器、导出卡死现场快照，配合 perftest、`roce_perf_test.sh` 回归与硬件侧镜像抓包，故障可从现象追到寄存器状态，不必靠猜。
- **与上层软件联动**：对内保持 `rdma_cm`、NCCL 与 perftest 的既有路径；对外经 `yuancli` / `ynictrl` 与配置面开放读写与操控，监控与策略可纳入既有运维体系。
- **改动可验证**：RTL、驱动、provider 同仓，协议字段、拥塞算法、重传策略与队列整形的改动，重编固件即可上板，与 ConnectX-7 对测回归。

### 4.4 接口软件

- **主机接口**：PCIe Gen5 x16（R-tile）+ AXI MCDMA，doorbell、WQE 取指与 CQE 写回全硬件完成。
- **内核驱动**：`yuannic.ko` 提供 netdev，`yuanrdma.ko` 接入 `ib_core` 提供 RDMA 设备。
- **provider**：`libyuanrdma` 与 rdma-core v66 同源编译，与系统 DOCA 栈隔离共存。

## 5 资源规模

队列、表项与内存翻译合并如下；规格由 `QP_NUM` 等参数化配置决定，可随固件调整。

<table width="100%" style="width:100%;border:0;border-collapse:collapse">
<tr><td style="border:0;padding:0">

<table width="100%" style="width:100%">
<tr><th style="width:48%">项</th><th style="width:52%">规格</th></tr>
<tr><td style="width:48%">QP 数量</td><td style="width:52%">默认 128，可扩展至 4096（<code>QP_NUM</code> 参数化）</td></tr>
<tr><td style="width:48%">CQ 数量</td><td style="width:52%">64</td></tr>
<tr><td style="width:48%">SQ / RQ 深度</td><td style="width:52%">4096</td></tr>
<tr><td style="width:48%">CQ 深度</td><td style="width:52%">最高 32768</td></tr>
<tr><td style="width:48%">建链资源</td><td style="width:52%">QP1 / GSI 承载 CM MAD</td></tr>
<tr><td style="width:48%">MTT 表项</td><td style="width:52%">131072</td></tr>
<tr><td style="width:48%">单个 MR 上限</td><td style="width:52%">512 MiB</td></tr>
<tr><td style="width:48%">校验与翻译</td><td style="width:52%"><code>lkey / rkey</code> 校验与地址翻译缓存在硬件完成</td></tr>
<tr><td style="width:48%">GPU 显存访问</td><td style="width:52%"><code>dma-buf</code> MR 注册（<code>ibv_reg_dmabuf_mr</code>，内核 ≥ 5.12），perftest 与 NCCL 已上板验证</td></tr>
</table>

</td></tr>
</table>

## 6 性能

测试条件：YuanNIC-NH400-C（PCIe Gen5 x16），对端 NVIDIA ConnectX-7（PCIe Gen5 x16），两端主机均为 Intel Xeon 服务器，400GbE 直连，IB MTU 1024，原版 perftest。带宽用例消息 1 MiB、每项 30 s；延迟用例消息 2 B、每项 5000 次，表中取 perftest 的典型值（typical，中位）。数据取自镜像 `R26.12.04-B0145-20261205-1X400G`。

<table width="100%" style="width:100%;border:0;border-collapse:collapse">
<tr><td style="border:0;padding:0">

<table width="100%" style="width:100%">
<tr><th style="width:26%">用例</th><th style="width:37%">YuanNIC 作客户端</th><th style="width:37%">YuanNIC 作服务端</th></tr>
<tr><td style="width:26%"><code>ib_write_bw</code>（1 QP）</td><td style="width:37%"><strong>353.1 Gb/s（88.3%）</strong></td><td style="width:37%">264.3 Gb/s（66.1%）</td></tr>
<tr><td style="width:26%"><code>ib_read_bw</code>（1 QP）</td><td style="width:37%">206.7 Gb/s（51.7%）</td><td style="width:37%">85.9 Gb/s（21.5%）</td></tr>
<tr><td style="width:26%"><code>ib_send_bw</code>（1 QP）</td><td style="width:37%"><strong>353.0 Gb/s（88.3%）</strong></td><td style="width:37%">264.0 Gb/s（66.0%）</td></tr>
<tr><td style="width:26%"><code>ib_write_bw</code>（4 QP）</td><td style="width:37%"><strong>353.1 Gb/s（88.3%）</strong></td><td style="width:37%"><strong>370.3 Gb/s（92.6%）</strong></td></tr>
<tr><td style="width:26%"><code>ib_read_bw</code>（4 QP）</td><td style="width:37%"><strong>370.3 Gb/s（92.6%）</strong></td><td style="width:37%"><strong>327.7 Gb/s（81.9%）</strong></td></tr>
</table>

</td></tr>
</table>

括号内为占 400 Gb/s 线速的比例。MTU 1024 下 400GbE 端口的有效载荷理论上限约 370 Gb/s。发送方向单 QP 达 353 Gb/s，与 4 QP 持平，由端口带宽封顶；接收方向 4 QP 并发时，YuanNIC 作服务端的 `ib_write_bw` 达 370 Gb/s、作客户端的 `ib_read_bw` 达 370 Gb/s，同样到达端口上限；单 QP 接收（YuanNIC 作服务端的 write / send）约 264 Gb/s。单 QP 的 RDMA Read 作客户端 207 Gb/s，作服务端约 86 Gb/s，仍是单 QP 场景的短板。

时延（2 B 消息，单向，typical / p99）：

<table width="100%" style="width:100%;border:0;border-collapse:collapse">
<tr><td style="border:0;padding:0">

<table width="100%" style="width:100%">
<tr><th style="width:26%">用例</th><th style="width:37%">YuanNIC 作客户端</th><th style="width:37%">YuanNIC 作服务端</th></tr>
<tr><td style="width:26%"><code>ib_write_lat</code></td><td style="width:37%"><strong>2.72 / 2.79 µs</strong></td><td style="width:37%"><strong>2.65 / 2.78 µs</strong></td></tr>
<tr><td style="width:26%"><code>ib_read_lat</code></td><td style="width:37%">4.41 / 4.51 µs</td><td style="width:37%">3.01 / 3.14 µs</td></tr>
<tr><td style="width:26%"><code>ib_send_lat</code></td><td style="width:37%">2.90 / 2.99 µs</td><td style="width:37%">2.86 / 2.95 µs</td></tr>
</table>

</td></tr>
</table>

写时延两端约 2.65–2.72 µs，发送时延约 2.86–2.90 µs；读时延客户端 4.41 µs、服务端 3.01 µs。p99 比 typical 高约 0.1 µs。时延对主机 CPU 的电源状态敏感：表中数据在空闲主机上测得，主机其它核有负载、CPU 不进入深度节能状态时，typical 会低约 0.3–0.7 µs。表中每项取 4 次测量的中位数，评估跨版本回归时应在相同主机状态下比较多次测量的 typical。

## 7 支持的硬件

<table width="100%" style="width:100%;border:0;border-collapse:collapse">
<tr>
<td width="62%" valign="top" style="border:0;padding:0">

<table width="100%" style="width:100%">
<tr><th style="width:48%">项</th><th style="width:52%">规格</th></tr>
<tr><td style="width:48%">型号</td><td style="width:52%">YuanNIC-NH400-A / YuanNIC-NH400-C</td></tr>
<tr><td style="width:48%">FPGA 器件</td><td style="width:52%">Agilex 7 I <code>AGIB027</code>（NH400-A）/ <code>AGIB041</code>（NH400-C）</td></tr>
<tr><td style="width:48%">网口</td><td style="width:52%">1 × 400G QSFP-112（F-tile 4x112）</td></tr>
<tr><td style="width:48%">端口模式</td><td style="width:52%">1x400G / 1x200G / 1x100G / 1x40G（同一 400G 笼口，按固件配置）</td></tr>
<tr><td style="width:48%">主机接口</td><td style="width:52%">PCIe Gen5 x16（R-tile）</td></tr>
<tr><td style="width:48%">核心时钟</td><td style="width:52%">RoCE 引擎 250 MHz</td></tr>
<tr><td style="width:48%">配置方式</td><td style="width:52%">Active Serial x4</td></tr>
<tr><td style="width:48%">网卡型号</td><td style="width:52%"><code>YN400GA7B027A</code>（NH400-A）/ <code>YN400GA7B041C</code>（NH400-C）</td></tr>
</table>

</td>
<td width="38%" valign="middle" align="center" style="border:0;padding:0">
  <img src="docs/image/YuanNIC-NH400.png" alt="YuanNIC-NH400" width="300">
</td>
</tr>
</table>

端口模式随固件编译选定，上板后按链路协商生效；速率切换只改 MAC 与链路层配置，verbs 接口与上层软件栈保持不变。互通性以 NVIDIA ConnectX-7 为对端验证。PCIe Gen5 x16 的主机侧带宽与 400GbE 线速基本对等，避免主机接口先成为瓶颈。

## 8 软件环境

<table width="100%" style="width:100%;border:0;border-collapse:collapse">
<tr><td style="border:0;padding:0">

<table width="100%" style="width:100%">
<tr><th style="width:22%"><strong>项</strong></th><th style="width:18%"><strong>版本</strong></th><th style="width:60%"><strong>说明</strong></th></tr>
<tr><td style="width:22%">操作系统</td><td style="width:18%">Ubuntu 22.04，内核 <code>5.15.0-203-generic</code></td><td style="width:60%">X86_64 / ARM_64 双架构；上板验证环境为 X86_64，驱动 vermagic 须与 <code>uname -r</code> 一致</td></tr>
<tr><td style="width:22%">主机架构</td><td style="width:18%">X86_64、ARM_64</td><td style="width:60%">驱动、provider 与工具链均在两种架构上提供构建路径</td></tr>
<tr><td style="width:22%">RDMA 用户态</td><td style="width:18%">rdma-core v66（随本仓库编译，PABI 65）</td><td style="width:60%">provider 与 rdma-core 同源编译，无稳定外部 ABI，须随架构重编</td></tr>
<tr><td style="width:22%">系统 RDMA 栈</td><td style="width:18%">DOCA 3.5.0</td><td style="width:60%">与本栈隔离共存，无需卸载</td></tr>
<tr><td style="width:22%">CUDA</td><td style="width:18%">12.4</td><td style="width:60%">仅 NCCL / GPUDirect RDMA 场景需要（T4 = sm_75，<code>NVCC_GENCODE=compute_75,sm_75</code>）</td></tr>
<tr><td style="width:22%">NCCL</td><td style="width:18%">2.22.3</td><td style="width:60%">源码编译，已验证兼容 2.19.3–2.22.3 区间</td></tr>
<tr><td style="width:22%">nccl-tests</td><td style="width:18%">v2.21.1</td><td style="width:60%">NCCL 2.21 / 2.22 API 对应的测试集，<code>all_reduce_perf</code> 双机</td></tr>
<tr><td style="width:22%">编译器</td><td style="width:18%">gcc 11 / g++ 11</td><td style="width:60%">Ubuntu 22.04 默认版本，<code>5.15</code> 内核用它编译，<code>code/kernel</code> 直接 <code>make</code></td></tr>
<tr><td style="width:22%">构建工具</td><td style="width:18%">cmake、ninja、make、autoconf/flex/bison</td><td style="width:60%">rdma-core 与 provider 用 cmake + ninja，perftest 用 autotools</td></tr>
<tr><td style="width:22%">FPGA 工具链</td><td style="width:18%">Quartus Prime Pro 26.1.1</td><td style="width:60%">仅出固件时需要</td></tr>
</table>

</td></tr>
</table>

## 9 快速开始

### 9.1 准备环境

- Ubuntu 22.04，X86_64 或 ARM_64 主机；Quartus Prime Pro **26.1.1**（仅编译固件需要）
- 系统依赖可用 `./deploy/yuanrdma_install.sh --check` 体检、`sudo ./deploy/yuanrdma_install.sh` 补齐，详见 [INSTALL.md](INSTALL.md)。
  用户态软件包 `YuanNIC_User_Package` 也带了安装指南（包根目录 `INSTALL.md`）和这个脚本（`tools/yuanrdma_install.sh`），
  拿到包后在包目录里执行 `./tools/yuanrdma_install.sh --check` 即可

### 9.2 烧写、加载驱动与测试

```bash
cd deploy                                  # 在仓库根目录下进入
./flash_and_init.sh --flash <镜像版本>     # 烧写固件 → PCIe 重枚举 → 加载驱动 → 配网 → 自检
./flash_and_init.sh                        # 不烧写，只重新拉起驱动与网络
ibv_devinfo -d yuanrdma0                   # 应看到 PORT_ACTIVE
./roce_perf_test.sh --label <镜像版本>     # 与 ConnectX-7 双向跑全套 perftest
```

JTAG 烧写、在线升级、MAC 与 SN 写入，以及 perftest 基线测试（测试拓扑、两台服务器的配置、启动方法、结果判读与参考值）的完整步骤见
[《YuanNIC-NH400 网卡使用手册》](docs/manual/YuanNIC-NH400网卡使用手册.pdf)（另有 [docx 版](docs/manual/YuanNIC-NH400网卡使用手册.docx)）。
板卡资源和引脚手册：NH400-A 见 [《YuanNIC-400G-A 板卡资源和引脚手册》](docs/manual/YuanNIC-400G-A板卡资源和引脚手册.xlsx)（FPGA 资源、全部引脚、配置 flash），NH400-C 见 [《YuanNIC-400G-C 板卡资源和引脚手册》](docs/manual/YuanNIC-400G-C板卡资源和引脚手册.xlsx)（板卡概览、FPGA 资源、全部引脚与 JTAG 接线）。

## 10 重点功能与路线图

### 10.1 重点功能

`[x]` 为已完成，`[ ]` 为进行中或规划中。

- **RDMA 传输（RoCEv2）**
  - [x] RC：Write / Write with Immediate / Read / Send / Send with Immediate，PSN、ACK / NAK、重传、ICRC 全部硬件完成
  - [x] UD：Send / Send with Immediate（带 DETH），上板功能验证通过
  - [x] 重传按 IBTA 规范：每个 PSN 缺口一个 NAK-SEQ，NAK-SEQ / 隐式 NAK / 超时共用 `retry_count`，与 ConnectX-7 互通验证
  - [x] 同卡环回 WRITE / SEND 无损：单 QP 264 Gb/s、4 QP 375 Gb/s
  - [x] 资源规格：QP 128（可扩至 4096）/ CQ 64 / MTT 131072 / 单 MR 512 MiB
  - [x] 同卡环回 RDMA Read 单独运行无损：单 QP 207 Gb/s、4 QP 378 Gb/s（应答方按环回信用逐 chunk 门控）
  - [ ] 同卡环回 RDMA Read 与线路流量并发时无损：环回 FIFO 仍可能溢出，靠重传恢复，待改进合流与环回信用
- **性能**
  - [x] 单 QP 发送 353 Gb/s（线速 88%），与 4 QP 持平，发送方向由端口带宽封顶
  - [x] 4 QP 接收到端口上限：YuanNIC 作服务端 `ib_write_bw` 370 Gb/s、作客户端 `ib_read_bw` 370 Gb/s
  - [x] 时延（typical）：写 2.65–2.72 µs，发送 2.86–2.90 µs
  - [x] RoCE 引擎 250 MHz，时序全部收敛
  - [ ] 单 QP RDMA Read（作客户端约 207 Gb/s、作服务端约 86 Gb/s）与单 QP 接收（约 264 Gb/s）提速
- **perftest 测试**
  - [x] 原版 perftest 不改代码运行：`ib_write_bw` / `ib_read_bw` / `ib_send_bw` 及对应时延用例，两个方向
  - [x] 多 QP（`-q`）、UD（`-c UD`）、rdma_cm 建链（`-R`）、GPU 显存（`--use_cuda_dmabuf`）
  - [x] 一键测试：`roce_perf_test.sh`（RC 六项 × 两个方向，失败自动诊断）、`roce_func_test.sh`（多 QP、UD、CM 互通、本机环回、NCCL、GPUDirect）
- **建链与互通**
  - [x] 标准 rdma-core（v66）provider 与 verbs 接口，应用无需修改
  - [x] RoCE CM：`rping`、`ucmatose`（含多连接）、`rdma_server` / `rdma_client`、UD 的 `udaddy`、perftest `-R`，两个方向全部通过
  - [x] 本机环回 CM：客户端与服务端在同一块卡上也能经 `rdma_cm` 建链收发
  - [x] 与 NVIDIA ConnectX-7 双向互通
- **NCCL 集合通信**
  - [x] NCCL 自带的 IB verbs 插件零改造运行（`NCCL_IB_HCA=yuanrdma0`）
  - [x] 双机六类集合通信（AllReduce / AllGather / ReduceScatter / Broadcast / AllToAll / SendRecv）经 RoCE 传输，数据校验全部正确
  - [x] 兼容 NCCL 2.19.3–2.22.3
  - [ ] 面向集合通信的通信库：多 QP 调度、拥塞反馈与重传收敛成可复用原语，上层无需自己管理 QP 并行度
- **GPUDirect RDMA**
  - [x] `dma-buf` MR 注册（`ibv_reg_dmabuf_mr`），内核 5.12 及以上
  - [x] perftest 直接收发 GPU 显存：write / read / send，两个方向
  - [x] NCCL 本端 GDRDMA：网卡直接读写显存，六类集合通信数据校验正确
- **KV-Cache 跨节点搬运**
  - [x] 所需原语：RDMA Write / Write with Immediate / Read 直达 GPU 显存（`dma-buf`），单 MR 512 MiB，128 QP 并发
  - [ ] P/D 分离推理中 KV Cache 传输框架的适配与上板验证
- **无损网络与拥塞控制**
  - [x] PFC 按优先级门控（IEEE 802.1Qbb）与 802.3x PAUSE
  - [x] RoCE 数据帧与 PAUSE / PFC 帧在网卡内过滤，不进 netdev
  - [x] DCQCN（RP / NP / CNP）覆盖 128 QP，参数全寄存器在线可调
- **端口、平台与运维**
  - [x] 1x400G / 1x200G / 1x100G / 1x40G 端口模式
  - [x] PCIe Gen5 x16，X86_64 与 ARM_64 双架构软件栈
  - [x] `yuancli`（参数配置、计数器、卡死快照）、`ynictrl`（固件在线升级）、`show_gids`、`ibstat`

### 10.2 扩大适配场景

以现有能力为基础——标准 verbs 接口、RoCE CM、NCCL 六类集合通信、GPUDirect RDMA（`dma-buf`）、128 QP 与 PFC / DCQCN——把应用从双机验证扩展到真实的 AI 业务负载：

- **AI 训练**：NCCL 从双机扩展到多机多卡，覆盖数据 / 张量 / 流水线并行与 MoE 专家并行（AllToAll 密集）的通信模式；在共享以太交换网上完成 PFC 与 DCQCN 的规模化上板验证，守住大规模集群的集合通信带宽。
- **AI 推理**：面向 P/D 分离部署（如 vLLM、SGLang），把 prefill 节点生成的 KV Cache 经 GPUDirect RDMA 直接写入 decode 节点显存，省掉主机内存中转；适配主流 KV Cache 传输层（如 Mooncake Transfer Engine、NIXL），推理框架无需感知网卡差异。
- **KV-Cache 池化与分层存储**：长上下文与多轮对话让 KV Cache 远超单卡显存，借助 RDMA Read / Write 与大 MR，把 KV Cache 卸载到远端 CPU 内存池或 NVMe-oF 存储、按需拉回显存，用网络带宽换显存容量。
- **NCCL 与集合通信**：跟进 NCCL 新版本，支持每连接多 QP 与两端 GPUDirect；结合 10.1 中规划的集合通信库，优化 AllReduce / AllToAll 等热点集合；同时完善多厂商网卡与交换机的互通矩阵。

### 10.3 800G（2027 年目标）

面向下一代互联的架构预研与实现：链路层带宽翻倍的时序收敛、更大 QP 规模下的缓存与调度开销，以及配套软件栈的适配。

### 10.4 已知问题

这些问题主动公开而不是藏着：它们是我们清楚还没做好的地方。其中任何一条影响了你的场景，请告诉我们，外部关注度高的会优先排进计划。

| 问题 | 现状 | 进展 |
| --- | --- | --- |
| 单 QP 的 RDMA Read | 作客户端 206.7 Gb/s、作服务端 85.9 Gb/s（线速的 51.7% / 21.5%）；4 QP 时读达 370.3（客户端）/ 327.7（服务端）Gb/s | 单 QP 路径的短板。读在应答方按请求门控，批量与流水化在路线图上；多 QP 场景不受影响 |
| 单 QP 接收 | 单 QP 约 264 Gb/s（线速 66%），4 QP 达 370.3 Gb/s | 接收能力随 QP 数扩展，属批量限制而非端口限制 |
| 同卡环回 Read 与线路流量并发 | 环回 READ 单独运行时无损，与线路流量并发时环回 FIFO 可能溢出丢帧，靠重传恢复 | 已知限制，信用机制目前只在应答方按 chunk 生效 |
| 多机 NCCL | 仅完成双机验证，六类集合通信数据校验通过 | 尚未在集群规模验证。正在找多机测试伙伴，这也是出借评估卡的主要对象 |
| IBGDA | GPU 自行按门铃，上板验证进行中 | 不宣称已支持，请走 CPU 门铃路径 |
| KV Cache 传输框架（NIXL、Mooncake） | 原语已具备：经 `dma-buf` 直读 GPU 显存的 Write / Write with Immediate / Read、单 MR 512 MiB、128 QP；框架适配尚未完成 | 在路线图上，见 10.2 |
| 操作系统覆盖 | 上板验证环境为 Ubuntu 22.04、内核 5.15，其他发行版未经测试 | 驱动随 `uname -r` 编译；其他发行版的反馈欢迎，适合提 issue |
| 固件构建 | 需要 Quartus Prime Pro 26.1.1 与 Altera IP 授权 | 仓库不提供预编译镜像，见「开源范围与门槛」 |

## 11 参与开发

YuanRDMA 旨在成为可开源、可学习、可扩展的 RDMA 网卡平台：RTL、驱动、provider 与测试工具都在仓库内，数据在真实 400G 硬件上测出来，不靠纸面参数。我们希望降低高性能网络的研究与工程门槛，让协议机制、拥塞控制、传输可靠性这些问题能在你手上跑得起来的硬件上得到答案。

最直接的几种参与方式：

- **报缺陷与互通报告。** 在你的交换机、网卡、发行版或业务负载上跑不通，就提 issue。用对应的模板，环境与完整命令比写得漂亮更重要。
- **复现测试。** 按第 6 节在你自己的硬件上重跑一遍并告诉我们结果。条件写清楚的前提下，与表中数字不一致的结果对我们比一致更有用。
- **评估硬件。** 如果你在高校、国家实验室或研究组，想做拥塞控制、重传机制或传输架构方面的工作，我们出借卡。协议 30–60 天，交付一页测试结论，负结果同样接受，具体条款来信索取。
- **上游工作。** 我们的工程师在 rdma-core、DPDK 与 NCCL 生态中做贡献；补丁和互通报告走向上游，而不是留在这个仓库。如果你在做类似的事，我们更希望协作而不是重复。
- **教学材料。** RTL 可作为课程材料。想围绕它搭实验，来信，我们提供支持。

提 PR 前请先读 [CONTRIBUTING.md](CONTRIBUTING.md)，缺陷、互通报告与评估申请请用对应的 issue 模板。

**联系方式。** 评估卡、价格与商务事宜请发 [sales@yuangrid.com](mailto:sales@yuangrid.com)；技术讨论请发 [hfli@yuangrid.com](mailto:hfli@yuangrid.com)。我们在中国（UTC+8），邮件两个工作日内回复；若超过这个时间没有回音，请当作漏信再发一次。有具体事项后可以转电话或 Slack Connect 沟通。GitHub 的 issue 与 Discussions 由编写 RTL 的工程师直接查看。

有意参与的单位或个人，欢迎通过邮件 [sales@yuangrid.com](mailto:sales@yuangrid.com) 与我们联系，具体对接人与回复时效见[第 11 节](#11-参与开发)。

RTL 修改后至少完成综合与时序分析。不提交 Quartus 生成物（`qdb/`、`dni/`、`output_files/`）。

## 12 许可证

`code/github/` 下的第三方开源项目遵循各自的许可证。板卡工程中源自合作方的 RTL 与参考设计受授权约束，保留原有 license 头，不对外分发。其余部分版权归垣易科技（YuanGrid）所有。

在学术工作中使用 YuanRDMA，引用格式见 [CITATION.cff](CITATION.cff)。
