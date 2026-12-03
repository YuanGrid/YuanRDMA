#!/bin/bash
# FPGA RoCE 网卡基线的功能 / 应用测试：perftest 单 QP 六项之外的基线项目，一条命令跑完，两端自动。
#
# 与 roce_perf_test.sh 的分工：
#   roce_perf_test.sh   RC 六项（write / read / send 的带宽与时延）× 两个方向，单 QP，主机内存
#   roce_func_test.sh   本脚本，基线里其余的项目，按组跑：
#     q4       4 QP write_bw / read_bw × 两个方向（调 roce_perf_test.sh --qp 4）
#     ud       UD：ud_send_bw / ud_pingpong × 两个方向（调 roce_perf_test.sh）
#     cm       RDMA CM 互通 9 项 × 两个方向：rping、ucmatose、ucmatose 4 连接、rdma_server / rdma_client、
#              perftest -R（write / send / read 带宽，read 时延）、udaddy
#     loop     本机环回：服务端和客户端都是本机 yuanrdma0 的 CM 10 项，再连跑 N 次本机 rping
#     nccl     NCCL 双机六个集合（all_reduce / all_gather / reduce_scatter / broadcast / alltoall / sendrecv），主机内存
#     gdr      GPUDirect RDMA：本机 perftest 收发 GPU 显存（--use_cuda --use_cuda_dmabuf），write / read / send × 两个方向
#     ncclgdr  NCCL 六个集合，本端开 GPUDirect（dma-buf）
#   默认按上面的顺序全跑（D=30 时约 25 分钟）。单项失败不停，跑完打印汇总表；有 FAIL 时退出码为 1。
#
# 用法：
#   ./roce_func_test.sh --label B0141                 # 全部组
#   ./roce_func_test.sh --only cm,nccl                # 只跑指定的组
#   ./roce_func_test.sh --skip loop,ncclgdr           # 跳过指定的组
#   ./roce_func_test.sh --check                       # 只做测前检查（两端驱动 / 链路 / 占用 / GPU / NCCL），不跑流量
#   ./roce_func_test.sh -D 10                         # q4 / ud / gdr 每项 10 秒（默认 30）
#   ./roce_func_test.sh --loop-rping 50               # 本机 rping 连跑 50 次（默认 200，0 = 不跑）
#
# 每一项先打一句说明（测什么、怎么测），再打出两端实际执行的命令（对端命令不带 ssh 外壳，口令不上屏），
# 最后是结果行。
# q4 / ud / gdr 调 roce_perf_test.sh，它自己的命令行与结果原样显示在下面。
#
# 判定：
#   FAIL  命令退出码非 0、没有结果行、rping 数据行不够、NCCL 的 #wrong 不为 0 或日志里有 NCCL WARN、
#         NCCL 没走 yuanrdma0 / IB、ncclgdr 本端没用上 GDRDMA；
#   WARN  功能正常，但本卡错误计数（yuancli register read_counters）在这一项里有增长；
#         只记录、不告警的：RX_BAD_QP / RX_DUP / RX_RNR_NAK，以及 gdr / ncclgdr 收进显存时的
#         RX_DROP / RX_SEQ_ERR / TX_NAK / RX_NAK / RETX_NAK（P2P 写显存跟不上线速，go-back-N 重传，数据不错）；
#   SKIP  缺前提（没有 GPU、没有 NCCL / nccl-tests、对端缺文件、驱动不支持 dma-buf），给出原因。
#   某一项出现 QP 错误后后面全部不通时，先 yuancli register soft_reset 复位数据通路再测（重载驱动不复位引擎）。
#
# 前提：
#   - 本机：root；驱动已加载、yuanrdma0 端口 ACTIVE（flash_and_init.sh 之后）；用户态包（env.sh）。
#   - 对端：CX7（mlx5_0），rdma-core / perftest 在 PATH 里；root ssh，免密优先，不通时用 PEER_PASS + sshpass。
#   - nccl / ncclgdr：两端都有 GPU、NCCL 库、nccl-tests、OpenMPI（版本一致），mpirun 经同一套 ssh 起对端进程。
#   - gdr / ncclgdr：本机 NVIDIA 驱动是开源内核模块（modinfo -F license nvidia = Dual MIT/GPL），dma-buf 才可用。
#   - 两端不能有别的 perftest / rdma_cm / NCCL 进程在跑：每项开始前会按进程名清场（pkill -x）。
#
# 环境变量：
#   PEER_HOST   对端管理地址，默认 192.168.10.122       PEER_PASS  对端 root 口令（免密 ssh 不通时才用）
#   PEER_IP     对端数据面地址，默认 192.168.50.2       NIC_IP     本机数据面地址，默认 192.168.50.1
#   PEER_DEV    对端 RDMA 设备，默认 mlx5_0             PEER_IF    对端数据面网口，默认 port1
#   GID_LOCAL   本机 GID 索引，默认现场探测 NIC_IP 的 RoCE v2 那条    GID_REMOTE  对端 GID 索引，默认 3
#   BDF         卡在 PCIe 上的地址（yuancli 用），默认 0000:6f:00.0
#   NCCL_HOME   NCCL 构建目录（含 lib/libnccl.so），默认依次找 <仓库>/code/github/build/nccl/src/build、/home/roce_build/nccl/build
#   NCCL_TESTS  nccl-tests 程序目录（含 all_reduce_perf 等），默认依次找 <仓库>/code/github/build/nccl-tests/bin、/home/roce_build/nccl-tests/build
#   PEER_NCCL_HOME / PEER_NCCL_TESTS  对端的这两个目录，默认与本机相同
#   NCCL_ARGS   nccl-tests 参数，默认 "-b 8 -e 256M -f 4 -g 1 -c 1"     NCCL_TMO  每个集合的超时秒数，默认 900
#   GDR_PEER    ncclgdr 时对端的 NCCL_NET_GDR_LEVEL，默认 0（对端用主机内存）；对端也开 GDR 时设 SYS
#   CUDA_DEV    gdr 用的本机 GPU 号，默认 0
#   MPI_IF      mpirun 用的管理网口，默认取本机到 PEER_HOST 的路由出口（两端网口名要相同）
#   NCCL_WRAP   NCCL 进程包装脚本放在两端的路径，默认 /tmp/yuannic_nccl_wrap.sh（每次运行重新生成）
#   OUT         结果目录，默认 <脚本目录>/work/func/<label>-<时间>（run.log、summary.txt、各组原始日志、计数快照）

set -uo pipefail
# 判断模块是否已加载：读 /proc/modules，不用 `lsmod | grep -q`（pipefail 下会被 SIGPIPE 误判）
mod_loaded() { grep -q "^$1 " /proc/modules; }

HERE=$(cd "$(dirname "$0")" && pwd)

# 放置位置与 roce_perf_test.sh 相同：
#   1) deploy/                      在源码仓库里运行，包在 deploy/YuanNIC_User_Package（或 YUANNIC_PKG_OUT）
#   2) YuanNIC_User_Package/        包就是当前目录
#   3) YuanNIC_User_Package/tools/  交付布局，包在上一级
UT=""; REPO=""
if [ -f "$HERE/env.sh" ] && [ -d "$HERE/bin" ]; then
    NIC="$HERE"; WORK_BASE="$HERE/work"
elif [ -f "$HERE/../env.sh" ] && [ -d "$HERE/../bin" ]; then
    NIC=$(cd "$HERE/.." && pwd); WORK_BASE="$HERE/work"
else
    UT="$HERE"
    NIC="${YUANNIC_PKG_OUT:-$UT/YuanNIC_User_Package}"
    WORK_BASE="$UT/work"
    REPO=$(cd "$HERE/.." && pwd)
fi
PERF="$HERE/roce_perf_test.sh"
CLI="$NIC/bin/yuancli"

PEER_HOST=${PEER_HOST:-192.168.10.122}
PEER_PASS=${PEER_PASS:-}
PEER_IP=${PEER_IP:-192.168.50.2}
NIC_IP=${NIC_IP:-192.168.50.1}
PEER_DEV=${PEER_DEV:-mlx5_0}
PEER_IF=${PEER_IF:-port1}
GID_REMOTE=${GID_REMOTE:-3}
BDF=${BDF:-0000:6f:00.0}
NCCL_HOME=${NCCL_HOME:-}
NCCL_TESTS=${NCCL_TESTS:-}
NCCL_ARGS=${NCCL_ARGS:-"-b 8 -e 256M -f 4 -g 1 -c 1"}
NCCL_TMO=${NCCL_TMO:-900}
NCCL_WRAP=${NCCL_WRAP:-/tmp/yuannic_nccl_wrap.sh}
GDR_PEER=${GDR_PEER:-0}
CUDA_DEV=${CUDA_DEV:-0}
MPI_IF=${MPI_IF:-}
OUT=${OUT:-}
DURATION=${DURATION:-30}
LOOP_RPING=${LOOP_RPING:-200}
LABEL=${LABEL:-}

ALL_GROUPS="q4 ud cm loop nccl gdr ncclgdr"
NCCL_COLLS="all_reduce all_gather reduce_scatter broadcast alltoall sendrecv"
# 错误计数：HARD 有增长就告警；SOFT 只记录（见文件头「判定」）
ERR_HARD="RX_ICRC_ERR RX_DROP RX_SEQ_ERR TX_NAK RX_NAK RETX_TIMEOUT RETX_NAK TX_RNR_NAK CQ_OVERFLOW RX_ACCESS_ERR"
ERR_SOFT="RX_BAD_QP RX_DUP RX_RNR_NAK"
GPU_SOFT="RX_DROP RX_SEQ_ERR TX_NAK RX_NAK RETX_NAK"
# 板卡被占用的判据：这些进程在跑就不开测（两端都查）
BUSY_PAT='ynictrl|ib_(send|write|read|atomic)_(bw|lat)|ibv_[a-z]*_pingpong|rping|ucmatose|udaddy|rdma_server|rdma_client|_perf -b|mpirun|iperf3'

usage()
{
    awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$0"
    exit "${1:-0}"
}

ONLY=""; SKIP=""; CHECK_ONLY=0
while [ $# -gt 0 ]; do
    case "$1" in
        --label)        LABEL="$2"; shift ;;
        --only)         ONLY="$2"; shift ;;
        --skip)         SKIP="$2"; shift ;;
        -D|--duration)  DURATION="$2"; shift ;;
        --loop-rping)   LOOP_RPING="$2"; shift ;;
        --out)          OUT="$2"; shift ;;
        --check)        CHECK_ONLY=1 ;;
        -h|--help)      usage 0 ;;
        *) echo "未知参数: $1"; usage 1 ;;
    esac
    shift
done

say()  { printf '\033[1m%s\033[0m\n' "$*"; }
warn() { printf '\033[33m%s\033[0m\n' "$*"; }
die()  { printf '\033[31m%s\033[0m\n' "$*" >&2; exit 1; }
# 命令回显：show_cmd <哪一侧> <命令…>，只打不跑
show_cmd() { local who="$1"; shift; printf '    %s: %s\n' "$who" "$*"; }
# 测试说明：desc <项> <一句话>，每一项开头打一句「测什么、怎么测」
desc() { printf '  \033[36m%s: %s\033[0m\n' "$1" "$2"; }

# q4 / ud / gdr 每一项的说明
perf_desc() # <组> <用例> <client|server>
{
    local g=$1 t=$2 side=$3 who dir=""
    [ "$side" = client ] && who="FPGA 作客户端" || who="FPGA 作服务端、对端 CX7 发起"
    case "$t:$side" in
        write_bw:client)   dir="本机 RDMA WRITE 写对端内存" ;;
        write_bw:server)   dir="对端 RDMA WRITE 写本机内存" ;;
        read_bw:client)    dir="本机 RDMA READ 读对端内存" ;;
        read_bw:server)    dir="对端 RDMA READ 读本机内存" ;;
        send_bw:client)    dir="本机 SEND、对端 RECV" ;;
        send_bw:server)    dir="对端 SEND、本机 RECV" ;;
        ud_send_bw:client) dir="本机发 UD SEND、对端收" ;;
        ud_send_bw:server) dir="对端发 UD SEND、本机收" ;;
        ud_pingpong:*)     dir="UD 报文一来一回 200 次（ibv_ud_pingpong）" ;;
    esac
    case "$g" in
        q4)  echo "$who，4 个 QP 并发，$dir，1 MiB 消息跑 ${DURATION}s；看多 QP 能否打满端口（单 QP 由 roce_perf_test.sh 测）" ;;
        ud)  if [ "$t" = ud_send_bw ]; then echo "$who，$dir，消息为 1 个 MTU，跑 ${DURATION}s；测 UD 吞吐与包率"
             else echo "$who，$dir；测 UD 往返时延"; fi ;;
        gdr) echo "$who，$dir，本机这一侧的数据放在 GPU $CUDA_DEV 显存（dma-buf 注册 MR），1 MiB 跑 ${DURATION}s；验证网卡直接读写显存（GPUDirect RDMA）" ;;
    esac
}

# cm / loop 每一项的说明：cm_desc <项> <场景> <带宽项的消息长度与时长>
cm_desc()
{
    local name=$1 ctx=$2 bw=$3
    case "$name" in
        rping)     echo "$ctx；经 rdma_cm 建 RC 连接，100 轮「SEND 通告缓冲 → 服务端 RDMA READ 取数据 → RDMA WRITE 回写」，客户端逐条打印校验" ;;
        ucmatose)  echo "$ctx；rdma_cm 建 1 条 RC 连接，双方互发 SEND 后断开；验证 CM 建链 / 断链与 SEND 收发" ;;
        ucmatose4) echo "$ctx；同 ucmatose，4 条连接同时建链、收发、断开" ;;
        rdma_cs)   echo "$ctx；librdmacm 的 rdma_server / rdma_client 示例，建链后客户端 SEND 一条、服务端回一条" ;;
        wbw_R)     echo "$ctx；perftest 用 rdma_cm 建链（-R，不走 TCP 交换 QP 信息），RDMA WRITE $bw；验证 CM 建出的 QP 能跑流量" ;;
        sbw_R)     echo "$ctx；perftest 用 rdma_cm 建链（-R，不走 TCP 交换 QP 信息），SEND / RECV $bw；验证 CM 建出的 QP 能跑流量" ;;
        rbw_R)     echo "$ctx；perftest 用 rdma_cm 建链（-R，不走 TCP 交换 QP 信息），RDMA READ $bw；验证 CM 建出的 QP 能跑流量" ;;
        wlat_R)    echo "$ctx；perftest -R 建链，RDMA WRITE 2 字节往返 1000 次，测时延" ;;
        rlat_R)    echo "$ctx；perftest -R 建链，RDMA READ 2 字节往返 1000 次，测时延" ;;
        udaddy)    echo "$ctx；rdma_cm 解析地址并建 UD QP（SIDR 交换 QPN / Q_Key），互发 UD 消息" ;;
    esac
}

# nccl / ncclgdr 每一项的说明：nccl_desc <集合> <0|1：本端 GDR>
nccl_desc()
{
    local op mem
    case "$1" in
        all_reduce)     op="全归约：两卡数据逐元素求和，结果两边都有" ;;
        all_gather)     op="全收集：每卡出一段，拼成完整数据发给所有卡" ;;
        reduce_scatter) op="归约分散：求和后每卡只留其中一段" ;;
        broadcast)      op="广播：rank 0 的数据发给所有卡" ;;
        alltoall)       op="全交换：每卡给每卡各发一段" ;;
        sendrecv)       op="点对点：两卡互相 send / recv" ;;
    esac
    [ "$2" = 1 ] && mem="本端网卡直接读写 GPU 显存（GDRDMA）" || mem="GPU 数据经主机内存中转（GDR 关）"
    echo "NCCL 双机各 1 张 GPU，$op；消息长度逐档（$NCCL_ARGS），nccl-tests 校验每档结果（#wrong）；数据经 yuanrdma0 ↔ $PEER_DEV 走 RDMA，$mem"
}

# 组列表：--only 给了就用它（仍按 ALL_GROUPS 的顺序跑），再去掉 --skip 的
for g in ${ONLY//,/ } ${SKIP//,/ }; do
    case " $ALL_GROUPS " in *" $g "*) ;; *) die "未知的组 $g（可选：$ALL_GROUPS）" ;; esac
done
GROUPS_RUN=""
for g in $ALL_GROUPS; do
    if [ -n "$ONLY" ]; then case " ${ONLY//,/ } " in *" $g "*) ;; *) continue ;; esac; fi
    case " ${SKIP//,/ } " in *" $g "*) continue ;; esac
    GROUPS_RUN="$GROUPS_RUN $g"
done
GROUPS_RUN=${GROUPS_RUN# }
[ -n "$GROUPS_RUN" ] || die "没有要跑的组"
want() { case " $GROUPS_RUN " in *" $1 "*) return 0 ;; esac; return 1; }

# ---------------------------------------------------------------- 本机 GID 索引
# 优先现场探测（GID 会随 IP 增减和驱动重载漂移），探不到再用 flash_and_init.sh 写的缓存，最后才是 3。
# 必须取 RoCE v2 那条：同一个 IP 还有一条 v1，用它建 QP 会在 RTR 阶段失败。
probe_gid()
{
    local hex i g t
    # shellcheck disable=SC2046
    hex=$(printf '%02x%02x:%02x%02x' $(echo "$NIC_IP" | tr '.' ' ') 2>/dev/null) || return 1
    for i in $(seq 0 31); do
        g=$(cat "/sys/class/infiniband/yuanrdma0/ports/1/gids/$i" 2>/dev/null) || break
        case "$g" in *"$hex") ;; *) continue ;; esac
        t=$(cat "/sys/class/infiniband/yuanrdma0/ports/1/gid_attrs/types/$i" 2>/dev/null)
        case "$t" in *v2*) echo "$i"; return 0 ;; esac
    done
    return 1
}
if [ -z "${GID_LOCAL:-}" ]; then
    GID_LOCAL=$(probe_gid) || GID_LOCAL=""
fi
if [ -z "$GID_LOCAL" ]; then
    for c in "$NIC/.gid_local" "${UT:+$UT/.gid_local}" "$HERE/.gid_local"; do
        [ -n "$c" ] && [ -f "$c" ] && { GID_LOCAL=$(cat "$c" 2>/dev/null); break; }
    done
fi
GID_LOCAL=${GID_LOCAL:-3}

# ---------------------------------------------------------------- 对端 ssh
# 免密优先（mpirun 起对端进程也走这条）；不通再用 PEER_PASS + sshpass。显示用的版本把口令换成 ***。
SSH_OPTS="-o StrictHostKeyChecking=no -o ConnectTimeout=8 -o LogLevel=ERROR"
SSH_AGENT=""; SSH_AGENT_SHOW=""; SSH_MODE=""
setup_ssh()
{
    if timeout 20 ssh -o BatchMode=yes $SSH_OPTS "root@$PEER_HOST" true > /dev/null 2>&1; then
        SSH_AGENT="ssh -o BatchMode=yes $SSH_OPTS"; SSH_AGENT_SHOW=$SSH_AGENT; SSH_MODE="免密"
    elif [ -n "$PEER_PASS" ] && command -v sshpass > /dev/null 2>&1 \
         && timeout 20 sshpass -p "$PEER_PASS" ssh $SSH_OPTS "root@$PEER_HOST" true > /dev/null 2>&1; then
        SSH_AGENT="sshpass -p $PEER_PASS ssh $SSH_OPTS"; SSH_AGENT_SHOW="sshpass -p *** ssh $SSH_OPTS"; SSH_MODE="口令"
    else
        return 1
    fi
    SSH="$SSH_AGENT root@$PEER_HOST"
}

# ---------------------------------------------------------------- 测前检查
PF_FAIL=0
pf_ok()   { printf '   \033[32mOK\033[0m    %s\n' "$*"; }
pf_warn() { printf '   \033[33mWARN\033[0m  %s\n' "$*"; }
pf_fail() { printf '   \033[31mFAIL\033[0m  %s\n' "$*"; PF_FAIL=$((PF_FAIL + 1)); }
pf_skip() { printf '   \033[36mSKIP\033[0m  %s\n' "$*"; }
# 各组缺前提时的原因（非空 = 这一组跳过）
declare -A GROUP_SKIP=()

busy_local() { pgrep -af "$BUSY_PAT" 2>/dev/null | grep -v -e pgrep -e roce_func_test -e roce_perf_test | head -3 | cut -c1-100 | tr '\n' ';'; }

# NCCL 与 nccl-tests 的位置（见文件头 NCCL_HOME / NCCL_TESTS）
find_nccl()
{
    local c
    if [ -z "$NCCL_HOME" ]; then
        for c in ${REPO:+"$REPO/code/github/build/nccl/src/build"} /home/roce_build/nccl/build; do
            compgen -G "$c/lib/libnccl.so*" > /dev/null && { NCCL_HOME=$c; break; }
        done
    fi
    if [ -z "$NCCL_TESTS" ]; then
        for c in ${REPO:+"$REPO/code/github/build/nccl-tests/bin"} /home/roce_build/nccl-tests/build; do
            [ -x "$c/all_reduce_perf" ] && { NCCL_TESTS=$c; break; }
        done
    fi
    PEER_NCCL_HOME=${PEER_NCCL_HOME:-$NCCL_HOME}
    PEER_NCCL_TESTS=${PEER_NCCL_TESTS:-$NCCL_TESTS}
}

preflight()
{
    say "== 测前检查（本机 $(hostname) / 对端 $PEER_HOST）=="
    [ "$(id -u)" = 0 ] && pf_ok "root" || pf_fail "需要 root（yuancli 直读 BAR2、perftest 用 /dev/infiniband）"
    if [ -f "$NIC/env.sh" ]; then
        pf_ok "用户态包 $NIC（$(awk -F' *: *' '/^version|^build|^git_head/{printf "%s ", $2}' "$NIC/VERSION" 2>/dev/null)）"
    else
        pf_fail "找不到用户态包 $NIC/env.sh（先 yuannic_user_build.sh）"
    fi
    [ -x "$CLI" ] && pf_ok "yuancli：$CLI" || pf_fail "找不到 $CLI"
    mod_loaded yuanrdma && pf_ok "yuanrdma 驱动已加载" || pf_fail "yuanrdma 未加载（先 flash_and_init.sh）"
    local st; st=$(cat /sys/class/infiniband/yuanrdma0/ports/1/state 2>/dev/null)
    [ "${st%%:*}" = 4 ] && pf_ok "yuanrdma0 端口 ACTIVE，本机 GID $GID_LOCAL" || pf_fail "yuanrdma0 端口状态 ${st:-未知}"
    NIC_IF=$(ip -o -4 addr show 2>/dev/null | awk -v ip="$NIC_IP" '{split($4, a, "/")} a[1] == ip {print $2; exit}')
    [ -n "$NIC_IF" ] && pf_ok "$NIC_IP 在本机网口 $NIC_IF 上" || pf_fail "本机没有 $NIC_IP（配好 yuanrdma 网口的地址再测）"
    local busy; busy=$(busy_local)
    [ -z "$busy" ] && pf_ok "本机没有在用板卡的进程" || pf_fail "本机板卡被占用：$busy"
    if [ "$(pgrep -c -f 'quartus_(syn|fit|sta|asm)')" != 0 ] || [ "$(pgrep -c -x Vtop)" != 0 ]; then
        pf_warn "本机有编译 / 仿真在跑（负载 $(cut -d' ' -f1 /proc/loadavg)）：功能判定不受影响，带宽数字会偏"
    fi
    if want q4 || want ud || want gdr; then
        [ -x "$PERF" ] && pf_ok "roce_perf_test.sh：$PERF" || pf_fail "找不到 $PERF（q4 / ud / gdr 要用）"
    fi

    # 对端
    if ! setup_ssh; then
        pf_fail "ssh root@$PEER_HOST 不通（免密不通，PEER_PASS 也没给或不对；用口令时要装 sshpass）"
        return
    fi
    local p; p=$(timeout 30 $SSH "hostname; cat /sys/class/infiniband/$PEER_DEV/ports/1/state 2>/dev/null; echo; \
        pgrep -af '$BUSY_PAT' | grep -v pgrep | head -3 | cut -c1-80 | tr '\n' ';'; echo" 2>/dev/null)
    local P; mapfile -t P <<< "$p"
    pf_ok "对端 ssh 通（$SSH_MODE，主机名 ${P[0]:-?}）"
    case "${P[1]:-}" in 4:*) pf_ok "对端 $PEER_DEV 端口 ACTIVE" ;; *) pf_fail "对端 $PEER_DEV 端口状态 ${P[1]:-未知}" ;; esac
    [ -z "${P[2]:-}" ] && pf_ok "对端没有在跑的 perftest / rdma_cm / NCCL" || pf_fail "对端被占用：${P[2]}"

    # GPUDirect：本机 GPU、开源内核模块（dma-buf）、包内 perftest 带 CUDA
    if want gdr || want ncclgdr; then
        local why="" lic
        # 先取输出再匹配：pipefail 下 `cmd | grep -q` 会因 cmd 非 0 退出（ib_write_bw --help 返回 1）或 SIGPIPE 误判
        if ! grep -q "^GPU $CUDA_DEV:" <<< "$(nvidia-smi -L 2>/dev/null)"; then
            why="本机没有 GPU $CUDA_DEV（nvidia-smi -L）"
        else
            lic=$(modinfo -F license nvidia 2>/dev/null)
            [ "$lic" = "Dual MIT/GPL" ] || why="NVIDIA 驱动不是开源内核模块（license=${lic:-未知}），没有 dma-buf"
        fi
        if [ -z "$why" ] && ! grep -q use_cuda_dmabuf <<< "$( source "$NIC/env.sh" > /dev/null 2>&1; ib_write_bw --help 2>&1 )"; then
            why="包内 perftest 不支持 --use_cuda_dmabuf（编包时没找到 CUDA）"
        fi
        if [ -n "$why" ]; then
            want gdr && GROUP_SKIP[gdr]=$why
            want ncclgdr && GROUP_SKIP[ncclgdr]=$why
            pf_skip "gdr / ncclgdr：$why"
        else
            pf_ok "GPUDirect：GPU $CUDA_DEV（$(nvidia-smi -L 2>/dev/null | sed -n "s/^GPU $CUDA_DEV: \([^(]*\).*/\1/p" | sed 's/ *$//')），开源内核模块，dma-buf 可用"
        fi
    fi

    # NCCL：两端的 NCCL 库、nccl-tests、OpenMPI、GPU
    if want nccl || want ncclgdr; then
        find_nccl
        local why="" t miss=""
        MPI_ROUTE=$(ip -o route get "$PEER_HOST" 2>/dev/null)
        MGMT_IP=$(echo "$MPI_ROUTE" | sed -n 's/.* src \([0-9.]*\).*/\1/p')
        [ -n "$MPI_IF" ] || MPI_IF=$(echo "$MPI_ROUTE" | sed -n 's/.* dev \([^ ]*\).*/\1/p')
        if ! command -v mpirun > /dev/null 2>&1; then why="本机没有 mpirun（OpenMPI）"
        elif [ -z "$MGMT_IP" ] || [ -z "$MPI_IF" ]; then why="找不到到 $PEER_HOST 的路由（MPI_IF / 管理地址）"
        elif [ -z "$NCCL_HOME" ]; then why="找不到 NCCL 库（设 NCCL_HOME，见 --help）"
        elif ! compgen -G "$NCCL_HOME/lib/libnccl.so*" > /dev/null; then why="本机 $NCCL_HOME/lib 下没有 libnccl.so（NCCL_HOME 不对）"
        elif [ -z "$NCCL_TESTS" ]; then why="找不到 nccl-tests（设 NCCL_TESTS，见 --help）"
        elif ! grep -q '^GPU ' <<< "$(nvidia-smi -L 2>/dev/null)"; then why="本机没有 GPU"
        fi
        if [ -z "$why" ]; then
            for t in $NCCL_COLLS; do [ -x "$NCCL_TESTS/${t}_perf" ] || miss="$miss ${t}_perf"; done
            [ -z "$miss" ] || why="本机 $NCCL_TESTS 缺:$miss"
        fi
        if [ -z "$why" ]; then
            local q
            q=$(timeout 30 $SSH "ls $PEER_NCCL_HOME/lib/libnccl.so* > /dev/null 2>&1 || echo 'NO_NCCL'; \
                for t in $NCCL_COLLS; do [ -x $PEER_NCCL_TESTS/\${t}_perf ] || echo NO_TEST \${t}_perf; done; \
                command -v orted > /dev/null || echo NO_MPI; nvidia-smi -L 2>/dev/null | grep -q '^GPU ' || echo NO_GPU; \
                mpirun --version 2>/dev/null | head -1" 2>/dev/null)
            case "$q" in
                *NO_NCCL*) why="对端没有 $PEER_NCCL_HOME/lib/libnccl.so（设 PEER_NCCL_HOME）" ;;
                *NO_TEST*) why="对端 $PEER_NCCL_TESTS 缺:$(echo "$q" | sed -n 's/^NO_TEST//p' | tr '\n' ' ')（设 PEER_NCCL_TESTS）" ;;
                *NO_MPI*)  why="对端没有 OpenMPI（orted）" ;;
                *NO_GPU*)  why="对端没有 GPU" ;;
            esac
            if [ -z "$why" ]; then
                local lv pv
                lv=$(mpirun --version 2>/dev/null | head -1); pv=$(echo "$q" | tail -1)
                [ "$lv" = "$pv" ] || pf_warn "两端 OpenMPI 版本不同（本机 $lv / 对端 $pv），mpirun 可能起不来"
            fi
        fi
        if [ -n "$why" ]; then
            want nccl && GROUP_SKIP[nccl]=$why
            want ncclgdr && [ -z "${GROUP_SKIP[ncclgdr]:-}" ] && GROUP_SKIP[ncclgdr]=$why
            pf_skip "nccl / ncclgdr：$why"
        else
            pf_ok "NCCL：本机 $NCCL_HOME + $NCCL_TESTS；对端 $PEER_NCCL_HOME + $PEER_NCCL_TESTS；mpirun 走 $MPI_IF（$MGMT_IP）"
        fi
    fi
}

# ---------------------------------------------------------------- 结果记录
R_N=0; N_OK=0; N_WARN=0; N_FAIL=0; N_SKIP=0
declare -a R_LINE=()
# record <组> <项> <方向> <OK|WARN|FAIL|SKIP> <说明>
record()
{
    local g=$1 it=$2 sd=$3 st=$4 info=$5 c
    case "$st" in
        OK)   N_OK=$((N_OK + 1));     c='\033[32m' ;;
        WARN) N_WARN=$((N_WARN + 1)); c='\033[33m' ;;
        FAIL) N_FAIL=$((N_FAIL + 1)); c='\033[31m' ;;
        *)    N_SKIP=$((N_SKIP + 1)); c='\033[36m' ;;
    esac
    R_LINE[R_N]=$(printf '%-8s %-16s %-7s %-5s %s' "$g" "$it" "$sd" "$st" "$info")
    R_N=$((R_N + 1))
    printf "  ${c}%-5s\033[0m %-16s %-7s %s\n" "$st" "$it" "$sd" "$info"
}

# 计数快照与增量：每项前后各读一次 read_counters
snap() { timeout 20 "$CLI" register read_counters -d "$BDF" > "$1" 2>&1; }
# delta <前> <后> [额外只记录的键] → 两行：告警类增量、只记录类增量（形如 "RX_DROP+12 TX_NAK+3"）
delta()
{
    awk -v hard="$ERR_HARD" -v soft="$ERR_SOFT ${3:-}" '
        BEGIN { n = split(hard, h, " "); for (i = 1; i <= n; i++) H[h[i]] = 1
                n = split(soft, s, " "); for (i = 1; i <= n; i++) S[s[i]] = 1 }
        FNR == 1 { f++ }
        /^[A-Z][A-Z0-9_]+ +[0-9]+/ { if (f == 1) b[$1] = $2; else a[$1] = $2 }
        END { for (k in a) { if (!(k in b)) continue; d = a[k] - b[k]; if (d <= 0) continue
                  if (k in S) so = so " " k "+" d; else if (k in H) ha = ha " " k "+" d }
              print substr(ha, 2); print substr(so, 2) }' "$1" "$2"
}
STEP=0; STEP_ID=""; CM_BW_TXT=""
step_begin() { STEP=$((STEP + 1)); STEP_ID=$(printf '%02d_%s' "$STEP" "$1"); snap "$OUT/cnt/$STEP_ID.before"; }
# step_end <组> <项> <方向> <OK|FAIL> <说明> [额外只记录的计数键]
step_end()
{
    local g=$1 it=$2 sd=$3 st=$4 info=$5 extra=${6:-} hard soft
    snap "$OUT/cnt/$STEP_ID.after"
    { read -r hard; read -r soft; } < <(delta "$OUT/cnt/$STEP_ID.before" "$OUT/cnt/$STEP_ID.after" "$extra")
    if [ -n "$hard" ]; then info="$info  [错误计数 $hard]"; [ "$st" = OK ] && st=WARN; fi
    [ -n "$soft" ] && info="$info  [记录 $soft]"
    record "$g" "$it" "$sd" "$st" "$info"
}

# 本机后台进程收尾：最多等 10 秒自己退出，还在就按名字杀掉
reap() # <pid> <进程名>
{
    local i
    for i in $(seq 1 20); do kill -0 "$1" 2>/dev/null || break; sleep 0.5; done
    pkill -x "$2" 2>/dev/null
    wait "$1" 2>/dev/null
}

# ---------------------------------------------------------------- q4 / ud / gdr：调 roce_perf_test.sh
# perf_seg <组> <client|server> <用例> [只记录的计数键] [roce_perf_test.sh 额外参数...]
perf_seg()
{
    local g=$1 side=$2 t=$3 extra=$4; shift 4
    local log="$OUT/perf/$g-$side-$t.log" line st info rc
    step_begin "$g-$side-$t"
    desc "$t" "$(perf_desc "$g" "$t" "$side")"
    show_cmd 本机 "$PERF" --label "${LABEL:-func}" --sides "$side" --only "$t" -D "$DURATION" --keep-going "$@"
    ( export PEER_HOST PEER_IP NIC_IP GID_LOCAL GID_REMOTE BDF
      export PEER_PASS=${PEER_PASS:-unused}      # roce_perf_test.sh 要求非空；免密时 sshpass 的口令用不上
      export DIAG_DIR="$OUT/diag" SRV_LOG_DIR="$OUT/srv" UD_LOG_DIR="$OUT/ud"
      "$PERF" --label "${LABEL:-func}" --sides "$side" --only "$t" -D "$DURATION" --keep-going "$@" ) 2>&1 \
        | sed -u 's/\x1b\[[0-9;]*m//g' | tee "$log" \
        | awk '/^== FPGA 作/ {on = 1; next} on {print "  " $0; fflush()}'
    rc=${PIPESTATUS[0]}
    line=$(grep -E "^  $t " "$log" | tail -1)
    if [ -z "$line" ]; then
        st=FAIL; info="没有结果行（rc=$rc）：$(grep -vE '^\s*$' "$log" | tail -2 | tr '\n' ' ' | cut -c1-120)"
    elif echo "$line" | grep -q FAIL; then
        st=FAIL; info=$(echo "$line" | awk '{$1 = ""; print}' | sed 's/^ *//')
    else
        st=OK; info=$(echo "$line" | awk '{$1 = ""; print}' | sed 's/^ *//')
    fi
    step_end "$g" "$t" "$side" "$st" "$info" "$extra"
}

run_q4()
{
    local side t
    for side in client server; do
        for t in write_bw read_bw; do perf_seg q4 "$side" "$t" "" --qp 4; done
    done
}
run_ud()
{
    local side t
    for side in client server; do
        for t in ud_send_bw ud_pingpong; do perf_seg ud "$side" "$t" ""; done
    done
}
run_gdr()
{
    local side t
    for side in client server; do
        for t in write_bw read_bw send_bw; do perf_seg gdr "$side" "$t" "$GPU_SOFT" --cuda "$CUDA_DEV"; done
    done
}

# ---------------------------------------------------------------- CM 判读
# cm_judge <名字> <本机 rc> <对端或服务端 rc> <日志...> → 设置 CM_ST / CM_INFO
cm_judge()
{
    local name=$1 rc1=$2 rc2=$3; shift 3
    local n last
    CM_ST=OK; CM_INFO="rc=${rc1:-?}/${rc2:-?}"
    [ "${rc1:-x}" = 0 ] && [ "${rc2:-x}" = 0 ] || CM_ST=FAIL
    case "$name" in
        rping)
            n=$(cat "$@" 2>/dev/null | grep -c 'ping data')
            CM_INFO="$CM_INFO  ping data $n 行"
            [ "$n" -ge 100 ] || CM_ST=FAIL ;;
        *bw_R|*lat_R)
            # perftest -R 的结果行：带宽取 BW average（第 4 列，MiB/s），时延取 t_typical（第 5 列）
            last=$(grep -hE '^\s*[0-9]+\s+[0-9]+\s+[0-9.]+\s+[0-9.]+' "$@" 2>/dev/null | tail -1 \
                | awk -v t="${name%_R}" '{
                      if (t ~ /bw$/) printf "%.0f MiB/s", $4; else if (NF >= 5) printf "typical %s us", $5 }')
            if [ -n "$last" ]; then CM_INFO="$CM_INFO  $last"; else CM_INFO="$CM_INFO  没有结果行"; CM_ST=FAIL; fi ;;
    esac
}

# ---------------------------------------------------------------- cm：与对端互通
# cm_one <名字> <client|server> <对端命令> <本机命令> [超时秒]
cm_one()
{
    local name=$1 side=$2 peer=$3 loc=$4 tmo=${5:-40}
    local L="$OUT/cm/$name-$side" ptool=${3%% *} ltool=${4%% *} lrc prc bg
    step_begin "cm-$side-$name"
    if [ "$side" = client ]; then
        desc "$name" "$(cm_desc "$name" "对端 CX7 作服务端、本机作客户端连过去" "$CM_BW_TXT")"
        show_cmd "对端（服务端）" "$peer"
        show_cmd "本机（客户端）" "$loc"
        # 对端服务端：ssh 会话一直挂到服务端退出；setsid 让它不受 ssh 断开影响
        $SSH "pkill -x $ptool; sleep 0.3; setsid nohup timeout $((tmo + 10)) $peer > /tmp/yn_cm_$name.log 2>&1 < /dev/null; \
              echo rc=\$? >> /tmp/yn_cm_$name.log" > /dev/null 2>&1 &
        bg=$!
        sleep 2
        ( source "$NIC/env.sh" > /dev/null 2>&1; timeout "$tmo" $loc ) > "$L.loc" 2>&1; lrc=$?
        sleep 2
        timeout 20 $SSH "sleep 1; cat /tmp/yn_cm_$name.log" > "$L.peer" 2>&1
        prc=$(sed -n 's/^rc=//p' "$L.peer" | tail -1)
        timeout 15 $SSH "pkill -x $ptool" > /dev/null 2>&1
        sleep 0.5; kill "$bg" 2>/dev/null; wait "$bg" 2>/dev/null
    else
        desc "$name" "$(cm_desc "$name" "本机作服务端、对端 CX7 作客户端连过来" "$CM_BW_TXT")"
        show_cmd "本机（服务端）" "$loc"
        show_cmd "对端（客户端）" "$peer"
        pkill -x "$ltool" 2>/dev/null; sleep 0.3
        ( source "$NIC/env.sh" > /dev/null 2>&1; timeout $((tmo + 10)) $loc > "$L.loc" 2>&1; echo "rc=$?" >> "$L.loc" ) &
        bg=$!
        sleep 2
        timeout "$tmo" $SSH "$peer" > "$L.peer" 2>&1; prc=$?
        reap "$bg" "$ltool"
        lrc=$(sed -n 's/^rc=//p' "$L.loc" | tail -1)
        timeout 15 $SSH "pkill -x $ptool" > /dev/null 2>&1
    fi
    cm_judge "$name" "$lrc" "$prc" "$L.loc" "$L.peer"
    step_end cm "$name" "$side" "$CM_ST" "本机/对端 $CM_INFO"
}

run_cm()
{
    local L=$NIC_IP P=$PEER_IP D=$PEER_DEV BW="-s 1048576 -D 10"
    CM_BW_TXT="1 MiB 消息跑 10 s"
    cm_one rping      client "rping -s -a $P -C 100"          "rping -c -a $P -C 100 -v" 60
    cm_one ucmatose   client "ucmatose"                       "ucmatose -s $P"
    cm_one ucmatose4  client "ucmatose -c 4"                  "ucmatose -s $P -c 4"
    cm_one rdma_cs    client "rdma_server"                    "rdma_client -s $P"
    cm_one wbw_R      client "ib_write_bw -d $D -R $BW"       "ib_write_bw -d yuanrdma0 -R $BW $P"
    cm_one sbw_R      client "ib_send_bw -d $D -R $BW"        "ib_send_bw -d yuanrdma0 -R $BW $P"
    cm_one rbw_R      client "ib_read_bw -d $D -R $BW"        "ib_read_bw -d yuanrdma0 -R $BW $P"
    cm_one rlat_R     client "ib_read_lat -d $D -R"           "ib_read_lat -d yuanrdma0 -R $P"
    cm_one udaddy     client "udaddy"                         "udaddy -s $P"
    cm_one rping      server "rping -c -a $L -C 100 -v"       "rping -s -a $L -C 100" 60
    cm_one ucmatose   server "ucmatose -s $L"                 "ucmatose"
    cm_one ucmatose4  server "ucmatose -s $L -c 4"            "ucmatose -c 4"
    cm_one rdma_cs    server "rdma_client -s $L"              "rdma_server"
    cm_one wbw_R      server "ib_write_bw -d $D -R $BW $L"    "ib_write_bw -d yuanrdma0 -R $BW"
    cm_one sbw_R      server "ib_send_bw -d $D -R $BW $L"     "ib_send_bw -d yuanrdma0 -R $BW"
    cm_one rbw_R      server "ib_read_bw -d $D -R $BW $L"     "ib_read_bw -d yuanrdma0 -R $BW"
    cm_one rlat_R     server "ib_read_lat -d $D -R $L"        "ib_read_lat -d yuanrdma0 -R"
    cm_one udaddy     server "udaddy -s $L"                   "udaddy"
}

# ---------------------------------------------------------------- loop：本机环回
# loop_one <名字> <服务端命令> <客户端命令> [超时秒]
loop_one()
{
    local name=$1 srv=$2 cli=$3 tmo=${4:-40}
    local L="$OUT/loop/$name" stool=${2%% *} crc src bg
    step_begin "loop-$name"
    desc "$name" "$(cm_desc "$name" "本机连本机（服务端、客户端都是 yuanrdma0，报文走 RTL 本机环回）" "$CM_BW_TXT")"
    show_cmd "本机（服务端）" "$srv"
    show_cmd "本机（客户端）" "$cli"
    pkill -x "$stool" 2>/dev/null; sleep 0.3
    ( source "$NIC/env.sh" > /dev/null 2>&1; timeout $((tmo + 10)) $srv > "$L.srv" 2>&1; echo "rc=$?" >> "$L.srv" ) &
    bg=$!
    sleep 2
    ( source "$NIC/env.sh" > /dev/null 2>&1; timeout "$tmo" $cli ) > "$L.cli" 2>&1; crc=$?
    reap "$bg" "$stool"
    src=$(sed -n 's/^rc=//p' "$L.srv" | tail -1)
    cm_judge "$name" "$crc" "$src" "$L.cli" "$L.srv"
    step_end loop "$name" local "$CM_ST" "客户端/服务端 $CM_INFO"
}

# 本机 rping 连跑 N 次（每次 -C 10），数失败次数
loop_rping_repeat()
{
    local n=$1 L="$OUT/loop/rping_repeat.log" fail
    step_begin "loop-rping_x$n"
    desc "rping_x$n" "本机 rping 连跑 $n 次，每次「建链 → 10 轮往返 → 断链」；看反复建链 / 断链会不会失败"
    show_cmd "本机（服务端）" "rping -s -a $NIC_IP -C 10        （连跑 $n 次）"
    show_cmd "本机（客户端）" "rping -c -a $NIC_IP -C 10 -v     （连跑 $n 次）"
    ( source "$NIC/env.sh" > /dev/null 2>&1
      f=0
      # 失败那次的两端输出留在 loop/rping_fail_<次>.srv / .cli，成功的不留
      for i in $(seq 1 "$n"); do
          ( timeout 20 rping -s -a "$NIC_IP" -C 10 -v > "$OUT/loop/rping_cur.srv" 2>&1; echo "rc=$?" >> "$OUT/loop/rping_cur.srv" ) &
          sleep 0.3
          if ! timeout 15 rping -c -a "$NIC_IP" -C 10 -v > "$OUT/loop/rping_cur.cli" 2>&1; then
              f=$((f + 1)); echo "第 $i 次失败（输出见 loop/rping_fail_$i.srv / .cli）"
              wait
              mv "$OUT/loop/rping_cur.srv" "$OUT/loop/rping_fail_$i.srv"; mv "$OUT/loop/rping_cur.cli" "$OUT/loop/rping_fail_$i.cli"
          fi
          wait
          [ $((i % 50)) = 0 ] && echo "已跑 $i / $n 次，失败 $f 次"
      done
      rm -f "$OUT/loop/rping_cur.srv" "$OUT/loop/rping_cur.cli"
      echo "fail=$f" ) 2>&1 | tee "$L" | grep -v '^fail=' | sed -u 's/^/    /'
    fail=$(sed -n 's/^fail=//p' "$L" | tail -1)
    if [ "${fail:-x}" = 0 ]; then
        step_end loop "rping_x$n" local OK "失败 0 / $n"
    else
        step_end loop "rping_x$n" local FAIL "失败 ${fail:-?} / $n"
    fi
}

run_loop()
{
    local L=$NIC_IP BW="-s 4096 -D 5"
    CM_BW_TXT="4 KB 消息跑 5 s"
    # 4 KB：判的是环回建链与收发，不是吞吐（单 QP 大消息环回吞吐另有限制）
    loop_one rping     "rping -s -a $L -C 100"              "rping -c -a $L -C 100 -v" 60
    loop_one ucmatose  "ucmatose"                           "ucmatose -s $L"
    loop_one ucmatose4 "ucmatose -c 4"                      "ucmatose -s $L -c 4"
    loop_one rdma_cs   "rdma_server"                        "rdma_client -s $L"
    loop_one wbw_R     "ib_write_bw -d yuanrdma0 -R $BW"    "ib_write_bw -d yuanrdma0 -R $BW $L"
    loop_one sbw_R     "ib_send_bw -d yuanrdma0 -R $BW"     "ib_send_bw -d yuanrdma0 -R $BW $L"
    loop_one rbw_R     "ib_read_bw -d yuanrdma0 -R $BW"     "ib_read_bw -d yuanrdma0 -R $BW $L"
    loop_one wlat_R    "ib_write_lat -d yuanrdma0 -R"       "ib_write_lat -d yuanrdma0 -R $L"
    loop_one rlat_R    "ib_read_lat -d yuanrdma0 -R"        "ib_read_lat -d yuanrdma0 -R $L"
    loop_one udaddy    "udaddy"                             "udaddy -s $L"
    [ "$LOOP_RPING" -gt 0 ] 2>/dev/null && loop_rping_repeat "$LOOP_RPING"
}

# ---------------------------------------------------------------- NCCL
# 两端用同一路径的包装脚本：mpirun 在两端执行同一条命令，包装脚本按「本机有没有 NIC_IP」区分角色，
# 给本端设包内 libibverbs / provider 与 yuanrdma0，给对端设 mlx5 与它自己的 NCCL；YN_GDR=1 时本端开 GPUDirect。
nccl_prepare()
{
    cat > "$OUT/nccl/nccl_wrap.sh" <<EOF
#!/bin/bash
# 由 roce_func_test.sh 生成（$(date '+%F %T')），NCCL 双机测试的进程包装；两端放同一路径。
if hostname -I | tr ' ' '\n' | grep -qx '$NIC_IP'; then
    export LD_LIBRARY_PATH=$NCCL_HOME/lib:$NIC/lib\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}
    export RDMAV_DRIVERS=$NIC/lib/libyuanrdma IBV_CONFIG_DIR=$NIC/etc/libibverbs.d
    export NCCL_IB_HCA=yuanrdma0 NCCL_SOCKET_IFNAME=$NIC_IF NCCL_IB_GID_INDEX=$GID_LOCAL
    if [ "\${YN_GDR:-0}" = 1 ]; then export NCCL_NET_GDR_LEVEL=SYS NCCL_DMABUF_ENABLE=1; else export NCCL_NET_GDR_LEVEL=0; fi
    T=$NCCL_TESTS
else
    export LD_LIBRARY_PATH=$PEER_NCCL_HOME/lib\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}
    export NCCL_IB_HCA=$PEER_DEV NCCL_SOCKET_IFNAME=$PEER_IF NCCL_IB_GID_INDEX=$GID_REMOTE
    if [ "\${YN_GDR:-0}" = 1 ]; then export NCCL_NET_GDR_LEVEL=\${YN_GDR_PEER:-0} NCCL_DMABUF_ENABLE=1; else export NCCL_NET_GDR_LEVEL=0; fi
    T=$PEER_NCCL_TESTS
fi
export NCCL_IB_QPS_PER_CONNECTION=1 NCCL_BUFFSIZE=8388608 NCCL_P2P_DISABLE=1 NCCL_IB_TIMEOUT=22
export NCCL_DEBUG=\${NCCL_DEBUG:-INFO}
prog=\$1; shift
exec "\$T/\$prog" "\$@"
EOF
    chmod +x "$OUT/nccl/nccl_wrap.sh"
    cp "$OUT/nccl/nccl_wrap.sh" "$NCCL_WRAP" || return 1
    timeout 20 $SSH "cat > $NCCL_WRAP && chmod +x $NCCL_WRAP" < "$OUT/nccl/nccl_wrap.sh" || return 1
}

# nccl_one <组> <集合> <0|1：本端 GDR>
nccl_one()
{
    local g=$1 coll=$2 gdr=$3 log="$OUT/nccl/$1-$2.log" rc r st info
    local -a cmd=(mpirun --allow-run-as-root -np 2 -H "$MGMT_IP:1,$PEER_HOST:1"
        --mca btl_tcp_if_include "$MPI_IF" --mca oob_tcp_if_include "$MPI_IF"
        -x NCCL_DEBUG -x YN_GDR -x YN_GDR_PEER "$NCCL_WRAP" "${coll}_perf")
    step_begin "$g-$coll"
    desc "$coll" "$(nccl_desc "$coll" "$gdr")"
    show_cmd 本机 "NCCL_DEBUG=INFO YN_GDR=$gdr YN_GDR_PEER=$GDR_PEER ${cmd[*]:0:4} --mca plm_rsh_agent \"$SSH_AGENT_SHOW\" ${cmd[*]:4} $NCCL_ARGS"
    # shellcheck disable=SC2086
    NCCL_DEBUG=INFO YN_GDR=$gdr YN_GDR_PEER=$GDR_PEER timeout "$NCCL_TMO" \
        "${cmd[@]:0:4}" --mca plm_rsh_agent "$SSH_AGENT" "${cmd[@]:4}" $NCCL_ARGS > "$log" 2>&1
    rc=$?
    # 结果：行数 #wrong NCCL_WARN 128MiB_busbw 平均busbw 本端用了yuanrdma0 用了IB 本端GDRDMA通道数
    r=$(python3 -I - "$log" <<'PYEOF'
import re, sys
L = open(sys.argv[1], errors='ignore').read().splitlines()
rows = [l.split() for l in L if re.match(r'^\s+\d+\s+\d+\s+\w+\s+\w+\s+-?\d+\s', l)]
wrong, bb = 0, '-'
for r in rows:
    wrong += sum(int(x) for x in r[8:9] + r[12:13] if x.isdigit())
    if r[0] == '134217728' and len(r) > 11:
        bb = f'{r[7]}/{r[11]}'
avg = next((l.split(':', 1)[1].strip() for l in L if 'Avg bus bandwidth' in l), '-')
warn = sum('NCCL WARN' in l for l in L)
# 本端进程：打出 "NET/IB : Using [0]yuanrdma0" 的那一行，行首是 "<主机>:<pid>:<tid>"
loc = next((l.split()[0] for l in L if 'NET/IB : Using [0]yuanrdma0' in l), '')
pre = loc.rsplit(':', 1)[0] + ':' if loc.count(':') >= 2 else ''
gdr = sum(1 for l in L if pre and l.startswith(pre) and 'GDRDMA' in l)
ib = any('Using network IB' in l for l in L)
print(len(rows), wrong, warn, bb, avg.replace(' ', ''), int(bool(loc)), int(ib), gdr)
PYEOF
)
    local nrow wrong nwarn bb avg yuan ib ngdr
    read -r nrow wrong nwarn bb avg yuan ib ngdr <<< "$r"
    st=OK; info="rc=$rc  128 MiB busbw ${bb:--} GB/s  平均 ${avg:--}  #wrong=${wrong:-?}"
    [ "$gdr" = 1 ] && info="$info  本端 GDRDMA 通道 ${ngdr:-0}"
    if [ "$rc" != 0 ]; then st=FAIL; [ "$rc" = 124 ] && info="$info  （${NCCL_TMO}s 超时）"; fi
    [ "${nrow:-0}" -gt 0 ] 2>/dev/null || { st=FAIL; info="$info  没有结果行"; }
    [ "${wrong:-1}" = 0 ] || st=FAIL
    [ "${nwarn:-1}" = 0 ] || { st=FAIL; info="$info  NCCL WARN ${nwarn:-?} 条"; }
    { [ "${yuan:-0}" = 1 ] && [ "${ib:-0}" = 1 ]; } || { st=FAIL; info="$info  没走 yuanrdma0 / IB"; }
    [ "$gdr" = 1 ] && [ "${ngdr:-0}" = 0 ] && { st=FAIL; info="$info  本端没用上 GDRDMA"; }
    [ "$st" = FAIL ] && info="$info  （日志 $log）"
    local soft=""; [ "$gdr" = 1 ] && soft=$GPU_SOFT
    step_end "$g" "$coll" "-" "$st" "$info" "$soft"
}

run_nccl_group() # <组> <0|1>
{
    local g=$1 gdr=$2 c
    show_cmd "包装" "$NCCL_WRAP（两端同路径，内容见 $OUT/nccl/nccl_wrap.sh）"
    for c in $NCCL_COLLS; do nccl_one "$g" "$c" "$gdr"; done
}

# ---------------------------------------------------------------- 主流程
# 测前检查的输出先存一份，建好结果目录后并进 run.log（preflight 要在当前 shell 里跑，它设置的变量后面要用）
PF_LOG=$(mktemp)
preflight > >(tee "$PF_LOG")
wait $! 2>/dev/null
if [ "$CHECK_ONLY" = 1 ]; then
    rm -f "$PF_LOG"
    echo
    [ "$PF_FAIL" = 0 ] && say "检查通过" || printf '\033[31m检查未通过：%s 项 FAIL\033[0m\n' "$PF_FAIL"
    exit $([ "$PF_FAIL" = 0 ] && echo 0 || echo 1)
fi
[ "$PF_FAIL" = 0 ] || { rm -f "$PF_LOG"; die "测前检查有 $PF_FAIL 项 FAIL，不跑。"; }

OUT=${OUT:-$WORK_BASE/func/${LABEL:-func}-$(date +%Y%m%d-%H%M%S)}
mkdir -p "$OUT/cnt" "$OUT/perf" "$OUT/cm" "$OUT/loop" "$OUT/nccl" "$OUT/diag" "$OUT/srv" "$OUT/ud" \
    || die "建不了结果目录 $OUT"
# 屏幕输出同时存一份 run.log（开头是测前检查）
cat "$PF_LOG" > "$OUT/run.log"; rm -f "$PF_LOG"
exec > >(tee -a "$OUT/run.log") 2>&1
TEE_PID=$!

echo
say "== 功能测试 ${LABEL:+$LABEL }：$GROUPS_RUN =="
printf '  结果目录 : %s\n' "$OUT"
printf '  本机     : yuanrdma0 %s（%s）GID %s   对端：%s %s GID %s（%s）\n' \
    "$NIC_IP" "${NIC_IF:-?}" "$GID_LOCAL" "$PEER_DEV" "$PEER_IP" "$GID_REMOTE" "$PEER_HOST"
printf '  计数     : 每项前后各读一次 %s register read_counters -d %s，快照在 cnt/\n' "$CLI" "$BDF"
printf '  方向     : client = FPGA 作客户端，server = FPGA 作服务端，local = 本机环回\n'

T0=$(date +%s)
for g in $GROUPS_RUN; do
    echo
    case "$g" in
        q4)      say "== q4：4 QP write_bw / read_bw × 两个方向（每项 ${DURATION}s）==" ;;
        ud)      say "== ud：UD send_bw / pingpong × 两个方向 ==" ;;
        cm)      say "== cm：RDMA CM 互通（本机 yuanrdma0 ↔ 对端 $PEER_DEV），9 项 × 两个方向 ==" ;;
        loop)    say "== loop：本机环回 CM 10 项 + 本机 rping 连跑 $LOOP_RPING 次 ==" ;;
        nccl)    say "== nccl：NCCL 双机六个集合，主机内存 ==" ;;
        gdr)     say "== gdr：本机 perftest 收发 GPU $CUDA_DEV 显存（dma-buf）× 两个方向（每项 ${DURATION}s）==" ;;
        ncclgdr) say "== ncclgdr：NCCL 双机六个集合，本端 GPUDirect（对端 NCCL_NET_GDR_LEVEL=$GDR_PEER）==" ;;
    esac
    if [ -n "${GROUP_SKIP[$g]:-}" ]; then
        record "$g" "-" "-" SKIP "${GROUP_SKIP[$g]}"
        continue
    fi
    case "$g" in
        q4)   run_q4 ;;
        ud)   run_ud ;;
        cm)   run_cm ;;
        loop) run_loop ;;
        gdr)  run_gdr ;;
        nccl|ncclgdr)
            if [ -z "${NCCL_READY:-}" ]; then
                if nccl_prepare; then NCCL_READY=1; else NCCL_READY=0; fi
            fi
            if [ "$NCCL_READY" = 1 ]; then
                run_nccl_group "$g" "$([ "$g" = ncclgdr ] && echo 1 || echo 0)"
            else
                record "$g" "-" "-" FAIL "包装脚本放不到两端的 $NCCL_WRAP"
            fi ;;
    esac
done

# ---------------------------------------------------------------- 汇总
echo
say "== 汇总 ${LABEL:+$LABEL }（用时 $(( ($(date +%s) - T0) / 60 )) 分钟）=="
{
    printf '%s\n' "组       项               方向    结果  说明"
    for ((i = 0; i < R_N; i++)); do printf '%s\n' "${R_LINE[i]}"; done
    printf '\nOK %d   WARN %d   FAIL %d   SKIP %d\n' "$N_OK" "$N_WARN" "$N_FAIL" "$N_SKIP"
} | tee "$OUT/summary.txt" | sed 's/^/  /'
echo
echo "原始日志、计数快照与汇总：$OUT（run.log / summary.txt）"
[ "$N_FAIL" = 0 ] && rc=0 || rc=1
exec 1>&- 2>&-
wait "$TEE_PID" 2>/dev/null
exit $rc
