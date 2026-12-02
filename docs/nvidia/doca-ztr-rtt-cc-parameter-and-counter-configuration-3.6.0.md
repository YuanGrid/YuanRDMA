# ZTR-RTT CC Parameter and Counter Configuration

> - 原始 URL：<https://networking-docs.nvidia.com/doca/archive/3-6-0/ztr-rtt-cc-parameter-and-counter-configuration>
> - 文档版本：NVIDIA DOCA Documentation v3.6.0（页面标注 Last updated: 2026-11-16）
> - 抓取日期：2026-12-02
> - 说明：NVIDIA 公开网页正文的存档副本（导航、页脚、脚本已去掉；图片只保留原站链接；公式保留 LaTeX 源码）。版权归 NVIDIA Corporation，以官网最新版为准。

This page guides network administrators and developers in fine-tuning the ZTR-RTT CC algorithm on NVIDIA network adapters. It details the specific configuration variables, hardware counters, and debug tools required for optimization.

## Introduction

The Zero Touch RoCE Round-Trip Time Congestion Control (ZTR-RTT CC) algorithm utilizes hardware-based feedback loops to proactively manage network congestion. To ensure optimal performance across diverse workloads, the algorithm offers a highly configurable parameter set. This document provides a comprehensive reference for tuning ZTR-RTT CC, detailing its configuration parameters, fixed-point datatypes (such as `fxpN`), and the specific `mlxreg` commands used to apply these tunings. Additionally, it outlines the available performance counters and debugging modes necessary for monitoring congestion states and troubleshooting network flows.

## ZTR-RTT CC Parameters

### Datatypes

- All parameters are saved as integers in the algorithm. Therefore, integer values need to be used for tuning.
- Some parameters have a different datatype than integer.
    - In the parameters table we summarize the available integer values and the other datatype values.
- Datatype fixed point `N` (`fxpN`):
    - A 32-bit integer represents fixed point number with N bits in the fraction part

        |  |  |  |
        |---|---|---|
        | **32-N bits** | **.** | **N bits** |

    - To cast between integer representation of `fxpN` to its real value need to divide the integer by
        - For example, 3932 in `fxp16` represents the number

### Parameter Table

| **Index** | **Parameter Name** | **Description** | **Units** | **Datatype** | **Range** | **Default – RoCE** | **Recommended Tuning Range** |
|---|---|---|---|---|---|---|---|
| 0 | `BW_G` | NIC port bandwidth | Gb/s | Integer | 100–800 | Auto config by device bandwidth | Auto config by device bandwidth |
| 1 | `ALPHA` | `ZTR_RTTCC` evaluate the congestion state by comparing the RTT to target RTT which is $O(\frac{1}{\sqrt{rate}})$ .<br>ALPHA represents the linear connection between target RTT and $\frac{1}{\sqrt{rate}}$ .<br>The formula is:<br>$TargetRTT = CongDelayTH \cdot \left( 1 + ALPHA \cdot \left( \frac{1}{\sqrt{rate}} - 1 \right) \right)$ | None | `fxp16` | As integer: 0–2<sup>16</sup> | 6553 | As integer: 0–2<sup>16</sup> |
| 1 | `ALPHA` | `ZTR_RTTCC` evaluate the congestion state by comparing the RTT to target RTT which is $O(\frac{1}{\sqrt{rate}})$ .<br>ALPHA represents the linear connection between target RTT and $\frac{1}{\sqrt{rate}}$ .<br>The formula is:<br>$TargetRTT = CongDelayTH \cdot \left( 1 + ALPHA \cdot \left( \frac{1}{\sqrt{rate}} - 1 \right) \right)$ | None | `fxp16` | As fxp16: 0–1 | 0.1 | As fxp16: 0–1 |
| 2 | `MAX_DEC` | The maximal multiplicative decrement allowed in one update.<br>The algorithm updates a congestion window (`cwnd`) in bytes and converges it to rate by the formula:<br>$rate = \frac{cwnd}{RTT \cdot linkRate}$<br>For better stability the algorithm limit the rate decrement by `MAX_DEC`. | None | `fxp16` | As integer: 1–2<sup>16</sup> | 63570 | As integer: 45875–64880 |
| 2 | `MAX_DEC` | The maximal multiplicative decrement allowed in one update.<br>The algorithm updates a congestion window (`cwnd`) in bytes and converges it to rate by the formula:<br>$rate = \frac{cwnd}{RTT \cdot linkRate}$<br>For better stability the algorithm limit the rate decrement by `MAX_DEC`. | None | `fxp16` | As fxp16: $1.5e-5$ –1 | 0.97 | As fxp16: 0.7–0.99 |
| 3 | `MAX_INC` | The maximal multiplicative decrement allowed in one update.<br>The algorithm updates a congestion window (`cwnd`) in bytes and converges it to rate by the formula:<br>$rate = \frac{cwnd}{RTT \cdot linkRate}$<br>For better stability the algorithm limit the rate increment by `MAX_INC`. | None | `fxp16` | As integer: 2<sup>16</sup>–2<sup>20</sup> | 69468 | As integer: 2<sup>16</sup>–2<sup>18</sup> |
| 3 | `MAX_INC` | The maximal multiplicative decrement allowed in one update.<br>The algorithm updates a congestion window (`cwnd`) in bytes and converges it to rate by the formula:<br>$rate = \frac{cwnd}{RTT \cdot linkRate}$<br>For better stability the algorithm limit the rate increment by `MAX_INC`. | None | `fxp16` | As fxp16: 1–16 | 1.06 | As fxp16: 1–4 |
| 4 | `AI` | Additive increase value in Bytes per 100Gb/s.<br>That is, config X will give the value $X \times \frac{BW\_G}{100}$ . | Bytes per 100Gb/s | Integer | 1–5000 | 9 | 5–100 |
| 5 | `HAI` | Hyper additive increase value per 100Gb/s.<br>That is, config X will give the value $X \times \frac{BW\_G}{100}$ . | Bytes per 100Gb/s | Integer | 1–5000 | 300 | 200–2000 |
| 6 | `HAI_PERIOD_NS` | After this period without any decrement, moving from additive increase to hyper additive increase | nsec | Integer | 1–`UINT32_MAX` | 7000000 (7ms) | 100µs–20ms |
| 7 | `CONGESTION_DELAY_THRESHOLD` | `ZTR_RTTCC` will react only when the MIN RTT is above this value.<br>The minimal value of `targetRTT` is `CONGESTION_DELAY_THRESHOLD`. See [ALPHA](https://networking-docs.nvidia.com/doca/archive/3-6-0/ztr-rtt-cc-parameter-and-counter-configuration#id-(3.6.0%29ZTR-RTTCCParameterandCounterConfiguration-ALPHA). | nsec | Integer | 1–`UINT32_MAX` | 15000 (15µs) | 2µs–15µs |
| 8 | `MAX_DELAY` | When RTT is above this value `ZTR_RTTCC` will react more aggressively. | nsec | Integer | 1–2<sup>20</sup> | 250000 (250µs) | 30µs–1ms |
| 9 | `RATE_ON_FIRST_CONGESTION` | At the first time RTT passed `MAX_DELAY`, `ZTR_RTTCC` will set the rate to this value. | None | `fxp20` | As integer: 1–2<sup>20</sup> | 65536 | As integer: 10485–2<sup>20</sup> |
| 9 | `RATE_ON_FIRST_CONGESTION` | At the first time RTT passed `MAX_DELAY`, `ZTR_RTTCC` will set the rate to this value. | None | `fxp20` | As fxp20: $9.5e-7$ –1 | 0.0625 | As fxp20: 0.01–1 |
| 10 | `DELAY_ONLY` | Use only RTT as congestion indication | None | Boolean | 0,1 | 0 | 0 |
| 11 | `CNP_VLD_RTT` | CNP to validate RTT.<br>When this parameter is set we ignore RTT measurement if there was no CNP during it. | None | Boolean | 0,1 | 0 | 0,1 |
| 12 | `TX_DEC` | When set, `ZTR_RTTCC` does not wait for RTT measurement to end.<br>the rate in TX events based on the delay measured until this time. | None | Boolean | 0,1 | 1 | 0,1 |
| 13 | `FIXED_RATE` | Available only in debug version of the algorithm.<br>Disable the algorithm rate updates and set a fix rate.<br>When value is 0 the algorithm works as usual. | None | `fxp20` | As integer: 1–2<sup>23</sup> | 0 | 0 |
| 13 | `FIXED_RATE` | Available only in debug version of the algorithm.<br>Disable the algorithm rate updates and set a fix rate.<br>When value is 0 the algorithm works as usual. | None | `fxp20` | As fxp20: $9.5e-7$ –8 | 0 | 0 |
| 14 | `FAST_SCHED` | The maximal rate of the NIC scheduler.<br>Can be more than line rate to improve tx pipelining. | None | `fxp20` | As integer: 1–2<sup>23</sup> | 2097152 | As integer: 2<sup>20</sup>–2<sup>22</sup> |
| 14 | `FAST_SCHED` | The maximal rate of the NIC scheduler.<br>Can be more than line rate to improve tx pipelining. | None | `fxp20` | As fxp20: $9.5e-7$ –8 | 2 | As fxp20: 1 to 4 |
| 15 | `TOPOLOGY_AWARE` | The value 1 is available only with `ADVANCED_FEATURES_EN=1`.<br>Evaluate the congestion state by comparing the RTT to the minimum measured RTT. | None | Boolean | 0,1 | 0 | 0,1 |
| 16 | `ADVANCED_FEATURES_EN` | Param to enable advance feature in the algorithm that was not fully tested. | None | Boolean | 0,1 | 0 | 0,1 |

### Parameter Tunning Command

```
mlxreg -d <dev> -y --set "cmd_type=8,value=<parameter value>" --reg_name PPCC --indexes "local_port=1,pnat=0,lp_msb=0,algo_slot=1,algo_param_index=<parameter index>"
```

## ZTR_RTT CC Counters

| **Index** | **Name** | **Description** |
|---|---|---|
| 0 | `ZTR_CC_CNP_HANDLE_COUNTER` | Number of CNPs handled by the algorithm.<br>Active only if `CNP_DEC` or `CNP_VLD_RTT` parameters are set. |
| 1 | `ZTR_CC_NACK_HANDLE_COUNTER` | Number of NACKs handled by the algorithm. |
| 2 | `ZTR_CC_AI_INC_COUNTER` | Number of additive increments. |
| 3 | `ZTR_CC_HAI_INC_COUNTER` | Number of hyper additive increments. |
| 4 | `ZTR_CC_DEC_COUNTER` | Number of decrements. |
| 5 | `ZTR_CC_HYPER_DEC_COUNTER` | Number of hyper decrements. |
| 6 | `ZTR_CC_TX_DEC_COUNTER` | Number of decrements in TX event.<br>Active only if `TX_DEC` parameter is set. |
| 7 | `ZTR_CC_MAX_RTT` | Maximal RTT measured by the algorithm. |
| 8 | `ZTR_CC_MIN_RTT` | Minimal RTT measured by the algorithm. |
| 9 | `ZTR_CC_SUM_RTT` | Sum of RTTs measured by the algorithm. |
| 10 | `ZTR_CC_NUM_RTT` | Number of RTTs measured by the algorithm.<br>With `ZTR_CC_SUM_RTT` and `ZTR_CC_NUM_RTT`, the average RTT can be calculated. |
| 11 | `ZTR_CC_NOT_VLD_RTT_COUNTER` | Number of time RTT measurement was not validate by CNP.<br>Active only when `CNP_VLD_RTT` parameter is set. |
| 12 | `ZTR_CC_MAX_RATE` | The maximal output rate determined by the algorithm. |
| 13 | `ZTR_CC_MIN_RATE` | The minimal output rate determined by the algorithm. |
| 14 | `ZTR_CC_EMPTY_SYS_RTT_COUNTER` | Number of times the algorithm detected global minimum RTT. |
| 15 | `ZTR_CC_RTT_TIMEOUT_COUNTER` | Number of RTT probe timeouts. |

## Debug Tools

### Debug Mode

ZTR RTTCC algorithm has two working modes:

- Default in `algo_slot 0`.
- Debug in `algo_slot 1`.

Counters are available only in debug mode.

Moving to debug mode requires the following steps:

1. Disable deployment mode in `algo_slot 0`.
2. Enable debug mode in `alg_slot 1` and enable counters.

Example:

- Disable deployment mode:

    ```
    sudo mlxreg -d /dev/mst/mt4129_pciconf0 -y --set "cmd_type=2" --reg_name PPCC --indexes "local_port=1,pnat=0,lp_msb=0,algo_slot=0,algo_param_index=0"
    ```

- Enable debug mode and counters:

    ```
    sudo mlxreg -d /dev/mst/mt4129_pciconf0 -y --set "cmd_type=1,counter_en=1" --reg_name PPCC --indexes "local_port=1,pnat=0,lp_msb=0,algo_slot=1,algo_param_index=0"
    ```

### Query Counters

Example:

- Reset counters:

    ```
    sudo mlxreg -d /dev/mst/mt4129_pciconf0  -y --set "cmd_type=13" --reg_name PPCC --indexes "local_port=1,pnat=0,lp_msb=0,algo_slot=1,algo_param_index=0"
    ```

- Query counters:

    ```
     mlxreg -d /dev/mst/mt4129_pciconf0 -y --set "cmd_type=12" --reg_name PPCC --indexes "local_port=1,pnat=0,lp_msb=0,algo_slot=1,algo_param_index=0"
    ```

In the output $text[i]$ will indicate the value of counter number $i$ .
