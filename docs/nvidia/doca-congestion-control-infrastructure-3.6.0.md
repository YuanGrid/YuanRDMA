# Congestion Control Infrastructure

> - 原始 URL：<https://networking-docs.nvidia.com/doca/archive/3-6-0/congestion-control-infrastructure>
> - 文档版本：NVIDIA DOCA Documentation v3.6.0（页面标注 Last updated: 2026-11-16）
> - 抓取日期：2026-12-02
> - 说明：NVIDIA 公开网页正文的存档副本（导航、页脚、脚本已去掉；图片只保留原站链接；公式保留 LaTeX 源码）。版权归 NVIDIA Corporation，以官网最新版为准。

NVIDIA® BlueField® DPUs and NVIDIA® ConnectX® SuperNICs provide a set of production-ready congestion control algorithms that execute natively on the device’s DPA-based congestion control engine—the same underlying infrastructure used by the programmable PCC framework. Spanning reactive and proactive congestion-avoidance approaches, these algorithms address a broad range of RoCE fabric conditions, using both explicit congestion notifications and delay-based detection to make real-time, per-flow rate decisions on the device.

NVIDIA provides two deployable native CC algorithms:

- [DCQCN algorithm](https://networking-docs.nvidia.com/doca/archive/3-6-0/dcqcn-cc-algorithm) (legacy interoperability) – a closed-loop, ECN-based algorithm that coordinates Congestion Points, Notification Points, and Reaction Points.
- [ZTR-RTT CC algorithm](https://networking-docs.nvidia.com/doca/archive/3-6-0/ztr-rtt-cc-algorithm) (GA) – augments the DCQCN feedback model with hardware-timestamped round-trip time (RTT) measurements, enabling Zero Touch RoCE deployments without specialized switch configuration.

Native and user-programmed CC are separate, mutually exclusive execution paths. The `USER_PROGRAMMABLE_CC` firmware setting determines which path is active. Within the selected path, the PPCC (Port Programmable Congestion Control) register provides per-port control for enabling algorithms and managing their parameters and counters.

The native algorithms expose tunable parameters that allow deployments to adjust congestion sensitivity, rate-recovery behavior, and latency objectives.

The same infrastructure underpins NVIDIA DOCA [Programmable Congestion Control (PCC)](https://networking-docs.nvidia.com/doca/archive/3-6-0/doca-pcc), enabling users to design and deploy custom CC algorithms tailored to their fabric and traffic characteristics.
