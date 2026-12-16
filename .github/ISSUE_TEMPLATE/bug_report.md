---
name: Bug report
about: Something is broken — a crash, a wrong result, a test that fails
title: ""
labels: bug
assignees: ""
---

<!--
Please fill this in as far as you can. The environment block is the part that
usually decides whether we can reproduce it — an issue that says "ib_write_bw
fails" and an issue that says "ib_write_bw -d yuanrdma0 -x 3 fails with
local length error on firmware R26.12.04-B0145, kernel 5.15.0-203" are not the
same amount of work for us.
-->

## What happened

<!-- One or two sentences. What did you expect, and what did you get instead? -->

## How to reproduce

<!-- The exact commands, in order, starting from a known state. -->

```bash

```

## Environment

| | |
| --- | --- |
| Card | <!-- YuanNIC-NH400-A / YuanNIC-NH400-C / other --> |
| Firmware image | <!-- in ibv_devinfo, e.g. R26.12.04-B0145; please include this, numbers move between images --> |
| OS and kernel | <!-- output of `uname -a` --> |
| rdma-core / provider | <!-- v66 from this tree, or your own build --> |
| Peer NIC | <!-- ConnectX-7, another YuanNIC, a switch port, ... --> |
| Link speed in use | <!-- 400G / 200G / 100G / 40G --> |
| CUDA / NCCL (if relevant) | |

## Diagnostics

<!--
Anything you already collected. `ibv_devinfo -d yuanrdma0`, dmesg around the
failure, `yuancli` counter output, the perftest command line and its output.
Paste the output, not a screenshot.
-->

<details>
<summary>ibv_devinfo</summary>

```

```

</details>

<details>
<summary>dmesg / counters</summary>

```

```

</details>

## Anything else

<!--
Did it work before? Did it work against a different peer? Does it happen every
time or intermittently? If it is intermittent, roughly what fraction of runs?
-->
