# Reference documents

Specifications and vendor documentation the RoCEv2 engine and the drivers were written against. **The documents themselves are not mirrored here** — they are the copyright of their publishers, so this page points at the official copies instead.

| Document | Publisher | Why we point at it | Link |
| --- | --- | --- | --- |
| InfiniBand Architecture Specification, Volume 1 (General Specifications), Release 1.4 | InfiniBand Trade Association | The authoritative text for the transport engine. Chapter 9 (Reliable Service: PSN, ACK / NAK, retransmission, retry / RNR counters; error handling) and Annex A17 (RoCEv2: UDP 4791, ICRC, incoming checks, GID / addressing, lossless network) are the sections we implement against. | <https://infinibandta.org/ibta-specification/> |
| InfiniBand Architecture Specification, Volume 2 (Physical Specifications) | InfiniBand Trade Association | InfiniBand electrical, optical and mechanical layers. Not used by this project — the port is Ethernet PHY, not InfiniBand PHY. | <https://infinibandta.org/ibta-specification/> |
| DOCA documentation: DCQCN CC algorithm, DCQCN CC parameters, congestion-control infrastructure, ZTR-RTT CC | NVIDIA | Parameter names, units, defaults and the rate-update rules that DCQCN is measured against. | <https://docs.nvidia.com/doca/sdk/> |
| DOCA documentation: Ethernet QoS, Flow Control, Explicit Congestion Notification, Ethtool | NVIDIA | Host-side PFC / ECN / QoS configuration and the counters used when debugging a lossless fabric. | <https://docs.nvidia.com/doca/sdk/> |
| Cumulus Linux 5.19: RoCE and QoS chapters | NVIDIA | Switch-side PFC / ECN / buffer configuration, for readers building the other end of a lossless fabric. | <https://docs.nvidia.com/networking-ethernet-software/cumulus-linux-519/> |
| NCCL User Guide: environment variables and networking troubleshooting | NVIDIA | The `NCCL_IB_*` variables this card is configured with, and the standard troubleshooting sequence. | <https://docs.nvidia.com/deeplearning/nccl/user-guide/docs/> |

If you are looking for our own documentation, the user manual (flashing, MAC/SN provisioning, the perftest baseline) and the board pinout are in [`docs/manual/`](../manual/).
