# ZTR-RTT CC Algorithm

> - 原始 URL：<https://networking-docs.nvidia.com/doca/archive/3-6-0/ztr-rtt-cc-algorithm>
> - 文档版本：NVIDIA DOCA Documentation v3.6.0（页面标注 Last updated: 2026-11-16）
> - 抓取日期：2026-12-02
> - 说明：NVIDIA 公开网页正文的存档副本（导航、页脚、脚本已去掉；图片只保留原站链接；公式保留 LaTeX 源码）。版权归 NVIDIA Corporation，以官网最新版为准。

This page introduces NVIDIA Zero Touch RoCE (ZTR) and its hardware-based congestion control algorithm (ZTR-RTT CC), explaining how they enable the seamless, large-scale deployment of high-performance RoCE without requiring specialized switch configurations.

## Introduction

The ZTR-RTT algorithm is a congestion control (CC) mechanism within the DOCA Programmable Congestion Control (PCC) framework. It relies on measuring network delay alongside traditional explicit notifications. By closely monitoring Round Trip Time (RTT), the algorithm dynamically adjusts transmission rates to maintain high throughput while avoiding queue buildup and packet drops in the network fabric.

## Congestion Control & Head-of-the-Line Blocking

To understand the necessity of an algorithm like ZTR-RTT, we must look at how congestion spreads in a network, specifically through a phenomenon called Head-of-the-Line (HOL) Blocking.

Consider a scenario with two switches, `S1` and `S2`:

[Image: Head-of-the-Line-Blocking-Scenario.png](https://networking-docs.nvidia.com/doca/__attachments/a_ba31de69c684eccb1b4904c5a599e60ddc780705a9606b84912bd8a6e7ff3eda/Head-of-the-Line-Blocking-Scenario.png?cb=5e94f80df47b6330cd891f79bf42df7a)

- The shared link – `S1` is forwarding two different traffic flows to `S2`: a blue flow ( $A_1$ ) destined for egress port $O_A$ , and a purple flow ( $V$ ) destined for egress port $O_V$ . They share the physical link between `S1` and `S2`.
- The congestion point – At switch `S2`, the blue flow ( $A_1$ ) must compete with several other incoming blue flows ( $A_2$ , $A_3$ , $A_4$ , $A_5$ ) that are all trying to exit out of the same port ( $O_A$ ). This aggregation overwhelms $O_A$ , causing blue packets to back up into `S2`'s shared ingress queue.
- The HOL blocking effect – Because that shared queue fills up with congested blue packets, the purple packets ( $V$ ) get stuck waiting behind them; even though their destination port ( $O_V$ ) is completely uncongested and ready to transmit.

A highly responsive CC algorithm like ZTR-RTT prevents HOL blocking by detecting the delay on the blue flow and throttling it before it can fill the shared queue, allowing the purple flow to pass through uninterrupted.

## ZTR-RTT Congestion Indications

To determine the health of the network path and avoid the buffering scenarios described above, the algorithm monitors two primary congestion indicators:

- RTT (Round Trip Time) – Real-time measurement of the delay between sending a packet and receiving its acknowledgment.
- CNP (Congestion Notification Packet) – Explicit notifications sent by the network or receiver when congestion is encountered.

## Rate Update Scheme

The algorithm continuously evaluates the current congestion state by comparing the measured RTT against the expected delay based on the current transmission rate.

- Congestion evaluation – The congestion state is determined mathematically by comparing the measured RTT to $\frac{1}{\sqrt{rate}}$ .
- Adjustment method – Based on this evaluation, the algorithm employs an Additive Increase (gradually adding to the rate when the network is clear) and a Multiplicative Decrease (cutting the rate by a percentage when congestion is detected) approach to maintain an optimal flow.

## Algorithmic Windowing & Fast Reaction

- Algorithmic windowing – The algorithm mimics traditional window-based CC behavior (similar to standard TCP) by adjusting the transmission rate dynamically whenever the measured RTT changes.
- Fast reaction on first congestion – The algorithm is designed to implement an immediate, fast rate reaction upon the very first indication of network congestion, preventing severe packet drops and maintaining a stable fabric.

## RTT Measurement Flow

To accurately calculate the RTT without introducing excessive processing overhead, the Sender (Reaction Point) and Receiver (Notification Point) execute a highly synchronized, hardware-assisted timestamping sequence:

[Image: RTT-Measurement-Flow.png](https://networking-docs.nvidia.com/doca/__attachments/a_a3d5d39682dd3a1f5d79f7819086c736fa5fa2efde7b48973f4d9ffa2d2a2c04/RTT-Measurement-Flow.png?cb=a3249acb606f4a850d2460537f979cb6)

1. Initiation (Sender) – The CC algorithm initiates an `RTT req` (Request).
2. Sender Transmit Pipe – The transmit pipe waits until after the next burst of the flow. It then creates the RTT packet and stamps it with a req send timestamp before transmitting it across the network (`RTT req sent`).
3. Receiver Receive Pipe – The packet arrives at the Receiver, where the receive pipe immediately adds a req receive timestamp.
4. Receiver Transmit Pipe (Reverse Path) – As the acknowledgment packet is routed back to the sender, the transmit pipe adds a resp send timestamp.
5. Completion (Sender) – The packet arrives back at the Sender's receive pipe, which extracts all the timestamp data and triggers an RTT event back to the CC algorithm to calculate the final delay and update the rate accordingly.
