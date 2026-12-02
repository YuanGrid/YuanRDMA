# DCQCN CC Algorithm

> - 原始 URL：<https://networking-docs.nvidia.com/doca/archive/3-6-0/dcqcn-cc-algorithm>
> - 文档版本：NVIDIA DOCA Documentation v3.6.0（页面标注 Last updated: 2026-11-16）
> - 抓取日期：2026-12-02
> - 说明：NVIDIA 公开网页正文的存档副本（导航、页脚、脚本已去掉；图片只保留原站链接；公式保留 LaTeX 源码）。版权归 NVIDIA Corporation，以官网最新版为准。

## Introduction

The Data Center Quantized Congestion Notification (DCQCN) algorithm operates in a closed-loop system consisting of three primary roles:

- The Congestion Point (CP)
- The Notification Point (NP)
- The Reaction Point (RP)

Each NIC can have multiple flows transmitting to a CP, and each flow must react to congestion independently.

[Image: rtaImage.jpg](https://networking-docs.nvidia.com/doca/__attachments/a_354394c9cd0b82b7482fabcef4e4634b4056ccbbbec6c5e351cdea42de8dcdfc/rtaImage.jpg?cb=bb2bf80a31c984f88d30576bbab67805)

## Congestion Point – The Switch

The CP is typically the network switch. It monitors its egress queue length and marks passing packets to signal congestion.

- ECN marking – The CP marks the Explicit Congestion Notification (ECN) bits in the packet header based on the egress queue size.

- Marking probability – As the queue size grows past a minimum threshold (`Kmin`), the probability of marking a packet increases linearly until it reaches a maximum probability (`Pmax`) at the full mark threshold (`Kmax`).

- [Image: dcqcn-cp-ecn-marking-probability.jpg](https://networking-docs.nvidia.com/doca/__attachments/a_8a048904657da6c0aaf13b630be3aec3bef4a96779a36a6d9fe8c3673619fd67/dcqcn-cp-ecn-marking-probability.jpg?cb=bb13bbb9c0dec8d87fb06e539a49e51f)

    Compatibility – This is a standard functionality supported by commodity Ethernet switches and is also utilized for DCTCP.

[Image: dcqcn-cp-ecn-marking-thresholds.jpg](https://networking-docs.nvidia.com/doca/__attachments/a_0c1aa826bbe3ce9f771e967c0373fd22f73221d48a15970037505926feba1017/dcqcn-cp-ecn-marking-thresholds.jpg?cb=8957e271d5fdd3eeadcb7274f7ccb3bf)

## Notification Point – The Receiver

The NP is the receiving NIC. Its job is to alert the sender that congestion was encountered along the path.

- CNP generation – When an ECN-marked packet arrives at the NP, a Congestion Notification Packet (CNP) is generated and sent back to the sender.
- Hardware acceleration – This CNP generation is implemented directly in the NIC's hardware, providing a highly fast response.
- Flow identification – The CNP specifically identifies the flow (Queue Pair) experiencing congestion.
- QoS delivery – The CNP can be delivered via a guaranteed low-latency path to ensure the sender is notified as quickly as possible.

[Image: dcqcn-np-cnp-feedback.jpg](https://networking-docs.nvidia.com/doca/__attachments/a_e8ac70ecb68c1d871c9bb3af2f6ca5c87a9367c5fd7a16efb0330505911ca88a/dcqcn-np-cnp-feedback.jpg?cb=b54c79b8f7eed7a7608a0a6ef98aaf92)

## Reaction Point – The Sender

The RP is the sending NIC. It uses the incoming CNPs (or lack thereof) to dynamically calculate and adjust its transmission rate. The RP manages its rate through three mechanisms: Alpha Update, Rate Decrease, and Rate Increase.

### Alpha (α) Update

Alpha is a weighting factor that determines how aggressively the sending rate should be modified. It is updated every `DCE_TCP_RTT` microseconds.

- Incrementing alpha – If a CNP was received during the update period, alpha is incremented using the following formula $\alpha = \alpha \cdot G + (1 - G)$ .
- Decrementing alpha – If no CNP was received during the update period, alpha is decremented $\alpha = \alpha \cdot G$ .
- The $G$ parameter – $G$ controls the aggressiveness of alpha's changes. The lower $G$ is, the more aggressive the changes will be.

### Rate Decrease Logic

The RP monitors incoming CNPs over a defined window called `RATE_REDUCE_MONITOR_PERIOD` (in microseconds). After this time elapses, if CNPs were detected, the rate is cut.

1. Remember target rate – The algorithm saves the current rate as the target rate recovery point ( $TargetRate = CurrentRate$ ). If `CLAMP_TARGET_RATE` is enabled, the algorithm only remembers this on the *first* decrement.
2. Decrease current rate – The rate is mathematically reduced using the current alpha value and the `RPG_GD` parameter: $CurrentRate = CurrentRate \cdot \left(1 - \frac{\alpha}{2^{RPG\_GD}}\right)$
3. Reset counters – After a rate decrease, all increment timers and counters (Time, Byte Counter, etc.) are immediately reset.

[Image: dcqcn-rp-rate-decrease.jpg](https://networking-docs.nvidia.com/doca/__attachments/a_8e4949c01af857e3cdc0d5d3bbab87691c6ea10b5838c86705053cdf46ea60b0/dcqcn-rp-rate-decrease.jpg?cb=21af58d3f97056640e32c517a6262330)

### Rate Increase Logic

If no CNPs are received, the RP will systematically increase its transmission rate based on two primary triggers:

- Timer – Rate increments after `TIME_RESET` microseconds.
- Byte counter – Rate increments after `BYTE_RESET` bytes are transmitted.

[Image: dcqcn-rp-rate-increase-triggers.jpg](https://networking-docs.nvidia.com/doca/__attachments/a_c649092ef27644b69a2c8cc6c76d601b72372484da9c0a424de66f58e8f662fb/dcqcn-rp-rate-increase-triggers.jpg?cb=be6501a5f158f1bda0289e0d11ed4ebe)

The rate increase happens across three distinct stages:

#### Fast Recovery

This is the initial stage of rate recovery.

$CurrentRate = \frac{CurrentRate + TargetRate}{2}$

#### Additive Increase (AI)

This stage begins after `RPG_THRESHOLD` consecutive time resets or `RPG_THRESHOLD` consecutive byte resets.

- The Target Rate is increased by a fixed Additive Increase (AI) value: $TargetRate += AI$
- The Current Rate is then recalculated: $CurrentRate = \frac{CurrentRate + TargetRate}{2}$

[Image: dcqcn-rp-rate-increase-stages.jpg](https://networking-docs.nvidia.com/doca/__attachments/a_cfcf1b5df362daa2f45bf8b00852ae0bf5c8944b1ddda9286b6f798dfb65f2b0/dcqcn-rp-rate-increase-stages.jpg?cb=d0328ba7d205e7c0b30d649fc21a2fd4)

#### Hyper Increase (HA)

This aggressive stage begins only after `RPG_THRESHOLD` consecutive time resets and `RPG_THRESHOLD` consecutive byte resets.

- The Target Rate is increased by a fixed Hyper Additive Increase (HAI) value: $TargetRate += HAI$
- The Current Rate is then recalculated: $CurrentRate = \frac{CurrentRate + TargetRate}{2}$
