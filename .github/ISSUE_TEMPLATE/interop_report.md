---
name: Interop report
about: YuanNIC working (or not working) against a switch, NIC or fabric
title: "[Interop] "
labels: interop
assignees: ""
---

<!--
Interop reports are the most useful thing this project gets. A report that says
"works against X" is worth as much as a bug report — it tells the next person
their setup is not the first one.

Negative results are welcome and are not read as criticism. If it did not work,
we would rather know which combination failed than have you stay quiet.
-->

## The combination

| | |
| --- | --- |
| YuanNIC firmware | <!-- e.g. R26.12.04-B0145 --> |
| Peer device | <!-- exact model: ConnectX-7, another YuanNIC, switch model and port --> |
| Peer firmware / OS | <!-- whatever the peer reports --> |
| Link speed | <!-- 400G / 200G / 100G / 40G; state if you used a breakout --> |
| Cable / optics | <!-- vendor, part number, DAC or AOC or optics --> |
| Switch, if there is one | <!-- model, NOS and version; PFC / ECN configuration if lossless --> |
| Host OS and kernel | |
| MTU | <!-- 1024, 4096, ... --> |

## Result

<!-- Pick one, and then fill in the details below. -->

- [ ] Works — traffic flows, data checks pass
- [ ] Works with caveats
- [ ] Fails
- [ ] Not tested yet (reporting a setup we could test on, or asking about it)

## What you ran

<!-- The perftest command lines, NCCL test settings, or your own workload. -->

```bash

```

## Numbers

<!--
If you measured anything, put it here with the conditions. Bandwidth, latency,
message size, QP count. Comparable to README section 6 is ideal, but anything
with stated conditions is useful.
-->

| Test | Direction | Result |
| --- | --- | --- |
| | | |

## What did not work

<!-- For failures and caveats: what you saw, what the counters said, anything you already ruled out. -->

## May we list this?

<!--
- [ ] Yes, list the combination publicly (vendor and model, no contact details)
- [ ] No, keep this between us
-->
