// roce_pkg.sv
// RoCEv2 引擎公共参数。寄存器和表项格式的权威定义在 code/rdmasw/include/yuanrdma_hw.h，
// 这里的常量必须与之一致。
`timescale 1ns/1ps
package roce_pkg;

    // 资源规格
    // QP_NUM 从 16 扩到 128，QPN 128..255 映到 index 0..127。
    // roce_rx_parse 改成 qp_index = dest_qpn − QPN_BASE（减法映射），QPN_BASE 不再要求是 QP_NUM 的整数倍，
    // 扩到 8192 及以上时基址仍是 128，老内核（QPN = 128 + idx）配新镜像照常可用。剩下的前提只有一条：
    // QPN_BASE 是 lane 数的整数倍（roce_rx_demux 在 mac_clk 上直接拿 QPN 低位分 lane，见 qpn_base_ok()）。
    // 当前镜像取 128（QP_W=7、LANE_QPS=32）。256 拟合实测 98%（ALM）、LAB 需要 91,480 > 91,280，
    // 放不下；128 拟合实测 70%，留出余量给时序与打包。LANE_QPS=32 仍是 2 的幂，one-hot 位图不留空洞。
    localparam int QP_NUM      = 128;
    // QP 索引位宽（参数化，QP_NUM=16 时 QP_W=4，与原来逐位相同）。扩 QP 时只改 QP_NUM。
    localparam int QP_W        = (QP_NUM > 1) ? $clog2(QP_NUM) : 1;
    // 引擎 lane 数 = 2^PKG_LANE_W（roce_top 的 LANES=4）。
    // **不能叫 LANE_W**：roce_top / roce_engine / roce_rx_demux / roce_rx_qpn_split / roce_pcie_hub 都
    // `import roce_pkg::*` 且各自声明 localparam LANE_W；只要模块在本地声明之前（例如端口表里）用到过
    // LANE_W，就等于先引用了包里的同名常量，Quartus 报 Error (13396) "already declared"（Verilator 不报）。
    localparam int PKG_LANE_W = 2;
    // 每 lane 只存 1/4 的 QP 项。lane 交错持有（qp_index[LANE_BITS-1:0] == lane），
    // 所以「qp 的 lane 局部索引」= qp 去掉低 LANE_BITS 位。凡按 lane 缩容的阵列/RAM 一律用
    // QP_LW 位局部索引；**QPC 读口的 rd_addr/rd_addr_q 例外，必须保持全局 QP_W 位**（消费方
    // 比的是全局 qp_index，改成局部索引会静默读到别的 QP 的 QPC）。
    localparam int LANE_BITS   = PKG_LANE_W;
    localparam int QP_LW       = (QP_W > LANE_BITS) ? QP_W - LANE_BITS : 1;
    localparam int LANE_QPS    = QP_NUM >> LANE_BITS;
    // ------------------------------------------------------------ 活跃 QP 契约
    // QP_NUM 是「可创建」数，**活跃数**才是数据面的资源依据：同时活跃 128（每 lane 32），
    // 最差 4 个 QP 满速、单 QP 能满速。凡是「每活跃 QP 一项」的存储（就绪队列、停放队、
    // 以后的池化槽位）一律按 ACTIVE_QPS_LANE 定深，**不要再用 LANE_QPS** —— 那个数随 QP_NUM
    // 线性涨：QP_NUM=8192 时每 lane 2048 项，就绪队列会变成 2048 深 × 13 位的 MLAB 加 13 位指针。
    // 每 QP 上下文（QPC / PSN / WQE 游标）仍按 QP_NUM 全量常驻 M20K，那是另一条账（每 QP 几十
    // bit 的 block RAM，与活跃数无关），不是这里说的资源。
    // 代价（写清楚，别当等价）：活跃数超过 ACTIVE_QPS_LANE 时按活跃数定深的队列会背压
    // （入队推迟一拍，三个入队来源都是电平式的，不丢项），不是功能错。
    localparam int ACTIVE_QPS      = 128;
    localparam int ACTIVE_QPS_LANE = ACTIVE_QPS >> LANE_BITS;   // 32
    // 就绪队 / 停放队每 lane 的深度 = 2 × 活跃数（32 → 64）。满判据 (wp - rp) == RQ_DEPTH-1
    // 靠指针模 2^RQ_PTR_W 回绕才唯一，所以深度必须正好是 2 的幂（rq_depth_ok() 兜底）。
    // 当前 128 QP（LANE_QPS=32）：每半区 64 项，是每 lane 活跃数 32 的 2 倍余量（改前是每半区 32 项）。
    localparam int RQ_DEPTH        = 2 * ACTIVE_QPS_LANE;
    localparam int RQ_PTR_W        = (RQ_DEPTH > 1) ? $clog2(RQ_DEPTH) : 1;
    // 由 roce_req 的仿真断言调用（package 里不能写 initial）：深度是 2 的幂，且装得下
    // 一个活跃集（满判据吃掉一项，所以要多留 1）。
    function automatic bit rq_depth_ok();
        return ((1 << RQ_PTR_W) == RQ_DEPTH) && (RQ_DEPTH >= ACTIVE_QPS_LANE + 1);
    endfunction
    // QP 按 lane 分配：qp_index[PKG_LANE_W-1:0] == lane 编号。roce_tbl 的 QPC/SQ/RQ 状态只由
    // 属主 lane 持有，非属主 lane 的这些项恒为 0，扫描/取指天然看不到它们。
    function automatic logic qp_owned(input logic [QP_W-1:0] qp, input logic [PKG_LANE_W-1:0] lane_id);
        qp_owned = (qp[PKG_LANE_W-1:0] == lane_id);
    endfunction
    // lane 局部索引：qp 去掉低 LANE_BITS 位。
    function automatic logic [QP_LW-1:0] qp_local(input logic [QP_W-1:0] qp);
        qp_local = qp[QP_W-1:LANE_BITS];
    endfunction
    // ------------------------------------------------------------ 活跃槽（roce_slot_alloc）
    // 每个 lane 一个槽分配器：NSLOT 个槽装「本 lane 当前活跃的 QP」，QPN → 槽是全相联 CAM。
    // NSLOT 取每 lane 的 QP 数（LANE_QPS，现为 32）：同一 lane 的活跃 QP 数不会超过它，所以槽满
    // 只会背压、不会丢；lane 间不均（一个 lane 挤多个 QP）同样只背压。槽索引位宽与 QP_LW 相同，
    // 消费方按本地索引查 32 项表；CAM 键仍是全局 QPN，避免在请求路径上多做一次截位。
    // 槽外状态按 QPN 存冷副本，写回 / 填充走 SLOT_BANKS 份表，换入时先写回、后填充。
    localparam int NSLOT            = LANE_QPS;   // 32：每 lane 活跃槽数
    localparam int SLOT_W           = (NSLOT > 1) ? $clog2(NSLOT) : 1;   // 5，与 QP_LW 相同
    localparam int SLOT_QPN_W       = QP_W;       // CAM 键是全局 QPN（7）
    localparam int SLOT_AGE_W       = 5;          // 近似 LRU 年龄宽度
    localparam int SLOT_AGE_TICK_LG = 8;          // 每 2^8 拍年龄 +1
    localparam int SLOT_ACK_HOLD    = 7;          // ensure 完成后的保护窗口（拍）
    localparam int SLOT_BANKS       = 3;          // req / resp / dcqcn 三份冷副本
    // ---- 数据面环池（每 lane 一份）
    // WQE 缓存（兼作 go-back-N 重发存储）与 meta 不再按 QP 固定 32 槽，而是 WQE_RINGS 个 32 槽的环：
    // QP 要取 WQE 时绑一个空环，环里的 WQE 全部退休、且没有取指在途后由扫描器收回。环里的槽位
    // 仍按 SQ 序号低 5 位定址，所以发包 / 重发 / 退休读写的形状与固定槽相同，只是行号换成环号。
    // 环不够时只背压取指（不丢）；有 QP 在等环时，已连续取满 WQE_LEASE 个 WQE 的 QP 停止取新 WQE，
    // 排空后交出环，保证等待者不会饿死。
    // RQ 预取同样按环分配（PF_RINGS 个 16 槽环）；预取环用完只是不预取，退回直取 RQ 的慢路径。
    // 环数取 min(LANE_QPS, *_RINGS_MAX)：QP 数不超过上限时每个 QP 总能拿到环（与固定槽行为相同），
    // 超过上限后存储深度不再随 QP 数增长。
`ifdef ROCE_SIM_WQE_RINGS
    localparam int WQE_RINGS_MAX    = `ROCE_SIM_WQE_RINGS;     // 仿真用：压小环池做耗尽压力
`else
    localparam int WQE_RINGS_MAX    = 64;
`endif
    localparam int WQE_RINGS        = (LANE_QPS < WQE_RINGS_MAX) ? LANE_QPS : WQE_RINGS_MAX;
    localparam int WQE_RING_W       = (WQE_RINGS > 1) ? $clog2(WQE_RINGS) : 1;
    localparam int WQE_LEASE_LG     = 5;          // 等环时持环 QP 的租期：绑定后再取 32 个 WQE
    localparam bit WQE_POOLED       = (WQE_RINGS < LANE_QPS);   // 池小于 QP 数时才启用租期公平
`ifdef ROCE_SIM_PF_RINGS
    localparam int PF_RINGS_MAX     = `ROCE_SIM_PF_RINGS;
`else
    localparam int PF_RINGS_MAX     = 64;
`endif
    localparam int PF_RINGS         = (LANE_QPS < PF_RINGS_MAX) ? LANE_QPS : PF_RINGS_MAX;
    localparam int PF_RING_W        = (PF_RINGS > 1) ? $clog2(PF_RINGS) : 1;
    localparam bit PF_POOLED        = (PF_RINGS < LANE_QPS);    // 池小于 QP 数时才启用收回/驱逐
    // CQ 16 → 64。CQ_W 随 CQ_NUM 走（16 时 4、64 时 6）。**不要在任何地方再写死 4**：
    // CQ 编号 N 与 N&15 撞号是最可能的事故模式（与 QP 扩到 128 时 QP68/QP4 撞号同型：高位静默截断，
    // 编译与仿真都不报错，只是 CQE 写进了别的 CQ 的环）。定向台子 test/sim/roce_cq64 钉住这一点。
    // 由 1024 退回 64：CQ 1024 在 A 卡占约 45K ALM，
    // 与 QP 一起回退给打包和时序留余量。QPC dw0 的 scq/rcq 位段仍固定 10 bit，ABI 不变。
    localparam int CQ_NUM      = 64;
    localparam int CQ_W        = (CQ_NUM > 1) ? $clog2(CQ_NUM) : 1;
    // QPC dw0 里 scq/rcq 各占 10 bit（见下方 qpc_scq/qpc_rcq，CQ 扩到 1024 时由 6 bit 加宽）。
    // CQ_NUM 再往前扩（> CQ_FIELD_W 位能表示的 1024）必须先改位段与 yuanrdma_hw.h 的
    // struct ynrdma_qpc，否则高位被静默截断。cq_field_fits() 在 roce_tbl 的 initial 里兜住这条。
    // package 里不能写 initial，所以做成函数，由 roce_tbl 在其 initial 里调用。
    localparam int CQ_FIELD_W  = 10;
    function automatic bit cq_field_fits();
        return CQ_W <= CQ_FIELD_W;
    endfunction
    localparam int MR_NUM      = 64;
    // MTT 8192 → 131072（16×）。每页 4 KB，单 MR 上限从 32 MiB 变 512 MiB。
    // **必须与 code/rdmasw/include/yuanrdma_hw.h 的 YNRDMA_MAX_MTT 同步**。
    // MTT_IDX_W / MTT_ADDR_W 在 roce_tbl 内部按本值派生（见该文件「MTT 池位宽」一节）：
    //   8192 → 13 / 12（与扩池前写死的值逐位相同），131072 → 17 / 16。
    // 池必须是 2 的幂，roce_tbl 的 initial 里有 $fatal 兜底。
    localparam int MTT_NUM     = 131072;
    localparam int QPN_BASE    = 128;   // 与驱动 YNRDMA_QPN_BASE 一致；减法映射后只要求是 lane 数的整数倍
    // 由 roce_tbl 的 initial 调用（package 里不能写 initial）：QPN 低 PKG_LANE_W 位必须等于 qp_index 的 lane 位，
    // roce_rx_demux 用 QPN 低位分 lane、roce_rx_parse 用减法求 qp_index，两者只有在基址按 lane 数对齐时一致。
    function automatic bit qpn_base_ok();
        return (QPN_BASE % (1 << PKG_LANE_W)) == 0;
    endfunction

    localparam logic [31:0] ID_MAGIC   = 32'h524f_4345;
    localparam logic [31:0] HW_VERSION = 32'h0001_0000;

    // CSR 偏移（AVMM slot 内 20 bit 字节地址）
    localparam logic [19:0] REG_ID         = 20'h00000;
    localparam logic [19:0] REG_VERSION    = 20'h00004;
    localparam logic [19:0] REG_CAPS       = 20'h00008;
    localparam logic [19:0] REG_CTRL       = 20'h0000C;
    localparam logic [19:0] REG_STATUS     = 20'h00010;
    localparam logic [19:0] REG_MAC_LO     = 20'h00014;
    localparam logic [19:0] REG_MAC_HI     = 20'h00018;
    localparam logic [19:0] REG_IPV4       = 20'h0001C;
    localparam logic [19:0] REG_CORE_CLOCK = 20'h00020; // RO 引擎 core 时钟 MHz
    // RO 扩展能力位（REG_CAPS 四个字节已占满）。改前的镜像读这个地址回 0xdeadbeef，
    // 内核必须把 0xdeadbeef 当作 0（yuanrdma_hw.h YNRDMA_REG_CAPS2）。
    //   [0] SQ doorbell record + 空闲 epoch（roce_req 的 sqd_*，QPC dw13[0] 打开）
    //   [1] ADP 自适应短超时（REG_ADP 与计数器 ADP_RETX / ADP_RETX_TO 存在）
    //   [2] REG_ADP 有 DEC_MODE / INIT_SPAN 两个字段，ADP 开时 retry 总时长按 CX7（≈ retry_cnt × Ttr）
    //   [3] REG_ACK_TMO_MIN 存在（ack timeout 下限）
    //   [4] VLAN / GID 表（REG_VLAN_CTRL、REG_GID_IP/L2(i)、QPC dw14）
    //   [5] REG_DBG_RX_DROP 与计数器 DBG_RX_DROP 存在（收方向按类型丢 ACK / NAK 的调试开关）
    //   [7] REG_ADP[1] LB_NO_ADP 存在（本机目的 QP 是否走 ADP 短档的运行时开关）
    //   [9] MTT40：MTT 每项只存 PA[51:12]；写 MTT 时 8 项里任何一项 PA[63:52] ≠ 0 整组拒绝（table_error）。
    //       驱动只认带这一位的镜像，并把设备 DMA mask 设成 52 位（yuanrdma_hw.h YNRDMA_CAPS2_MTT40）
    localparam logic [19:0] REG_CAPS2      = 20'h00024;
    // [8] QP16 = QPN 减法映射（qp_index = QPN − 128，基址不必按 QP 数对齐）、CQE dw1 qp_idx 在 [31:16]（16 位）、
    //   访问错快照 qp 字段 {[223:216], [19:13]}、DCQCN A_STATUS_GRP（0x0B58）。驱动 / 工具据此按 REG_CAPS[7:0] 的 QP 数工作。
    localparam logic [31:0] CAPS2_VALUE    = 32'h0000_00AF | 32'h0000_0010 | 32'h0000_0100 | 32'h0000_0200;   // [0][1][2][3][5][7] | [4] VLAN | [8] QP16 | [9] MTT40
    // RW 请求方 ADP 自适应短超时（roce_req）。CAPS2[1] = 0 的镜像读这里回 0xdeadbeef；CAPS2[2] = 0 的镜像 [31:18] 读 0、写无效。
    // 复位值 0x03310A03 = 对端 CX7（fw 28.39.1002，ADP 默认 profile 0）实测行为+ LB_NO_ADP 开。
    //   [0]     EN        复位 1：开（对齐 CX7 roce_adp_retrans_en 默认 1）；0 = 只按 QP ack_timeout 超时（IBTA C9-141）
    //   [1]     LB_NO_ADP 复位 1：目的是本机（QPC dmac / dip = 本卡）的 QP 不走 ADP 短档，只按有效 Q 超时（环回已无损，
    //                     应答 lane 排队会让本机目的 QP 没丢帧也短超时）；0 = 本机目的 QP 也走 ADP。roce_req 编译期参数 LB_NO_ADP = 0
    //                     时这一位不起作用。CAPS2[7] = 0 的镜像这一位读 0、写无效
    //   [12:8]  MIN_EXP   复位 10：最小档指数，超时 = 4.096 us × 2^MIN_EXP（10 → 4.19 ms）；0 当 1。
    //                     CX7 实测首次超时 3.7～33 ms（4.096 ms 的 1～8 倍），对应指数 10～13；最小档下沿 (2^MIN−1)×4.096 us
    //                     还要大于每 QP 两次 ACK 的间隔（128 QP 全线速、MTU 1024 约 195 us），10 远大于它
    //   [17:16] STEP      复位 1：连续超时每次升几档（封顶有效 Q）；0 当 1
    //   [21:20] DEC_MODE  复位 3：进展（ACK 推进 / WQE 退休 / READ 响应落地）后档位怎么回落，编码同 NVIDIA PRM 的 dec_mode：
    //                     0 = TO_DIV_4（降 2 档）、1 = TO_DIV_2（降 1 档）、2 = TO_LOW_BOUND（回 MIN，原行为）、3 = 不回落（CX7 实测）；
    //                     下限都是 MIN。一次派发（一个 ACK / 一个 READ 响应）只算一次进展
    //   [25:24] INIT_SPAN 复位 3：QP 新建 / 改状态 / 软复位时档位 = MIN + (随机 & SPAN)（饱和到 31），各 QP 错开首次超时（CX7 同样随机化）
    localparam logic [19:0] REG_ADP        = 20'h00028;
    // RW ack timeout 下限（roce_req；CX7 ROCE_ACCL.min_ack_timeout_limit_disabled = 0 时固件把 ack timeout 抬到 2^17）。
    // CAPS2[3] = 0 的镜像读这里回 0xdeadbeef、写无效。与 ADP 无关（ADP 关时同样生效），所以单独一个寄存器。
    //   [4:0]   MIN_EXP   复位 17：QP ack_timeout 非 0 且小于它时按它算（IBTA C9-140：厂商定最小值、可以用它代替）；
    //                     0 = 关（只按 QP 值）；> 20 当 20（定时器 21 位）。QP ack_timeout = 0（定时器关）不受影响
    localparam logic [19:0] REG_ACK_TMO_MIN = 20'h0002C;
    // RW 收方向调试丢包（roce_req）：把对端发来的 ACK / NAK 当作线上丢了（请求方不处理、不计 RX_ACK / RX_NAK / RX_RNR_NAK），
    // 用来在板上造「ACK / NAK 丢了只能等超时」的场景、量 ADP。CAPS2[5] = 0 的镜像读这里回 0xdeadbeef、写无效。复位 0 = 关。
    //   [0]     ACK       丢 ACK（AETH syndrome[7:5] = 000）
    //   [1]     NAK_SEQ   丢 NAK-PSN Sequence Error（syndrome 0x60）
    //   [2]     RNR       丢 RNR NAK（syndrome[7:5] = 001）
    //   [31:16] RATE      每个匹配的包按概率 RATE / 65535 丢：0 = 不丢，0xFFFF = 全丢。每 lane 一个开关专用的 16 位 LFSR，
    //                     每接收一个匹配包跳 16 步（相邻两次不相关、不成串）、TYPE = 0 时回到种子：每次从关到开，第 k 个匹配包丢不丢是确定的（可复现）
    //   只看 opcode = Acknowledge 的包（READ 响应不在内）；只丢通过 QP / 状态检查的包。丢掉的计 CNT_DBG_RX_DROP。
    localparam logic [19:0] REG_DBG_RX_DROP = 20'h00034;
    // 带 VLAN 的 RoCE。CAPS2[4] = 0 的镜像读这些地址回 0xdeadbeef。
    // RW REG_VLAN_CTRL：[0] RX_EN 收单层 C-tag（0x8100）的 RoCE，复位 1；[1] VID_STRICT 目的 IP 与 VID 须属同一 GID 项（rxe 语义），复位 1；
    //                   [2] TRUST_PCP 1 = PCP（带 tag 取 PCP、不带为 0；复位，同 ConnectX 出厂）/ 0 = DSCP（TOS[7:5]）；
    //                   [6:4] CNP_PCP 复位 6（NVIDIA cnp_802p_prio 默认）。复位值 0x67。
    // RW REG_GID_IP(i) = REG_GID_BASE + 8i（IPv4，字节序同 REG_IPV4）、REG_GID_L2(i) = +4：[11:0] VID、[12] VLAN_EN、[31] VALID；i = 0..15，复位全 0。
    //    REG_IPV4 仍有效：当作第 16 项（不带 VLAN、非 0 即有效），旧驱动只写它时行为与改前相同。
    localparam logic [19:0] REG_VLAN_CTRL  = 20'h00030;
    localparam logic [19:0] REG_GID_BASE   = 20'h00040;   // .. 0x000BC
    localparam int          GID_NUM        = 16;
    // GID 表的单项命中——收方向 roce_vlan_rx、环回判本机 roce_loopback、环回准入 roce_req 共用这一份判据，不各写各的。
    //   表 = GID 表 16 项 + REG_IPV4（第 16 项：不带 VLAN，值非 0 即有效，旧驱动只写它）。
    //   第 k 项命中 = 目的 IP 与该项相等 && VID 条件：
    //     VID_STRICT = 1：该项 vlan_en = 1 → 帧带 tag 且 VID 相等；vlan_en = 0 → 帧不带 tag 或 VID 0（priority tag）。
    //     VID_STRICT = 0：不看 VID。
    //   「帧带 tag / VID」：收方向取线上的 tag；环回与准入取发送边带 / QPC dw14 的 {vlan_en, vid}（同一帧上线后的样子）。
    //   用法：配置派生 gid_entry_class（只依赖 CSR，准静态，各模块自己寄存一拍）；数据侧把 IP / VID 比较结果寄存后调 gid_entry_hit。
    localparam int          GID_NE         = GID_NUM + 1;
    function automatic logic [GID_NE-1:0] gid_ne_valid(input logic [GID_NUM-1:0] gid_valid, input logic [31:0] legacy_ip);
        return {(legacy_ip != 32'd0), gid_valid};
    endfunction
    function automatic logic [GID_NE-1:0] gid_ne_vlan_en(input logic [GID_NUM-1:0] gid_vlan_en);
        return {1'b0, gid_vlan_en};
    endfunction
    // 单项类别 {u_ok, t_any, t_en, t_noen}：u_ok = 帧不带 tag 时可命中；带 tag 时 t_any 不看 VID、t_en 要 VID 相等、t_noen 要 VID 为 0
    function automatic logic [3:0] gid_entry_class(input logic valid, input logic vlan_en, input logic vid_strict);
        return {valid && (!vid_strict || !vlan_en),
                valid && !vid_strict,
                valid && vid_strict && vlan_en,
                valid && vid_strict && !vlan_en};
    endfunction
    function automatic logic gid_entry_hit(input logic [3:0] cls, input logic ip_eq, input logic frame_tagged,
                                           input logic vid_eq, input logic vid_zero);
        return ip_eq && (frame_tagged ? (cls[2] || (cls[1] && vid_eq) || (cls[0] && vid_zero)) : cls[3]);
    endfunction
    localparam logic [19:0] REG_CMD_DATA   = 20'h00100; // 16 x 32 bit
    localparam logic [19:0] REG_CMD        = 20'h00140;
    localparam logic [19:0] REG_CMD_STATUS = 20'h00144;
    localparam logic [19:0] REG_CNT        = 20'h00200; // CNT_NUM x 32 bit
    localparam logic [19:0] REG_DT_SRC_LO  = 20'h00300;
    localparam logic [19:0] REG_DT_SRC_HI  = 20'h00304;
    localparam logic [19:0] REG_DT_DST_LO  = 20'h00308;
    localparam logic [19:0] REG_DT_DST_HI  = 20'h0030C;
    localparam logic [19:0] REG_DT_LEN     = 20'h00310;
    localparam logic [19:0] REG_DT_REPEAT  = 20'h00314;
    localparam logic [19:0] REG_DT_CTRL    = 20'h00318;
    localparam logic [19:0] REG_DT_STATUS  = 20'h0031C;
    localparam logic [19:0] REG_DT_CYCLES  = 20'h00320;
    // 调试（2026-10-24 加，BAS/RX 卡死定位用）
    localparam logic [19:0] REG_DBG_BAS_STICKY = 20'h00400; // RO/W1C 见 roce_bas_mon.sv
    localparam logic [19:0] REG_DBG_BAS_LIVE   = 20'h00404; // RO 当前 valid/ready 电平
    localparam logic [19:0] REG_DBG_RX_STATE   = 20'h00410; // RO [3:0]resp main_state [8]disp busy [9]disp owner [23:16]staging 占用
    localparam logic [19:0] REG_SOFT_RST       = 20'h00414; // W 触发数据通路软复位；RO [0]=复位进行中
    // 扩展调试寄存器（2026-10-25 加，卡死现场定位用，地址表见 roce_debug.sv 文件头）
    // B6396 起分三组：0x0500..（共享/旧地址别名）、0x0600..（RX lane）、0x0680..（RDMA core lane）、
    // 0x0740..（TX 汇合与 RX 分流）。END 必须覆盖到最后一条，否则 CSR 侧不会把读请求
    // 转给 roce_debug，那些地址读成 0xdeadbeef，看起来像"镜像没更新"。
    localparam logic [19:0] REG_DBG_BASE       = 20'h00500;
    // B6405 起的上界：组 A 到 0x640、组 B 到 0x780（0x680 + 0x40*LANES，LANES=4）、
    // 组 C 挪到 0x7C0..0x7DC。判据是 `<=`，END 取组 C 窗口的最后一个字地址 0x7DC。
    // （B6444 曾在 0x7E0..0x7EC 加过写路径探针的控制字、END 扩到 0x7EC；该探针
    //   2026-11-17 按用户要求整体删除，END 收回 0x7DC。）
    localparam logic [19:0] REG_DBG_END        = 20'h007DC;
    // 拥塞控制寄存器窗口（2026-11-09）。地址表与 code/rdmasw/include/yuanrdma_hw.h 的 YNRDMA_* 一致。
    //   0x0800..0x09FC  PFC 控制器（roce_pfc.sv）
    //   0x0A00..0x0AFC  ECN / CNP（NP 侧）
    //   0x0B00..0x0BFC  DCQCN（RP 侧）
    // 选 0x0800 起：避开调试窗口（<= 0x7DC）与门铃（0x1000 起）。
    localparam logic [19:0] REG_CC_BASE        = 20'h00800;
    localparam logic [19:0] REG_PFC_BASE       = 20'h00800;
    localparam logic [19:0] REG_PFC_END        = 20'h009FC;
    localparam logic [19:0] REG_CNP_BASE       = 20'h00A00;
    localparam logic [19:0] REG_CNP_END        = 20'h00AFC;
    localparam logic [19:0] REG_DCQCN_BASE     = 20'h00B00;
    localparam logic [19:0] REG_DCQCN_END      = 20'h00BFC;
    localparam logic [19:0] REG_ACC_BASE       = 20'h00C00;   // 每 lane 8 字的 access error 快照（B6433）
    localparam logic [19:0] REG_ACC_END        = 20'h00C7C;
    localparam logic [19:0] REG_CC_END         = 20'h00BFC;
    localparam logic [19:0] DB_SQ          = 20'h01000;
    localparam logic [19:0] DB_RQ          = 20'h01004;
    localparam logic [19:0] DB_CQ          = 20'h01008;

    // 表编号（REG_CMD[27:24]）
    localparam logic [3:0] TBL_QPC = 4'd1;
    localparam logic [3:0] TBL_MPT = 4'd2;
    localparam logic [3:0] TBL_MTT = 4'd3;
    localparam logic [3:0] TBL_CQC = 4'd4;

    // 计数器编号（与 enum ynrdma_cnt 一致）
    localparam int CNT_TX_PKTS       = 0;
    localparam int CNT_RX_PKTS       = 1;
    localparam int CNT_RX_ICRC_ERR   = 2;
    localparam int CNT_RX_DROP       = 3;
    localparam int CNT_RX_BAD_QP     = 4;
    localparam int CNT_RX_DUP        = 5;
    localparam int CNT_RX_SEQ_ERR    = 6;
    localparam int CNT_TX_ACK        = 7;
    localparam int CNT_TX_NAK        = 8;
    localparam int CNT_RX_ACK        = 9;
    localparam int CNT_RX_NAK        = 10;
    localparam int CNT_RETX_TIMEOUT  = 11;
    localparam int CNT_RETX_NAK      = 12;
    localparam int CNT_TX_RNR_NAK    = 13;
    localparam int CNT_RX_RNR_NAK    = 14;
    localparam int CNT_CQE           = 15;
    localparam int CNT_CQ_OVERFLOW   = 16;
    localparam int CNT_RX_ACCESS_ERR = 17;
    localparam int CNT_BAS_AW_HS     = 18;  // 以下 5 个来自 roce_bas_mon（pcie_clk 域，格雷码跨域）
    localparam int CNT_BAS_W_LAST_HS = 19;
    localparam int CNT_BAS_B         = 20;
    localparam int CNT_BAS_AR_HS     = 21;
    localparam int CNT_BAS_R_LAST    = 22;
    // RX 固定开销分解：每 core_clk 累计（用于测量每包拍数分布）
    // 读法：cnt/RX_PKTS 即均值。**必须取前后快照做差**：32 位 × 100 MHz = 43 s 回绕，
    // 直接拿绝对值除 RX_PKTS 会得到荒谬的小数（B6389 实测踩到 0.76 拍/包）。
    localparam int CNT_RESP_CYCLES      = 23; // roce_resp main_state != IDLE 的拍数
    // B6390：24 号从 CNT_DISP_BUSY_CYCLES 换成 CNT_PAGE_HIT。原 DISP_BUSY 已被 B6389 实测证否：
    // 纯 WRITE 流量下它与 RESP_CYCLES 逐拍相等，因为 disp busy 窗口正好等于
    // resp 非 IDLE 窗口，差值恒 0，测不到任何东西。换成命中计数后可直接验收"首包也走页缓存"。
    localparam int CNT_PAGE_HIT         = 24; // roce_resp 页缓存命中次数（WRITE 包；B0125 起含 RC SEND 续包）
    localparam int CNT_PAGE_MISS        = 25; // roce_resp 页缓存未命中（走真翻译）次数，计 WRITE 与 RC SEND 续包
    // ADP：ADP 短超时触发的重发次数（对齐 CX7 roce_adp_retrans，含升到有效 Q 的那一次）；CNT_ADP_RETX_TO 原为「ADP 连续超时
    // 升到 QP ack_timeout 的次数」，按 CX7 实测口径恒 0（地址保留）。标准超时（ADP 关或已在有效 Q 档）仍计 RETX_TIMEOUT。
    localparam int CNT_ADP_RETX         = 26;
    localparam int CNT_ADP_RETX_TO      = 27;
    // REG_DBG_RX_DROP 丢掉的 ACK / NAK 个数（四个 lane 合计；CAPS2[5] = 0 的镜像读 0）
    localparam int CNT_DBG_RX_DROP      = 28;
    localparam int CNT_NUM              = 29;

    // QP 状态
    localparam logic [2:0] QPS_RESET = 3'd0;
    localparam logic [2:0] QPS_INIT  = 3'd1;
    localparam logic [2:0] QPS_RTR   = 3'd2;
    localparam logic [2:0] QPS_RTS   = 3'd3;
    localparam logic [2:0] QPS_ERR   = 3'd6;

    // SQ WQE opcode（主机写在 ynrdma_sq_wqe.dw0[3:0]，见 yuanrdma_hw.h enum ynrdma_wqe_op）
    localparam logic [3:0] WQE_WRITE     = 4'd0;
    localparam logic [3:0] WQE_WRITE_IMM = 4'd1;
    localparam logic [3:0] WQE_SEND      = 4'd2;
    localparam logic [3:0] WQE_SEND_IMM  = 4'd3;
    localparam logic [3:0] WQE_READ      = 4'd4;
    // UD 发送。**这是 WQE 编码，不是线上 opcode**——UD 真正发到线上的
    // BTH opcode 是 OP_SEND_ONLY_UD(0x64) / OP_SEND_ONLY_UD_IMM(0x65)，由 roce_req 的
    // tx_opcode_of() 从这两个 WQE opcode 翻译出来。与 RC 的 WQE_SEND/WQE_SEND_IMM(2/3)
    // 是两套独立编码，不要因为「都是 SEND」就复用。
    // 取值必须与 yuanrdma_hw.h 的 YNRDMA_WQE_UD_SEND/YNRDMA_WQE_UD_SEND_IMM 一致。
    localparam logic [3:0] WQE_UD_SEND     = 4'd5;
    localparam logic [3:0] WQE_UD_SEND_IMM = 4'd6;

    // BTH opcode（RC）
    localparam logic [7:0] OP_SEND_FIRST      = 8'h00;
    localparam logic [7:0] OP_SEND_MIDDLE     = 8'h01;
    localparam logic [7:0] OP_SEND_LAST       = 8'h02;
    localparam logic [7:0] OP_SEND_LAST_IMM   = 8'h03;
    localparam logic [7:0] OP_SEND_ONLY       = 8'h04;
    localparam logic [7:0] OP_SEND_ONLY_IMM   = 8'h05;
    localparam logic [7:0] OP_WRITE_FIRST     = 8'h06;
    localparam logic [7:0] OP_WRITE_MIDDLE    = 8'h07;
    localparam logic [7:0] OP_WRITE_LAST      = 8'h08;
    localparam logic [7:0] OP_WRITE_LAST_IMM  = 8'h09;
    localparam logic [7:0] OP_WRITE_ONLY      = 8'h0A;
    localparam logic [7:0] OP_WRITE_ONLY_IMM  = 8'h0B;
    localparam logic [7:0] OP_READ_REQ        = 8'h0C;
    localparam logic [7:0] OP_READ_RESP_FIRST = 8'h0D;
    localparam logic [7:0] OP_READ_RESP_MID   = 8'h0E;
    localparam logic [7:0] OP_READ_RESP_LAST  = 8'h0F;
    localparam logic [7:0] OP_READ_RESP_ONLY  = 8'h10;
    localparam logic [7:0] OP_ACK             = 8'h11;
    // BTH opcode：CNP（IBTA Annex A17，RoCEv2 Congestion Notification Packet）。
    // 0x80 是 RC 的 CNP opcode（bit7=1 表示 congestion notification，bit6..0=0 表 RC）。
    localparam logic [7:0] OP_CNP             = 8'h81;   // 与 CX 实测一致（0x81 = F+BECN 置位形式）

    // BTH opcode：UD（Unreliable Datagram，IBTA §9.8.5）。opcode 的高 3 位是传输类型
    // 编码，UD = 011，所以 SEND_ONLY = 0b011_00100 = 0x64、SEND_ONLY_IMM = 0b011_00101 = 0x65。
    // UD 的 BTH 后面跟 **DETH 8 B**（Q_Key 4 B + 源 QPN 3 B + 1 B 保留）而不是 RETH。
    // 注意这与 RC 的 OP_SEND_ONLY(0x04)/OP_SEND_ONLY_IMM(0x05) 是**两套不同的 opcode**，
    // 0x64 的 bit2=1 让两者不会混淆（见 op_is_ud 的判据）。
    localparam logic [7:0] OP_SEND_ONLY_UD     = 8'h64;
    localparam logic [7:0] OP_SEND_ONLY_UD_IMM = 8'h65;

    // AETH syndrome
    localparam logic [7:0] AETH_ACK        = 8'h1F; // 无效信用
    localparam logic [7:0] AETH_RNR_NAK    = 8'h20; // | timer
    localparam logic [7:0] AETH_NAK_SEQ    = 8'h60;
    localparam logic [7:0] AETH_NAK_INV    = 8'h61;
    localparam logic [7:0] AETH_NAK_ACCESS = 8'h62;
    localparam logic [7:0] AETH_NAK_OPERR  = 8'h63;

    // ibv_wc_opcode / ibv_wc_status（CQE dw0）
    localparam logic [7:0] WC_SEND           = 8'd0;
    localparam logic [7:0] WC_RDMA_WRITE     = 8'd1;
    localparam logic [7:0] WC_RDMA_READ      = 8'd2;
    localparam logic [7:0] WC_RECV           = 8'd128;
    localparam logic [7:0] WC_RECV_RDMA_IMM  = 8'd129;
    localparam logic [7:0] WCS_SUCCESS       = 8'd0;
    localparam logic [7:0] WCS_LOC_LEN_ERR   = 8'd1;
    localparam logic [7:0] WCS_LOC_OP_ERR    = 8'd3;   /* IBV_WC_LOC_OP_ERR（本地操作错误） */
    localparam logic [7:0] WCS_LOC_PROT_ERR  = 8'd4;
    localparam logic [7:0] WCS_REM_INV_REQ   = 8'd9;
    localparam logic [7:0] WCS_REM_ACCESS    = 8'd10;
    localparam logic [7:0] WCS_REM_OP_ERR    = 8'd11;
    localparam logic [7:0] WCS_RETRY_EXC     = 8'd12;
    localparam logic [7:0] WCS_RNR_RETRY_EXC = 8'd13;

    localparam logic [15:0] ROCE_UDP_PORT = 16'd4791;

    // RX 解析结果（每帧一个）。数值字段已转成主机序；imm 保持线上字节序
    // （[7:0] 为线上第 0 字节，可原样写入 CQE）。RC 回包地址取自 QPC，不用报文源地址。
    typedef struct packed {
        logic [7:0]  opcode;
        logic        solicited;
        logic        ack_request;
        logic        becn;
        logic        ecn_congestion;           // IPv4 ECN == CE
        logic [23:0] dest_qpn;
        logic [QP_W-1:0] qp_index;
        logic        qp_valid;        // dqpn 落在本端 QP 范围内
        logic [23:0] psn;
        logic        has_reth;
        logic [63:0] reth_virtual_address;
        logic [31:0] reth_rkey;
        logic [31:0] reth_length;
        logic        has_aeth;
        logic [7:0]  aeth_syndrome;
        logic [23:0] aeth_msn;
        logic        has_immediate;
        logic [31:0] immediate;          // 线上字节序
        // UD（0x64/0x65）的 DETH。RC 包这些位恒 0。RoCEv2 的 DETH 紧跟在 BTH 后（字节 54），
        // 带 Imm 时 ImmDt 在 62。RoCEv2 线上**没有 40 B GRH**（那是 RoCEv1 / InfiniBand 的格式），
        // 所以这里不需要 has_grh 或 GRH 字段本身——见 roce_resp.sv 里 UD CQE 的说明。
        logic        has_deth;
        logic [31:0] deth_qkey;           // 主机序
        logic [23:0] deth_src_qp;
        // UD 合成 GRH 用的源 IPv4（主机序，取 IPv4 头字节 26..29）。只有 UD 有意义，RC 恒 0。
        // 为什么需要它：IB 语义下 UD 收到的 CQE 若带 IBV_WC_GRH，接收缓冲**前 40 B 必须是 GRH**，
        // 而那 40 B 是由接收侧从 IPv4/UDP 头合成出来的（RoCEv2 线上没有 GRH）。GRH 里的
        // Source GID 低 32 位就是 IPv4 源地址（GRH 的 GID = ::ffff:<IPv4>），所以必须把源 IP
        // 从解析级带上来；rx_hdr_t 以前只有目的侧信息，合成不出来。
        logic [31:0] src_ip;
        // UD 接收的 CQE 还要带 IPv4 的 TTL / TOS（2026-11-27）：provider 合成的 GRH 里 hop_limit /
        // traffic_class 取它们，ibv_create_ah_from_wc 造出的回包 AH 才与对端发来的同 DSCP。RC 恒 0。
        logic [7:0]  ip_ttl;
        logic [7:0]  ip_tos;
        logic [12:0] payload_length;      // 0..4096
        logic        bad;          // 头部不合法（长度、opcode）
    } rx_hdr_t;


    // QPC 字段（512 bit，dw i 在 [i*32 +: 32]），布局见 yuanrdma_hw.h struct ynrdma_qpc
    //
    // 现行布局（CQ 扩到 1024 时 scq/rcq 由 6 bit 扩到 10 bit）：
    //     位       含义
    //     [2:0]    state
    //     [5:3]    pmtu（roce_resp 的 {qpc_rd_data, 3'd0} 仍成立）
    //     [15:6]   send_cq (10 bit)
    //     [25:16]  recv_cq (10 bit)
    //     [26]     remote_write
    //     [27]     remote_read
    //     [28]     remote_atomic（权限以 MPT 为准，此位只作记录）
    //     [29]     qp_type（0 = RC，1 = UD；支持 UD 时新增）
    //     [31:30]  保留
    // 历史：CQ 16 时 send_cq=[11:8] / recv_cq=[15:12]（各 4 bit）；
    //       CQ 64 时 6 bit（[11:6] / [17:12]，rw/rr 挪到 [18]/[19]、atomic [20]、qp_type [21]）；
    //       CQ 1024 起 10 bit，即上表。改了必须一并改 yuanrdma_hw.h / 内核 / provider / 台子。
    // 跨 RTL / 内核 / provider / 台子的契约。改这里必须同步改：
    //   code/rdmasw/include/yuanrdma_hw.h（struct ynrdma_qpc 的 dw0 注释）
    //   code/kernel/yuanrdma/yuanrdma_verbs.c（create_qp 拼 dw0、modify_qp 掩码）
    //   test/sim/common/roce_hw.py（pack_qpc）
    // 内核与 provider 都不看 remote_write/remote_read 的这位（权限走 MPT），
    // RTL 也没有消费方（qpc_rwrite/qpc_rread 无引用）——它们只是记录，跟着上面两项一起挪即可。
    function automatic logic [31:0] qpc_dw(input logic [511:0] qp_context, input int dword);
        return qp_context[dword*32 +: 32];
    endfunction
    function automatic logic [2:0]  qpc_state  (input logic [511:0] qp_context); return qp_context[2:0];        endfunction
    function automatic logic [2:0]  qpc_pmtu   (input logic [511:0] qp_context); return qp_context[5:3];        endfunction
    // CQ 位段用**固定**切片，不写成 `[11 -: CQ_W]`：后者会让改 CQ_NUM 静默挪动 QPC 布局，
    // 而 QPC 布局是跨 RTL/内核/provider 的契约，必须只有一处（这里）决定它。
    // 下面的 elaboration 检查把「CQ_NUM 与位段宽度」钉在一起，改一忘一在编译期就报错。
    function automatic logic [9:0]  qpc_scq    (input logic [511:0] qp_context); return qp_context[15:6];       endfunction
    function automatic logic [9:0]  qpc_rcq    (input logic [511:0] qp_context); return qp_context[25:16];      endfunction
    function automatic logic        qpc_rwrite (input logic [511:0] qp_context); return qp_context[26];         endfunction
    function automatic logic        qpc_rread  (input logic [511:0] qp_context); return qp_context[27];         endfunction
    /* QP 类型：1 = UD、0 = RC。RTL 用它把「WQE opcode 是 UD」与「QP 本身是 UD」
     * 分开校验 —— 只看 WQE opcode 的话，RC QP 里混一条 UD WQE 就直接发出 0x64，而
     * 驱动侧没有 UD/RC 开关，运行期完全靠这一位；反过来 UD QP 发 RC WQE 也一样。
     * 取值只有 1 bit，不枚举 IBV_QPT_*：RTL 只需要区分「这个 QP 能不能发 UD」。
     * 跨层契约：yuanrdma_hw.h 的 ynrdma_qpc.dw0 注释、内核 create_qp 拼 dw0、
     * test/sim/common/roce_hw.py 的 pack_qpc 三处必须同步。 */
    function automatic logic        qpc_is_ud  (input logic [511:0] qp_context); return qp_context[29];         endfunction
    function automatic logic [23:0] qpc_dqpn   (input logic [511:0] qp_context); return qp_context[1*32 +: 24]; endfunction
    function automatic logic [31:0] qpc_dip    (input logic [511:0] qp_context); return qp_context[2*32 +: 32]; endfunction
    function automatic logic [47:0] qpc_dmac   (input logic [511:0] qp_context); return {qp_context[4*32 +: 16], qp_context[3*32 +: 32]}; endfunction
    function automatic logic [15:0] qpc_sport  (input logic [511:0] qp_context); return qp_context[4*32+16 +: 16]; endfunction
    function automatic logic [23:0] qpc_sq_psn (input logic [511:0] qp_context); return qp_context[5*32 +: 24]; endfunction
    function automatic logic [23:0] qpc_rq_psn (input logic [511:0] qp_context); return qp_context[6*32 +: 24]; endfunction
    function automatic logic [4:0]  qpc_timeout(input logic [511:0] qp_context); return qp_context[7*32 +: 5];  endfunction
    function automatic logic [2:0]  qpc_retry  (input logic [511:0] qp_context); return qp_context[7*32+5 +: 3]; endfunction
    function automatic logic [2:0]  qpc_rnr_rty(input logic [511:0] qp_context); return qp_context[7*32+8 +: 3]; endfunction
    function automatic logic [4:0]  qpc_min_rnr(input logic [511:0] qp_context); return qp_context[7*32+11 +: 5]; endfunction
    function automatic logic [7:0]  qpc_tos    (input logic [511:0] qp_context); return qp_context[7*32+16 +: 8]; endfunction
    function automatic logic [7:0]  qpc_ttl    (input logic [511:0] qp_context); return qp_context[7*32+24 +: 8]; endfunction
    function automatic logic [63:0] qpc_sq_base(input logic [511:0] qp_context); return {qp_context[9*32 +: 32], qp_context[8*32 +: 32]};  endfunction
    function automatic logic [63:0] qpc_rq_base(input logic [511:0] qp_context); return {qp_context[11*32 +: 32], qp_context[10*32 +: 32]}; endfunction
    function automatic logic [3:0]  qpc_sq_lg  (input logic [511:0] qp_context); return qp_context[12*32 +: 4];   endfunction
    function automatic logic [3:0]  qpc_rq_lg  (input logic [511:0] qp_context); return qp_context[12*32+4 +: 4]; endfunction
    function automatic logic [3:0]  qpc_max_rd (input logic [511:0] qp_context); return qp_context[12*32+8 +: 4]; endfunction
    function automatic logic [3:0]  qpc_max_drd(input logic [511:0] qp_context); return qp_context[12*32+12 +: 4]; endfunction
    function automatic logic [15:0] qpc_pd     (input logic [511:0] qp_context); return qp_context[12*32+16 +: 16]; endfunction
    // SQ doorbell record（dw13[0]，见 roce_req 的「SQ doorbell record」）。record 页不在 QPC 里给地址：
    // 它紧跟 SQ 环，物理地址 = sq_base + max(64 << sq_lg, 4096)，由内核按同一公式分配
    // （yuanrdma_hw.h YNRDMA_SQ_DBR_OFFSET）。页内 +0 是 sq_dbr（provider 写 producer），
    // +64 是 sq_arm（硬件空闲时写 epoch）。
    function automatic logic        qpc_sq_dbr_en(input logic [511:0] qp_context); return qp_context[13*32]; endfunction
    // 带 VLAN 的 RoCE（QPC dw14，原保留、旧驱动写 0 = 不带 tag、优先级 0）：驱动在 modify_qp(AV) 时按源 GID 填——
    //   [3:0] sgid_index（选源 IP 用）、[6:4] eth_prio = sl & 7、[7] vlan_en、[19:8] vid（rdma_read_gid_l2_fields）。
    // qpc_vlan_sb = {vlan_en, eth_prio, vid}，就是 tx_job_t.vlan_sb / roce_vlan_tx 的边带格式（CNP 的 PCP 另取 CNP_PCP）。
    function automatic logic [3:0]  qpc_sgid_index(input logic [511:0] qp_context); return qp_context[14*32 +: 4]; endfunction
    function automatic logic [2:0]  qpc_eth_prio  (input logic [511:0] qp_context); return qp_context[14*32+4 +: 3]; endfunction
    function automatic logic [15:0] qpc_vlan_sb   (input logic [511:0] qp_context);
        return {qp_context[14*32+7], qp_context[14*32+4 +: 3], qp_context[14*32+8 +: 12]};
    endfunction
    // ibv_mtu 1..5 -> 256..4096 字节
    function automatic logic [12:0] pmtu_bytes (input logic [2:0] mtu_code); return 13'd128 << mtu_code; endfunction

    // 访问权限（MPT dw0[4:1]）
    localparam logic [3:0] ACC_LOCAL_WRITE  = 4'b0001;
    localparam logic [3:0] ACC_REMOTE_WRITE = 4'b0010;
    localparam logic [3:0] ACC_REMOTE_READ  = 4'b0100;

    // CQC
    typedef struct packed {
        logic        valid;
        logic [3:0]  log2_depth;
        logic [63:0] base;
    } cqc_t;


    // B6461：重传代际位宽（见下方 tx_job_t 的 rtx / rtx_epoch）。
    // 16 个代际：回绕导致「旧任务被当成当前批次」需要同一个任务在在途 FIFO 里活过 16 次 restart，
    // 而每次 restart 之间至少要走完 REQ_RESTART→WRITE_BACK→IDLE→派发 十几拍。
    localparam int RTX_EPOCH_W = 4;

    // TX 包任务（每个任务一个包）。
    // 组头所需的 QPC 字段（dmac/dip/sport/dqpn/ttl/tos）与 IP 校验和静态部分
    // 由**生成任务的一方**（roce_req / roce_resp / CNP）从自己已装载的上下文填进任务，roce_tx 不再
    // 按 qp_index 查 QPC——原来那里是 512 位 × QP_NUM 选 1 的组合选路，128 QP 时必挂。
    typedef struct packed {
        logic [QP_W-1:0] qp_index;
        logic [7:0]  opcode;
        logic [23:0] psn;
        logic        ack_request;
        logic        solicited;
        logic [63:0] reth_virtual_address;       // 仅 RETH 类 opcode
        logic [31:0] reth_rkey;
        logic [31:0] reth_length;
        logic [7:0]  aeth_syndrome;      // 仅 AETH 类 opcode
        logic [23:0] aeth_msn;
        logic [31:0] immediate;           // 线上字节序
        logic [12:0] payload_length;           // payload 字节数，0..4096
        logic [63:0] physical_address0;           // payload 首字节物理地址
        logic [63:0] physical_page1;           // 跨页时下一页物理页地址
        // 组头字段：数据包/ACK 取 QPC 的 TOS；CNP 取 cnp_tos（NVIDIA 默认 cnp_dscp = 48，ECN=00）。
        logic [7:0]  tos;
        // tos 恒有效（CNP 的覆盖由引擎在生成任务时直接填 cnp_tos），原 tos_valid 二选一已删。
        logic [7:0]  ttl;
        logic [47:0] dmac;
        logic [31:0] dip;
        logic [15:0] sport;
        logic [23:0] dqpn;
        // IPv4 头校验和中与包无关的部分：0x4000(DF) + {ttl,0x11} + 本端 IP + 目的 IP（20 位未折叠和）。
        // roce_tx 的 PREP 只再加 {0x45,tos} 与总长两项（与 B6433 的三操作数口径相同）。
        logic [19:0] csum_base;
        // 派生长度（B6439）：全部是 (opcode, payload_length) 的纯函数，由产生方算好随任务流过
        // 在途 FIFO，PREP 拍直接读寄存器，不再在 FIFO 出口做 4 项译码求和 + 两级加法 + 反相。
        // B6438 最差 core 路径 (u_inflight → add_4/5/87/86/88 →
        // u_skip_align|out_data) 就是这条链，−0.301 ns。
        logic [6:0]  header_length;         // 54 + extension_length
        logic [6:0]  header_skip;           // 128 - header_length，直接喂 skip_align.meta_skip
        logic [15:0] ip_total_length;       // 44 + extension_length + payload_length + pad_count
        logic [12:0] frame_length;          // 54 + extension_length + payload_length + pad_count
        // UD 的 DETH 载荷。**仅 op_is_ud(opcode) 为真时有效，其它 opcode 恒 0。**
        // 目的 QPN 不在这里：复用上面的 dqpn（BTH Dest QP 本来就是 UD 的目的 QPN），
        // DETH 里只有 Q_Key 和源 QPN 需要另带（IBTA §9.8.5：DETH = Q_Key 4 B + src QP 3 B + 保留 1 B）。
        // roce_tx 在组头时把 deth_qkey 写 [432 +: 32]、deth_src_qp 写 [464 +: 24]、字节 61 保留 0。
        //
        // 【同步义务】加字段必须同时改这三处，漏一处必静默错位：
        //   1) roce_engine.sv 的 CNP 全字段赋值（cnp_job 的 '{...} 是 assignment pattern，
        //      少一个字段直接编译报错；但要显式补 deth_qkey: 32'd0, deth_src_qp: 24'd0 才算写清）；
        //   2) test/sim/common/roce_hw.py 的 TX_JOB_FIELDS（顺序 + 位宽，新字段追加在**末尾**）；
        //   3) pack_tx_job() 的默认值（缺字段会被 pack_fields 当 0 填，但顺序错就是整条任务错位）。
        logic [31:0] deth_qkey;             // 主机序（组头时 swap32 成网络序）
        logic [23:0] deth_src_qp;           // 源 QPN，组头时 swap24
        // ---- B6461：重传代际（只服务 roce_tx 在途 FIFO 的丢弃钩子）
        // rtx=1 表示「本任务是某 QP 某一次 go-back-N 重发批次里的包」，rtx_epoch 是入队时的批次号。
        // roce_req 在**每次** REQ_RESTART 把该 QP 的代际 +1，并经 rtx_epoch_notify 边带告诉 roce_tx；
        // roce_tx 在 PREP 拍发现 rtx=1 且代际 != 该 QP 的当前值 → 整包丢弃（含它自己的 DMA 读拍）。
        // 依据：REQ_RESTART 只拨回 next_psn / tx_index，已经排进 32 深在途 FIFO 的
        // 上一批重传没有 flush 钩子，第二批复发时两批会一起上线。
        // rtx=0（首次发送 / 响应方 / CNP）时这两项恒 0，**永不被丢弃**——丢弃判据必须与 rtx 相与。
        logic        rtx;
        logic [RTX_EPOCH_W-1:0] rtx_epoch;
        // ---- 发送边带 {vlan_en, PCP, VID}（= qpc_vlan_sb；CNP 的 PCP 换成 REG_VLAN_CTRL.CNP_PCP）。
        // roce_tx 按帧放进帧信息队列、每拍随帧送出，roce_tx_out / pfc_egress / tx_mux / loopback 透传，
        // roce_vlan_tx 在 loopback 之后按它插 802.1Q tag。vlan_en = 0（旧驱动 dw14 = 0）时帧不变。
        // 同步义务同上（CNP 赋值、roce_hw.py 的 TX_JOB_FIELDS 末尾、pack_tx_job 默认值）。
        logic [15:0] vlan_sb;
    } tx_job_t;
    // roce_tx 送出的整帧边带 = {egress_prio[2:0], vlan_sb[15:0]}，每拍相同。
    // egress_prio = vlan_en ? PCP : tos[7:5]（发方向不看 trust，同 ConnectX；派发准入 roce_tbl qp_prio 同一规则），在 roce_tx
    // 入帧信息队列时算好，roce_pfc_egress 直接拿它做 8 选 1 的索引（PRIO_SB_LSB），与原来取帧头 TOS[7:5] 级数相同；不带 tag 时两者逐帧相等。
    // mac 侧 USERF = {tx_sb, last_bytes[6:0]}：last_bytes [6:0]、vlan_sb [22:7]、egress_prio [25:23]。
    localparam int TX_SB_W = 19;

    function automatic logic [19:0] ip_csum_base(input logic [31:0] dip, input logic [7:0] ttl,
                                                 input logic [31:0] local_ip);
        return 20'h04000 + {4'd0, ttl, 8'h11} +
               {4'd0, local_ip[7:0], local_ip[15:8]} + {4'd0, local_ip[23:16], local_ip[31:24]} +
               {4'd0, dip[7:0], dip[15:8]} + {4'd0, dip[23:16], dip[31:24]};
    endfunction

    // tx_job 的派生长度（产生方调用；与 roce_tx 内部逐位等价）
    function automatic logic [6:0] tx_ext_length(input logic [7:0] opcode);
        tx_ext_length = (op_has_reth(opcode) ? 7'd16 : 7'd0) + (op_has_aeth(opcode) ? 7'd4 : 7'd0) +
                        (op_has_imm(opcode) ? 7'd4 : 7'd0) + (op_is_cnp(opcode) ? 7'd16 : 7'd0) +
                        (op_has_deth(opcode) ? 7'd8 : 7'd0);
    endfunction
    function automatic logic [1:0] tx_pad_count(input logic [12:0] payload_length);
        tx_pad_count = 2'(-payload_length);
    endfunction
    function automatic logic [6:0] tx_header_length(input logic [7:0] opcode);
        tx_header_length = 7'd54 + tx_ext_length(opcode);
    endfunction
    function automatic logic [15:0] tx_ip_total_length(input logic [7:0] opcode, input logic [12:0] payload_length);
        tx_ip_total_length = 16'd44 + {9'd0, tx_ext_length(opcode)} + {3'd0, payload_length} +
                             {14'd0, tx_pad_count(payload_length)};
    endfunction
    function automatic logic [12:0] tx_frame_length(input logic [7:0] opcode, input logic [12:0] payload_length);
        tx_frame_length = 13'd54 + {6'd0, tx_ext_length(opcode)} + payload_length +
                          {11'd0, tx_pad_count(payload_length)};
    endfunction

    function automatic logic op_has_reth(input logic [7:0] opcode);
        return (opcode == OP_WRITE_FIRST) || (opcode == OP_WRITE_ONLY) || (opcode == OP_WRITE_ONLY_IMM) ||
               (opcode == OP_READ_REQ);
    endfunction
    function automatic logic op_has_aeth(input logic [7:0] opcode);
        return (opcode == OP_READ_RESP_FIRST) || (opcode == OP_READ_RESP_LAST) ||
               (opcode == OP_READ_RESP_ONLY) || (opcode == OP_ACK);
    endfunction
    function automatic logic op_has_imm(input logic [7:0] opcode);
        return (opcode == OP_SEND_LAST_IMM) || (opcode == OP_SEND_ONLY_IMM) ||
               (opcode == OP_WRITE_LAST_IMM) || (opcode == OP_WRITE_ONLY_IMM) ||
               (opcode == OP_SEND_ONLY_UD_IMM);
    endfunction
    // UD：BTH 后跟 DETH 8 B（不是 RETH）。判据只认这两个 opcode，**不要**写成
    // `opcode[7:5] == 3'b011`：0x60..0x67 里还有 RDMA WRITE_ONLY 等 UD 变体，本引擎目前
    // 只支持 SEND_ONLY / SEND_ONLY_IMM，其余必须落到 bad 帧而不是被当 SEND 收下。
    function automatic logic op_is_ud(input logic [7:0] opcode);
        return (opcode == OP_SEND_ONLY_UD) || (opcode == OP_SEND_ONLY_UD_IMM);
    endfunction
    function automatic logic op_has_deth(input logic [7:0] opcode);
        return op_is_ud(opcode);
    endfunction
    // CNP 的 BTH 后面跟 16 B 保留字段（不是 RETH/AETH），长度与 READ RESP 的 AETH 不同。
    function automatic logic op_is_cnp(input logic [7:0] opcode);
        return opcode == OP_CNP;
    endfunction

endpackage
