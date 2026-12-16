# YuanRDMA 安装指南

本文说明如何准备 YuanRDMA 研发与运行所需的软件环境，以及如何从源码编译出可用的固件、驱动和用户态软件包。

面向两类人：

- **开发者**：要改 RTL / 驱动 / provider，需要完整的编译与仿真环境。
- **用户**：只用已经发布好的固件与软件包，只需要驱动加载与测试环境。

一键安装脚本：`deploy/yuanrdma_install.sh`。它按本文第 2~6 节逐项安装，每步打印正在装什么、成功还是失败。先自检：

```bash
./deploy/yuanrdma_install.sh --check       # 只体检，不装任何东西
```

用户包 `YuanNIC_User_Package`（第 8.1 节）里也带了本文（包根目录 `INSTALL.md`）和这个脚本（`tools/yuanrdma_install.sh`），
拿到包后在包目录里体检、安装即可：

```bash
cd YuanNIC_User_Package
./tools/yuanrdma_install.sh --check        # 只体检
sudo ./tools/yuanrdma_install.sh           # 安装缺的系统软件包，并检测 Quartus / CUDA
```

在包内运行时，脚本默认只做第 2 节（系统软件包）、第 5 节（Quartus，用 `tools/flash_and_init.sh --flash` 经 JTAG 烧写时需要）、第 6 节（CUDA）；
第 3、4 节的仿真依赖只在源码仓库里用得上，默认跳过（需要时用 `--only python` / `--only verilator` 指定）。本文其余命令里的 `./deploy/yuanrdma_install.sh` 在包内换成 `./tools/yuanrdma_install.sh`，
`docs/manual/` 下的手册在包内 `doc/` 目录：使用手册 [《YuanNIC-NH400 网卡使用手册》](docs/manual/YuanNIC-NH400网卡使用手册.pdf)，板卡资源和引脚手册 [NH400-A](docs/manual/YuanNIC-400G-A板卡资源和引脚手册.xlsx) / [NH400-C](docs/manual/YuanNIC-400G-C板卡资源和引脚手册.xlsx)。

---

## 1. 环境要求

| 项 | 要求 | 说明 |
|---|---|---|
| 操作系统 | **Ubuntu 22.04 LTS x86_64** | 本项目只在 22.04 上验证过；其它发行版包名不同 |
| 内核 | `5.15.0-203-generic`（上板验证版本） | 驱动模块的 vermagic 必须与 `uname -r` 一致 |
| 架构 | x86_64 | — |
| 磁盘 | ≥ 60 GiB 空闲 | Quartus 编译工作目录约 40 GiB，CUDA 约 6 GiB |
| 权限 | root 或 sudo | 安装软件包、加载内核模块、烧写固件都需要 |

检查当前环境：

```bash
lsb_release -d && uname -r && uname -m && df -h /
```

---

## 2. 系统软件包

编译链、Python、RDMA、DPDK、内核头文件、调试工具，共 44 个包。脚本只装缺的：

```bash
sudo ./deploy/yuanrdma_install.sh --only apt
```

分组与用途：

| 组 | 包 | 用途 |
|---|---|---|
| 编译链 | `build-essential` `gcc-12` `g++-12` `make` `pkg-config` `git` `rsync` `bc` `unzip` `ccache` | provider / perftest / 内核模块 |
| Python | `python3` `python3-pip` `python3-dev` `python3-venv` `python3-lxml` `python3-pyelftools` | 仿真台子、`yuancli`、DPDK 构建（`pyelftools`） |
| RDMA | `libibverbs-dev` `librdmacm-dev` `libnl-3-dev` `libnl-route-3-dev` `cmake` | rdma-core v66 编译 |
| DPDK | `meson` `ninja-build` `libnuma-dev` `libelf-dev` | `code/dpdk` 的 `net_mcdma` PMD |
| 内核 | `linux-headers-generic` + `linux-headers-$(uname -r)` | `code/kernel` 外部模块编译 |
| 调试 | `ethtool` `pciutils` `ipmitool` `tcpdump` `strace` `lsof` `psmisc` `procps` `xxd` `jq` | 上板排障、PFC/DCQCN 验证；`procps`（pgrep/pkill）与 `xxd` 供门禁与报文脚本使用 |

> **gcc-12 为什么必须装**：`code/kernel` 的外部模块编译会沿用内核的编译器。只装默认的 gcc-11，在部分内核配置下会失败。装完后编译内核模块可显式 `make CC=gcc-12`。

**内核头文件必须与运行内核同版本**，否则 `code/kernel` 编不过：

```bash
ls /usr/src/linux-headers-$(uname -r)     # 必须存在
```

---

## 3. Python 依赖（仿真必需）

cocotb 台子按 **cocotb 1.9 API** 编写，**不要升到 2.x**（2.x 移除了 `cocotb.result` 等模块，台子会直接导入失败）。

```bash
sudo pip3 install "cocotb==1.9.2" "cocotb-bus==0.3.0" "cocotbext-axi==0.1.28" scapy
```

| 包 | 版本 | 用途 |
|---|---|---|
| `cocotb` | 1.9.2 | 仿真框架 |
| `cocotb-bus` | 0.3.0 | 总线模型 |
| `cocotbext-axi` | 0.1.28 | roce_* 台子的 AXI 从机模型 |
| `scapy` | ≥2.4,<3 | 仿真台子用它交叉验证 RoCEv2 报文的 ICRC |

验证：

```bash
python3 -c "import cocotb, cocotb_bus, cocotbext.axi; import importlib.metadata as m; print(m.version('cocotb'), m.version('cocotbext-axi'))"
```

> 注意导入名与包名不同：`cocotb-bus` → `cocotb_bus`，`cocotbext-axi` → `cocotbext.axi`（子模块）。

---

## 4. Verilator（仿真必需，需 ≥ 5.0）

**apt 的 Verilator 4.038 不能用**——本仓库全部 cocotb 台子都开了 `--timing`，4.x 不支持这个开关。必须源码编译 5.032。

```bash
sudo ./deploy/yuanrdma_install.sh --only verilator
```

手工等价命令：

```bash
git clone --depth 1 -b v5.032 https://github.com/verilator/verilator
cd verilator
autoconf && ./configure --prefix=/opt/verilator
make -j"$(nproc)" && sudo make install
```

装到 `/opt/verilator` 不会自动进 `PATH`，需要：

```bash
echo 'export PATH=/opt/verilator/bin:$PATH' | sudo tee /etc/profile.d/verilator.sh
source /etc/profile.d/verilator.sh
```

验证：

```bash
verilator --version        # 应输出 Verilator 5.032
```

---

## 5. Quartus Prime Pro（仅编译固件需要）

**只做驱动 / 仿真 / 测试的话，这一节可以跳过。**

| 项 | 值 |
|---|---|
| 版本 | **Quartus Prime Pro 26.1.1** |
| 安装位置 | 自选（例如 `/opt/altera_pro/26.1`），下文用 `$QUARTUS_ROOT` 代指，其下是 `quartus/bin` |
| license | 自备，用 `LM_LICENSE_FILE` 指定，没有默认位置 |

Quartus 体积大且需要 license，**安装脚本不代为下载**。安装完成后设置环境变量（路径换成实际位置）：

```bash
export QUARTUS_ROOT=/opt/altera_pro/26.1                  # 安装根目录
export LM_LICENSE_FILE=/path/to/license_26.1.dat          # license 文件
```

`flash_and_init.sh` 烧写时找 `quartus_pgm` 的顺序：`QUARTUS_BIN` → `PATH` → `$QUARTUS_ROOTDIR/bin` → `/opt/{altera_pro,intelFPGA_pro}/<版本>/quartus/bin` → `$HOME/{altera_pro,intelFPGA_pro}/<版本>/quartus/bin`；装在别处时设 `QUARTUS_BIN=$QUARTUS_ROOT/quartus/bin`。

验证：

```bash
$QUARTUS_ROOT/quartus/bin/quartus_sh --version
```

> **遇到 `Unknown device part AGIB...` 先查 license**，不是器件型号写错。

---

## 6. CUDA 12.4（仅 NCCL / GPUDirect 需要）

只做 RDMA 功能验证可以跳过。要做 NCCL 多卡通信或 GPUDirect RDMA 才需要。

| 项 | 值 |
|---|---|
| 版本 | **CUDA 12.4** |
| GPU 对应 | Tesla T4 = compute capability **7.5**，编译用 `NVCC_GENCODE=compute_75,sm_75` |
| 驱动要求 | ≥ 550.54.14（本机 580.178.04 满足）；**GPUDirect RDMA 必须用 NVIDIA 开源内核模块**（见下文） |

### 安装步骤

```bash
wget https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2204/x86_64/cuda-keyring_1.1-1_all.deb
sudo dpkg -i cuda-keyring_1.1-1_all.deb
sudo apt-get update
sudo apt-get install -y cuda-toolkit-12-4
```

> ⚠️ **必须装 `cuda-toolkit-12-4`，不要装 `cuda` 或 `cuda-12-4`。**
> 后两者依赖 `cuda-drivers` 元包，会替换或升级现有显卡驱动，可能影响正在进行的编译与上板环境。

### 环境变量

```bash
sudo tee /etc/profile.d/cuda.sh >/dev/null <<'EOF'
export CUDA_HOME=/usr/local/cuda-12.4
export PATH=$CUDA_HOME/bin:$PATH
export LD_LIBRARY_PATH=$CUDA_HOME/lib64:$LD_LIBRARY_PATH
EOF
source /etc/profile.d/cuda.sh
```

### 验证

```bash
nvcc --version                              # release 12.4
nvidia-smi                                  # 驱动版本未被改动
```

实际编译一次确认可用：

```bash
cd /tmp && cat > t.cu <<'EOF'
#include <cstdio>
int main(){int n=0;cudaGetDeviceCount(&n);cudaDeviceProp p;cudaGetDeviceProperties(&p,0);
printf("devices=%d name=%s cc=%d.%d\n",n,p.name,p.major,p.minor);return 0;}
EOF
nvcc -arch=sm_75 -o t t.cu && ./t
```

期望输出包含 `cc=7.5`。

### GPUDirect RDMA：换用 NVIDIA 开源内核模块

本卡的 GPUDirect 走上游的 **dma-buf** 路径（`ibv_reg_dmabuf_mr`，NCCL / perftest `--use_cuda_dmabuf` 都用它），
要求 GPU 驱动能把显存导出成 dma-buf。**NVIDIA 专有内核模块不支持**（`CU_DEVICE_ATTRIBUTE_DMA_BUF_SUPPORTED = 0`），
必须换成同版本的开源内核模块（Turing 及以后的 GPU 支持，T4 可用）。用户态库不变，只换内核模块包：

```bash
# 1. 看当前是哪种模块：Dual MIT/GPL = 开源模块；NVIDIA = 专有模块
modinfo -F license nvidia

# 2. 换成同版本的 -open 包（apt 会自动卸掉专有的 nvidia-dkms-580-server 等 3 个包）
sudo apt-get install --no-install-recommends nvidia-driver-580-server-open

# 3. 重新加载模块（或直接重启）。有桌面的机器先停显示管理器
sudo systemctl stop gdm nvidia-persistenced
sudo rmmod nvidia_drm nvidia_modeset nvidia_uvm nvidia
sudo modprobe nvidia && sudo modprobe nvidia_uvm && sudo modprobe nvidia_drm
sudo systemctl start nvidia-persistenced gdm
```

验证：

```bash
modinfo -F license nvidia                     # Dual MIT/GPL
head -1 /proc/driver/nvidia/version           # NVIDIA UNIX Open Kernel Module ...
```

再用 CUDA 确认能导出 dma-buf（期望 `DMA_BUF_SUPPORTED=1 export_rc=0`）：

```bash
cat > /tmp/dmabuf_q.c <<'SRC'
#include <cuda.h>
#include <stdio.h>
int main(void){CUdevice d;CUcontext c;CUdeviceptr p;int v=-1,fd=-1;cuInit(0);cuDeviceGet(&d,0);
cuDeviceGetAttribute(&v,CU_DEVICE_ATTRIBUTE_DMA_BUF_SUPPORTED,d);cuCtxCreate(&c,0,d);cuMemAlloc(&p,2<<20);
CUresult r=cuMemGetHandleForAddressRange(&fd,p,2<<20,CU_MEM_RANGE_HANDLE_TYPE_DMA_BUF_FD,0);
printf("DMA_BUF_SUPPORTED=%d export_rc=%d\n",v,(int)r);return 0;}
SRC
gcc -I/usr/local/cuda/include /tmp/dmabuf_q.c -o /tmp/dmabuf_q -L/usr/local/cuda/lib64/stubs -lcuda && /tmp/dmabuf_q
```

内核侧不需要额外模块：`yuanrdma.ko` 在 5.12 及以上内核直接支持 dma-buf MR（不依赖 `nvidia_peermem`）。
板上验证：`ib_write_bw -d yuanrdma0 -x 3 --use_cuda=0 --use_cuda_dmabuf <对端IP>`。
GPU 与网卡之间的 P2P 带宽取决于主板拓扑（经 CPU 根复合体时明显低于主机内存），部分桌面平台不支持 P2P。

---

## 7. NCCL 与 nccl-tests（可选）

仅做多卡集合通信验证时需要。依赖第 6 节的 CUDA。

```bash
# NCCL 2.22.3
git clone -b v2.22.3 https://github.com/NVIDIA/nccl.git
cd nccl
make -j src.build CUDA_HOME=/usr/local/cuda-12.4 \
     NVCC_GENCODE="-gencode=arch=compute_75,code=sm_75"

# nccl-tests v2.21.1
git clone -b v2.21.1 https://github.com/NVIDIA/nccl-tests.git
cd nccl-tests
make -j MPI=0 CUDA_HOME=/usr/local/cuda-12.4 \
     NCCL_HOME=$HOME/nccl/build \
     NVCC_GENCODE="-gencode=arch=compute_75,code=sm_75"
```

运行前需要的环境变量（本卡实测值）：

```bash
export NCCL_IB_HCA=yuanrdma0
export NCCL_IB_GID_INDEX=2        # 本卡实测值（不同平台的默认 index 不一样，必须显式指定）
export NCCL_SOCKET_IFNAME=eth0
export NCCL_NET_GDR_LEVEL=0       # 走 host 内存；要 GPUDirect 改成 SYS（需第 6 节的开源内核模块）
export NCCL_P2P_DISABLE=1         # 单卡无 NVLink
export NCCL_IB_TIMEOUT=22
```

> **GPUDirect RDMA**：按第 6 节换用 NVIDIA 开源内核模块后，设 `NCCL_NET_GDR_LEVEL=SYS`、`NCCL_DMABUF_ENABLE=1`，
> NCCL 日志里出现 `via NET/IB/0/GDRDMA` 即生效。**目前还要加 `NCCL_GDR_FLUSH_DISABLE=1`**：NCCL 的 GDR flush
> 用一条连回自己的 QP 发 1 字节 RDMA READ，本卡尚不支持本机环回，这个 READ 会超时、QP 进错误态。

---

## 8. 编译本项目

环境就绪后，按依赖顺序编译。

### 8.1 用户态软件包（rdma-core + provider + perftest + 内核模块）

```bash
cd deploy
./yuannic_user_build.sh              # 全量：rdma-core v66 + provider + perftest + ko + 工具
./yuannic_user_build.sh --no-ko      # 只编用户态，不编内核模块
./yuannic_user_build.sh --clean      # 清理后重编
```

产物在 `deploy/YuanNIC_User_Package/`（打好的 `.tgz` 也在 `deploy/`），**不向系统路径安装任何文件**，与系统 DOCA 栈完全隔离：

```
YuanNIC_User_Package/
├── bin/        perftest + ibv_* + yuancli + ynictrl
├── lib/        libibverbs / librdmacm / libyuanrdma-rdmav65.so
├── include/    头文件
├── ko/         yuanrdma.ko / yuanmcdma.ko / yuannic.ko
├── env.sh      运行前 source，切换库与程序路径
├── INSTALL.md  本文（环境安装指南）
├── tools/      flash_and_init.sh / roce_perf_test.sh / yuanrdma_install.sh（环境体检与安装）
└── firmware/   最新一版固件：.jic（整片 flash）/ .rpd（在线升级）/ .sof（JTAG 临时加载）+ SHA256SUMS
```

`firmware/` 取自仓库根 `firmware/`（可用 `YUANNIC_FW_DIR` 指定），按「日期，再按 Build 号」选最新一版。
包内 `tools/flash_and_init.sh --flash <镜像名>` 直接在包内 `firmware/` 里找镜像；配置 flash 器件 NH400-A 为 MT25QU02G、NH400-C 为 MX66U2G。

每次使用前：

```bash
source deploy/YuanNIC_User_Package/env.sh
```

### 8.2 FPGA 固件

**需要第 5 节的 Quartus。** 用 Quartus Prime Pro 26.1.1 的图形界面编译。两张卡各有一套工程，下文 `<板卡>` 按实际板卡取 `YuanNIC-NH400-A`（YN400GA7B027A）或 `YuanNIC-NH400-C`（YN400GA7B041C）：

1. **File → Open Project**，打开 `code/quartus/<板卡>/active/project/YuanRDMA.qpf`。
2. **Processing → Start Compilation**。全量编译需要数小时。
3. 产物是 `code/quartus/<板卡>/active/output/YuanRDMA.sof`。
4. boot（Factory 镜像）工程同理：`code/quartus/<板卡>/boot/project/YuanRDMA.qpf`，产物在 `boot/output/YuanRDMA.sof`。

编译完先看时序：**Compilation Report → Timing Analyzer**，Setup / Hold / Recovery / Removal 四类的最差余量都应 ≥ 0。

编译开始前，工程会把编译时间写进 `rtl_src/sys_cfg/compile_time.v`（固件里可读回的编译日期就来自这里），所以编译后 `git status` 里会看到这个文件被修改，属正常现象；
`output/` 等编译输出目录已在 `.gitignore` 里。

整片烧写用的 `.jic` 由 boot 与 active 两个 `.sof` 合成，配置文件是 `code/quartus/<板卡>/jic_cfg/fpga_gen_jic.pfg`，
在 Quartus 的 Programming File Generator 中的操作步骤见 [《YuanNIC-NH400 网卡使用手册》](docs/manual/YuanNIC-NH400网卡使用手册.pdf)附录二。

---

## 9. 上板

> ⚠️ 烧写会覆盖板上镜像，且可能让卡掉出 PCIe 总线需要冷断电。脚本要求**显式加开关**才烧写。

```bash
cd deploy

# 不烧写，只重新拉起驱动与网络（日常最常用）
./flash_and_init.sh

# 烧 flash（.jic，掉电保持）
./flash_and_init.sh --flash B6456

# 烧 SRAM（.sof，掉电回退到 flash 里那版，调试用）
./flash_and_init.sh --sram B6456
```

烧写前的只读检查（root 下执行，都不写 flash；`yuancli` / `ynictrl` 在 `env.sh` 加进的 PATH 里，`ynictrl` 需要 yuannic.ko 已加载）：

```bash
lspci -s 6f:00.0 -vv | grep -E 'LnkSta:|Region 2:'   # 链路 x16，BAR2 已分配 64M 窗口（BDF 按实际改）
yuancli register read_address 0x01700000             # RoCE 引擎 ID，应读到 0x524f4345（"ROCE"）
ynictrl -a 0 -q                                      # 只读查询 TYPE（YN400GA7B027A / YN400GA7B041C）/ VERSION / SN
```

### 验证链路

```bash
ibv_devinfo -d yuanrdma0          # 应看到 PORT_ACTIVE，rate 400 Gb/sec
ip link show eth0                 # 应 UP
ping -c 3 <对端 IP>
```

### 跑性能测试

```bash
cd deploy
PEER_PASS=<对端密码> ./roce_perf_test.sh --label B6457
```

必须显式给出 `PEER_PASS`（无内置默认值）。测试结果按 Gbps 记录。

---

## 10. 一键安装与自检

```bash
sudo ./deploy/yuanrdma_install.sh                 # 装全部
sudo ./deploy/yuanrdma_install.sh --only apt      # 只装系统包
sudo ./deploy/yuanrdma_install.sh --skip-cuda     # 不做 NCCL 的机器
./deploy/yuanrdma_install.sh --check              # 只体检
./deploy/yuanrdma_install.sh --dry-run            # 只打印计划
./deploy/yuanrdma_install.sh -h                   # 完整用法

# 在用户包目录（YuanNIC_User_Package/）里
./tools/yuanrdma_install.sh --check               # 体检系统软件包 / Quartus / CUDA
sudo ./tools/yuanrdma_install.sh --only apt       # 只装系统包
```

脚本行为：

- **两个运行位置**：在源码仓库 `deploy/` 下不给 `--only` 时跑全部组；在用户包 `tools/` 下（上一级目录有 `env.sh` 和 `bin/`）只跑 apt / quartus / cuda 三组，其他组用 `--only` 指定。
- **幂等**：已装的跳过并标注「已存在」，可重复执行。
- **只装缺的**：先 `dpkg -s` 求差集，不重复下载。
- **缺什么直接 apt 装**，不手工下载第三方包。
- **失败不吞**：每步记录状态，末尾汇总；有失败退出码 1。
- **不烧写、不动 BMC、不改厂商固件。**

退出码：`0` 全部成功 / `1` 有步骤失败 / `2` 用法或环境错误。

---

## 11. 常见问题

| 现象 | 原因 | 处理 |
|---|---|---|
| `make` 编 `code/kernel` 报编译器错误 | 缺 gcc-12 或内核头不匹配 | 装 `gcc-12`，确认 `/usr/src/linux-headers-$(uname -r)` 存在 |
| `Unknown device part AGIB...` | 缺 license 或版本不符 | 检查 `LM_LICENSE_FILE`，确认 Quartus 是 26.1.1 |
| `ibv_devinfo` 看不到设备 | 驱动未加载 / 固件不匹配 | `./flash_and_init.sh`，再查 `dmesg \| grep yuanrdma` |
| 装了 CUDA 后 `nvidia-smi` 异常 | 误装了 `cuda` 元包改动了驱动 | 重装 `nvidia-driver-580-server`，以后只装 `cuda-toolkit-12-4` |
| `nvcc: command not found` | 环境变量未持久化 | 按第 6 节写 `/etc/profile.d/cuda.sh` 并重新登录 |
| `--use_cuda_dmabuf` / NCCL GDR 注册显存失败，`DMA_BUF_SUPPORTED=0` 或 CUDA 返回 801 | 加载的是 NVIDIA 专有内核模块 | 按第 6 节换 `nvidia-driver-580-server-open` |
| NCCL 开 GDR 后报 `status=12 ... (Flush)` | GDR flush 需要本机环回，本卡尚不支持 | 加 `NCCL_GDR_FLUSH_DISABLE=1` |

---

## 12. 相关文档

| 文档 | 内容 |
|---|---|
| [README.md](README.md) | 项目总览、特性、架构 |
| [deploy/yuanrdma_install.sh](deploy/yuanrdma_install.sh) | 一键安装脚本（第 10 节） |
