# deploy

交付物目录：打包、安装脚本、用户手册、固件镜像、程序等对外交付内容的统一落点。

## 现有内容

| 文件 | 说明 |
|---|---|
| `yuanrdma_install.sh` | 环境一键安装（apt / Python / Verilator / DPDK 依赖 / CUDA），按 `INSTALL.md` 第 2~6 节。`ROOT=$HERE/..` 指向仓库根。打包时与仓库根 `INSTALL.md` 一起带进包（脚本放 `tools/`，`INSTALL.md` 放包根目录）；在包内运行时按「上一级有 `env.sh` 和 `bin/`」判定，默认只跑 apt / quartus / cuda 三组 |
| `yuannic_user_build.sh` | 用户态栈构建与打包。产物默认出到本目录的 `YuanNIC_User_Package/`（与 `.tgz` 同在本目录），要改存放位置用 `YUANNIC_PKG_OUT` 覆盖（下面两个脚本认同一个变量）。本目录的 `flash_and_init.sh` / `roce_perf_test.sh` / `roce_func_test.sh` / `yuanrdma_install.sh` 放进包内 `tools/`，`show_gids` 与 rdma-core 的常用工具（ibv_* / rping 等 rdma_cm 工具 / ibstat / ibstatus）放进 `bin/`，仓库根 `INSTALL.md` 放包根目录 |
| `flash_and_init.sh` | 上板：清理 → 卸驱动 → [可选烧写] → PCIe 重枚举 → 装驱动 → 配网 → 自检。**默认不烧写**，烧写要显式加 `--flash` / `--sram`。在本目录运行时使用本目录的 `YuanNIC_User_Package/`，GID 缓存写在本目录的 `.gid_local`；打包时原样放进包内 `tools/` |
| `roce_perf_test.sh` | perftest 六项 + 4 QP，双向；含 UD（`--ud`）、失败自动诊断。在本目录运行时诊断输出落本目录的 `work/`；打包时原样放进包内 `tools/`。消息 ≤ `PIN_MAX_BYTES`（默认 4096）时，本机 perftest 自动 `taskset` 到避开 ifc_mcdma 收包中断的核（`PIN_CPU=auto/off/<核>`），FPGA 作服务端的小消息 send_bw 加 `--rx-depth=$SRV_RX_DEPTH`（默认 2048）。每个用例先打出两端实际执行的命令；`--cuda <GPU 号>` 让本机 perftest 收发 GPU 显存（`--use_cuda_dmabuf`） |
| `roce_func_test.sh` | 基线里 perftest 单 QP 六项之外的项目一条命令跑完，两端自动：`q4`（4 QP）、`ud`（单对 UD 两项 × 两个方向；FPGA 作服务端的 `ud_send_bw` 另核对两边包数相等、对端没收到 pause；再加多对 UD 接收 `ud_multi`：对端起 N 个 `ib_send_bw -c UD` 并发打本机 N 个服务端（`--ud-pairs`，默认 4），量本卡 UD 接收能力，判据两边包数对上、`RX_DROP` 为 0、`RX_BAD_QP` ≤ 0.01%、合计 ≥ 3.75 Mpps × 对数）、`cm`（RDMA CM 互通 9 项 × 两个方向）、`loop`（本机环回 CM 10 项 + 本机 rping 连跑）、`nccl`（NCCL 双机六个集合）、`gdr`（GPU 显存 perftest）、`ncclgdr`（NCCL 本端 GPUDirect）。`--only` / `--skip` 选组，`--check` 只做测前检查；每项先打一句测试说明（测什么、怎么测）和两端命令，再给结果与本卡错误计数增量，最后出汇总表（OK / WARN / FAIL / SKIP），结果落 `work/func/`。NCCL 路径用 `NCCL_HOME` / `NCCL_TESTS` 指定；打包时原样放进包内 `tools/` |
| `show_gids` | 列 RDMA 设备的 GID 表（索引 / GID / IPv4 / RoCE 版本 / 网口），挑 perftest `-x` 与 `NCCL_IB_GID_INDEX` 用；纯 bash、只读 sysfs，输出列与常见的 show_gids 工具一致。打包时放进包内 `bin/` |

## 流控（802.3x PAUSE）参数

- 本卡发 802.3x 的行为与 ConnectX-7 作发送方时的实测一致：XOFF quanta 0xFFFF、缓存回到 XON 水位以下立刻发 XON、
  无最短保持（`HOLD_US` 复位 0）、XOFF / XON 128 / 105 拍（回差 2944 B，CX7 为 2880 B）。续发间隔由 F-tile 决定（83.9 µs，CX7 67 µs），
  软件改不了。
- B0141 及以前的镜像复位是 `HOLD_US` 10、XON 64：FPGA 作服务端单 QP write / send 约 205 / 204 Gb/s。现场绕法（在线、不重编）：
  `yuancli pfc config --hold-us 0 --xon-thr 105,105,105,105,105,105,105,105` → 264 / 264 Gb/s，其余用例不变、不丢包。
- 这几处要一起改、口径一致：`yuancli pfc config -h`（`--hold-us` / `--xon-thr` 的复位值与示例）、`yuannic_user_build.sh` 生成的
  `doc/user-guide.md` 5.1 节与 `doc/perftest-guide.md` 3.1 节、`yuanrdma_hw.h` 的寄存器注释。

## 约定

- 打包用的固件放在仓库根 `firmware/`（不入库）：用 Quartus 编译后，按使用手册附录二生成 `.jic`，按 `.rpd` / `.sof` / `.jic` 的命名规则放进去。
  若在本目录放交付副本，说明哪一份是权威来源。
- 大体积二进制（`.sof` / `.rpd` / `.jic` / 安装包）入库前确认 `.gitignore` 没有排除它们。
