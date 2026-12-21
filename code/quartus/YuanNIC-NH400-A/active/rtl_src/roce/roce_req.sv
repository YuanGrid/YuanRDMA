// roce_req.sv
// 请求方（本端 SQ）：
//  - 取指：SQ doorbell -> 按 QP 轮询从主机 SQ 环读 64 B WQE 到片上环（每 QP 32 槽）；
//  - 发送：按 PMTU 切分 WRITE/SEND，READ 发一个请求包；lkey 翻译后交 roce_tx；
//  - 响应：ACK/NAK/READ RESP 按 PSN 依次退休 WQE（写 CQE），READ RESP 数据写回本地 MR；
//  - 重传：NAK-SEQ / 超时 / 丢失 READ 时 go-back-N（从队头 WQE 内的 PSN 重发，READ 从第一个缺失的响应续读）；
//    recovering 期间同 PSN 的 NAK-SEQ 是重复 NAK，丢弃（IBTA：应答方每个缺口只 NAK 一次）；READ 续读这一轮的头又丢时
//    响应 PSN 回落 = implied NAK，再续读一轮（READ_REGRESS），与超时 / NAK 一样扣一次 retry 配额；
//    RNR NAK 等 RNR 定时器到期后重发。重试次数耗尽 -> 错误 CQE，QP 置 ERR（retry_count 语义同 IBTA / mlx5 QPC）。
//  - 本机环回准入（LB_ADMIT）：环回 FIFO 过 XOFF 水位时，目的是本机的 QP 不派发新请求包（与 PFC 同一道闸），
//    XON 后放行；ACK / NAK / READ RESP 由 roce_resp 出，不经这道闸（不会形成依赖环）。
//    READ 的响应由应答方 roce_resp 按环回信用逐 chunk 门控；这里另给本 lane 本机目的 QP 的在途 READ 总数封顶（LB_RD_LANE_MAX），
//    让应答方排队的 READ 条目装得下；本机目的 QP 不走下面的 ADP 短超时档（LB_NO_ADP）。
//  - ADP 自适应短超时（CSR REG_ADP）：每 QP 一个超时档 lvl（4.096 µs × 2^lvl），重传定时器按 min(lvl, 有效 Q) 到期；
//    QP 新建 / 改状态 / 软复位时 lvl = MIN + 随机（INIT_SPAN），连续超时每次升 STEP 档、封顶有效 Q；进展（retry_left 回满的三处，
//    一次派发算一次）按 DEC_MODE 回落（复位 = 不回落，CX7 实测）。短超时不扣 retry，升到有效 Q 的那一次扣 2 次，
//    所以对端永不应答时报 RETRY_EXC 的时刻 ≈ retry_cnt × Ttr（对齐 CX7 实测与 NVIDIA qp_total_timeout；ADP 关时按 IBTA 是 (retry_cnt+1) × Ttr）。
//  - ack timeout 下限（CSR REG_ACK_TMO_MIN）：有效 Q = max(min(QP ack_timeout, 20), 下限)，QP ack_timeout = 0（定时器关）不抬；
//    IBTA C9-140 允许厂商定最小值，CX7 默认 2^17（约 537 ms）。ADP 开关都生效。
//    LB_NO_ADP（另受 REG_ADP[1] 运行时控制，复位开）：本机目的 QP 的 qp_rto_exp 恒为有效 Q（含下限），
//    ADP 的短超时 / 免扣 retry / ADP_RETX 判定都从它来，等同 EN=0；
//    INIT_SPAN / DEC_MODE / 升档只改 qp_adp_lvl，对本机目的 QP 不起作用。
// 状态划分：取指相关（pi/fi/fd）只由取指逻辑写；定时器只由定时逻辑写；其余由主状态机写。
`default_nettype none
`timescale 1ns/1ps
module roce_req
    import roce_pkg::*;
#(
    parameter int CORE_CLOCK_MHZ = 250,
    // 本 lane 的编号。每 lane 只持有 global qp[LANE_BITS-1:0] == LANE_ID 的那些 QP（交错持有），
    // 用 qp_local() 做局部索引（QP_LW 位）；每 QP 阵列、候选向量、round-robin 全部在 LANE_QPS 位
    // 局部域里做，只有 QPC 读口地址 / 掩码输出回到全局域。
    // 注意：roce_engine 例化本模块时必须传 .LANE_ID(...)，否则所有实例都当 0 号 lane，
    // 其余 3/4 的 QP 无人服务（静默错误，不是编译错误）。
    parameter int LANE_ID = 0,
    // RX payload 拍宽（1024 / 2048）。READ RESP 数据原样转给 DMA 写客户端，所以 dma_write_data
    // 与 rx_payload_data 同宽、同拍数（ceil(len / (RX_DW/8))），本模块不按字节数数拍，只看 last。
    parameter int RX_DW = 1024,
    // 提前 record 读的门限（SQ doorbell record）：上一次 record 读带回了新的 producer、
    // 且已知未取的 WQE（producer - issued）少于它时，不等追上就再读一次 record。0 = 关（只在追上时读，即原来的行为）。
    parameter int SQD_EARLY_TH = 32,
    // READ_REGRESS：recovering 期间 READ 响应的 PSN 不升反降（≤ 上一个响应），说明续读这一轮的头几个响应丢了
    // （这一轮的响应已经在到、而期望的那个没到 = implied NAK sequence error），再续读一轮，扣一次 retry 配额
    // （与超时 / 首个缺口同样计数，进展处回满；连续 retry_count 次都没进展就报 RETRY_EXC，不需要另设额度）。
    // 旧一轮还在路上的响应 PSN 递增，不触发。0 = 改前行为（recovering 中响应缺口一律等超时），只给台子做阴性对照。
    parameter bit READ_REGRESS = 1'b1,
    // LB_ADMIT：本机环回准入。lb_xoff（环回 FIFO 过 XOFF 水位，roce_loopback 已同步到 core 域）为 1 时，
    // 目的是本机（QPC 的 dmac / dip 等于本机 MAC / IP）的 QP 不派发新请求包，与 PFC 同一道闸（tx_pfc_blocked_q）。
    // 0 = 改前行为（只靠环回 FIFO 满则丢），只给台子做阴性对照。
    parameter bit LB_ADMIT = 1'b1,
    // RSP_FAST：READ 响应快路径（同一 READ 的按序 MIDDLE 跳过 WALK、命中两页缓存时也跳过翻译）。0 = 改前行为，只给台子做阴性对照。
    parameter bit RSP_FAST = 1'b1,
    // LB_RD_LANE_MAX：本 lane 目的是本机的 QP（qp_lb_q）在途 READ 总数上限。应答方把本机目的的 READ 响应按环回信用逐 chunk
    // 挡住，READ 条目在应答方的 lb FIFO（roce_resp LB_FIFO_DEPTH = 128 条）里排队；不封顶时 16 QP × 每 QP 16 个在途 = 256 条，
    // 应答 QP 集中在一个 lane 时会把 lb FIFO 塞满、走逃生（丢帧）。4 个请求 lane 各 ≤ 16，最坏全打到同一个应答 lane 也只有 64 条，
    // 留一半给 ACK / NAK。单 QP 与改前相同（max_rd 16）。
    // 0 = 不封顶（改前行为），只给台子做阴性对照。
    parameter int LB_RD_LANE_MAX = 16,
    // LB_NO_ADP：目的是本机的 QP（qp_lb_q）不走 ADP 短超时档，定时器只按 QP ack_timeout 到期。
    // 环回 READ 响应按环回信用门控后，应答 lane 里多个 QP 的 READ 条目按 FIFO 一个做完再做下一个，某 QP 两次进展间隔
    // ≈ 同 lane 排在前面的 READ 字节 / 落地速率（板上 16 QP × 1 MiB 约 0.4 ms），大于 ADP 最小档（262 µs）→ 没丢帧也短超时、
    // go-back-N 重发 READ、应答方重做。环回已无损（请求派发的环回准入 + READ 响应的环回信用），短超时没有可加速恢复的丢包。线路 QP 不受影响。
    // 0 = 本机目的 QP 也走 ADP（加本参数前的行为），只给台子做阴性对照。
    parameter bit LB_NO_ADP = 1'b1
)(
    input  wire                    clk,
    input  wire                    rst,
    input  wire  [31:0]            local_ip,       // 任务里的 IP 校验和静态部分要用
    input  wire  [47:0]            local_mac,      // 判 QP 目的是不是本机（环回准入），与 roce_loopback 的判据相同
    input  wire                    lb_xoff,        // 环回 FIFO 过 XOFF 水位（core 域，roce_loopback 已两级同步）
    // ADP（CSR REG_ADP，roce_csr 寄存、准静态；本模块再寄存一拍）：使能、最小档指数（0 当 1）、每次连续超时升几档（0 当 1）
    input  wire                    adp_enable,
    input  wire  [4:0]             adp_min_exp,
    input  wire  [1:0]             adp_step,
    // REG_ADP 的 DEC_MODE（进展后怎么回落：0 降 2 档、1 降 1 档、2 回 MIN、3 不变）与 INIT_SPAN（初值随机范围），
    // REG_ACK_TMO_MIN（ack timeout 下限指数，0 = 关）；同样准静态、本模块再寄存一拍
    input  wire  [1:0]             adp_dec_mode,
    input  wire  [1:0]             adp_init_span,
    input  wire  [4:0]             ack_tmo_min,
    // REG_ADP[1] LB_NO_ADP：1（复位）= 本机目的 QP 不走 ADP 短档；0 = 也走。编译期参数 LB_NO_ADP = 0 时不起作用。
    // 准静态，本模块再寄存一拍。没接（单元台子）时为 0 = 本机目的 QP 也走 ADP（与 LB_NO_ADP 合入前相同）
    input  wire                    adp_lb_no_adp,
    // REG_DBG_RX_DROP：收方向按类型丢对端发来的 ACK / NAK（[0] ACK、[1] NAK-SEQ、[2] RNR NAK），每个匹配包按 RATE / 65535 的概率丢；
    // 0 = 关。准静态，本模块再寄存一拍。没接（单元台子）时为 0 = 关
    input  wire  [2:0]             dbg_rx_drop_type,
    input  wire  [15:0]            dbg_rx_drop_rate,
    // QPC 不再以 QP_NUM×512 位组合总线输入，改读 roce_tbl 的 M20K 寄存读口（每口：给地址，
    // 下一拍出数据 + 产生数据的地址 + 读那一沿是否无写入）。口 0 = 主状态机，口 1 = 取指。
    output wire  [15:0]            qpc_rd0_addr,
    input  wire  [508:0]           qpc_rd0_data,
    input  wire  [15:0]            qpc_rd0_addr_q,
    input  wire                    qpc_rd0_fresh,
    output wire  [15:0]            qpc_rd1_addr,
    input  wire  [508:0]           qpc_rd1_data,
    input  wire  [15:0]            qpc_rd1_addr_q,
    input  wire                    qpc_rd1_fresh,
    // 下面三组每 QP 视图只有本 lane 的 LANE_QPS 项，下标 = lane 局部索引
    //   （roce_tbl 直接引出本 lane 的寄存器阵列；原来是 QP_NUM 位全局下标、非属主项恒 0）。以后这些视图搬进 RAM 时去掉。
    input  wire  [LANE_QPS*5-1:0]  qp_timeout_l,   // 每 QP 重传超时指数（定时器并行扫描用）
    input  wire  [LANE_QPS*3-1:0]  qp_prio_l,      // 每 QP 优先级 = vlan_en ? PCP : TOS[7:5]（PFC 准入用，roce_tbl 算好）
    input  wire  [511:0]           qpc_last_write, // 与 qp_state_change_valid 同拍：触发它的那次 QPC 写入值
    output wire  [31:0]            debug_qp_context_low,   // 当前 QP 的 QPC dw0（roce_debug 0x0570 用）
    input  wire  [LANE_QPS*3-1:0]  qp_state_l,     // QPC 的 [2:0] 单独引出，见 roce_tbl.sv
    // QP 状态变化事件（有效 + 全局下标，roce_tbl 一次只改一个 QP），内部解码成本 lane one-hot qsc_l
    input  wire                    qp_state_change_valid,
    input  wire  [QP_W-1:0]        qp_state_change_qp,
    // 置错事件（有效 + 全局下标）。原来是 QP_NUM 位 one-hot，且在这里被同拍的 qp_state_change 挡掉；
    //   这道挡现在在 roce_tbl（SE_QSC_MASK），本端口只带 !proc_abort_q。
    output wire                    qp_set_error_valid,
    output wire  [QP_W-1:0]        qp_set_error_qp,
    input  wire                    doorbell_sq_valid,
    input  wire  [31:0]            doorbell_data,
    // PFC：接收侧**生效** pause（core 域已同步），[8]=802.3x 全局，[7:0]=每优先级。
    // 这不是 F-tile 的原始电平：roce_pfc 已经做过 honor 掩码、RX 看门狗与 CTRL2.ANY_ALL，
    // 本模块直接按位用即可（见 roce_pfc.sv 文件头的「收方向」）。
    // 只挡「新 WQE 派发」，已开始的包发完；ACK/NAK/READ RESP 的准入在 roce_engine。
    input  wire  [8:0]             rx_pfc,
    input  wire                    pfc_gate_enable,   // = ~REG_CTRL[2]，复位 1；写 CTRL[2]=1 关门控便于 A/B 对照
    // DCQCN 速率准入：roce_dcqcn 的每 QP 信用闸门。CTRL.EN=0 时恒全 1（不影响行为）。
    // 只挡「派发新 WQE」，已派发的包发完；与 PFC 准入串联（两者都满足才派发）。
    // 只给本 lane 的 LANE_QPS 位（下标 = lane 局部索引，roce_top 按常量切片）。以后改成出队时读 DCQCN 信用，届时去掉。
    input  wire  [LANE_QPS-1:0]    tx_rate_ready_l,
    // RX（dispatcher 分配的响应包）
    input  wire                    rx_header_valid,
    output reg                     rx_header_ready,
    input  rx_hdr_t                rx_header,
    input  wire                    rx_payload_valid,
    output wire                    rx_payload_ready,
    input  wire  [RX_DW-1:0]       rx_payload_data,
    input  wire                    rx_payload_last,
    output reg                     done,
    // 地址翻译
    output wire                    translate_valid,
    input  wire                    translate_ready,
    output reg   [31:0]            translate_key,
    output reg   [63:0]            translate_virtual_address,
    output reg   [12:0]            translate_length,
    output reg   [3:0]             translate_access,
    output wire  [15:0]            translate_protection_domain,
    input  wire                    translate_response,
    input  wire  [63:0]            translate_physical_address0,
    input  wire  [63:0]            translate_physical_page1,
    input  wire                    translate_error,
    // 发送页缓存的作废源：MPT 表写 = MR 注销/重注册，映射可能已变。
    // 与 roce_resp 的页缓存同一组信号、同一判据。
    input  wire                    table_request,
    input  wire                    table_write_enable,
    input  wire  [3:0]             table_select,
    // DMA 读（WQE 取指）
    output wire                    dma_read_request_valid,
    input  wire                    dma_read_request_ready,
    output wire  [63:0]            dma_read_request_address,
    output wire  [63:0]            dma_read_request_page1,
    output wire  [12:0]            dma_read_request_length,
    input  wire                    dma_read_valid,
    output wire                    dma_read_ready,
    input  wire  [1023:0]          dma_read_data,
    // DMA 写（READ RESP 数据）
    output reg                     dma_write_request_valid,
    input  wire                    dma_write_request_ready,
    output reg   [63:0]            dma_write_request_address,
    output reg   [63:0]            dma_write_request_page1,
    output reg   [12:0]            dma_write_request_length,
    output wire                    dma_write_valid,
    input  wire                    dma_write_ready,
    output wire  [RX_DW-1:0]       dma_write_data,
    // DMA 写（SQ doorbell record 的空闲 epoch：写 record 页 +64 的 sq_arm，4 B）。
    // roce_engine 把它与 DMA 自测合用写客户端 3：arm_write_allow=0（自测占用）时不发新请求；
    // arm_write_busy 表示还有请求未握手 / 写未完成（自测要等它为 0 才能启动，见 roce_engine）。
    // 写完成按请求顺序返回（roce_dma 单 AWID、u_arb 按授权顺序记账）。
    output reg                     arm_write_request_valid,
    input  wire                    arm_write_request_ready,
    output reg   [63:0]            arm_write_request_address,
    output wire  [12:0]            arm_write_request_length,
    output reg                     arm_write_valid,
    input  wire                    arm_write_ready,
    output reg   [31:0]            arm_write_data,
    input  wire                    arm_write_complete,
    input  wire                    arm_write_allow,
    output wire                    arm_write_busy,
    // CQE
    output reg                     cqe_valid,
    input  wire                    cqe_ready,
    output reg   [CQ_W-1:0]        cqe_cq_index,
    // 与 roce_resp 对齐：cqe_data 是整个 32 B CQE（dw0..dw7），发送完成的 dw4..dw7 恒 0。
    output reg   [255:0]           cqe_data,
    // TX 任务
    output reg                     tx_job_valid,
    input  wire                    tx_job_ready,
    output tx_job_t                tx_job,
    // 重传代际的下发边带（B6461，直连同一 lane 的 roce_tx）。
    // 每次 REQ_RESTART 把本 QP 的代际 +1 并在那一拍脉冲一拍：roce_tx 据此把在途 FIFO 里
    // 还排着的上一批重传任务整包丢弃（判据是任务里的 rtx / rtx_epoch，见 roce_pkg 的 tx_job_t）。
    output reg                     rtx_epoch_valid,
    output reg  [QP_LW-1:0]        rtx_epoch_qp,      // lane 局部索引（roce_tx 的表的写法）
    output reg  [RTX_EPOCH_W-1:0]  rtx_epoch_value,   // 新代际
    // 计数
    output reg                     event_rx_ack,
    output reg                     event_rx_nak,
    output reg                     event_rx_rnr,
    output reg                     event_retransmit_timeout,   // 标准超时（按 QP ack_timeout 到期）触发的重发
    output reg                     event_retransmit_nak,
    // ADP 短超时触发的重发（对齐 CX7 roce_adp_retrans，含升到有效 Q 的那一次）。event_adp_retx_to 原为「ADP 连续超时升到
    // QP ack_timeout」；按 CX7 实测口径（升到最高档时 roce_adp_retrans_to 仍 +0）不再计，恒 0。
    output reg                     event_adp_retx,
    output reg                     event_adp_retx_to,         // 恒 0（CX7 口径：升到有效 Q 不计 roce_adp_retrans_to），端口与计数器地址保留
    output reg                     event_dbg_rx_drop,         // 调试开关丢掉一个 ACK / NAK（单拍）
    // ECN / CNP：本 QP 收到一个 CNP（BTH opcode 0x81）。CNP 不是 ACK，
    // 不改 PSN / 不动退休逻辑，只报告给 RP 侧（DCQCN 用它降速）；这里只做计数与拒绝非法 QP。
    output reg                     event_rx_cnp,
    // 收到 CNP 的 QP（原 QP_NUM 位 one-hot）→ 全局下标，有效位就是 event_rx_cnp（两者同拍置、同拍清）
    output wire  [QP_W-1:0]        event_rx_cnp_qp,
    // 调试观测（布局见 roce_debug.sv 地址表 0x0560 / 0x0570）
    //   [19:0]  {local_error, recovering, reads_outstanding[4:0],
    //            2'b00, retry_left[2:0], 1'b0, dispatch_reason[1:0], state[4:0]}
    //           即 state[4:0] dispatch_reason[6:5] retry_left[10:8]
    //            reads_outstanding[17:13] recovering[18] local_error[19]
    //   [23:20] qp_index
    //   [47:24] next_psn
    //   [71:48] unacked_psn
    //   [77:72] ack_counter
    //   [95:78] 保留
    //   [127:96] tx_offset
    output wire  [127:0]           debug_state
);
    localparam int WQE_SLOTS = 32;
    // 本 lane 只持有自己的 1/4 项（LANE_QPS = QP_NUM >> LANE_BITS，当前 128 QP 下为 32）。
    // 索引一律用 lane 局部位 qp[QP_W-1:LANE_BITS]，与 roce_pkg 的 qp_local() 等价。
    // **不能拿全局 qp_index 直接下标**：数组只有 LANE_QPS 项，全局索引会回绕到别的 QP 上，
    // 是静默数据错（Verilator 只报 SELRANGE，-Wno-fatal 下不拦）。
    // 与 roce_resp 一致：索引写裸 part-select 而不是 qp_local(...)——Verilator 对
    // 「NBA 写 + 函数调用下标」偶发 Internal Error（V3MultipleWrite refs on LHS of NBA）。
    // 对外不再有 QP_NUM 位的总线。置错 / CNP 原来是本 lane 的 LANE_QPS 位 one-hot，
    //   再按常量下标展开成 QP_NUM 位；所有置位点用的都是当前 QP 的 qp_lidx（每拍最多一个 QP），所以改成
    //   「有效 + 局部下标」寄存器逐拍等价，全局下标 = {局部下标, LANE_IDX}。
    localparam logic [PKG_LANE_W-1:0] LANE_IDX = PKG_LANE_W'(LANE_ID & ((1 << LANE_BITS) - 1));
    reg                 qp_set_error_v;       // 本拍有置错（= 原 |qp_set_error_l）
    reg  [QP_LW-1:0]    qp_set_error_li;      // 置错 QP 的 lane 局部下标（只在 qp_set_error_v 时有意义）
    reg  [QP_LW-1:0]    event_rx_cnp_li;      // 收到 CNP 的 QP 的 lane 局部下标（有效位 = event_rx_cnp）
    // 主状态机处理某 QP 期间主机改了它的状态（proc_abort_q，见主状态机前的说明），这次处理的
    //   结论作废，置错也不能再送给 roce_tbl——否则主机刚写的 RESET 会被下一拍的置错改回 ERR。
    //   qp_set_error_v 只在判定那拍置位、下一拍才出端口：proc_abort_q 覆盖到判定那拍为止的状态变化。
    //   同拍的状态变化（主机前一拍写表）原来在这里逐位挡，现在由 roce_tbl 按 SE_QSC_MASK 挡（同一寄存器，逐拍相同）。
    reg  proc_abort_q;
    assign qp_set_error_valid = qp_set_error_v && !proc_abort_q;
    assign qp_set_error_qp    = {qp_set_error_li, LANE_IDX};
    assign event_rx_cnp_qp    = {event_rx_cnp_li, LANE_IDX};
    // 状态变化事件解码成本 lane one-hot（= 原 qp_state_change 的本 lane 切片）：第 lq 项的全局下标是常量，一级比较。
    wire [LANE_QPS-1:0] qsc_l;
    genvar go;
    generate
        for (go = 0; go < LANE_QPS; go = go + 1) begin : gen_qsc_l
            assign qsc_l[go] = qp_state_change_valid && (qp_state_change_qp == {QP_LW'(go), LANE_IDX});
        end
    endgenerate

    // ------------------------------------------------------------ 主状态机拥有的每 QP 状态
    reg  [15:0] qp_tx_index   [LANE_QPS];    // 下一个要发的 WQE（SQ 索引）
    reg  [15:0] qp_unacked_index  [LANE_QPS];    // 最老未退休的 WQE
    // qp_next_psn / qp_unacked_psn 已搬进 qp_rty_ram（写选通与 rty 组逐拍相同）。
    //   原来每拍被 lane 宽逻辑并行读的三处改成下面这两个寄存影子（更新逻辑在 RAM 段），
    //   READ 响应快路径那一处改读「当前工作 QP」的读出值。仿真镜像见 RAM 段（translate_off）。
    reg  [LANE_QPS-1:0] psn_eq_q;      // (unacked_psn == next_psn)：定时器按住 / timer_expired
    reg  [LANE_QPS-1:0] txwin_ok_q;    // (next_psn − unacked_psn) < 2048：tx_eligible_q 的发送窗口
    // qp_tx_offset / qp_tx_started / qp_retry_left / qp_rnr_retry_left /
    //   qp_ack_counter / qp_recover_psn / qp_rsp_last 这七个「上下文专用」阵列已搬进 M20K，
    //   见下面「每 QP 上下文存储器」。留在这里的都是每拍被 lane 宽并行逻辑读的字段。
    reg  [4:0]  qp_reads_outstanding  [LANE_QPS];    // 在途 READ 数
    reg         qp_local_error [LANE_QPS];
    reg         qp_rnr_waiting [LANE_QPS];    // 等 RNR 定时器
    reg         qp_recovering  [LANE_QPS];    // go-back-N 重发后尚无进展：忽略乱序响应/NAK，靠超时兜底
    // B6461：每 QP 的重传代际。只在 REQ_RESTART 里 +1（主状态机独占写），经 rtx_epoch_* 送给 roce_tx。
    // 不复位在 QP 状态变更上：它是「批次号」不是「QP 状态」，单调递增即可；全 0 复位只在全局 rst。
    // 4 位回绕：旧任务要在在途 FIFO 里活过 16 次 restart 才会被误认成当前批次（见 roce_pkg 的注释）。
    reg  [RTX_EPOCH_W-1:0] qp_rtx_epoch [LANE_QPS];

    // ------------------------------------------------------------ 取指逻辑拥有的状态
    reg  [15:0] qp_sq_producer [LANE_QPS];
    reg  [15:0] qp_fetch_issued [LANE_QPS];      // 已发出取指
    reg  [15:0] qp_fetch_done [LANE_QPS];      // 已取回

    // ------------------------------------------------------------ WQE 环池（每 lane 一份）
    // 环号绑定在 QP 上：第一次取 WQE 时从空闲 FIFO 取一个空环，取回写进 {环号, 序号低 5 位}。
    // 收回由扫描器做：该 QP 取回的 WQE 全部退休（fetch_done == unacked_index，即 issued == done ==
    // unacked_index）、环上没有取指在途（ring_infl == 0）、且不在取指流水 / 主状态机处理中。
    //   ring_free_fifo：空闲环号队列（复位时装 0..WQE_RINGS-1），环数 WQE_RINGS 是 2 的幂时指针自然回绕。
    //   qp_ring / qp_ring_v：QP → 环号绑定（只在取指块里改）。
    //   ring_infl：环上在途 WQE 读个数（fire 加、写进环那拍减；不受 QP 复位影响，收回要等它归零，
    //              否则复位前发出的读读回时会写进已经换了主人的环）。
    //   qp_lease：绑环后已取走的 WQE 个数（低 WQE_LEASE_LG 位，回绕）。有人等环（ring_wait）时，
    //              持环 QP 取满 32 个就停取（qp_lease_exp），排空后交环；没人等时取满只置这一位，不卡取指。
    //   ring_wait：有空闲环的 QP 没环可取（有 QP 在等环）——只用于租期公平，不参与功能。
    reg  [WQE_RING_W-1:0] ring_free_fifo [WQE_RINGS];
    reg  [WQE_RING_W:0]   ring_free_wp, ring_free_rp;      // 多一位：满 / 空区分（计数值 = wp - rp）
    // 空闲环个数单独寄存一份（与 wp - rp 恒等）：原来在取指选择锥里做 6 位减法 + 比较，
    // 改从寄存器直接 1 级 LUT 出 any / one。
    reg  [WQE_RING_W:0]   ring_free_num;
    wire                  ring_free_any = (ring_free_num != '0);
    wire                  ring_free_one = (ring_free_num == (WQE_RING_W+1)'(1));
    wire [WQE_RING_W-1:0] ring_free_head = ring_free_fifo[ring_free_rp[WQE_RING_W-1:0]];
    reg  [WQE_RING_W-1:0] qp_ring     [LANE_QPS];
    reg  [LANE_QPS-1:0]   qp_ring_v;
    reg  [LANE_QPS-1:0]   qp_lease_exp;       // 持环且已取满租期
    reg  [WQE_LEASE_LG-1:0] qp_lease [LANE_QPS];
    reg  [6:0]            ring_infl   [WQE_RINGS];
    wire [WQE_RINGS-1:0]  ring_idle;
    genvar rgi;
    generate
        for (rgi = 0; rgi < WQE_RINGS; rgi = rgi + 1) begin : gen_ring_idle
            assign ring_idle[rgi] = (ring_infl[rgi] == 7'd0);
        end
    endgenerate
    // 等环：有 QP 有 WQE 可取（且 RTS）但自己没环（寄存一拍；只决定租期何时开始 / 是否停取）。
    // ring_block_le 只在池化配置（WQE_POOLED，QP 数 > 环数）下生效：任一 QP 等环时，取满租期的
    // 持环 QP 停止取新 WQE、排空交环。QP 数不超过环数时恒 0，与固定槽行为逐拍相同。
    reg  [LANE_QPS-1:0] ring_need_q;          // 每 QP：有 WQE 要取但没有环（寄存一拍）
    wire                ring_starved  = |ring_need_q;
    wire                ring_block_le = WQE_POOLED && ring_starved;
    // 环收回扫描器：每拍扫一个 QP（两拍流水：选 + 判、复核 + 交还）。
    //   第 1 拍（扫描指针 rscan_ptr）记下候选 {有效, QP, 环}；
    //   第 2 拍复核后归还：QP 仍是绑定该环、issued == done == unacked_index、环上无在途、且不在取指流水
    //   也不在资格位里（资格位为 0 说明它不会进第 2 级被选走）。主状态机在 REQ_IDLE 以外处理该 QP 时
    //   若它还没写回（unacked_index 尚未更新），条件自然不成立；写回之后 issued == unacked_index 才成立。
    reg  [QP_LW-1:0]      rscan_ptr;
    reg                   rscan_v;
    reg  [QP_LW-1:0]      rscan_qp;
    reg  [WQE_RING_W-1:0] rscan_ring;

    // ------------------------------------------------------------ SQ doorbell record + 空闲 epoch（sqd_*）
    // 目的：硬件忙时 provider 不敲 MMIO 门铃（每次约 150 ns，单线程小消息发包率的墙）。
    // 主机内存里每 QP 一页 record（紧跟 SQ 环，见 roce_pkg qpc_sq_dbr_en）：
    //   +0  sq_dbr：provider 每次 post 写最新 producer（普通内存写）；
    //   +64 sq_arm：硬件空闲时 DMA 写 epoch（{1, 15'd0, epoch[15:0]}，最高位恒 1，永不等于内核清零的初值）。
    // provider：写 WQE → sq_dbr = producer → mfence → 读 sq_arm；与上次见到的不同才敲门铃并记下。
    // 硬件（每 QP 一个状态机，只在 QPC dw13[0]=1 时动作）：
    //   IDLE    已写过 epoch、不读 record；任何门铃 → RUN。
    //   RUN     取指追上 producer（issued == producer）时经取指流水读一次 record（kind=record）→ RD1_WAIT；
    //           上一次 record 读带回了新 producer（sqd_early_ok）且已知未取 < SQD_EARLY_TH 时提前读（不等追上）。
    //   RD1_WAIT 读回比 producer 新 → 更新 producer、回 RUN 接着取；没有新的：已追上 → ARM_REQ，还没追上（提前读）→ 回 RUN。
    //   ARM_REQ  epoch+1，经写口写 sq_arm（请求握手 → ARM_WAIT，同时清 woken）。
    //   ARM_WAIT 等**写完成**（AXI 读写通道不保序，必须等 B 再读，读才排在写之后）→ RD2_REQ。
    //   RD2_REQ  再读一次 record（收口读）→ RD2_WAIT。
    //   RD2_WAIT 读回更新了 producer、或 woken=1（写 epoch 之后来过门铃）→ RUN；否则 → IDLE。
    // woken：门铃到达置 1、epoch 写请求握手时清 0（同拍两者都有时置 1 优先）。它是必需的：provider 看到
    //   新 epoch 才敲门铃并记下这个 epoch，此后它不再敲；若门铃的值硬件已经从 record 里读到过（producer 不变），
    //   或者门铃赶在收口读返回之前到达，单看「producer 有没有前进」会让硬件回 IDLE、provider 不再敲门铃，睡死。
    // 不丢唤醒的论证（Dekker）：provider「写 dbr; mfence; 读 arm」，硬件「写 arm; 等写完成; 读 dbr」。
    //   某次 post 读到的 arm 若是本轮新 epoch E 之前的值，则它的 dbr 写在 E 落地之前，收口读必见；
    //   若读到 E 且与记下的不同 → 敲门铃；若读到 E 且与记下的相同 → 它早先为 E 敲过门铃，那个门铃在 E 的写
    //   请求握手之后到达，woken=1，硬件不会回 IDLE。
    // producer 更新：门铃与 record 读回都按 16 位序号比较**只增不减**（原来门铃整值覆盖，多线程门铃乱序或
    //   门铃晚于 record 读回时 producer 会倒退，取指资格 issued != producer 就会去取垃圾 WQE）。
    // 与原设计稿的差别：原稿是「读回没有新的且发送已排空才写 epoch」，这里读回没有新的就写 epoch。
    //   排空条件会让 provider 在排空前的 post 不敲门铃、要等排空后再一次读往返才被发现，
    //   perftest UD（tx_depth 128、每 100 个 WR 一个完成）每轮会空出约一个读往返的链路空闲；
    //   不等排空只是每个空闲周期多一次门铃。
    localparam logic [2:0] SQD_IDLE = 3'd0, SQD_RUN = 3'd1, SQD_RD1_WAIT = 3'd2, SQD_ARM_REQ = 3'd3,
                           SQD_ARM_WAIT = 3'd4, SQD_RD2_REQ = 3'd5, SQD_RD2_WAIT = 3'd6;
    reg  [2:0]          sqd_state [LANE_QPS];
    reg  [LANE_QPS-1:0] sqd_en;              // QPC dw13[0]，QP 状态变化那拍从 qpc_last_write 锁存
    reg  [LANE_QPS-1:0] sqd_woken;
    // 本 QP 有 record 读在途（握手置 1、这个 QP 的任何读回清 0，不论状态）。在途时不发新的 record 读：
    // QP 复位前发出的读若复位后才返回，新一代可能已经进到 RD1_WAIT，没有这一位旧读回会被当成新读回接收、
    // producer 跳到上一代的值（sq_dbr 台子 test_dbr_qp_reset 种子 2 抓到）。有了它，旧读回只会在 IDLE / RUN 时到达，被忽略。
    reg  [LANE_QPS-1:0] sqd_rd_busy;
    // 提前 record 读（2026-11-30）。原来只在取指追上 producer 时读 record：这次读按序排在
    // 已发出的 WQE 读后面（约一个读往返），读回之后才能发新的 WQE 读（又一个往返），而片上环 32 槽只够 TX 消耗约 416 拍
    // （UD 1 KB，13 拍/包），provider 批量下发、硬件每次都是「追上才知道」时每次追上留下约 100 拍空档（sq_dbr 台子
    // test_sq_dbr_tput 实测，-l 16 比门铃模式慢 10%；板上 B0132 慢 8%）。现在读回带来新值后，只要已知未取的少于门限
    // 就再读一次，读往返与剩下的 WQE 读重叠。仍是每 QP 至多一个 record 读在途（sqd_rd_busy）；读回没有新的就不再提前读
    // （sqd_early_ok 清掉），等追上按原流程读——provider 停下来时不会空转读 record。
    //   sqd_near_q  ：(producer - issued) < SQD_EARLY_TH，寄存一拍。只决定要不要提前读，晚一拍只差一次读的时机，不影响正确性。
    //   sqd_cu_q    ：issued == producer，寄存一拍。RD1_WAIT 读回没有新的时：1 → ARM_REQ（与原来相同），0 → 回 RUN。
    //                晚一拍的两种情形都无害：刚追上却看成没追上 → 回 RUN，下一拍按追上再读一次再 ARM（多一个往返才空闲）；
    //                门铃刚推进 producer 却看成已追上 → ARM_REQ，门铃已置 woken，收口读后回 RUN（与原来门铃撞收口相同）。
    //   sqd_early_ok：读回带来新 producer（RD1_WAIT / RD2_WAIT）后**隔一拍**置 1（经 sqd_newrd_q）；本 QP 的 record 读握手的
    //                下一拍（fetch_fired_*，全是寄存器，不接读 ready）清 0；QP 复位清 0。握手那拍 sqd_rd_busy 已置 1，晚一拍清不会多发一次。
    //                隔一拍的原因：读回更新 producer 的那个沿 sqd_near_q 还是按更新前的 producer 算的（读回前已知未取很少，判成「近」），
    //                若 early_ok 同沿置 1，下一拍就会按这个过时的「近」再发一次读——实测（sq_dbr 台子）读回后总是立刻再读，
    //                门限形同虚设、record 读每个往返一次。隔一拍后 near_q 已按新 producer 重算。
    reg  [LANE_QPS-1:0] sqd_near_q;
    reg  [LANE_QPS-1:0] sqd_cu_q;
    reg  [LANE_QPS-1:0] sqd_newrd_q;
    reg  [LANE_QPS-1:0] sqd_early_ok;
    // 16 位序号比较：a 比 b 新（差在 1..32767）。SQ 深度 <= 4096，producer 与 issued 的差远小于 2^15。
    function automatic logic seq_newer(input [15:0] a, input [15:0] b);
        logic [15:0] d;
        d = a - b;
        seq_newer = (d != 16'd0) && !d[15];
    endfunction

    // ------------------------------------------------------------ 片上 WQE 环与 meta
    // WQE 本身是 64 B：DMA 读回的 1024 位里 WQE 在低 512 位（rd_align 从第 0 字节对齐、keep 屏蔽
    // 高位），高 512 位读口从来不取。再往下看真正被读的字段：只到 dw10（= 44 B = 352 位）——
    // dw0 opcode/flags、dw1 length、dw2 lkey、dw3 immediate、dw4-5 local addr、dw6-7 remote addr、
    // dw8 rkey、dw9 remote_qpn、dw10 remote_qkey；dw11~dw15 是保留区，req 端一个都不读。
    // 实测（QP_NUM=1024 综合）：Quartus 早就按「被读的位片」把它裁到 318 位
    // （8192 项 × 318 = 2.61 Mbit/lane ≈ 128 块 M20K），所以收窄声明**不再省 M20K**。
    // 收窄的真实收益是 wqe_write_data 那个写数据寄存器从 1024 位降到 352 位（每 lane 少 672 个
    // 触发器，也减小写使能/写数据的扇出）；声明与实际字段一致，则不再依赖综合工具的位片裁剪。
    // 环池（roce_pkg 的 WQE_RINGS）：不再每 QP 一行，而是 WQE_RINGS 个 32 槽的环，QP 取 WQE 时绑定一个，
    // 全部退休后收回（见下方「WQE 环池」）。环内仍按 SQ 序号低 5 位定址，读写形状与每 QP 固定槽相同。
    (* ramstyle = "no_rw_check,m20k" *) reg [351:0] wqe_ram  [WQE_RINGS*WQE_SLOTS];
    (* ramstyle = "no_rw_check,m20k" *) reg [47:0]  meta_ram [WQE_RINGS*WQE_SLOTS];
    // 片上 WQE 环地址 = {环号, slot[4:0]}
    localparam int WQE_ADDR_W = WQE_RING_W + 5;
    reg  [WQE_ADDR_W-1:0] ram_read_address;
    reg  [511:0] wqe_read_data;
    reg  [47:0]  meta_read_data;
    reg          meta_write_enable;
    reg  [WQE_ADDR_W-1:0] meta_write_address;
    reg  [47:0]  meta_write_data;
    reg          wqe_write_enable;
    reg  [WQE_ADDR_W-1:0] wqe_write_address;
    reg  [351:0] wqe_write_data;       // WQE 有效字段 dw0~dw10（44 B，dw11 以上不读也不存）
    // B0138 core_clk 最差路径（+0.003）：wqe_write_data 原来在取指块里「!rst && dma_read_valid」时才装，
    // dma_read_valid 由读数据 skid 的 tag 译码而来（roce_dma_arb），这个使能扇出到很宽的寄存器、跨约 140 列
    // （u_read_data_skid tag → u_arb → u_req 使能 LUT → wqe_write_data ena，末跳 2.0 ns）。
    // 改成每拍无条件跟着 dma_read_data 走、不挂复位：它只在 wqe_write_enable = 1 的那拍被 RAM 写口读，
    // 而 wqe_write_enable 只在 dma_read_valid 那拍的下一拍为 1（其余每拍清 0），那一拍装进来的正是同一拍的读数据，
    // 所以写进 wqe_ram 的内容与地址逐拍不变；tag 译码只剩写使能 / 地址 / done 这几位。
    always @(posedge clk) wqe_write_data <= dma_read_data[351:0];
    always @(posedge clk) begin
        if (wqe_write_enable)  wqe_ram[wqe_write_address]   <= wqe_write_data;   // WQE 只存 dw0~dw10（44 B）
        if (meta_write_enable) meta_ram[meta_write_address] <= meta_write_data;
    end
    // 读口单独一个 always：B6458 起读地址要在 TX_ADDRESS 那一拍**组合**给出（见下方
    // 「取包读口」），所以读进程必须放在 qp_lidx / tx_index / state 声明之后。
    // 读写分成两个进程不影响推断结果：仍是单读口 + 单写口、同沿读写取旧值（与原来在同一个
    // always 里写 read/write 的语义逐拍相同），ramstyle = "no_rw_check,m20k" 不变。

    // 取指在途 FIFO：记录每个读回拍属于哪个 QP（读数据按序返回）
    // 存的是 **lane 局部**下标（QP_LW 位），因为下游 qp_fetch_done / qp_fetch_issued
    // 都是 LANE_QPS 项。原来是 QP_W 位；QP_NUM=128 时拼进 WQE_ADDR_W=QP_LW+5=10 位会被截断，
    // 且 qp_fetch_done[fetch_owner_qp] 会用全局号索引 32 项阵列（静默回绕）。
    // 最高位 = 这次读是 SQ doorbell record（不是 WQE）：读回不写片上环、不推进 qp_fetch_done。
    // QP 字段固定留 16 位（目标 QP 65536），不随 QP_LW 变——以前写 QP_LW 位，扩 QP 时这个 FIFO
    // 的位段会跟着漂，读回侧一旦忘了跟着改就静默串 QP。落盘仍取 [QP_LW-1:0] 索引 lane 阵列。
    // 环池：条目再带上这次读要写进的环号（握手时的绑定），读回直接按它写，不再回头查 QP 的绑定——
    // 读在途期间 QP 被复位、环被换掉也写不到别的环上（环在读回落地前不会被收回，见 ring_infl）。
    localparam int FETCH_OWNER_QP_W = 16;
    reg  [FETCH_OWNER_QP_W+WQE_RING_W:0] fetch_owner_fifo [64];
    reg  [6:0]  fetch_owner_write_pointer, fetch_owner_read_pointer;
    // owner FIFO 的「可装第 3 级」判据（2026-11-28 修，sq_dbr 台子发现的老缺陷）。
    // 原来是组合的 (wp - rp) < 64，只数已握手的项，漏了第 3 级里还没握手的那一个：占用 63 时第 3 级握手、
    // 同拍 fetch_move 再装一个（63 < 64），它随后握手（握手不看本判据）→ 占用 65，覆盖最老一项，
    // 那次读回被记到别的 QP 名下（WQE 串到别的 QP 的片上环、本 QP 跳号）。在途 WQE 读超过 64 个才会触发
    // （读往返约 1 µs、同 lane 多 QP 连续取指时可以达到）。
    // 现在寄存一拍：判据晚 1 拍，占用每拍最多 +1，再加第 3 级那一个，所以门限取 62，最多 64 项不溢出。
    // 顺带把 7 位减法从 fetch_move（读 ready 握手环上）的组合路径里拿掉。
    reg         fetch_owner_ready_q;
    always @(posedge clk)
        fetch_owner_ready_q <= !rst && ((fetch_owner_write_pointer - fetch_owner_read_pointer) < 7'd62);
    wire        fetch_owner_ready = fetch_owner_ready_q;
    wire [FETCH_OWNER_QP_W+WQE_RING_W:0] fetch_owner_entry = fetch_owner_fifo[fetch_owner_read_pointer[5:0]];
    wire [FETCH_OWNER_QP_W-1:0] fetch_owner_qp_field = fetch_owner_entry[FETCH_OWNER_QP_W-1:0];
    wire [QP_LW-1:0] fetch_owner_qp    = fetch_owner_qp_field[QP_LW-1:0];   // lane 局部号，索引用
    wire [WQE_RING_W-1:0] fetch_owner_ring = fetch_owner_entry[FETCH_OWNER_QP_W +: WQE_RING_W];
    wire             fetch_owner_dbr   = fetch_owner_entry[FETCH_OWNER_QP_W+WQE_RING_W];

    // ------------------------------------------------------------ 取指 / 发送候选共用
    // 候选向量全部降到 lane 局部域（LANE_QPS=32 位），全局 QP_NUM=128 位只在端口上。
    // 局部下标 i 对应全局 QP = (i << LANE_BITS) | LANE_ID，是**编译期常量**，
    // 所以这里的 generate 全是连线，不产生逻辑级。
    // LANE_IDX 挪到文件前面（置错 / CNP 事件拼全局下标要用）。
    wire [LANE_QPS-1:0] qp_is_rts;
    genvar rts_gen;
    generate
        for (rts_gen = 0; rts_gen < LANE_QPS; rts_gen = rts_gen + 1) begin : gen_qp_is_rts
            assign qp_is_rts[rts_gen] = (qp_state_l[rts_gen*3 +: 3] == QPS_RTS);   // 本 lane 向量
        end
    endgenerate

    // round-robin 选择：从 start 往上找第一个置位的下标，找不到再从 0 往上找。
    // 与原来「candidate 倒序扫、qp = (rr + candidate) % N、后写覆盖」的选择结果逐位相同。
    // 宽度从 QP_NUM(128) 降到 LANE_QPS(32)——128 位变址移位 + 双 128 位优先编码是
    // 约 15 级 LUT，在 core 250 MHz（B6439 slack 已 −0.09）上不可接受；32 位约 5 级。
    function automatic [QP_LW:0] rr_pick(input [LANE_QPS-1:0] cand, input [QP_LW-1:0] start);
        logic [LANE_QPS-1:0] upper;
        logic                found_upper, found_any;
        logic [QP_LW-1:0]    index_upper, index_any;
        // 按位常数比较（i >= start）：原式 (1<<start)-1 的移位 + 32 位减法有一条
        // carry 链；这里每位是 5 位 start 的常数比较 + cand，一级 LUT6。
        for (int i = 0; i < LANE_QPS; i++)
            upper[i] = cand[i] && (QP_LW'(i) >= start);
        found_upper = 1'b0;  index_upper = '0;
        found_any   = 1'b0;  index_any   = '0;
        for (int i = LANE_QPS - 1; i >= 0; i--) begin
            if (upper[i]) begin found_upper = 1'b1; index_upper = QP_LW'(i); end
            if (cand[i])  begin found_any   = 1'b1; index_any   = QP_LW'(i); end
        end
        rr_pick = {found_any, found_upper ? index_upper : index_any};
    endfunction

    // ------------------------------------------------------------ 取指（B6417：三级流水）
    // 历史：B6409 把「选路 → QPC 读出 → 基址加法」拆成两级；B6416（250 MHz）这里仍是 u_req 内部
    // 最大的违例族（REQ_REQ 5308 条，最差 −0.563）：
    //   fetch_round_robin → (rr+candidate)%16 变址 → 16 路 qp_fetch_issued/qp_sq_producer/
    //   qp_unacked_index 选路 + 16 位减法比较 → 优先链 → fetch_pick → QPC 选路 + 基址加法 → 寄存器。
    // 现在三级：
    //   第 1 级 fetch_eligible_q[qp]：每 QP 按**常量下标**并行算「有未取 WQE 且片上环有空槽」并寄存；
    //   第 2 级 fetch_sel_*        ：资格位 & RTS & ~在途掩码 → rr_pick → 寄存选中的 QP；
    //   第 3 级 fetch_req_*        ：按**寄存器** fetch_sel_qp 读 QPC、算 WQE 地址，寄存后直接驱动 DMA。
    //
    // 正确性（资格位比真实状态晚 1 拍，必须保证同一 WQE 不被取两遍）：
    //   qp_fetch_issued 只在 fetch_fire 时对 fetch_req_qp 自增。某 QP 在
    //     a) 处于第 2 级（fetch_sel_valid && fetch_sel_qp == qp），
    //     b) 处于第 3 级（fetch_req_valid && fetch_req_qp == qp），
    //     c) 上一拍刚握手（fetch_fired_d && fetch_fired_qp_d == qp，自增尚未反映进资格位）
    //   这三种情况下都从候选里排除，所以被选中时它的 issued 已经稳定且资格位已反映最新值；
    //   第 3 级装载时读的 qp_fetch_issued[fetch_sel_qp] 也就是该 QP 当前真实的下一个 WQE。
    //   其余输入的滞后都是保守的：producer 只增（门铃）、unacked_index 只增（退休），
    //   晚 1 拍只会晚 1 拍发现可取；QP 被复位/置错时 qp_is_rts 是当拍值，直接挡住。
    // 代价：单 QP 连续取指 4 拍一个 WQE（原来 2 拍），多 QP 交错时仍可每拍一个。
    //   每个 WQE 至少一包、每包 ≥ 9 拍，取指不在关键路径上。
    reg  [QP_LW-1:0] fetch_round_robin;
    reg  [LANE_QPS-1:0] fetch_eligible_q;
    reg  [LANE_QPS-1:0] fetch_dbr_q;        // 被第 3 级装载时发 record 读：功能开（sqd_en）且没有可取的 WQE
    reg         fetch_sel_valid;
    reg  [QP_LW-1:0] fetch_sel_qp;          // lane 局部索引（全局 = {qp, LANE_IDX}）
    reg         fetch_req_valid;
    reg  [QP_LW-1:0] fetch_req_qp;
    reg  [63:0] fetch_req_address;
    reg         fetch_req_dbr;              // 第 3 级这次读是 SQ doorbell record
    reg  [WQE_RING_W-1:0] fetch_req_ring;   // 第 3 级这次 WQE 读的环号（fire 时记进 owner FIFO）
    reg         fetch_fired_d;
    reg  [QP_LW-1:0] fetch_fired_qp_d;
    reg         fetch_fired_dbr_d;
    reg  [51:0] fetch_fired_page_d;          // 刚握手的那次读的页号（record 读时记进 qp_sqdpg_ram）

    // record 读的资格（sqd_*）：RUN 且已追上 producer、或 RD2_REQ（收口读），且本 QP 没有 record 读在途。
    // 与 WQE 资格共用同一个 issued/producer 等值比较；sqd_en / sqd_rd_busy / 状态 3 位都是寄存器，
    // 可以先与比较并行合成两项，最后的与或仍是一级。
    // fetch_dbr_q：第 3 级的读类型。必须带 sqd_en——功能关的 QP 在第 2 级时被 RESET（issued / producer 清零，
    // WQE 资格变 0），若类型只按「没有 WQE 资格」定，它会被当成 record 读，而内核没给这种 QP 分配 record 页，
    // 地址落在 SQ 环分配区之外（sq_dbr 台子 test_dbr_off_reset_st2）。
    // 带上 sqd_en 后功能关的 QP 永远读 WQE（复位后读环内槽 0，与门铃时代相同）。sqd_en 是寄存器，
    // 并进 WQE 资格最后那一级 LUT（!=、<32 两项 → 再加一个输入），不加级。
    // 提前 record 读：sqd_early_want 只由寄存器组成（state / early_ok / near_q / rd_busy），在比较器之外先合成，
    // 并进两个 D 端最后那一级 LUT——资格多一项「RUN 且 early」、类型多一项「或 early」，不进 16 位比较的进位链。
    // 类型按 fetch_dbr_q 定：没有可取的 WQE，或者要提前读（这时即使有可取的 WQE 也先发这一次 record 读，
    // 之后 sqd_rd_busy 置 1，WQE 读照常继续；单 QP 取指每 5 拍一个读，多插一个读只占 5 拍的取指带宽）。
    wire [LANE_QPS-1:0] sqd_early_want;
    genvar sqd_ew;
    generate
        for (sqd_ew = 0; sqd_ew < LANE_QPS; sqd_ew = sqd_ew + 1) begin : gen_sqd_early
            assign sqd_early_want[sqd_ew] = !sqd_rd_busy[sqd_ew] && (sqd_state[sqd_ew] == SQD_RUN) &&
                                            sqd_early_ok[sqd_ew] && sqd_near_q[sqd_ew];
        end
    endgenerate
    always @(posedge clk) begin
        if (rst) begin
            fetch_eligible_q <= '0;
            fetch_dbr_q      <= '0;
            sqd_near_q       <= '0;
            sqd_cu_q         <= '0;
            ring_need_q      <= '0;
        end else
            for (int lq = 0; lq < LANE_QPS; lq++) begin
                // WQE 可取：与原来相同。环池加一项「有环，或有空闲环可绑，且（有 QP 等环时）没取满租期」——
                // 环不够时只背压取指；有人等环时取满租期的 QP 停取（qp_lease_exp），排空后由扫描器收回交环。
                fetch_eligible_q[lq] <= (((qp_fetch_issued[lq] != qp_sq_producer[lq]) &&
                                          ((qp_fetch_issued[lq] - qp_unacked_index[lq]) < 16'(WQE_SLOTS))) &&
                                         ((qp_ring_v[lq] || ring_free_any) &&
                                          !(ring_block_le && qp_ring_v[lq] && qp_lease_exp[lq]))) ||
                                        (sqd_en[lq] && !sqd_rd_busy[lq] &&
                                         (((sqd_state[lq] == SQD_RUN) && (qp_fetch_issued[lq] == qp_sq_producer[lq])) ||
                                          (sqd_state[lq] == SQD_RD2_REQ))) ||
                                        (sqd_en[lq] && sqd_early_want[lq]);
                fetch_dbr_q[lq]      <= sqd_en[lq] &&
                                        (!((qp_fetch_issued[lq] != qp_sq_producer[lq]) &&
                                           ((qp_fetch_issued[lq] - qp_unacked_index[lq]) < 16'(WQE_SLOTS))) ||
                                         sqd_early_want[lq]);
                sqd_cu_q[lq]         <= (qp_fetch_issued[lq] == qp_sq_producer[lq]);
                sqd_near_q[lq]       <= ((qp_sq_producer[lq] - qp_fetch_issued[lq]) < 16'(SQD_EARLY_TH));
                ring_need_q[lq]      <= (qp_fetch_issued[lq] != qp_sq_producer[lq]) && !qp_ring_v[lq] &&
                                        qp_is_rts[lq];
            end
    end

    // 掩码在 lane 局部域做（32 位变址移位约 3 级），不再对 128 位做
    wire [LANE_QPS-1:0] fetch_busy = (fetch_sel_valid ? (LANE_QPS'(1) << fetch_sel_qp)     : LANE_QPS'(0)) |
                                     (fetch_req_valid ? (LANE_QPS'(1) << fetch_req_qp)     : LANE_QPS'(0)) |
                                     (fetch_fired_d   ? (LANE_QPS'(1) << fetch_fired_qp_d) : LANE_QPS'(0));

    // 取指的 QPC 走读口 1（原来是 qpc 扁平总线按 fetch_sel_qp 做 512 位 × QP_NUM 选 1，
    // 改寄存读时去掉的三处组合选路之一）。地址是寄存器 fetch_sel_qp，数据在它装进第 2 级的**下一拍**才
    // 对得上，fetch_qpc_ok 同时排除「读那一沿正好有 QPC 写入」（同沿读写结果未定义）。
    // 代价：第 2 级至少停 2 拍——单 QP 取指 4 → 5 拍/WQE、多 QP 交错 1 → 2 拍/WQE；
    // 每个 WQE 至少一包、每包 ≥ 9 拍，取指仍不在关键路径上（test_tx_path_profile 复测）。
    // 按 lane 缩容的铁律：**读口地址与回传地址都是全局 QP 号**，局部索引只在内部用（{local,LANE_IDX} 拼接）。
    assign       qpc_rd1_addr   = 16'({fetch_sel_qp, LANE_IDX});
    wire [511:0] fetch_qpc      = {qpc_rd1_data, 3'd0};      // state 位不参与地址计算
    wire         fetch_qpc_ok   = qpc_rd1_fresh && (qpc_rd1_addr_q[QP_W-1:0] == {fetch_sel_qp, LANE_IDX});
    // WQE 读：sq_base + (issued mod 深度) * 64；record 读：sq_base + max(64 << sq_lg, 4096)。
    // 偏移的每一位都只是 {dbr, issued 对应位, sq_lg[3:0]} 的函数（6 输入，一级 LUT，与原来的
    // 「issued 位 & 深度掩码」同级），加法器与 qp_fetch_issued 的选路都不变，所以第 3 级不加逻辑级。
    // dbr 来自 fetch_dbr_q[fetch_sel_qp]（寄存器按寄存的下标选，与 qp_fetch_issued[fetch_sel_qp] 并行）。
    function automatic [63:0] fetch_sq_address(input [511:0] qpc_ctx, input [15:0] issued, input dbr);
        logic [3:0]  lg;
        logic [21:0] off_wqe, off_dbr;
        lg      = qpc_sq_lg(qpc_ctx);
        off_wqe = {issued & ((16'd1 << lg) - 16'd1), 6'd0};
        off_dbr = (lg <= 4'd6) ? 22'h1000 : (22'd64 << lg);
        fetch_sq_address = qpc_sq_base(qpc_ctx) + {42'd0, dbr ? off_dbr : off_wqe};
    endfunction

    wire        fetch_fire     = fetch_req_valid && dma_read_request_ready;
    // 第 3 级这次读的环号：QP 已持环直接用；没有环且是 WQE 读（record 读不占环）就用空闲 FIFO 的头，
    // move 时绑定（下面的取指块同拍把 ring_free_rp 推进一格、qp_ring_v/qp_ring 更新）。
    // 资格位晚 1 拍：第 2 级选中的时候还有空闲环、到 move 时可能已被别的 QP 绑走（同拍只可能绑一个，
    // 但上一拍可能已被绑掉）。所以绑环的 move 要求 ring_free_any 当拍仍为真，没有就停在原地等下一拍。
    // need_ring 向量先算好：fetch_sel_bind 就是需要绑环的 QP 才要装的环，直接 32:1 选一位
    // （原来分别选 qp_ring_v / fetch_dbr_q 再与，多级 mux）。
    wire [LANE_QPS-1:0] fetch_need_ring;
    genvar fr_need_g;
    generate
        for (fr_need_g = 0; fr_need_g < LANE_QPS; fr_need_g = fr_need_g + 1) begin : gen_fetch_need_ring
            assign fetch_need_ring[fr_need_g] = !qp_ring_v[fr_need_g] && !fetch_dbr_q[fr_need_g];
        end
    endgenerate
    wire        fetch_sel_bind = fetch_need_ring[fetch_sel_qp];
    wire [WQE_RING_W-1:0] fetch_sel_ring = qp_ring_v[fetch_sel_qp] ? qp_ring[fetch_sel_qp] : ring_free_head;
    wire        fetch_move_ok  = fetch_sel_valid && fetch_owner_ready && fetch_qpc_ok &&
                                 (!fetch_req_valid || dma_read_request_ready);
    wire        fetch_move     = fetch_move_ok && (!fetch_sel_bind || ring_free_any);
    // 环池：绑环的 move 在本拍消耗空闲 FIFO 头。候选掩码挡住「需要绑环、但本拍 move 之后
    // 就没有空闲环了」的 QP，免得它占住第 2 级干等；真正无环可绑时取指资格里的
    // (qp_ring_v || ring_free_any) 已经把它挡住（背压，不丢）。
    // 绑环并消耗最后一个空闲环：fetch_move_ok && fetch_sel_bind && ring_free_one
    // （ring_free_one 蕴含 ring_free_any，原式里的 ring_free_any 项已并入）。
    wire        fetch_bind_go = fetch_move_ok && fetch_sel_bind && ring_free_any;
    wire        ring_free_after_move = ring_free_any &&
                                       !(fetch_move_ok && fetch_sel_bind && ring_free_one);
    wire [LANE_QPS-1:0] fetch_candidates = fetch_eligible_q & qp_is_rts & ~fetch_busy &
                                           (~fetch_need_ring | {LANE_QPS{ring_free_after_move}});
    wire        fetch_any;
    wire [QP_LW-1:0] fetch_pick;
    assign {fetch_any, fetch_pick} = rr_pick(fetch_candidates, fetch_round_robin);
    wire        fetch_sel_load = fetch_any && (!fetch_sel_valid || fetch_move);

    assign dma_read_request_valid = fetch_req_valid;
    assign dma_read_request_address  = fetch_req_address;
    assign dma_read_request_page1 = fetch_req_address + 64'd4096;
    assign dma_read_request_length   = 13'd64;
    assign dma_read_ready = 1'b1;

    always @(posedge clk) begin
        if (rst) begin
            fetch_sel_valid   <= 1'b0;
            fetch_sel_qp      <= {QP_LW{1'b0}};
            fetch_req_valid   <= 1'b0;
            fetch_req_qp      <= {QP_LW{1'b0}};
            fetch_req_address <= 64'd0;
            fetch_req_dbr     <= 1'b0;
            fetch_fired_d     <= 1'b0;
            fetch_fired_qp_d  <= {QP_LW{1'b0}};
            fetch_fired_dbr_d <= 1'b0;
            fetch_req_ring    <= {WQE_RING_W{1'b0}};
        end else begin
            fetch_fired_d      <= fetch_fire;
            fetch_fired_qp_d   <= fetch_req_qp;
            fetch_fired_dbr_d  <= fetch_req_dbr;
            fetch_fired_page_d <= fetch_req_address[63:12];
            // 第 3 级：fetch_move 时装上第 2 级的 QP（同拍旧请求若握手，move 的条件已包含 ready）。
            // kind 在这里按当前的 fetch_dbr_q 定：第 2 级按 record 读选中的 QP，若这期间门铃让它有了
            // 可取的 WQE（fetch_dbr_q 变 0，且 WQE 资格在本 QP 握手前只增不减），就直接取 WQE；
            // 功能开且没有可取的 WQE 时发 record 读——多一次读无害（读回按序号比较，旧值不生效）。
            // 功能关的 QP fetch_dbr_q 恒 0：第 2 级期间被 RESET 也只读 WQE（环内槽 0），不读 record。
            if (fetch_move) begin
                fetch_req_valid   <= 1'b1;
                fetch_req_qp      <= fetch_sel_qp;
                fetch_req_dbr     <= fetch_dbr_q[fetch_sel_qp];
                fetch_req_address <= fetch_sq_address(fetch_qpc, qp_fetch_issued[fetch_sel_qp],
                                                      fetch_dbr_q[fetch_sel_qp]);
                fetch_req_ring    <= fetch_sel_ring;   // 环号与请求一起进第 3 级（fire 时记进 owner FIFO）
            end else if (fetch_fire) begin
                fetch_req_valid   <= 1'b0;
            end
            // 第 2 级
            if (fetch_sel_load) begin
                fetch_sel_valid <= 1'b1;
                fetch_sel_qp    <= fetch_pick;
            end else if (fetch_move) begin
                fetch_sel_valid <= 1'b0;
            end
        end
    end

    // ------------------------------------------------------------ producer 更新（门铃 / record 读回）
    // 两路都先寄存一拍，再每 QP 按常量下标并行比较（只增不减）。门铃因此晚 1 拍生效（4 ns，对 µs 级的
    // 门铃 → 取指 → 派发无影响）；好处是比较器的输入全是寄存器，不进门铃 / DMA 读数据的组合路径。
    // 同拍两路命中同一 QP 时取较新的那个（sqd_db_beats_rd 由原始输入算好寄存，每 QP 只剩 2 选 1）。
    reg              sqd_db_v, sqd_rd_v;
    reg  [QP_LW-1:0] sqd_db_qp, sqd_rd_qp;
    reg  [15:0]      sqd_db_val, sqd_rd_val;
    reg              sqd_db_beats_rd;
    always @(posedge clk) begin
        sqd_db_v        <= !rst && doorbell_sq_valid;
        sqd_db_qp       <= doorbell_data[QP_W-1:LANE_BITS];   // 门铃 [7:0] = qp_idx（取 lane 局部位；roce_engine 的 owns_doorbell_qp 保证只到属主 lane）
        sqd_db_val      <= doorbell_data[31:16];
        sqd_rd_v        <= !rst && dma_read_valid && fetch_owner_dbr;
        sqd_rd_qp       <= fetch_owner_qp;
        sqd_rd_val      <= dma_read_data[15:0];              // sq_dbr 在 record 页 +0（小端 32 位，低 16 位即序号）
        sqd_db_beats_rd <= seq_newer(doorbell_data[31:16], dma_read_data[15:0]);
    end
    // 空闲 epoch 写口送来的事件（见下方「空闲 epoch 写」，都是寄存器）
    reg              sqd_go_q, sqd_done_q;
    reg  [QP_LW-1:0] sqd_go_qp_q, sqd_done_qp_q;
    // 每 QP 的事件（常量下标展开，纯组合；输入全是寄存器，只有 fire_rec 带 fetch_fire）
    wire [LANE_QPS-1:0] sqd_hit_db, sqd_rd_ret, sqd_hit_rd, sqd_upd, sqd_fire_rec, sqd_go, sqd_done;
    wire [LANE_QPS-1:0] sqd_fired_rec_d;   // 本 QP 的 record 读上一拍握手（全是寄存器，清 sqd_early_ok 用）
    wire [15:0]         sqd_cand [LANE_QPS];
    genvar sqd_gen;
    generate
        for (sqd_gen = 0; sqd_gen < LANE_QPS; sqd_gen = sqd_gen + 1) begin : gen_sqd
            assign sqd_hit_db[sqd_gen]   = sqd_db_v && (sqd_db_qp == QP_LW'(sqd_gen));
            assign sqd_rd_ret[sqd_gen]   = sqd_rd_v && (sqd_rd_qp == QP_LW'(sqd_gen));
            assign sqd_hit_rd[sqd_gen]   = sqd_rd_ret[sqd_gen] &&
                                           ((sqd_state[sqd_gen] == SQD_RD1_WAIT) || (sqd_state[sqd_gen] == SQD_RD2_WAIT));
            // 门铃值、读回值各自与 producer 比较（两个 16 位减法器并行），二选一放在比较之后：
            // 进位链前面只有寄存器，不串「命中判断 → 2 选 1」两级。与「先选 cand 再比较」逐位等价：
            // use_db 时 upd = newer_db；否则 cand 是读回值，命中只可能来自 hit_rd。
            wire sqd_newer_db = seq_newer(sqd_db_val, qp_sq_producer[sqd_gen]);
            wire sqd_newer_rd = seq_newer(sqd_rd_val, qp_sq_producer[sqd_gen]);
            wire sqd_use_db   = sqd_hit_db[sqd_gen] && (!sqd_hit_rd[sqd_gen] || sqd_db_beats_rd);
            assign sqd_cand[sqd_gen]     = sqd_use_db ? sqd_db_val : sqd_rd_val;
            assign sqd_upd[sqd_gen]      = sqd_use_db ? sqd_newer_db : (sqd_hit_rd[sqd_gen] && sqd_newer_rd);
            assign sqd_fire_rec[sqd_gen] = fetch_fire && fetch_req_dbr && (fetch_req_qp == QP_LW'(sqd_gen));
            assign sqd_fired_rec_d[sqd_gen] = fetch_fired_d && fetch_fired_dbr_d && (fetch_fired_qp_d == QP_LW'(sqd_gen));
            assign sqd_go[sqd_gen]       = sqd_go_q   && (sqd_go_qp_q   == QP_LW'(sqd_gen));
            assign sqd_done[sqd_gen]     = sqd_done_q && (sqd_done_qp_q == QP_LW'(sqd_gen));
        end
    endgenerate

    always @(posedge clk) begin
        wqe_write_enable <= 1'b0;
        if (rst) begin
            fetch_round_robin    <= '0;
            fetch_owner_write_pointer <= '0;
            fetch_owner_read_pointer <= '0;
            // 取指三兄弟只在本块里驱动（门铃写 producer、取指自增 issued、取回自增 done），
            // 所以清零也必须留在这里。主状态机块里再清一次会触发 Quartus
            //   Error (13264): Can't resolve multiple constant drivers
            // ——2026-10-25 B6371 首次编译就栽在这上面。sqd_state / sqd_en / sqd_woken 同理只在本块驱动。
            for (int lq = 0; lq < LANE_QPS; lq++) begin
                qp_sq_producer[lq]  <= 16'd0;
                qp_fetch_issued[lq] <= 16'd0;
                qp_fetch_done[lq]   <= 16'd0;
                sqd_state[lq]       <= SQD_IDLE;
            end
            sqd_en       <= '0;
            sqd_woken    <= '0;
            sqd_rd_busy  <= '0;
            sqd_early_ok <= '0;
            sqd_newrd_q  <= '0;
        end else begin
            if (fetch_fire) begin
                // 握手在第三级完成：owner 记录发给 DMA 的那个 QP，自增它的 issued。
                // round-robin 也在这里推进。下一拍该 QP 由 fetch_fired_d 挡住（资格位还是自增前的），
                // 再下一拍资格位已按自增后的 issued 重算。
                // record 读不推进 issued（它不占片上环的槽），owner 里记 kind 位。
                fetch_owner_fifo[fetch_owner_write_pointer[5:0]] <=
                    {fetch_req_dbr, fetch_req_ring, FETCH_OWNER_QP_W'(fetch_req_qp)};
                fetch_owner_write_pointer <= fetch_owner_write_pointer + 7'd1;
                if (!fetch_req_dbr)
                    qp_fetch_issued[fetch_req_qp] <= qp_fetch_issued[fetch_req_qp] + 16'd1;
                fetch_round_robin <= fetch_req_qp + QP_LW'(1);
            end
            if (dma_read_valid) begin
                // 写数据 wqe_write_data 在下面单独的 always 里每拍无条件装；只有写使能与 done 看 kind
                wqe_write_enable       <= !fetch_owner_dbr;
                wqe_write_address       <= {fetch_owner_ring, qp_fetch_done[fetch_owner_qp][4:0]};
                if (!fetch_owner_dbr)
                    qp_fetch_done[fetch_owner_qp]    <= qp_fetch_done[fetch_owner_qp] + 16'd1;
                fetch_owner_read_pointer       <= fetch_owner_read_pointer + 7'd1;
            end
            // producer 与 SQ doorbell record 状态机（每 QP 常量下标并行）
            for (int lq = 0; lq < LANE_QPS; lq++) begin
                if (sqd_upd[lq]) qp_sq_producer[lq] <= sqd_cand[lq];
                if (sqd_en[lq]) begin
                    case (sqd_state[lq])
                        SQD_IDLE:     if (sqd_hit_db[lq])   sqd_state[lq] <= SQD_RUN;
                        SQD_RUN:      if (sqd_fire_rec[lq]) sqd_state[lq] <= SQD_RD1_WAIT;
                        SQD_RD1_WAIT: if (sqd_hit_rd[lq])   sqd_state[lq] <= (sqd_upd[lq] || !sqd_cu_q[lq]) ? SQD_RUN : SQD_ARM_REQ;
                        SQD_ARM_REQ:  if (sqd_go[lq])       sqd_state[lq] <= SQD_ARM_WAIT;
                        SQD_ARM_WAIT: if (sqd_done[lq])     sqd_state[lq] <= SQD_RD2_REQ;
                        SQD_RD2_REQ:  if (sqd_fire_rec[lq]) sqd_state[lq] <= SQD_RD2_WAIT;
                        SQD_RD2_WAIT: if (sqd_hit_rd[lq])
                                          sqd_state[lq] <= (sqd_upd[lq] || sqd_woken[lq] || sqd_hit_db[lq]) ? SQD_RUN : SQD_IDLE;
                        default:                            sqd_state[lq] <= SQD_IDLE;
                    endcase
                end
                if (sqd_hit_db[lq])  sqd_woken[lq] <= 1'b1;
                else if (sqd_go[lq]) sqd_woken[lq] <= 1'b0;
                // 同一 QP 同时至多一个 record 读在途，握手与读回不会同拍（不随 QP 复位清）
                if (sqd_fire_rec[lq])    sqd_rd_busy[lq] <= 1'b1;
                else if (sqd_rd_ret[lq]) sqd_rd_busy[lq] <= 1'b0;
                sqd_newrd_q[lq] <= sqd_hit_rd[lq] && sqd_upd[lq];
                if (sqd_newrd_q[lq])          sqd_early_ok[lq] <= 1'b1;
                else if (sqd_fired_rec_d[lq]) sqd_early_ok[lq] <= 1'b0;
            end
        end
        // 只遍历本 lane 的 32 项。全局号 = (lq << LANE_BITS) | LANE_ID 是**常量表达式**，
        // 对全局总线 qp_state_change / qp_state_i 的切片因此保持静态（不产生变址逻辑）。
        for (int lq = 0; lq < LANE_QPS; lq++) begin
            if (qsc_l[lq] &&
                qp_state_l[lq*3 +: 3] <= QPS_INIT) begin
                qp_sq_producer[lq] <= 16'd0;
                qp_fetch_issued[lq] <= 16'd0;
                qp_fetch_done[lq] <= 16'd0;
                sqd_state[lq] <= SQD_IDLE;
                sqd_woken[lq] <= 1'b0;
                sqd_early_ok[lq] <= 1'b0;
                sqd_newrd_q[lq]  <= 1'b0;
            end
            // dw13[0] 在每次状态变化时重新锁存（内核每次 modify_qp 都整项写 QPC，dw13 随影子 QPC 保持）
            if (qsc_l[lq])
                sqd_en[lq] <= qpc_sq_dbr_en(qpc_last_write);
        end
    end

    // ------------------------------------------------------------ 空闲 epoch 写（SQ doorbell record）
    // 每 QP 同时至多一个 epoch 写在途（sqd_arm_busy）；写完成按序，在途 QP 号记在 sqd_aw_fifo。
    // 选哪个 QP 只看寄存的 sqd_arm_pend_q；请求握手后的两拍（sqd_go_q / sqd_go_d）不选新的——
    // 那两拍 sqd_arm_pend_q 还是握手前的状态（状态机在 sqd_go_q 那拍才转到 ARM_WAIT）。
    // record 页号在 record 读握手的下一拍记进 qp_sqdpg_ram（ARM_REQ 一定在本 QP 的一次 record 读之后）。
    // epoch 不随 QP 复位清零（只在全局复位清）：QP 号被新 QP 复用时，旧值落地也不会与新值撞上。
    // sqd_page_mem / sqd_epoch 已搬进两块 M20K（每项只有「选中时读一次、握手后写一次」，
    //   不像 rty 组那样每拍被 lane 宽逻辑并行读）。两块分开是因为写口不同：
    //     page  组 52 位：record 读回那一拍整字写，ARM 请求那一拍读出拼 arm 写地址；原实现不复位，无有效位。
    //     epoch 组 16 位：全局复位清 0（用有效位 qpr_sqde_init 代替扫内容），握手记账那一拍读—改—写 +1。
    //   读口在「选中 QP」的前一拍发 sqd_aw_cand（选中拍 sqd_aw_qp 就是它），选中拍直接得到两项，
    //   请求/数据都在选中拍那一沿装，**不增加拍数**。选中拍把 epoch 锁进 sqd_epoch_pick_q（page 走 sqd_page_q 直用），供握手的下一拍写回。
    localparam int QPR_SQDPG_W = 52;
    (* ramstyle = "no_rw_check,m20k" *) reg [QPR_SQDPG_W-1:0] qp_sqdpg_ram [LANE_QPS];
    (* ramstyle = "no_rw_check,m20k" *) reg [15:0]             qp_sqdep_ram [LANE_QPS];
    reg  [LANE_QPS-1:0]  qpr_sqde_init;        // epoch 组「写过」有效位（复位值 0）
    reg  [LANE_QPS-1:0]  sqd_arm_busy;
    reg  [LANE_QPS-1:0]  sqd_arm_pend_q;
    reg                  sqd_aw_pick;          // 已选中，下一拍装请求
    reg  [QP_LW-1:0]     sqd_aw_qp;
    reg                  sqd_go_d;
    reg  [QP_LW-1:0]     sqd_aw_fifo [LANE_QPS];
    reg  [QP_LW:0]       sqd_aw_wp, sqd_aw_rp;
    wire                 sqd_aw_nonempty = (sqd_aw_wp != sqd_aw_rp);
    wire [QP_LW-1:0]     sqd_aw_head     = sqd_aw_fifo[sqd_aw_rp[QP_LW-1:0]];
    assign arm_write_request_length = 13'd4;
    assign arm_write_busy = sqd_aw_pick || arm_write_request_valid || arm_write_valid || sqd_aw_nonempty;
    // 最低位优先：每 QP 两次 epoch 写之间至少隔一次写完成 + 两次 record 读，饿不死
    function automatic [QP_LW:0] lowest_set(input [LANE_QPS-1:0] v);
        lowest_set = '0;
        for (int i = LANE_QPS - 1; i >= 0; i--)
            if (v[i]) lowest_set = {1'b1, QP_LW'(i)};
    endfunction
    wire [QP_LW:0] sqd_aw_cand = lowest_set(sqd_arm_pend_q);

    // 读口：选中拍 sqd_aw_qp，其余拍预读 sqd_aw_cand（二者在选中拍相等）。epoch 读出时按有效位恢复复位值 0。
    wire [QP_LW-1:0] sqd_rd_a = sqd_aw_pick ? sqd_aw_qp : sqd_aw_cand[QP_LW-1:0];
    reg  [51:0]      sqd_page_q;        // 寄存读：上一拍地址的数据（选中拍即为 sqd_aw_qp 的）
    reg  [15:0]      sqd_epoch_q;
    reg  [15:0]      sqd_epoch_pick_q;
    always @(posedge clk) begin
        sqd_page_q  <= qp_sqdpg_ram[sqd_rd_a];
        sqd_epoch_q <= qpr_sqde_init[sqd_rd_a] ? qp_sqdep_ram[sqd_rd_a] : 16'd0;
        if (sqd_aw_pick) sqd_epoch_pick_q <= sqd_epoch_q;   // page 走 sqd_page_q 直用，不锁存
    end

    always @(posedge clk) begin
        if (fetch_fired_d && fetch_fired_dbr_d)
            qp_sqdpg_ram[fetch_fired_qp_d] <= fetch_fired_page_d;
        sqd_go_q      <= 1'b0;
        sqd_done_q    <= 1'b0;
        sqd_go_qp_q   <= sqd_aw_qp;
        sqd_done_qp_q <= sqd_aw_head;
        sqd_go_d      <= sqd_go_q;
        if (rst) begin
            sqd_aw_pick             <= 1'b0;
            arm_write_request_valid <= 1'b0;
            arm_write_valid         <= 1'b0;
            sqd_aw_wp               <= '0;
            sqd_aw_rp               <= '0;
            sqd_arm_busy            <= '0;
            sqd_arm_pend_q          <= '0;
            qpr_sqde_init           <= '0;      // epoch 组不扫内容：有效位清 0 后读出即复位值 0
        end else begin
            for (int lq = 0; lq < LANE_QPS; lq++)
                sqd_arm_pend_q[lq] <= sqd_en[lq] && (sqd_state[lq] == SQD_ARM_REQ) && !sqd_arm_busy[lq];
            if (!sqd_aw_pick && !arm_write_request_valid && !arm_write_valid && !sqd_go_q && !sqd_go_d &&
                arm_write_allow && sqd_aw_cand[QP_LW]) begin
                sqd_aw_pick <= 1'b1;
                sqd_aw_qp   <= sqd_aw_cand[QP_LW-1:0];
            end
            if (sqd_aw_pick) begin
                sqd_aw_pick               <= 1'b0;
                arm_write_request_valid   <= 1'b1;
                arm_write_request_address <= {sqd_page_q, 12'h040};
                arm_write_valid           <= 1'b1;
                arm_write_data            <= {1'b1, 15'd0, 16'(sqd_epoch_q + 16'd1)};
            end
            if (arm_write_request_valid && arm_write_request_ready) begin
                arm_write_request_valid <= 1'b0;
                sqd_go_q                <= 1'b1;
            end
            if (arm_write_valid && arm_write_ready)
                arm_write_valid <= 1'b0;
            // 握手的下一拍记账（组合的 ready 不直接驱动每 QP 的寄存器）
            if (sqd_go_q) begin
                qp_sqdep_ram[sqd_go_qp_q]         <= sqd_epoch_pick_q + 16'd1;
                qpr_sqde_init[sqd_go_qp_q]        <= 1'b1;
                sqd_arm_busy[sqd_go_qp_q]         <= 1'b1;
                sqd_aw_fifo[sqd_aw_wp[QP_LW-1:0]] <= sqd_go_qp_q;
                sqd_aw_wp                         <= sqd_aw_wp + 1'b1;
            end
            if (arm_write_complete && sqd_aw_nonempty) begin
                sqd_done_q                <= 1'b1;
                sqd_arm_busy[sqd_aw_head] <= 1'b0;
                sqd_aw_rp                 <= sqd_aw_rp + 1'b1;
            end
        end
    end

    // ------------------------------------------------------------ 定时器（4.096 us 一拍，按 CORE_CLOCK_MHZ 分频）
    localparam int TICK_CYCLES = (CORE_CLOCK_MHZ * 4096 + 500) / 1000;   // 4.096 us
    reg  [11:0] tick_divider;
    wire        timer_tick = (tick_divider == 12'd0);
    // 定时器阵列与两个触发向量全部降到 lane 局部域（LANE_QPS=32 项）。
    // 全局 QP 号只在遍历 qp_timeout_i（每 lane 一份、按**全局**下标展开的总线）时用常量拼出来。
    // qp_timer 递增计数器已删（改为 deadline）；装载/进展触发改走 deadline 写口。
    // deadline 写口每拍只接一个 QP，脉冲线保留（多路请求在定时器块里排队）。
    reg  [LANE_QPS-1:0] timer_restart;             // 每拍初始化为 0
    // B6460：RTO 起点改为「重传包交给 TX」，不再是「状态机进 REQ_RESTART」。
    //   REQ_RESTART 只把 next_psn 拨回重发起点，此刻一个重传包都还没产生；如果这里就 restart
    //   定时器（NAK 触发的 recovery 里 next_psn=retire_psn > unacked_psn，自动保持条件
    //   unacked==next 不成立），RTO 会从"还没发"开始计时。出口被按住（PFC/DCQCN 挡住派发、
    //   或 DMA 读不回来导致 tx_job_ready 长期为低）时，一次超时就白白扣掉一次重传。
    //   rto_hold 在 REQ_RESTART 置起、在第一个重传 job 握手成功那一拍清掉，同时 restart 定时器；
    //   按住期间 unacked_psn/next_psn 不动、定时器不跑，不会空烧重试次数。
    reg  [LANE_QPS-1:0] rto_hold_q;                // lane 局部：本 QP 的重发还没上线
    // qp_recover_psn（本轮 recovery 的起点，判「旧 NAK」用）已进 qp_ctx_ram，见上面的每 QP 上下文存储器。
    // 上一个 READ 响应 PSN 的低 13 位（REQ_RX_CLASSIFY 更新、REQ_WRITE_BACK 写回）。请求方 PSN 窗口 < 2048 + 1，
    // 在途响应两两相差 < 2^12，13 位有符号差就是精确的先后。不复位：recovering 置起之前一定已有一个响应写过它
    // （READ 的 recovering 由响应缺口或超时起；超时起的那轮，第一个到的旧响应先写它，之后才可能「回落」）。
    // 已进 qp_rsp_ram（原实现也不复位），见上面的每 QP 上下文存储器。
    reg  [LANE_QPS-1:0] rnr_load;               // RNR 装载脉冲（驱动 rnr 装载队列）
    reg  [17:0] rnr_load_value;                 // RNR 拍数（装载拍算 rnr_deadline）
    wire [LANE_QPS-1:0] timer_expired, rnr_expired;
    // ADP：每 QP 一个超时档 qp_adp_lvl（主状态机 REQ_LOAD 读、REQ_WRITE_BACK 写，复位 / 改状态置初值 adp_init_q）。
    //   定时器比较用的有效指数 qp_rto_exp = (EN && lvl < Q) ? lvl : Q 每拍寄存一次：比较路径是「寄存器 → 移位比较」；
    //   lvl / Q / EN 变化后晚一拍生效，而 lvl 只在 REQ_WRITE_BACK 变，那时定时器要么刚被进展重启、要么被 rto_hold 按在 0，晚一拍不会误判。
    // Q 改成每 QP 寄存的有效值 qp_q_eff = (QP ack_timeout == 0) ? 0 : max(min(QP ack_timeout, 20), 下限)，
    //   钳位与下限从 qp_rto_exp 的锥里挪出去，qp_rto_exp 的 D 端只剩「两个寄存器比较 + 二选一」。qp_q_eff 比 QP ack_timeout 晚一拍、
    //   qp_rto_exp 再晚一拍：QP ack_timeout 只在主机写 QPC（改状态）时变，那时 unacked_psn == next_psn、定时器按在 0，不会误判；
    //   下限是准静态 CSR，改它的那几拍最多让正在跑的定时器按新旧值之一到期。QP ack_timeout = 0 的定时器由 gen_timer 里的
    //   (timeout_exponent != 0) 关掉（IBTA C9-140：0 = 定时器关），下限不把它抬起来。
    reg         adp_en_q;
    reg  [4:0]  adp_min_q;
    reg  [1:0]  adp_step_q;
    reg  [1:0]  adp_dec_q;
    reg  [1:0]  adp_span_q;
    reg  [4:0]  ack_min_q;                    // 下限指数（0 = 关，> 20 当 20）
    reg  [4:0]  qp_adp_lvl [LANE_QPS];
    reg  [4:0]  qp_rto_exp [LANE_QPS];
    reg  [4:0]  qp_q_eff   [LANE_QPS];        // 每 QP 有效 Q
    wire [LANE_QPS*5-1:0] tmo_raw_v;          // 每 QP 的 QP ack_timeout 原值（gen_timer 里由 qp_timeout_l 切出）
    // 初值随机化：每 lane 一个自由运行的 16 位 LFSR（x^16 + x^14 + x^13 + x^11 + 1，周期 65535，不挂复位；全 0 锁死态装种子），
    //   各 lane 种子不同。adp_init_q = MIN + (LFSR[1:0] & SPAN)，饱和到 31，每拍寄存；主机建 QP 的时刻与时钟无关，所以每个 QP
    //   拿到的随机位互不相关（CX7 的 timeout_init_low_bound / range_size 同理：错开各 QP 的首次超时，避免一起重发）。
    localparam logic [15:0] ADP_LFSR_SEED = 16'hACE1 ^ 16'((LANE_ID & 3) * 16'h1F35);
    reg  [15:0] adp_lfsr;
    reg  [4:0]  adp_init_q;
    // 收方向调试丢包。丢不丢由开关专用的 16 位 LFSR（x^16 + x^15 + x^13 + x^4 + 1，取值 1..65535）决定：
    //   - 只在「接收了一个类型匹配的包」时前进（dbg_step_q），与包到达的时刻无关；TYPE = 0（关）时一直装种子。
    //     所以每次从关到开，第 k 个匹配包丢不丢是确定的，板上同样的流量能复现同样的丢包序列。
    //   - 每个匹配包前进 16 步（dbg_lfsr_leap16，纯异或网络），相邻两次比较用的是 m 序列里不重叠的 16 位窗口。
    //     只走一步时相邻状态是移位关系：LFSR ≤ RATE（高若干位为 0）之后下一个状态高位仍多半为 0，小比例时丢包成串
    //     （RATE 0x0400 整周期 1024 次丢里有 512 对相邻，独立应约 16 对）。gcd(16, 65535) = 1，跳 16 步仍走遍全部 65535 个状态。
    //   - dbg_arm_q = (LFSR ≤ RATE) 每拍寄存：RATE 0 = 不丢、0xFFFF = 全丢，概率 RATE / 65535。
    //   - REQ_IDLE 接收报头那拍把 dbg_arm_q 与类型匹配寄存成 dbg_drop_q；REQ_RX_CLASSIFY 只看这一个寄存器。
    //   走一步到 dbg_arm_q 更新要 2 拍，两次接收之间至少隔 LOAD / CLASSIFY / DRAIN 等 4 拍，仿真里逐次核对（sim_dbg_arm_bad）。
    localparam logic [15:0] DBG_LFSR_SEED = 16'h1D0F ^ 16'((LANE_ID & 3) * 16'h0B55);
    reg  [2:0]  dbg_type_q;
    reg  [15:0] dbg_rate_q;
    reg  [15:0] dbg_lfsr;
    reg         dbg_step_q;
    reg         dbg_arm_q;
    reg         dbg_drop_q;
    function automatic logic [15:0] dbg_lfsr_leap16(input logic [15:0] v);
        logic [15:0] t;
        t = v;
        for (int k = 0; k < 16; k++) t = {t[14:0], t[15] ^ t[14] ^ t[12] ^ t[3]};
        return t;
    endfunction
    function automatic logic dbg_type_hit(input rx_hdr_t h, input logic [2:0] m);
        dbg_type_hit = (h.opcode == OP_ACK) &&
                       ((m[0] && h.aeth_syndrome[7:5] == 3'b000) ||
                        (m[1] && h.aeth_syndrome == AETH_NAK_SEQ) ||
                        (m[2] && h.aeth_syndrome[7:5] == 3'b001));
    endfunction
    wire [5:0]  adp_init_sum = {1'b0, adp_min_q} + {4'd0, adp_lfsr[1:0] & adp_span_q};
    //   LB_NO_ADP：本机目的 QP（qp_lb_q，寄存器，赋值在下面 LB_ADMIT 段）不取 ADP 档，有效指数恒为有效 Q（qp_q_eff，含下限）。
    //   D 端只多一个寄存器输入（进 EN 与比较结果的那个与门），不加级；qp_lb_q 只在主机写 QPC 时变，晚一拍无影响。
    reg  [LANE_QPS-1:0] qp_lb_q;
    // 运行时开关 REG_ADP[1]：判定为 LB_NO_ADP（编译期，功能是否编进去）&& adp_lbna_q（CSR，先寄存）&& qp_lb_q[lq]。
    //   adp_lbna_q 与 adp_en_q 同为准静态寄存器，在 qp_rto_exp 的 D 端和它们进同一个与门，不加级。
    reg                 adp_lbna_q;
    always @(posedge clk) begin
        adp_en_q   <= adp_enable;
        adp_lbna_q <= adp_lb_no_adp;
        adp_min_q  <= (adp_min_exp == 5'd0) ? 5'd1 : adp_min_exp;     // 0 档 = 下一个 tick 就到期（0～4 µs），不允许
        adp_step_q <= (adp_step == 2'd0) ? 2'd1 : adp_step;
        adp_dec_q  <= adp_dec_mode;
        adp_span_q <= adp_init_span;
        ack_min_q  <= (ack_tmo_min > 5'd20) ? 5'd20 : ack_tmo_min;
        adp_lfsr   <= (adp_lfsr == 16'd0) ? ADP_LFSR_SEED
                                          : {adp_lfsr[14:0], adp_lfsr[15] ^ adp_lfsr[13] ^ adp_lfsr[12] ^ adp_lfsr[10]};
        adp_init_q <= adp_init_sum[5] ? 5'd31 : adp_init_sum[4:0];
        dbg_type_q <= dbg_rx_drop_type;
        dbg_rate_q <= dbg_rx_drop_rate;
        dbg_lfsr   <= (dbg_type_q == 3'd0 || dbg_lfsr == 16'd0) ? DBG_LFSR_SEED :
                      dbg_step_q ? dbg_lfsr_leap16(dbg_lfsr) : dbg_lfsr;
        dbg_arm_q  <= (dbg_lfsr <= dbg_rate_q);
        for (int lq = 0; lq < LANE_QPS; lq++) begin
            // ack_min_q ≤ 20，所以 QP 值 > 20 时有效 Q = 20 已不小于下限
            qp_q_eff[lq]   <= (tmo_raw_v[lq*5 +: 5] == 5'd0)     ? 5'd0 :
                              (tmo_raw_v[lq*5 +: 5] > 5'd20)     ? 5'd20 :
                              (tmo_raw_v[lq*5 +: 5] < ack_min_q) ? ack_min_q : tmo_raw_v[lq*5 +: 5];
            qp_rto_exp[lq] <= (adp_en_q && !(LB_NO_ADP && adp_lbna_q && qp_lb_q[lq]) && (qp_adp_lvl[lq] < qp_q_eff[lq])) ? qp_adp_lvl[lq] : qp_q_eff[lq];
        end
    end
    // ---- deadline 写入者（每拍最多一个 QP）+ 扫描器（每拍一项），free_counter 自由运行
    // armed 语义（与原 qp_timer 逐拍等价）：
    //   按住（rto_hold_q / unacked==next，原定时器恒 0）→ armed=0，deadline 不写（按住期间值无意义）。
    //   timer_restart（进展 / 首包上线）→ 写新 deadline（armed=1）。
    //   自持（在途且未按住但 armed=0）→ 补 armed，deadline 同式。这一条必须有：QP 从空闲进入在途
    //   那一刻的 timer_restart 会被同拍的 psn_eq_q 挡掉（写回还没落地，影子仍「两项相等」），
    //   此后没有任何事件再 arm 它 —— 该 QP 的重传定时器永久失效
    //   （req_err_flush S1/S2、retx_recover 场景 3）。
    // 单写口：一拍的多个 arm 请求最低下标优先，写不进的进 dl_rst_pend 排队。deadline 从「真正写入的
    //   那一拍」起算，所以排队只会让到期更晚、不会更早 —— RTO 方向上安全，上界 LANE_QPS 拍 = 128 ns。
    wire [LANE_QPS-1:0] dl_hold_lane = rto_hold_q | psn_eq_q;
    wire [LANE_QPS-1:0] dl_rst_act   = (timer_restart | dl_rst_pend) & ~dl_hold_lane;
    wire [LANE_QPS-1:0] dl_self_act  = ~dl_armed & ~dl_hold_lane;
    wire [QP_LW:0]      dl_pick_rst  = lowest_set(dl_rst_act);
    wire [QP_LW:0]      dl_pick_self = lowest_set(dl_self_act);
    wire                dl_arm_go    = dl_pick_rst[QP_LW] | dl_pick_self[QP_LW];
    wire [QP_LW-1:0]    dl_arm_qp    = dl_pick_rst[QP_LW] ? dl_pick_rst[QP_LW-1:0] : dl_pick_self[QP_LW-1:0];
    wire [LANE_QPS-1:0] dl_arm_one   = dl_arm_go ? (LANE_QPS'(1) << dl_arm_qp) : LANE_QPS'(0);

    // RNR 装载：值随请求一起排队（rnr_load_value 是共享寄存器，同一拍只能表示一次装载）。
    //   RNR 装载由主状态机一处发出、每拍最多一次，深度 4 足够。
    // QP 字段固定 16 位（目标 QP 65536）：以前是 QP_LW 位，QP_LW 5→8 时这里静默截断，
    // 高位 QP 的 RNR 到期会写到别的 QP 上。落盘仍取低 QP_LW 位索引 lane 阵列。
    localparam int RNR_Q_QP_W = 16;
    (* ramstyle = "mlab" *) reg [RNR_Q_QP_W+18-1:0] rnr_q_fifo [4];
    reg [1:0]  rnr_q_wp, rnr_q_rp;
    wire        rnr_q_empty = (rnr_q_wp == rnr_q_rp);
    wire        rnr_q_full  = ((rnr_q_wp - rnr_q_rp) == 2'd3);
    wire [RNR_Q_QP_W+18-1:0] rnr_q_head = rnr_q_fifo[rnr_q_rp];
    // 位段再取位段不能写成一个表达式：Quartus 报 Error(16918) "range is not allowed in a prefix"
    // （Verilator 接受，仿真看不出来）。先落成中间线网再取低 QP_LW 位。
    wire [RNR_Q_QP_W-1:0] rnr_wr_qp_full = rnr_q_head[18 +: RNR_Q_QP_W];
    wire [QP_LW-1:0]    rnr_wr_qp  = rnr_wr_qp_full[QP_LW-1:0];
    wire [LANE_QPS-1:0] rnr_wr_one = rnr_q_empty ? LANE_QPS'(0) : (LANE_QPS'(1) << rnr_wr_qp);

    // 扫描器：下标 0..LANE_QPS-1 逐拍循环，LANE_QPS 拍扫完一遍。读口寄存一拍，比较用上一拍下标的数据。
    wire [LANE_QPS-1:0] scan_one_d   = LANE_QPS'(1) << tmr_scan_idx_d;
    // 陈旧读抑制：上一拍写口正好写的是这里正在比较的地址，dl_rd_q 里是旧值 -> 本拍不判。
    wire                scan_stale   = dl_wr_v && (dl_wr_qp == tmr_scan_idx_d);
    wire                scan_tmo_hit = dl_armed [tmr_scan_idx_d] && !scan_stale &&
                                       ($unsigned(free_counter - dl_rd_q)  < 22'h200000);
    wire                scan_rnr_hit = rnr_armed[tmr_scan_idx_d] &&
                                       ($unsigned(free_counter - rnr_rd_q) < 22'h200000);

    always @(posedge clk) begin
        tick_divider <= (rst || tick_divider == 12'(TICK_CYCLES - 1)) ? 12'd0 : tick_divider + 12'd1;
        if (rst)             free_counter <= 22'd0;
        else if (timer_tick) free_counter <= free_counter + 22'd1;
    end

    always @(posedge clk) begin
        if (rst) begin
            rnr_q_wp <= 2'd0; rnr_q_rp <= 2'd0;
        end else begin
            if (|rnr_load && !rnr_q_full) begin
                rnr_q_fifo[rnr_q_wp] <= {RNR_Q_QP_W'(lowest_set(rnr_load)[QP_LW-1:0]), rnr_load_value};
                rnr_q_wp <= rnr_q_wp + 2'd1;
            end
            if (!rnr_q_empty) rnr_q_rp <= rnr_q_rp + 2'd1;
            if (rst) rnr_ld_v <= '0;
            else rnr_ld_v <= (rnr_ld_v |
                         ((|rnr_load && !rnr_q_full) ? (LANE_QPS'(1) << lowest_set(rnr_load)[QP_LW-1:0]) : LANE_QPS'(0)))
                        & ~rnr_wr_one;
        end
    end

    always @(posedge clk) begin
        if (rst) begin
            dl_armed    <= '0;
            rnr_armed   <= '0;
            dl_rst_pend <= '0;
            tmo_pend    <= '0;
            rnr_pend    <= '0;
            tmr_scan_idx   <= '0;
            tmr_scan_idx_d <= '0;
            dl_wr_qp  <= '0;
            dl_wr_v   <= 1'b0;
            dl_rd_q   <= '0;
            rnr_rd_q  <= '0;
        end else begin
            // ---- RTO 写入者（单写口）
            if (dl_arm_go) dl_dead[dl_arm_qp] <= free_counter + (22'd1 << qp_rto_exp[dl_arm_qp]);
            dl_wr_qp    <= dl_arm_qp;
            dl_wr_v     <= dl_arm_go;
            dl_armed    <= (dl_armed | dl_arm_one) & ~dl_hold_lane;
            dl_rst_pend <= dl_rst_act & ~dl_arm_one;
            // ---- RNR 写入者（单写口）
            if (!rnr_q_empty) rnr_dead[rnr_wr_qp] <= free_counter + 22'(rnr_q_head[17:0]);   // 低 18 位 = 拍数
            rnr_armed   <= rnr_armed | rnr_wr_one;
            // ---- 扫描器（两个单读口，下标延一拍对齐寄存读）
            tmr_scan_idx   <= tmr_scan_idx + QP_LW'(1);
            tmr_scan_idx_d <= tmr_scan_idx;
            dl_rd_q        <= dl_dead [tmr_scan_idx];
            rnr_rd_q       <= rnr_dead[tmr_scan_idx];
            // 结果位图：每扫到一项就重写该位（过期 -> 置位、否则清位），扫完一遍即全表刷新。
            //   「按住 / 待 arm / 出错 / 等 RNR」同时立刻清该位：这些都是当前拍的寄存器位，
            //   重启定时器那一拍位图就干净了，不会拿旧结论去派发。
            //   dl_arm_one：刚写了新 deadline 的那一项同样清（新 deadline 不可能已到期）。
            tmo_pend <= ((tmo_pend & ~scan_one_d) | (scan_tmo_hit ? scan_one_d : LANE_QPS'(0)))
                        & ~dl_hold_lane & ~dl_rst_act & ~dl_arm_one;
            //   rnr_ld_v：装载还在队列里（deadline 表里还是上一轮的旧值）时，位图恒 0，
            //   避免拿上一轮已过期的 deadline 提前判到期、白扣一次 rnr_retry。
            rnr_pend <= ((rnr_pend & ~scan_one_d) | (scan_rnr_hit ? scan_one_d : LANE_QPS'(0)))
                        & ~rnr_ld_v;
        end
    end
    // 到期向量：位图 & 使能位，1 级 LUT（与 QP 数无关）。已出错 / 等 RNR 的 QP 不跑重传定时器。
    //   qp_local_error / qp_rnr_waiting 是 unpacked 数组，这里只做位到位的连线（无逻辑），供位运算用。
    wire [LANE_QPS-1:0] local_err_v, rnr_wait_v;
    genvar pk_g;
    generate
        for (pk_g = 0; pk_g < LANE_QPS; pk_g = pk_g + 1) begin : gen_flags_pack
            assign local_err_v[pk_g] = qp_local_error[pk_g];
            assign rnr_wait_v [pk_g] = qp_rnr_waiting[pk_g];
        end
    endgenerate
    assign timer_expired = tmo_pend & tmo_en_q & ~dl_hold_lane & ~local_err_v & ~rnr_wait_v;
    assign rnr_expired   = rnr_pend & rnr_wait_v;

    // ---- #10 就绪队列入队 always 块（#16 sqd 事件化同在此处）
    // 四路入队来源（优先级 PW > P0 > P1 > P2，每拍最多入队一项；rq_in_queue 拦截重复）：
    //   PW  唤醒补入队（rq_wk：QP 在 RTS、有已取回未发的 WQE、不在队、状态机没在处理它，见下）
    //   P0  门铃事件（sqd_hit_db：producer 更新，QP 有待取 WQE）
    //   P1  写回（wb_go 写回时 fetch_done_current != tx_index，即写回后仍有待发包）
    //   P2  sqd_go 事件（ARM_REQ 触发，record 读完后决定重新参与调度）
    // 超时 / RNR 到期保留原 timer_expired / rnr_expired 扫描路径（主状态机 IDLE 检查），
    //   不入 rq（先保语义等价，以后改成每拍一项的扫描器时再把超时也纳入 rq）。
    //
    // 同拍多源**不得互相覆盖**：原来三个独立 if 都写 rq_wp，同一拍只有一个写口，后写的把先写的整个
    //   丢掉（同拍命中并不少见）。现在各源各自算出「本拍想入队的 QP」，按优先级选一个写入。
    //   P0 / P1 / P2 三个是单拍事件：门铃寄存一拍就撤，写回只占一拍，sqd_go 是寄存的脉冲。没写进去
    //   （输给更高优先级的源、输给停放、主队列满）就没有下一次，这个 QP 有活却不在队里——派发它只能靠
    //   「队头没资格时的轮询」，而队头一直有资格时轮询轮不到它，等多久没有上界。另外两种「有活了」也不是入队事件：
    //   写回那拍只有未取回的 WQE（取指在途，P1 判成没活），以及 SQ doorbell record 读回推进 producer。
    //   PW 把这些都收住：判据是电平（每拍按 QP 现状重算），任何原因漏掉的入队都会在几拍内补上。
    // 在队位与队里的项一一对应（不变式：rq_in_queue[q] = 1 当且仅当主队列 + 停放队里恰好有 q 的一项）。
    //   置 1 只在入队；清 0 只在这一项离开两个队列的那一拍（出队派发 / 停放队丢弃 / 主队列队头丢弃）；
    //   停放 / 并回只是在两个队列之间搬，保持 1。状态变化（qsc）**不碰**在队位，也不碰队里的项：
    //   原来 qsc 清在队位、项留在队里，QP 下一次入队就多出一项，之后那一项出队又把在队位清掉，
    //   每次 qsc 都让主队列永久多一项，qsc 频繁时主队列塞满、入队停掉，派发全部退回轮询；
    //   而且清位写在 if / else 的优先分支里，同拍别的 QP 的入队置位 / 出队清位整拍被丢
    //   （在队位 1 而队里没有它 = 这个 QP 再也入不了队）。
    //   QP 改状态后队里那一项照旧有效：回到 RTS 有活就照常派发；不在 RTS、或在 RTS 但没有活，就在主队列队头丢弃
    //   （rq_mdrop，见下）或停放队队头丢弃（rq_drop），丢弃时清在队位，之后有活再入队（PW 兜底）。
    // 三个入队来源不再各扫一遍 32 项。
    //   原来 rq_hit_db / rq_hit_go 是 32 路循环「命中就记下标、后写覆盖」，而 sqd_hit_db / sqd_go
    //   本身是**单热**矢量（sqd_db_v && (sqd_db_qp == i) 与 sqd_go_q && (sqd_go_qp_q == i)），
    //   所以逐位扫描等价于「直接取那个 QP 号，再判资格」。rq_hit_wb 本来就只有一项（qp_lidx）。
    //   改完每个来源只是一个「QP 号 + 有效位」，不再有 32 位优先编码与 32 路选路。
    //   资格判据与原扫描里的谓词逐字相同（RTS 且不在队），所以入队结果逐拍相同。
    wire        rq_db_ok = sqd_db_v && qp_is_rts[sqd_db_qp] && !rq_in_queue[sqd_db_qp];
    wire [QP_LW-1:0]  rq_qp_db = QP_LW'(sqd_db_qp);
    wire        rq_go_ok = sqd_go_q && qp_is_rts[sqd_go_qp_q] && !rq_in_queue[sqd_go_qp_q];
    wire [QP_LW-1:0]  rq_qp_go = QP_LW'(sqd_go_qp_q);
    wire        rq_wb_ok = wb_now && (state == REQ_WRITE_BACK) && (fetch_done_current != tx_index) &&
                           qp_is_rts[qp_lidx] && !rq_in_queue[qp_lidx];
    wire [QP_LW-1:0]  rq_qp_wb = QP_LW'(qp_lidx);

    // PW 唤醒补入队（rq_wk）：三级全寄存，动作拍只有 1 位选择与短比较。
    //   拍 t−1  每 QP 一位 rq_wk_req_q ← RTS ∧ 有已取回未发的 WQE（rq_has_disp_v，与发送资格共用比较器）∧ 不在队
    //           ∧ 状态机没在处理它（处理中的 QP 由自己的写回 P1 入队，它的 qp_tx_index 也还没写回）；
    //   拍 t    最低位优先选一个（lowest_set，输入全是寄存器）→ 寄存成 rq_wk_qp_q / rq_wk_v_q；
    //   拍 t+1  再核一遍：rq_wk_req_q 里它仍为 1（拍 t 的现状）、此刻在 RTS、不在队、没在被处理 → 入队。
    //           「不在队」用当拍的 rq_in_queue：t 到 t+1 之间若别的源已把它入队，这里就不再入（不会重复）。
    //   正常运行时（各源都入成了）rq_wk_req_q 恒 0、PW 不动作，入队顺序与只有 P0 / P1 / P2 时逐拍相同；
    //   只在某个入队被漏掉、或队头丢弃之后它又有了活时才补。
    //   优先级放在最前：补入队只被停放挡（停放连续发生的拍数不超过队里的项数）和主队列满挡，等待有上界；
    //   同拍输掉的 P0 / P1 / P2 若真有活，下一轮由 PW 自己补上。
    //   rq_wk_req_q 里多个 QP 同时为 1 时最低位优先：已入队的 QP 不会再申请，所以每个 QP 至多等 LANE_QPS 次补入队。
    wire [LANE_QPS-1:0] rq_has_disp_v;       // 每 QP qp_fetch_done != qp_tx_index（赋值在 rq_sw_ok_v 处）
    reg  [LANE_QPS-1:0] rq_wk_req_q;
    reg                 rq_wk_v_q;
    reg  [QP_LW-1:0]    rq_wk_qp_q;
    wire [LANE_QPS-1:0] rq_proc_v = (state != REQ_IDLE) ? (LANE_QPS'(1) << qp_lidx) : LANE_QPS'(0);
    wire [QP_LW:0]      rq_wk_cand = lowest_set(rq_wk_req_q);
    always @(posedge clk) begin
        rq_wk_req_q <= rst ? LANE_QPS'(0) : (qp_is_rts & rq_has_disp_v & ~rq_in_queue & ~rq_proc_v);
        rq_wk_v_q   <= !rst && rq_wk_cand[QP_LW];
        rq_wk_qp_q  <= rq_wk_cand[QP_LW-1:0];
    end
    wire        rq_wk_ok = rq_wk_v_q && rq_wk_req_q[rq_wk_qp_q] && qp_is_rts[rq_wk_qp_q] &&
                           !rq_in_queue[rq_wk_qp_q] && !rq_proc_v[rq_wk_qp_q];

    // 排队写口仲裁（各来源互斥——同拍都"成立"时只能有一个真正执行）。
    //   优先级：停放 > 入队（PW > P0 > P1 > P2）> 并回。停放排第一是因为它让出主队列头，直接决定后面 QP 能不能入队；
    //   并回是电平条件，输了下一拍再并。
    //   主队列与停放队现在是两块存储（见 rq_mfifo / rq_pfifo 的说明），互斥仲裁原样保留。
    wire        rq_enq_raw    = !rq_full && (rq_wk_ok || rq_db_ok || rq_wb_ok || rq_go_ok);
    wire [QP_LW-1:0]  rq_enq_qp = rq_wk_ok ? rq_wk_qp_q : (rq_db_ok ? rq_qp_db : (rq_wb_ok ? rq_qp_wb : rq_qp_go));
    wire        rq_unpark_raw = !pk_empty && qp_is_rts[pk_head_qp] && !tx_pfc_blocked_q[pk_head_qp] && !rq_full;

    // 停放判据：队头**只差** PFC / 环回这一道闸。其余资格（WQE 未发完 / RTS / 不在 RNR 等待或出错 /
    //   PSN 窗口 / 速率）必须都满足，否则它和「没资格的队头」一样留在队里等，不能搬进停放队——
    //   否则会把本该等 ACK 的 QP 停起来，它回来时还要等一次 XON。
    //   rq_deq 与 rq_park 天然互斥：rq_deq 走 tx_candidates（已含 !tx_pfc_blocked_q），rq_park 要求被挡。
    //
    //   每 QP 部分先按常量下标算成位向量，队头号只选 1 位（原 core_clk 关键路径：队头号读出 → 32 路选 qp_fetch_done /
    //   qp_tx_index 各 16 位 → 16 位比较 → 与 → rq_park → 排队存储写使能，8 级）。rq_sw_ok_v 的 16 位比较与
    //   tx_eligible_q 的 D 端是同一个式子（tx_eligible_q 直接用它），不新增比较器。
    //   逐拍等价：rq_sw_ok_v[q] 是原「rq_head_sw_ok 以 rq_head_qp 为下标的各项」逐 QP 的展开，同为当拍组合值。
    //   「有已取回、未发的 WQE」（qp_fetch_done != qp_tx_index）单独成一个位向量 rq_has_disp_v：发送资格、
    //   空队头丢弃（rq_noact_q）、唤醒补入队（rq_wk_req_q）三处共用这一组 16 位比较器，不另加比较。
    wire [LANE_QPS-1:0] rq_sw_ok_v;
    genvar rq_g;
    generate
        for (rq_g = 0; rq_g < LANE_QPS; rq_g = rq_g + 1) begin : gen_rq_sw_ok
            assign rq_has_disp_v[rq_g] = (qp_fetch_done[rq_g] != qp_tx_index[rq_g]);
            assign rq_sw_ok_v[rq_g] = rq_has_disp_v[rq_g] && !local_err_v[rq_g] &&
                                      !rnr_wait_v[rq_g] && txwin_ok_q[rq_g] && tx_rate_ready_l[rq_g];
        end
    endgenerate
    wire [LANE_QPS-1:0] rq_park_ok_v = rq_sw_ok_v & tx_pfc_blocked_q;
    wire        rq_park = !rq_empty && rq_park_ok_v[rq_head_qp] && !pk_full &&
                          !tx_any &&        // 有别的 QP 可发就让它们先发，不为停放占用 IDLE 拍
                          (state == REQ_IDLE) &&
                          !(ctx_pending && !ctx_ready) &&
                          !(rx_header_valid && !rx_header_ready && !(tx_any && prefer_tx)) &&
                          !(|timer_expired) && !(|rnr_expired);
    wire        rq_enq        = !rq_park && rq_enq_raw;
    wire        rq_unpark     = !rq_park && !rq_enq && rq_unpark_raw;
    // 并回判据用**电平**不用沿：停放队头放开了就逐拍并一项回主队列尾。
    //   用沿的话并回第一项之后沿就消失了，后面几项永远出不来（8 项要 8 拍，沿只有 1 拍）。
    //   停放期间 QP 被改状态 / 销毁：直接丢弃那一项并清在队位，否则在队位泄漏、QP 重建后永不入队。
    wire        pk_head_rts = qp_is_rts[pk_head_qp];
    wire        rq_drop    = !pk_empty && !pk_head_rts;
    // 主队列队头不在 RTS、或在 RTS 但没有活，就丢弃（rq_mdrop）。
    //   不在 RTS：QP 被置错 / 复位 / 销毁时它在主队列里的项走到队头。
    //   没有活（空队头）：在 RTS，但已 post 的 WQE 全发完了。这一项入队时是有活的，之后活被别的路径发完——
    //     队头没资格时轮询会派发队里任何有资格的 QP，它的项却还留在队里；QP 改过状态（复位后又回到 RTS）时
    //     上一代留下的项也是这样。
    //   两种队头原来都没有资格又不出队，一直堵在队头，派发全部退回轮询，直到这个 QP 回来 / 来新活，可以是任意长。
    //   丢掉之后它再有活：门铃 P0 照常入队；漏掉的由唤醒补入队 PW 补上（rq_wk，见入队来源）。
    //   「没有活」= 没有已取回未发的 WQE（qp_fetch_done == qp_tx_index）且没有未取的（qp_fetch_issued == qp_sq_producer），
    //     每 QP 寄存成 rq_noact_q（两个比较都与已有逻辑共用：发送资格的 rq_has_disp_v、取指资格的 issued != producer）。
    //     只有未取回 WQE 的队头（门铃入队、取指还在路上）不丢：取指完成就有资格，它在队头等的是取指往返。
    //   判据分两级寄存，动作那一拍只剩「寄存的决定 + 主状态机不在 IDLE + 本 lane 没有状态变化」：
    //     拍 t−1  rq_mh_* 寄存队头号 / 头指针 / 非空；
    //     拍 t    头指针没动（rq_rp == rq_mh_rp_q，同一项：项只写在 rq_wp，非空时 rq_wp ≠ rq_rp，队头那格不会被改写）、
    //             队头 QP 不在 RTS（本拍 qp_is_rts）或没有活（rq_noact_q，拍 t−1 的现状）、主状态机不在 IDLE
    //             （本拍不会出队 / 停放）、本拍没在丢 → 寄存成 rq_mdrop_q；
    //     拍 t+1  rq_mdrop_q 且主状态机仍不在 IDLE → 丢（头指针 +1、清 rq_mh_qp_q 的在队位）。
    //   t 拍不在 IDLE 保证 t→t+1 头指针不动，所以 t+1 的队头仍是 rq_mh_qp_q 那一项。
    //   出队（rq_deq）与停放（rq_park）只在 IDLE 发生，动作拍要求不在 IDLE，三者互斥，头指针每拍至多前进一格。
    //   本 lane 本拍或上一拍有状态变化（qsc）就推迟：QP 回到 RTS 只能经 qsc，不会把刚回 RTS 的 QP 丢掉。
    //   判定（拍 t−1 的现状）到动作（拍 t+1）之间这个 QP 来了活（取指完成）也不会丢唤醒：丢掉后它有活、不在队，PW 几拍内补入队。
    //   IDLE 期间不丢：队头没资格时 IDLE 要么在轮询派发（下一拍就离开 IDLE，派发的处理期间队头被丢掉），
    //     要么本 lane 没有能发的 QP（这时堵着也没有损失）。所以一个没活的队头至多让一次派发走轮询。
    //   时序：动作拍 rq_mdrop 是两个寄存器与两个短比较的与（2 级），进头指针使能 / 在队位清位时比 rq_deq / rq_park 早到；
    //   不经过 MLAB 读口与 rq_sw_ok_v / rq_park_ok_v。新加的「没有活」在拍 t 的 D 端：队头号（寄存器）选 1 位寄存的
    //   rq_noact_q，与已有的 qp_is_rts 选位并行，再多一级或；16 位比较在 rq_noact_q 之前，不进这条路径。
    reg  [LANE_QPS-1:0] rq_noact_q;
    always @(posedge clk)
        for (int lq = 0; lq < LANE_QPS; lq++)
            rq_noact_q[lq] <= !rq_has_disp_v[lq] && (qp_fetch_issued[lq] == qp_sq_producer[lq]);
    reg  [RQ_PTR_W-1:0] rq_mh_rp_q;
    reg  [QP_LW-1:0]    rq_mh_qp_q;
    reg                 rq_mh_v_q;
    reg                 rq_mdrop_q;
    reg                 rq_qsc_d;
    wire                rq_qsc_v = qp_state_change_valid && (qp_state_change_qp[LANE_BITS-1:0] == LANE_IDX);
    wire                rq_mdrop = rq_mdrop_q && (state != REQ_IDLE) && !rq_qsc_v && !rq_qsc_d;
    always @(posedge clk) begin
        rq_mh_rp_q <= rq_rp;
        rq_mh_qp_q <= rq_head_qp;
        rq_mh_v_q  <= !rst && !rq_empty;
        rq_qsc_d   <= !rst && rq_qsc_v;
        rq_mdrop_q <= !rst && rq_mh_v_q && (rq_mh_rp_q == rq_rp) &&
                      (!qp_is_rts[rq_mh_qp_q] || rq_noact_q[rq_mh_qp_q]) &&
                      (state != REQ_IDLE) && !rq_mdrop;
    end

    // 写口取值：停放写停放队尾（队头号）；入队 / 并回写主队列尾（并回取停放队头）。三者互斥（见上）。
    wire [QP_LW-1:0]  rq_mwr_data = rq_enq ? QP_LW'(rq_enq_qp) : pk_head_qp;

    always @(posedge clk) begin
        if (rst) begin
            rq_wp       <= '0;
            rq_rp       <= '0;
            pk_wp       <= '0;
            pk_rp       <= '0;
            rq_in_queue <= '0;
        end else begin
            // 排队内容写口（三个来源互斥，见上）
            if (rq_park)
                rq_pfifo[pk_wp] <= QP_LW'(rq_head_qp);
            if (rq_enq || rq_unpark)
                rq_mfifo[rq_wp] <= rq_mwr_data;
            // 主队列尾指针：入队 / 并回各推进一拍
            if (rq_enq || rq_unpark)
                rq_wp <= rq_wp + 1'b1;
            // 停放队尾指针
            if (rq_park)
                pk_wp <= pk_wp + 1'b1;
            // 停放队头指针：并回 / 因状态离开 RTS 丢弃
            if (rq_unpark || rq_drop)
                pk_rp <= pk_rp + 1'b1;
            // 主队列头指针：真出队（派发）、在 PFC 期间让出队头、或队头不在 RTS / 没有活时丢弃（三者互斥，见 rq_mdrop）
            if (rq_deq || rq_park || rq_mdrop)
                rq_rp <= rq_rp + 1'b1;
            // 在队位：入队置 1；出队派发 / 停放队丢弃 / 主队列队头丢弃清 0（停放期间保持 1，所以不会被重复入队）。
            //   四者各管各的 QP：入队要求在队位为 0，三种清位的 QP 都在队里（在队位为 1），不会同拍撞同一位。
            if (rq_enq)
                rq_in_queue[rq_enq_qp] <= 1'b1;
            if (rq_deq)
                rq_in_queue[rq_head_qp] <= 1'b0;
            if (rq_drop)
                rq_in_queue[pk_head_qp] <= 1'b0;
            if (rq_mdrop)
                rq_in_queue[rq_mh_qp_q] <= 1'b0;
        end
    end
    // 原来这里是对 32 个 QP 的 32 路并行比较锥（每 QP 一个 22 位移位器 + 22 位加法器 +
    //   22 位比较器，全部每拍都算）。改成「armed 位图 + deadline 表 + 每拍扫一项」：
    //   移位 / 加法每拍一次（写入者），比较每拍一次（扫描器），都不随 QP 数增长。
    //   到期精度 = 扫完一遍 = LANE_QPS 拍 = 128 ns（RTO 最小 4.096 µs，余量 32 倍）。
    //   tmo_raw_v 只是 qp_timeout_l 的别名（原来逐位切片展开），直接整体连。
    assign tmo_raw_v = qp_timeout_l;
    // 「定时器是否开着」（IBTA C9-140：QP ack_timeout == 0 即关）寄存成每 QP 1 位。
    //   超时下限不抬它：仍看 QP 原值。
    reg [LANE_QPS-1:0] tmo_en_q;
    always @(posedge clk)
        for (int lq = 0; lq < LANE_QPS; lq++)
            tmo_en_q[lq] <= (qp_timeout_l[lq*5 +: 5] != 5'd0);
    // （原来这里的 32 项展开 generate 已整块收进定时器段的扫描器。）

    // RNR NAK 定时器编码 -> 4.096 us 拍数（IBTA 表 45，向上取整）
    function automatic [17:0] rnr_timer_ticks(input [4:0] rnr_code);
        case (rnr_code)
            5'd0:  rnr_timer_ticks = 18'd160000; 5'd1:  rnr_timer_ticks = 18'd3;     5'd2:  rnr_timer_ticks = 18'd5;
            5'd3:  rnr_timer_ticks = 18'd8;      5'd4:  rnr_timer_ticks = 18'd10;    5'd5:  rnr_timer_ticks = 18'd15;
            5'd6:  rnr_timer_ticks = 18'd20;     5'd7:  rnr_timer_ticks = 18'd30;    5'd8:  rnr_timer_ticks = 18'd40;
            5'd9:  rnr_timer_ticks = 18'd59;     5'd10: rnr_timer_ticks = 18'd79;    5'd11: rnr_timer_ticks = 18'd118;
            5'd12: rnr_timer_ticks = 18'd157;    5'd13: rnr_timer_ticks = 18'd235;   5'd14: rnr_timer_ticks = 18'd313;
            5'd15: rnr_timer_ticks = 18'd469;    5'd16: rnr_timer_ticks = 18'd625;   5'd17: rnr_timer_ticks = 18'd938;
            5'd18: rnr_timer_ticks = 18'd1250;   5'd19: rnr_timer_ticks = 18'd1875;  5'd20: rnr_timer_ticks = 18'd2500;
            5'd21: rnr_timer_ticks = 18'd3750;   5'd22: rnr_timer_ticks = 18'd5000;  5'd23: rnr_timer_ticks = 18'd7500;
            5'd24: rnr_timer_ticks = 18'd10000;  5'd25: rnr_timer_ticks = 18'd15000; 5'd26: rnr_timer_ticks = 18'd20000;
            5'd27: rnr_timer_ticks = 18'd30000;  5'd28: rnr_timer_ticks = 18'd40000; 5'd29: rnr_timer_ticks = 18'd60000;
            5'd30: rnr_timer_ticks = 18'd80000;  default: rnr_timer_ticks = 18'd120000;
        endcase
    endfunction
    // ------------------------------------------------------------ 发送候选
    // B6411 的 250 MHz 做法：把「未确认 PSN 窗口」判断从扫描链里拿出来预计算（tx_window_ok）。
    // B6417：其余资格条件也一并按常量下标预计算、寄存成 tx_eligible_q。B6416 里
    //   tx_round_robin → (rr+candidate)%16 变址 → 16 路 qp_fetch_done/qp_tx_index 选路 + 16 位比较
    //   → 优先链 → tx_pick → tx_round_robin
    // 是 652 条、最差 −0.508 的违例；现在扫描只剩 rr_pick（两个 16 位优先编码 + 2 选 1）。
    //
    // 窗口判断是**软流控**（在途 PSN 数 < 2048），不是 24 位空间的回绕判定，2048 ≪ 2^24，
    // 寄存一拍最多让某一个 QP 多发出一包（下一拍窗口就会拦住），不会造成 PSN 歧义。
    //
    // 正确性（资格位晚 1 拍，必须保证同一 WQE 不被重复派发）：
    //   qp_tx_index / qp_local_error / qp_rnr_waiting / PSN 只在 REQ_WRITE_BACK 写回 qp_index
    //   （以及 qp_state_change 复位，那时 qp_is_rts 已为假）。写回后的下一拍主状态机回到 IDLE，
    //   此时 tx_eligible_q 还是写回前算的，所以这一拍用 tx_writeback_d 把 qp_index 挡掉；
    //   再下一拍资格位已按写回后的值重算。qp_fetch_done 只增，晚 1 拍是保守的。
    reg  [LANE_QPS-1:0] tx_eligible_q;     // lane 局部域（32 位）
    // PFC 准入（2026-11-09）：每个 QP 按 QPC 的 TOS[7:5] 选优先级，被 pause 的优先级不派发新 WQE。
    //   rx_pfc[8] 是 802.3x 全局 pause，挡住所有优先级；rx_pfc[7:0] 是 per-priority，
    //   受控注入已证明 F-tile 逐帧产出。
    // 只挡「新 WQE 派发」：已开始的包（REQ_TX_*）发完，ACK/NAK/READ RESP 由 roce_resp 直接出，不受影响。
    // 优先级 = TOS[7:5] = DSCP[5:3]（与 QDMA 路径 pfc_parser 的 IPv4 分类同口径）。
    //   qpc_tos 在 dw7[23:16]，即 qpc[7*32+16 +: 8]（roce_pkg::qpc_tos），其 [7:5] 直接位选 qpc[7*32+16+5 +: 3]。
    //   带 tag 的 QP（dw14 vlan_en）改取 dw14 eth_prio（= 帧上的 PCP），与出口门控同一规则、不看 trust；roce_tbl 写 QPC 时算好。
    // 与 tx_eligible_q 同拍寄存，选路逻辑上只多一个 QP_NUM 位的与。
    reg  [LANE_QPS-1:0] tx_pfc_blocked_q;  // lane 局部域（32 位）
    // 本机环回准入（LB_ADMIT）：环回 FIFO 过 XOFF 水位（lb_xoff）时，目的是本机的 QP 同样被这道闸挡住派发，
    //   相当于网卡对自己的环回缓冲做 PFC 式的 XOFF / XON（只挡请求包的派发；ACK / NAK / READ RESP 不经这里）。
    //   和 PFC 一样只挡「从 IDLE 派发」：已派发的包、同一 WQE 内的包间流水（≤ PIPE_BURST 包）照常发完。
    //   qp_lb_q：每 QP 一位「目的是本机」，判据与 roce_loopback 相同（dmac == 本机 MAC 且 dip == 本机 IP；tx_job 的 dmac / dip
    //   就是 QPC 原值，roce_tx 组头不换序，与 local_mac / local_ip 同一字节序）。只在主机写 QPC（qp_state_change）时判一次：
    //   80 位等值先寄存成 lb_match_q（3 级 LUT），下一拍按寄存的 qp_state_change（lb_chg_d）写进 qp_lb_q。
    //   qpc_last_write 与 qp_state_change 同拍有效（见 qp_state_change 处的说明），lb_match_q 与 lb_chg_d 在同一沿采到，下一拍写入不会错位。
    //   QP 建好后本机 MAC / IP 又改了（少见）这一位不跟着变：只影响准入，不影响正确性（照旧满则丢 + 重传）。
    //   时序：tx_pfc_blocked_q 的 D 端只多「lb_xoff_q && qp_lb_q[lq]」两个寄存器输入，进末级 LUT；lb_xoff 在本模块再寄存一拍，
    //   顶层来的同步信号只扇出到 4 个 lb_xoff_q。
    reg                 lb_match_q;
    reg                 lb_xoff_q;
    reg  [LANE_QPS-1:0] lb_chg_d;
    // qp_lb_q 的声明在上面 ADP 段（LB_NO_ADP 要用）
    always @(posedge clk) begin
        lb_match_q <= (qpc_dmac(qpc_last_write) == local_mac) && (qpc_dip(qpc_last_write) == local_ip);
        lb_xoff_q  <= LB_ADMIT && lb_xoff;
        for (int lq = 0; lq < LANE_QPS; lq++) begin
            lb_chg_d[lq] <= !rst && qsc_l[lq];
            if (rst)               qp_lb_q[lq] <= 1'b0;
            else if (lb_chg_d[lq]) qp_lb_q[lq] <= lb_match_q;
        end
    end
    // 本 lane 本机目的 QP 的在途 READ 总数（LB_RD_LANE_MAX 用）：Σ qp_lb_q[lq] ? qp_reads_outstanding[lq] : 0，
    //   三级加法树各级寄存（32 → 16 个 6 位 → 4 个 8 位 → 10 位），再与常量比较寄存成 lbrd_full_q。
    //   不另记信用：直接由每 QP 的 qp_reads_outstanding 现加——它在 READ 发出（+1）、READ 响应收完（−1）、go-back-N / 续读
    //   重发（清 0 后逐个再加）、超时、QP 状态变化 / 出错（清 0）时都已由现有逻辑维护，所以不会泄漏、也不会重复归还。
    //   时序：qp_reads_outstanding 在 WRITE_BACK 那一沿（E0）写入 → E1 进 lbrd_s1 → E2 进 lbrd_s2 → E3 进 lbrd_full_q（末级 4 个 8 位相加
    //   + 与常量比较，两级加法 + 2 级 LUT）。READ 发完必经 WRITE_BACK → IDLE → LOAD → TX_ADDRESS，下一个 READ 最早在 E3 之后的
    //   COMPUTE 拍判上限，看到的已经含刚发出的那个，不会超。READ 请求是单包（packet_last），包间流水（tx_pipe_ok 要 !packet_last）
    //   不会绕过 WRITE_BACK 连发两个 READ。
    reg  [5:0]  lbrd_s1 [LANE_QPS/2];
    reg  [7:0]  lbrd_s2 [LANE_QPS/8];
    // lbrd_sum 的位宽必须随 LANE_QPS 走：每项 lbrd_s2 最大 4×2×31 = 248，共 LANE_QPS/8 项。
    //   128 QP（LANE_QPS=32）：4 × 248 = 992，10 位够。
    //   1024 QP（LANE_QPS=256）：32 × 248 = 7936，**10 位会回绕**——回绕后只有恰好落在 0..15 时才判满，
    //   本 lane 本机目的 QP 的在途 READ 就完全不受 LB_RD_LANE_MAX 上限约束（环回 READ 溢出 / 短超时复发）。
    //   按 LANE_QPS×32 取上限（每 QP qp_reads_outstanding 是 5 位，最大 31）算位宽，扩 QP 时自动跟上。
    localparam int LBRD_SUM_W = $clog2(LANE_QPS * 32 + 1);
    reg  [LBRD_SUM_W-1:0] lbrd_sum;
    reg         lbrd_full_q;
    always_comb begin
        lbrd_sum = '0;
        for (int j = 0; j < LANE_QPS/8; j++)
            lbrd_sum = lbrd_sum + LBRD_SUM_W'(lbrd_s2[j]);
    end
    always @(posedge clk) begin
        for (int i = 0; i < LANE_QPS/2; i++)
            lbrd_s1[i] <= (qp_lb_q[2*i]   ? 6'(qp_reads_outstanding[2*i])   : 6'd0) +
                          (qp_lb_q[2*i+1] ? 6'(qp_reads_outstanding[2*i+1]) : 6'd0);
        for (int j = 0; j < LANE_QPS/8; j++)
            lbrd_s2[j] <= 8'(lbrd_s1[4*j]) + 8'(lbrd_s1[4*j+1]) + 8'(lbrd_s1[4*j+2]) + 8'(lbrd_s1[4*j+3]);
        lbrd_full_q <= !rst && (LB_RD_LANE_MAX != 0) && (lbrd_sum >= LBRD_SUM_W'(LB_RD_LANE_MAX));
    end
    always @(posedge clk) begin
        if (rst) tx_pfc_blocked_q <= '0;
        else
            // lane 局部域（32 项）；rx_pfc / qp_prio_i 是全局展开的总线，用常量号取
            for (int lq = 0; lq < LANE_QPS; lq++)
                tx_pfc_blocked_q[lq] <= (pfc_gate_enable &&
                                         (rx_pfc[8] || rx_pfc[qp_prio_l[lq*3 +: 3]])) ||
                                        (lb_xoff_q && qp_lb_q[lq]);
    end
    always @(posedge clk) begin
        if (rst) tx_eligible_q <= '0;
        else
            for (int lq = 0; lq < LANE_QPS; lq++)
                // rq_sw_ok_v[lq] = (qp_fetch_done != qp_tx_index) && !local_error && !rnr_waiting && txwin_ok_q && tx_rate_ready_l（rq 停放判据共用）
                tx_eligible_q[lq] <= rq_sw_ok_v[lq] && !tx_pfc_blocked_q[lq];
    end

    reg  [QP_LW-1:0] tx_round_robin;       // lane 局部轮转
    reg         tx_writeback_d;            // 上一拍在 REQ_WRITE_BACK（qp_index 的每 QP 状态刚写回）
    wire        tx_any;
    wire [QP_LW-1:0] tx_pick;

    // ---- 就绪队列：64 深 x 8 位 MLAB FIFO，[7:5]=reason [4:0]=lane 局部 QP 下标
    // reason 0=门铃/ACK退休/sqd事件  1=停放队（XOFF 期间被挡下的项）
    // rq_in_queue：在队位图（防重复入队）
    // 出队前检查 tx_candidates[rq_head_qp]：rq 只是优先顺序，不放宽资格检查。
    // 若队头 QP 还没资格（取指未完成 / PFC 挡住 / 窗口 / 速率），队头留在队里，
    //   这一拍 fallback 用 rr_pick；只差 PFC / 环回这一道闸的搬进停放队；
    //   QP 不在 RTS（被置错 / 复位 / 销毁）、或在 RTS 但没有活（WQE 全发完）的在队头丢弃（rq_mdrop），
    //   在队位随之清掉；之后它再有活由入队来源（含唤醒补入队 PW）重新入队。
    //
    // PFC / 环回准入停放：rq_mfifo 是主就绪队列，rq_pfifo 是停放 FIFO。
    //   指针 rq_wp / rq_rp / pk_wp / pk_rp 都是 RQ_PTR_W 位（2 的幂取模）。
    //   出队：队头只差 PFC / 环回这一道闸（其余资格都够）→ 移进停放 FIFO，主队列放它走但不派发，
    //   rq_in_queue 保持 1（不会被重复入队，也算"还有活"）。
    //   XON（tx_pfc_blocked_q 该 QP 位由 1 变 0）→ 停放 FIFO 整批并回主队列尾，逐拍一项。
    //   用 tx_pfc_blocked_q 而不是 rx_pfc 的边沿：QP 可能中途改优先级 / 改本机目的，
    //   判据要跟资格门控本身同一个信号，才对得上"什么时候又能发了"。
    //   停放 FIFO 也满时不停放，队头留在主队列（`!pk_full` 关门），不丢、不重复、不空转。
    // 深度随 LANE_QPS 走（主 LANE_QPS 项 + 停放 LANE_QPS 项），条目只存 lane 局部下标，
    //   指针 QP_LW 位（LANE_QPS 是 2 的幂，自然回绕）。高区地址 = {1'b1, ptr}。
    // 深度 = RQ_DEPTH（= 2 × 每 lane 活跃 QP 数 = 64），**不再随 QP_NUM 涨**：
    //   原来两半区各 LANE_QPS 项、指针 QP_LW 位，QP_NUM=8192 时是 2048 项 × 13 位、13 位减法比较。
    //   现在指针 6 位、每半区 64 项，与 QP_NUM 无关；条目只存 lane 局部 QP 号（QP_LW 位）。
    //   当前 128 QP（LANE_QPS=32）：每半区 64 项 = 活跃数 32 的 2 倍余量（改前每半区 32 项）；
    //   QP_NUM=256 时与按 LANE_QPS 定深的老形状逐项相同。
    // 主队列与停放队分成两块存储（core_clk 时序）：原来是一个 RQ_DEPTH×2 项的数组、两个读口（{0,rq_rp} 与 {1,pk_rp}），
    //   Quartus 只把一个读口做成 MLAB，另一个读口把整个数组复制成寄存器（每 lane 2×RQ_DEPTH×QP_LW 个 FF，
    //   每项一个写使能译码），关键路径的终点就是这份寄存器副本的写使能。两半区本来就各有自己的读写指针、
    //   互不访问，拆开后每块一读一写，各成一块 MLAB；写入条件与原写口逐拍相同（停放写高区 = 写 rq_pfifo，入队 / 并回写低区 = 写 rq_mfifo）。
    (* ramstyle = "mlab" *) reg [QP_LW-1:0] rq_mfifo [RQ_DEPTH];
    (* ramstyle = "mlab" *) reg [QP_LW-1:0] rq_pfifo [RQ_DEPTH];
    reg [RQ_PTR_W-1:0]  rq_wp, rq_rp;
    reg [RQ_PTR_W-1:0]  pk_wp, pk_rp;
    reg [LANE_QPS-1:0] rq_in_queue;
    wire        rq_empty = (rq_wp == rq_rp);
    wire        rq_full  = ((rq_wp - rq_rp) == RQ_PTR_W'(RQ_DEPTH-1));
    wire [QP_LW-1:0]  rq_head_qp = rq_mfifo[rq_rp];
    wire        pk_empty = (pk_wp == pk_rp);
    wire        pk_full  = ((pk_wp - pk_rp) == RQ_PTR_W'(RQ_DEPTH-1));
    wire [QP_LW-1:0]  pk_head_qp = rq_pfifo[pk_rp];
    // synthesis translate_off
    // 峰值占用：深度按活跃 QP 契约定成 RQ_DEPTH=64，台子按 dut.sim_rq_max_occ /
    //   dut.sim_pk_max_occ 取数——活跃 QP ≤ ACTIVE_QPS_LANE（32）时峰值必须 ≤ 32，即留 2 倍余量。
    //   这两个是 1 拍寄存的观测量，不参与综合。
    int sim_rq_max_occ = 0;
    int sim_pk_max_occ = 0;
    always @(posedge clk) begin
        if (!rst) begin
            if (int'(rq_wp - rq_rp) > sim_rq_max_occ) sim_rq_max_occ <= int'(rq_wp - rq_rp);
            if (int'(pk_wp - pk_rp) > sim_pk_max_occ) sim_pk_max_occ <= int'(pk_wp - pk_rp);
        end
    end
    // 参数自检：就绪队深度必须是 2 的幂且装得下一个活跃集（见 roce_pkg 的 rq_depth_ok()）。
    initial begin
        if (!roce_pkg::rq_depth_ok())
            $fatal(1, "roce_req: RQ_DEPTH=%0d (RQ_PTR_W=%0d) 不是 2 的幂或装不下 ACTIVE_QPS_LANE=%0d",
                   roce_pkg::RQ_DEPTH, roce_pkg::RQ_PTR_W, roce_pkg::ACTIVE_QPS_LANE);
    end
    // synthesis translate_on

    // ---- deadline 定时器：「armed 位图 + deadline 表 + 每拍扫一项」
    //   armed 每 QP 1 位，留寄存器位图：判定 timer_expired / rnr_expired 只需每拍并行读它（32 位与门）。
    //   deadline 值只有「写入者」与「扫描器」两处按索引访问 -> 进 M20K（32 深 × 22 位，单写口 + 单读口）。
    //   读口寄存一拍，扫描下标延一拍对齐。
    (* ramstyle = "no_rw_check,m20k" *) reg [21:0] dl_dead  [LANE_QPS];
    (* ramstyle = "no_rw_check,m20k" *) reg [21:0] rnr_dead [LANE_QPS];
    reg  [LANE_QPS-1:0] dl_armed, rnr_armed;
    reg  [LANE_QPS-1:0] tmo_pend, rnr_pend;      // 扫描结果位图（超时 FIFO 的位图形式）
    reg  [LANE_QPS-1:0] dl_rst_pend;             // 没能当拍写入的 timer_restart 请求
    reg  [LANE_QPS-1:0] rnr_ld_v;                // RNR 装载在队列里还没写成（抑制旧结论）
    reg  [QP_LW-1:0]    tmr_scan_idx, tmr_scan_idx_d;
    reg  [QP_LW-1:0]    dl_wr_qp;                // 上一拍写口地址（陈旧读抑制）
    reg                 dl_wr_v;                 // 上一拍写口真的写了（脉冲，只抑制那一拍）
    reg  [21:0]         dl_rd_q, rnr_rd_q;
    reg [21:0] free_counter;   // 自由运行 22 位，每 timer_tick 加 1

    // ------------------------------------------------------------ 主状态机
    localparam [4:0] REQ_IDLE = 5'd0, REQ_LOAD = 5'd1, REQ_TX_ADDRESS = 5'd2, REQ_TX_WAIT = 5'd3, REQ_TX_COMPUTE = 5'd4,
                     REQ_TX_TRANSLATE = 5'd5, REQ_TX_TRANSLATE_WAIT = 5'd6, REQ_TX_PUSH = 5'd7, REQ_RX_CLASSIFY = 5'd8, REQ_WALK_START = 5'd9,
                     REQ_WALK_WAIT2 = 5'd10, REQ_WALK_DECIDE = 5'd11, REQ_RESTART = 5'd12, REQ_RESP_TRANSLATE = 5'd13, REQ_RESP_TRANSLATE_WAIT = 5'd14,
                     REQ_RESP_WRITE_REQUEST = 5'd15, REQ_RESP_WRITE_DATA = 5'd16, REQ_RESP_FINISH = 5'd17, REQ_CQE = 5'd18, REQ_DRAIN = 5'd19,
                     REQ_WRITE_BACK = 5'd20, REQ_WALK_WAIT1 = 5'd21;
    localparam [2:0] EVENT_ACK = 3'd0, EVENT_NAK_SEQUENCE = 3'd1, EVENT_RNR_NAK = 3'd2, EVENT_NAK_ERROR = 3'd3, EVENT_READ_RESPONSE = 3'd4,
                     EVENT_TIMEOUT = 3'd5, EVENT_RNR_DONE = 3'd6;
    reg  [4:0]   state, cqe_return_state;
    reg  [1:0]   dispatch_reason;          // 0 发送 1 收包 2 超时 3 RNR 到期
    reg          prefer_tx;                // 收发都有时轮流服务，避免连续 READ 响应把重发/新请求饿住
    // B6501：寄存器只存 **lane 局部索引**（QP_LW=5 位），全局 qp_index 由常量 LANE_IDX 现拼。
    //   原因：qp_index[LANE_BITS-1:0] 在四个写点全部恒等于 LANE_IDX——
    //     rx_header.qp_index（roce_rx_qpn_split 按 qp_index[LANE_W-1:0] 分发，只送到属主 lane）、
    //     超时/RNR 扫描（(lq << LANE_BITS) | LANE_ID）、tx_pick（{tx_pick, LANE_IDX}）。
    //   所以低 2 位每 lane 两个 flop 是恒定值，却在 STA 里以 _Duplicate 副本跨区布线
    //   （qp_index[1] 副本 → Mux_101，−0.310）。改成局部寄存器后这 4 个 flop 与全部副本消失，
    //   宽 mux 的支路数也少两个常量支路；下游读写点语义逐位不变。
    //   另外 qp_lidx 直接是寄存器的全部，索引/移位不再从 7 位里截 5 位，少一层位选。
    reg  [QP_LW-1:0] qp_lidx;
    reg  [WQE_RING_W-1:0] cur_ring;      // 本轮处理 QP 绑定的 WQE 环号（REQ_LOAD 锁存；槽位地址的行号）
    // 全局号只在端口/编码边界出现一次：QPC 读口地址、tx_job、UD deth_src_qp、CQE、debug。
    wire [QP_W-1:0]  qp_index = {qp_lidx, LANE_IDX};
    // 当前 QP 是不是本机目的（qp_lb_q 32 选 1 先寄存；qp_lidx 在 IDLE 定下、处理期间不变，COMPUTE 时早已稳定）
    reg          qp_lb_cur;
    always @(posedge clk) qp_lb_cur <= qp_lb_q[qp_lidx];
    reg  [511:0] qp_context;
    // qp_context 仍是「本包处理期间不变」的 QPC 快照，装载分两段：
    //   REQ_LOAD 拍装 [2:0]（state，寄存器镜像，与原组合读同拍同值）并置 ctx_pending；
    //   读口 0 的地址恒为 qp_index（寄存器），LOAD 那一沿读出，下一拍（LOAD 之后第一个状态）
    //   数据到达即装 [511:3]。LOAD 之后的第一个状态（TX_ADDRESS / RX_CLASSIFY / WALK_START）
    //   都只用 [2:0]，[511:3] 最早在第二个状态才被用到，所以正常情况下**不增加拍数**。
    //   只有那一沿正好有主机 QPC 写入（rd0_fresh=0）时原地多停一拍重读。
    reg          ctx_pending;
    wire         ctx_ready = qpc_rd0_fresh && (qpc_rd0_addr_q[QP_W-1:0] == qp_index);
    assign       qpc_rd0_addr = 16'(qp_index);
    assign       debug_qp_context_low = qp_context[31:0];
    rx_hdr_t     header;
    reg  [2:0]   event_kind;
    reg  [23:0]  retire_psn;            // 退休门限：结束 PSN <= retire_psn 的 WQE 退休
    // B6503 簇 A：meta_ram 读出的**派生量**寄存版，供 walk/restart/resp_finish 用。
    //   原写法里 meta_psn_end = meta_psn_start + meta_packet_count 是纯组合 wire，直接在
    //   REQ_WALK_DECIDE 里参与 retire_psn - meta_psn_end 与 retire_psn + 1 == meta_psn_end，
    //   于是 M20K 输出 → 24 位加法 → 24 位减法/比较 → 状态机下态 mux 全在一拍内完成
    //   （B6502 STA 最差路径 10.182 ns > 4 ns 周期，−0.228）。修法：walk 路径上 REQ_WALK_WAIT2
    //   那一拍原本只是空转（等 M20K 读出），在那一拍把 start / count / end 寄存下来，
    //   判定拍就只剩一级减法和符号判断。**不增加拍数**（WAIT1/WAIT2 本来就在）。
    //   语义不变：ram_read_address 自 REQ_WALK_START 写入后，到 REQ_RESP_FINISH 之间不再改写
    //   （TX 取指与 walk 不会交错），寄存版与读出值逐位相同。REQ_TX_COMPUTE 仍用原组合
    //   wire —— 那条路径只取 [23:0]/[47:24] 的位选，不含加法，且 TX 侧没有空拍可利用。
    reg  [23:0]  meta_psn_start_q;      // REQ_WALK_WAIT2 采样的 WQE 起始 PSN
    reg  [23:0]  walk_psn_off_q;        // REQ_WALK_WAIT2 采样的 retire_psn - 起始 PSN（只在 DECIDE 用）
    reg  [23:0]  meta_psn_end_q;        // 同上，起始 PSN + 包数（已在 WAIT2 算好）
    reg  [7:0]   nak_syndrome;
    reg          payload_consumed, handling_rx;
    reg          rsp_done_sent;          // 本轮的 done 已在 REQ_RESP_FINISH 给过（WRITE_BACK 不再给）
    // 工作副本
    reg  [15:0]  tx_index, unacked_index;
    reg  [23:0]  next_psn, unacked_psn;
    reg  [31:0]  tx_offset;
    reg          tx_started, local_error, rnr_waiting;
    reg          recovering;
    reg          rto_hold;              // 工作副本：本轮 recovery 的重发还没交给 TX
    reg  [23:0]  recover_psn;           // 工作副本：本轮 recovery 的起点
    reg          old_nak_q;             // REQ_WALK_WAIT2 算好：NAK-SEQ 的 PSN 不比本轮起点新（B6460 的旧 NAK 条件，只在 DECIDE 用）
    reg  [12:0]  rsp_last; // 工作副本：本 QP 上一个 READ 响应 PSN 的低 13 位
    reg          rsp_back_q;            // REQ_RX_CLASSIFY 算好：本 READ 响应 PSN ≤ 上一个（只在 DECIDE 用）
    reg  [2:0]   retry_left, rnr_retry_left;
    // ADP 工作副本与 WAIT2 预算的判定（DECIDE 只看寄存器）
    reg  [4:0]   adp_lvl;               // 本 QP 的 ADP 档位（REQ_LOAD 装、REQ_WRITE_BACK 写回）
    reg  [4:0]   adp_rto;               // REQ_LOAD 装：本 QP 定时器当前的有效指数（超时派发时 = 刚到期的那一档）
    reg  [4:0]   adp_q;                 // REQ_LOAD 装：本 QP 的有效 Q（qp_q_eff，含下限与钳位）
    reg          adp_short_q;           // 这次超时是 ADP 短超时（有效指数 < 有效 Q）
    reg  [4:0]   adp_lvl_up_q;          // 超时后的新档位 min(lvl + STEP, Q)
    // DECIDE 的 NAK / 超时分支只看这几个寄存器（WAIT2 算好），输入比改前的 retry_left == 0（3 位）还少，不加级：
    reg          rty_exc_q;             // 报 RETRY_EXC：retry_left == 0 且不是 ADP 免扣的短超时；升到 Q 的那一次是 retry_left ≤ 1
    reg          rty_dec_q;             // 扣 retry：不是「recovering 中采纳更新的洞」的 NAK，也不是 ADP 免扣的短超时
    reg  [2:0]   rty_next_q;            // 扣完之后的 retry_left（升到 Q 的那一次扣 2，其余扣 1），DECIDE 直接装
    wire [4:0]   adp_q_now   = adp_q;
    wire [5:0]   adp_lvl_sum = {1'b0, adp_lvl} + {4'd0, adp_step_q};
    wire         adp_short_now = (adp_rto < adp_q_now);
    wire         adp_reach_now = (adp_lvl_sum >= {1'b0, adp_q_now});
    // 超时且短超时、升 STEP 档后仍未到 ack_timeout：不扣 retry，retry_left = 0 也照常重发
    wire         adp_free_now  = (event_kind == EVENT_TIMEOUT) && adp_short_now && !adp_reach_now;
    // 超时且短超时、这一次升到有效 Q：CX7 的总时长 ≈ retry_cnt × Ttr（NVIDIA qp_total_timeout = ack_timeout × retry_num），
    //   短档一路升上来约用掉 1 个 Ttr（STEP 1 时 Σ = 2^Q − 2^lvl0），所以这一次扣 2（短档那 1 个 Ttr + 本次），之后标准超时
    //   扣到 0 再来一次报错：总 = Σ短档 + (retry_cnt − 1) × Ttr ≈ retry_cnt × Ttr。retry_left ≤ 1 时这一次直接报 RETRY_EXC。
    //   CX7 实测（-u 14、retry 7，有效 Ttr 537 ms）：ADP 重发 5～8 次（共约 0.44～0.52 s）、标准重发 5 次、第 6 次标准超时报错，
    //   报错时刻 3.66～3.73 s；这里同一参数是标准重发 5 次、第 6 次报错，时刻 7 × 537 ms − 2^lvl0 × 4.096 µs ≈ 3.72～3.75 s。
    wire         adp_promote_now = (event_kind == EVENT_TIMEOUT) && adp_short_now && adp_reach_now;
    // 进展后的档位：DEC_MODE 0 降 2 档（NVIDIA TO_DIV_4）、1 降 1 档（TO_DIV_2）、2 回 MIN（TO_LOW_BOUND，原行为）、
    //   3 不变（CX7 默认 profile 实测：1 / 2 / 4 / 16 / 256 个 ACK、空闲 0.1～5 s 之后首次超时都还在原档）；下限都是 MIN。
    function automatic [4:0] adp_prog_f(input [4:0] x, input [1:0] dec, input [4:0] mn);
        logic [5:0] dn;
        begin
            dn = {1'b0, x} - ((dec == 2'd0) ? 6'd2 : (dec == 2'd1) ? 6'd1 : 6'd0);
            if (dec == 2'd2 || dn[5] || dn[4:0] < mn) adp_prog_f = mn;
            else                                     adp_prog_f = dn[4:0];
        end
    endfunction
    // 进展点（WALK 退休整条 WQE、ACK 推进 unacked、READ 响应落地）装的是寄存好的 adp_lvl_prog_q，不在 DECIDE 里现算：
    //   adp_lvl_prog_q 每拍 = adp_prog_f(adp_lvl_ld)，adp_lvl_ld 只在 REQ_LOAD 装（= 本轮派发开始时的档位），派发内不变。
    //   用 adp_lvl_ld 而不是 adp_lvl：一个 ACK 退休好几条 WQE 时 WALK 循环会经过好几次进展点，按 adp_lvl 现算就会一个 ACK 降好几次；
    //   用装载值则一次派发（一个 ACK / 一个 READ 响应）只算一次进展，与 NVIDIA「On Forward Progress (e.g., ACK received)」一致。
    //   依据（至少隔 1 拍）：REQ_LOAD 那拍末装 adp_lvl_ld，下一拍末 adp_lvl_prog_q 才是新值；最早的进展点 REQ_WALK_DECIDE 是
    //   LOAD → WALK_START → WAIT1 → WAIT2 → DECIDE（距 LOAD 4 拍），REQ_RESP_FINISH 前面还有 RX_CLASSIFY / RESP_TRANSLATE 等更多拍，
    //   ctx_pending 停拍只会更晚；派发内的超时升档（DECIDE 写 adp_lvl）之后不会再有进展点。下面的仿真断言逐拍核对，
    //   并记下进展点距 REQ_LOAD 的最小拍数（sim_adp_prog_min_age，台子打印，要求 ≥ 2）。
    reg  [4:0]   adp_lvl_ld;
    reg  [4:0]   adp_lvl_prog_q;
    always @(posedge clk) adp_lvl_prog_q <= adp_prog_f(adp_lvl_ld, adp_dec_q, adp_min_q);
    reg  [4:0]   reads_outstanding;
    reg  [5:0]   ack_counter;
    // 当前包
    reg  [12:0]  chunk_length;
    reg          packet_first, packet_last;
    reg  [23:0]  wqe_psn_start, wqe_packet_count;
    reg  [63:0]  physical_address0, physical_page1;
    reg  [7:0]   cqe_status;          // CQE 状态
    reg  [15:0]  cqe_wqe_index;         // CQE 对应的 WQE 索引
    reg  [7:0]   cqe_opcode;
    reg  [31:0]  cqe_length;
    reg          cqe_signaled;

    // ------------------------------------------------------------ WQE / meta 环的读口（B6458）
    // TX_ADDRESS 那一拍用**组合**地址，省掉原来的 TX_WAIT。
    //   原来 ram_read_address 是寄存器（TX_ADDRESS 末尾写入），而 M20K 的读也是寄存读
    //   （`wqe_read_data <= wqe_ram[ram_read_address]`），于是 TX_ADDRESS 那一沿读到的是
    //   **旧地址**的槽，必须再等一拍（TX_WAIT）才拿到本槽的数据——TX_WAIT 存在的唯一原因
    //   就是这一次「地址 → 数据」的延迟。
    //   现在 TX_ADDRESS 拍把地址直接送到 RAM 读口：那一沿读到的就是本槽，下一拍
    //   （TX_COMPUTE）直接可用，每包省 1 拍（单 QP 13 → 12 拍，再叠加包间流水）。
    //   其余状态仍走寄存器 ram_read_address，所以 walk 路径（WALK_START 写寄存器、
    //   WALK_WAIT1/2 读）与流水期间的读时序逐拍不变；packet_first 那一拍写进 meta 的
    //   {psn_start, packet_count} 也在下一个 TX_ADDRESS 拍被读到（同一沿写、下一沿读）。
    //   **不能只删 TX_WAIT 而不改这里**：那样 TX_COMPUTE 读到的是上一个槽（首包拿到全 0，
    //   现象是 chunk_length=0 / 物理地址 0，后续包沿用上一包的元数据）。定向台子
    //   test/sim/req_tx_pipeline 场景 1 就是抓这个的。
    wire [WQE_ADDR_W-1:0] tx_slot_address = {cur_ring, tx_index[4:0]};
    wire [WQE_ADDR_W-1:0] ram_read_port    = (state == REQ_TX_ADDRESS) ? tx_slot_address
                                                                      : ram_read_address;
    always @(posedge clk) begin
        wqe_read_data  <= {160'd0, wqe_ram[ram_read_port]};
        meta_read_data <= meta_ram[ram_read_port];
    end

    // B6418：写回后那拍不再把 qp_index 挡掉，而是用「写回值本身」算出的资格位替换它。
    //   B6417 的挡法让单 QP 每包在 IDLE 白等 1 拍（每包 14.25 → 14.64 拍，client write −2.6%）；
    //   多 QP 时 round-robin 能选别的 QP 填上，所以只伤单 QP。
    //   REQ_WRITE_BACK 那拍状态机工作副本（tx_index / next_psn / unacked_psn / local_error / rnr_waiting）
    //   就是要写进 qp_* 的值（同一 always 块里写回排在 qp_state_change 之后，同拍写回优先），
    //   所以在那拍寄存 tx_self_eligible_q，下一拍 IDLE 用它代替 tx_eligible_q[qp_index]——
    //   与 tx_eligible_q 两拍后按写回值重算的结果逐位一致，不会重复派发。
    //   qp_fetch_done[qp_lidx] 先寄存一拍（fetch_done_current）：只增不减，晚 1 拍是保守的；
    //   qp_index 从 REQ_LOAD 到 REQ_WRITE_BACK 都不变，寄存值在写回那拍已对准本 QP。
    //   全是寄存器项，16 路选路不进比较器，不重新引入 B6416 的扫描关键路径。
    reg  [15:0] fetch_done_current;
    reg         tx_self_eligible_q;
    always @(posedge clk) begin
        fetch_done_current <= qp_fetch_done[qp_lidx];
        // PFC 门控也要挡这条旁路：它替代的是 tx_eligible_q[qp_index]，若不带
        // !tx_pfc_blocked_q[qp_index]，每次 pause 都会从旁路多放一个包出去。
        tx_self_eligible_q <= (fetch_done_current != tx_index) && !local_error && !rnr_waiting &&
                              (24'(next_psn - unacked_psn) < 24'd2048) &&
                              tx_rate_ready_l[qp_lidx] &&   // qp_index = {qp_lidx, LANE_IDX} 恒属本 lane
                              !tx_pfc_blocked_q[qp_lidx];
    end

    // 候选向量在 lane 局部域拼（32 位变址移位），qp_index 的低 LANE_BITS 位恒等于 LANE_ID
    wire [LANE_QPS-1:0] tx_writeback_mask = tx_writeback_d ? (LANE_QPS'(1) << qp_lidx)
                                                           : LANE_QPS'(0);
    wire [LANE_QPS-1:0] tx_candidates = ((tx_eligible_q & ~tx_writeback_mask) |
                                       (tx_self_eligible_q ? tx_writeback_mask : LANE_QPS'(0))) & qp_is_rts;
    assign {tx_any, tx_pick} = rr_pick(tx_candidates, tx_round_robin);
    // 队头 QP 是否已满足 tx_candidates（资格检查，出队条件）
    wire rq_head_eligible = !rq_empty && tx_candidates[rq_head_qp];
    // 出队条件（主状态机 REQ_IDLE 中 rq_head_eligible 路径成立时拉起，入队 always 块消费）——
    // 避免 rq_rp / rq_in_queue 跨 always 块双驱动（Quartus Error 13264）。
    // 条件镜像 REQ_IDLE 分支中进 rq_head_eligible 路径的精确保护条件。
    wire rq_deq = rq_head_eligible &&
                  (state == REQ_IDLE) &&
                  !(ctx_pending && !ctx_ready) &&
                  !(rx_header_valid && !rx_header_ready && !(tx_any && prefer_tx)) &&
                  !(|timer_expired) && !(|rnr_expired);
    // ------------------------------------------------------------ 每 QP 上下文存储器
    // QP_NUM 128 → 1024（之后 8192）后每 QP 状态不能再全用寄存器组，这里把「只在上下文切换时
    //   整块进出」的字段搬进 M20K，合计 130 位 × LANE_QPS。按「主机改 QP 状态（qsc）时整字数不同」
    //   分三组，每组一个写口、一个读口：
    //     ctx 组 63 位 {tx_offset, tx_started, recover_psn, ack_counter}  qsc 且新状态 ≤ INIT 时整字重写
    //     rty 组 54 位 {next_psn, unacked_psn, retry_left, rnr_retry_left}
    //                                                                    qsc 无条件取 QPC 的 sq_psn / 两项
    //     rsp 组 13 位 {rsp_last}                                        qsc 不碰，只由包尾写回
    //   把 next_psn / unacked_psn 并进 rty 组：它们的写选通（qsc 无条件 / 包尾写回）与 rty 组
    //   逐拍相同，所以既不新增写口也不新增 M20K；原来每拍并行读它们的四处改成寄存影子：
    //     · 定时器按住判定（rto_hold_q || unacked==next）与 timer_expired 的 !(unacked!=next)  → psn_eq_q
    //     · tx_eligible_q 的窗口 (next − unacked) < 2048                                     → txwin_ok_q
    //     · READ 响应快路径 rc_coh_q 的 unacked_psn[rc_qp] == rc_psn_next                     → qpr_rty_q.unacked_psn
    //       （快路径命中本来就要求 rc_qp == qp_lidx，读口处理期间恒指向 qp_lidx）
    //   留在寄存器里的每 QP 字段（tx_index / unacked_index / local_error / rnr_waiting / recovering /
    //   reads_outstanding / rto_hold_q / rtx_epoch / adp_lvl / sqd_* / 取指三阵列）每拍都被
    //   lane 宽并行逻辑读（取指资格、发送资格、READ 在途求和），等取指 / 发送改成事件式再搬。
    //
    // 时序：主状态机是 IDLE → LOAD 两拍，IDLE 拍本来就在算「下一步选哪个 QP」（qp_lidx 的 D 端）。
    //   把同一个值当 RAM 读地址发出，寄存读在 IDLE 末给出数据，LOAD 拍直接装载——**不增加拍数**。
    //   这一点与 roce_resp 的每 QP 状态存储不同（那边 IDLE 与 LOAD 合一，只能靠写回后那一拍的旁路顶）。
    //   写只在包尾（REQ_WRITE_BACK）整块写回，包中间不碰 RAM。
    //
    // 写语义与原寄存器组逐位一致（原来是同一个循环里的 if (qsc_l) … else if (wb_go …)）：
    //   qsc 且新状态 ≤ INIT → ctx 组写 {0, 0, QPC 的 sq_psn, 0}，rty 组写 QPC 的 retry / rnr_rty
    //   qsc 且新状态 >  INIT → ctx 组保持，rty 组照写 QPC 的两项（**无条件**，不保持）
    //   写回                  → 三组都按工作副本整字写
    //   同拍同 QP 既有 qsc 又有写回 → qsc 赢，写回整条作废（原 else-if 的顺序）
    // 每个 RAM 每拍只有一次写：qsc 撞上不同 QP 的写回时进单深待写槽 qsc_pend，写口空出的下一拍补写。
    //
    // 读透传：RAM 是 no_rw_check，同址读写同沿读到旧值。包尾写之后隔着一拍 IDLE 才读，天然不撞；
    //   唯一会撞的是 qsc 正好落在「读那一拍」（IDLE）——那一拍的写数据寄存一拍（qsc_wr_d_*），装载时
    //   盖过读出值。这正是原实现「qsc 在 IDLE 拍清数组、下一拍 LOAD 读到清零值」的情形；不盖就会带着
    //   旧值写回，把主机刚写的清零覆盖掉。
    typedef struct packed {
        logic [31:0] tx_offset;      // qp_tx_index 这个 WQE 已发字节
        logic        tx_started;     // qp_tx_index 这个 WQE 已发过首包（meta 已写）
        logic [23:0] recover_psn;    // 本轮 recovery 的起点（判「旧 NAK」用）
        logic [5:0]  ack_counter;    // ACK 合并计数
    } qpr_ctx_t;
    typedef struct packed {
        logic [23:0] next_psn;       // 写选通与 rty 组逐拍相同，并进这一组不新增 M20K
        logic [23:0] unacked_psn;
        logic [2:0]  retry_left;
        logic [2:0]  rnr_retry_left;
    } qpr_rty_t;
    typedef struct packed {
        logic [12:0] rsp_last;       // 上一个 READ 响应 PSN 的低 13 位
    } qpr_rsp_t;
    localparam int QPR_CTX_W = $bits(qpr_ctx_t);   // 63
    localparam int QPR_RTY_W = $bits(qpr_rty_t);   // 54（并入 next_psn / unacked_psn）
    localparam int QPR_RSP_W = $bits(qpr_rsp_t);   // 13
    (* ramstyle = "no_rw_check,m20k" *) reg [QPR_CTX_W-1:0] qp_ctx_ram [LANE_QPS];
    (* ramstyle = "no_rw_check,m20k" *) reg [QPR_RTY_W-1:0] qp_rty_ram [LANE_QPS];
    (* ramstyle = "no_rw_check,m20k" *) reg [QPR_RSP_W-1:0] qp_rsp_ram [LANE_QPS];
    // 复位后没写过的项读出来要等于原来的复位值（RAM 内容不扫，同 roce_resp 的 qpd_init_* 手法）。
    //   rsp 组原实现不复位，所以不要有效位，读出什么用什么。
    reg  [LANE_QPS-1:0] qpr_ctx_init, qpr_rty_init;

    // ---- 读口地址：IDLE 拍按「下一步选哪个 QP」给出，与 qp_lidx 的 D 端同一套优先级
    //   （收包 > 超时 > RNR 到期 > 发送轮转；超时 / RNR 的遍历向下计数、后写的赢 = 最低的置位下标）。
    wire idle_rx_v = rx_header_valid && !rx_header_ready && !(tx_any && prefer_tx);
    reg  [QP_LW-1:0] idle_sel;
    // idle_sel 加入 rq_head_qp 路径（优先级：收包 > 超时 > RNR > 发送；发送分支先看 rq 再看 rr_pick）
    always_comb begin
        idle_sel = rq_head_eligible ? rq_head_qp : (tx_any ? tx_pick : QP_LW'(0));
        if (|rnr_expired)
            for (int lq = LANE_QPS - 1; lq >= 0; lq--) if (rnr_expired[lq]) idle_sel = QP_LW'(lq);
        if (|timer_expired)
            for (int lq = LANE_QPS - 1; lq >= 0; lq--) if (timer_expired[lq]) idle_sel = QP_LW'(lq);
        if (idle_rx_v)
            idle_sel = rx_header.qp_index[QP_W-1:LANE_BITS];
    end
    // IDLE 拍发地址、LOAD 拍用数据；其余状态按当前 QP 读（与装载无关，只为断言能核）。
    wire [QP_LW-1:0] qpr_rd_idx = (state == REQ_IDLE) ? idle_sel : qp_lidx;
    qpr_ctx_t qpr_ctx_q;              // 寄存读：拍 T 给地址，T+1 出数据
    qpr_rty_t qpr_rty_q;
    qpr_rsp_t qpr_rsp_q;
    reg  [QP_LW-1:0] qpr_rd_idx_q;    // 上一拍读的地址（仿真断言用）
    always @(posedge clk) begin
        qpr_ctx_q <= qp_ctx_ram[qpr_rd_idx];
        qpr_rty_q <= qp_rty_ram[qpr_rd_idx];
        qpr_rsp_q <= qp_rsp_ram[qpr_rd_idx];
        qpr_rd_idx_q <= rst ? QP_LW'(0) : qpr_rd_idx;
    end

    // ------------------------------------------------------------ WQE / meta 环池（绑定 / 收回 / 租期 / 在途）
    // 环号绑定在 QP 上：取指 move 时从空闲 FIFO 头取一个空环（qp_ring / qp_ring_v），
    // 读回按 owner FIFO 里记的环号写回；WQE 全部退休、且环上没有取指在途后由扫描器收回。
    // 收回扫描器两拍流水，每拍扫一个 QP：第 1 拍记候选（rscan_v/qp/ring），第 2 拍复核后归还。
    wire rscan_proc_q  = (state != REQ_IDLE) && (qp_lidx == rscan_ptr);
    wire rscan_pipe_q  = (fetch_sel_valid && (fetch_sel_qp == rscan_ptr)) ||
                         (fetch_req_valid && (fetch_req_qp == rscan_ptr)) ||
                         (fetch_fired_d   && (fetch_fired_qp_d == rscan_ptr));
    // IDLE 这一拍若正要派发这个 QP（收包 / 超时 / RNR / 发送），就不收：派发后主状态机在
    // REQ_LOAD 锁存的 cur_ring 会指向已归还、可能被别的 QP 绑走的环。idle_disp_go 是 IDLE
    // 真正离开 IDLE 的条件（与下面的 case 各项一一对应；卡在 ctx 重读时不算派发）。
    wire idle_disp_go  = !(ctx_pending && !ctx_ready) &&
                         (idle_rx_v || (|timer_expired) || (|rnr_expired) || rq_head_eligible || tx_any);
    wire rscan_idle_q1 = (state == REQ_IDLE) && idle_disp_go && (idle_sel == rscan_ptr);
    wire rscan_idle_q2 = (state == REQ_IDLE) && idle_disp_go && (idle_sel == rscan_qp);
    wire rscan_cand    = qp_ring_v[rscan_ptr] &&
                         (qp_fetch_issued[rscan_ptr] == qp_fetch_done[rscan_ptr]) &&
                         (qp_fetch_done[rscan_ptr] == qp_unacked_index[rscan_ptr]) &&
                         !rscan_proc_q && !rscan_pipe_q && !rscan_idle_q1;
    wire rscan2_proc_q = (state != REQ_IDLE) && (qp_lidx == rscan_qp);
    wire rscan2_pipe_q = (fetch_sel_valid && (fetch_sel_qp == rscan_qp)) ||
                         (fetch_req_valid && (fetch_req_qp == rscan_qp)) ||
                         (fetch_fired_d   && (fetch_fired_qp_d == rscan_qp));
    wire rscan_ok      = rscan_v &&
                         qp_ring_v[rscan_qp] && (qp_ring[rscan_qp] == rscan_ring) &&
                         (qp_fetch_issued[rscan_qp] == qp_fetch_done[rscan_qp]) &&
                         (qp_fetch_done[rscan_qp] == qp_unacked_index[rscan_qp]) &&
                         !rscan2_proc_q && !rscan2_pipe_q && !rscan_idle_q2 && ring_idle[rscan_ring];
    wire rel_go        = rscan_ok;
    wire bind_go       = fetch_bind_go;
    wire fire_wqe      = fetch_fire && !fetch_req_dbr;
    wire [LANE_QPS-1:0] ring_bind_mask = bind_go ? (LANE_QPS'(1) << fetch_sel_qp) : LANE_QPS'(0);
    wire [LANE_QPS-1:0] ring_rel_mask  = rel_go  ? (LANE_QPS'(1) << rscan_qp)    : LANE_QPS'(0);
    always @(posedge clk) begin
        if (rst) begin
            for (int r = 0; r < WQE_RINGS; r++) begin
                ring_free_fifo[r] <= WQE_RING_W'(r);
                ring_infl[r]      <= 7'd0;
            end
            ring_free_wp <= (WQE_RING_W+1)'(WQE_RINGS);
            ring_free_rp <= '0;
            ring_free_num <= (WQE_RING_W+1)'(WQE_RINGS);
            qp_ring_v    <= '0;
            qp_lease_exp <= '0;
            for (int lq = 0; lq < LANE_QPS; lq++) begin
                qp_ring[lq]  <= '0;
                qp_lease[lq] <= '0;
            end
            rscan_ptr  <= '0;
            rscan_v    <= 1'b0;
            rscan_qp   <= '0;
            rscan_ring <= '0;
        end else begin
            // 绑定（取指 move 拍）：从空闲 FIFO 头取环；租期从这里重新数
            if (bind_go) begin
                qp_ring[fetch_sel_qp]  <= ring_free_head;
                ring_free_rp           <= ring_free_rp + (WQE_RING_W+1)'(1);
            end
            // 收回（扫描第 2 拍）：环压回空闲 FIFO 尾
            if (rel_go) begin
                ring_free_fifo[ring_free_wp[WQE_RING_W-1:0]] <= rscan_ring;
                ring_free_wp <= ring_free_wp + (WQE_RING_W+1)'(1);
            end
            // 空闲环个数：绑环 -1、收回 +1（同拍两者相抵）。与 ring_free_wp - ring_free_rp 逐拍相同。
            if (bind_go && !rel_go)
                ring_free_num <= ring_free_num - (WQE_RING_W+1)'(1);
            else if (rel_go && !bind_go)
                ring_free_num <= ring_free_num + (WQE_RING_W+1)'(1);
            qp_ring_v <= (qp_ring_v | ring_bind_mask) & ~ring_rel_mask;
            // 租期：绑定 / 收回清 0；每取走一个 WQE 加 1，满 32 个置过期位
            for (int lq = 0; lq < LANE_QPS; lq++) begin
                if (bind_go && (fetch_sel_qp == QP_LW'(lq))) begin
                    qp_lease[lq]     <= '0;
                    qp_lease_exp[lq] <= 1'b0;
                end else if (rel_go && (rscan_qp == QP_LW'(lq))) begin
                    qp_lease[lq]     <= '0;
                    qp_lease_exp[lq] <= 1'b0;
                end else if (fire_wqe && (fetch_req_qp == QP_LW'(lq))) begin
                    if (&qp_lease[lq]) qp_lease_exp[lq] <= 1'b1;
                    qp_lease[lq] <= qp_lease[lq] + WQE_LEASE_LG'(1);
                end
            end
            // 环上在途 WQE 读计数：fire 加、真正写进环 RAM 的那一拍（RAM 写同拍）减。
            // 不受 QP 复位影响；收回必须等它归零。
            for (int r = 0; r < WQE_RINGS; r++) begin
                ring_infl[r] <= ring_infl[r]
                    + ((fire_wqe && (fetch_req_ring == WQE_RING_W'(r))) ? 7'd1 : 7'd0)
                    - ((wqe_write_enable && (wqe_write_address[WQE_ADDR_W-1:5] == WQE_RING_W'(r))) ? 7'd1 : 7'd0);
            end
            // 扫描器第 1 拍：扫下一个 QP，记下候选（第 2 拍复核）
            rscan_v    <= rscan_cand;
            rscan_qp   <= rscan_ptr;
            rscan_ring <= qp_ring[rscan_ptr];
            rscan_ptr  <= rscan_ptr + QP_LW'(1);
        end
    end
    // ---- 写口仲裁：包尾整字写 / qsc 重写二选一，三组共用同一套选通
    //   两个「不写回」的来源与原实现逐拍一致：本轮被主机改过状态（proc_abort_q，wb_go = 0）、
    //   包尾那拍正好卡在 QPC 读口重读（ctx_pending && !ctx_ready，整个 case 停一拍、wb_go 保持 0）。
    wire             wb_now  = !rst && (state == REQ_WRITE_BACK) && !(handling_rx && !payload_consumed) &&
                               !proc_abort_q && !(ctx_pending && !ctx_ready);
    // 原 qsc 写清零循环整段在 if (!rst) 里，复位期间不认状态变化。
    wire             qsc_here = !rst && qp_state_change_valid && (qp_state_change_qp[LANE_BITS-1:0] == LANE_IDX);
    wire [QP_LW-1:0] qsc_qp   = qp_state_change_qp[QP_W-1:LANE_BITS];
    wire             qsc_init = qsc_here && (qp_state_l[qsc_qp*3 +: 3] <= QPS_INIT);
    wire             qsc_same = qsc_here && (qsc_qp == qp_lidx);
    wire             wb_x     = wb_now && !qsc_same;      // 同一 QP 时 qsc 赢，写回整条作废
    reg              qsc_pend_v;                          // 写口被占时 qsc 的待写槽
    reg  [QP_LW-1:0] qsc_pend_qp;
    reg              qsc_pend_init;
    qpr_ctx_t        qsc_pend_ctx;
    qpr_rty_t        qsc_pend_rty;
    wire             pend_wr  = qsc_pend_v && !wb_x;      // 待写槽优先占用写口
    wire             fresh_wr = qsc_here && !wb_x && !pend_wr;
    wire             qsc_wr_v = pend_wr || fresh_wr;
    wire [QP_LW-1:0] qsc_wr_qp   = pend_wr ? qsc_pend_qp   : qsc_qp;
    wire             qsc_wr_init = pend_wr ? qsc_pend_init : qsc_init;
    wire qpr_ctx_t   qsc_wr_ctx;      // 本拍 qsc 的写数据（待写槽 / 新到）
    wire qpr_rty_t   qsc_wr_rty;
    // 结构体类型的 net 不能在声明处赋初值（Verilator 会当变量初始化、只在 0 时刻算一次），必须显式 assign。
    assign qsc_wr_ctx = pend_wr ? qsc_pend_ctx : {32'd0, 1'b0, qpc_sq_psn(qpc_last_write), 6'd0};
    // qsc 无条件把 next_psn / unacked_psn 都写成 QPC 的 sq_psn（原寄存器组逐拍就是这个语义），
    //   所以并进 rty 组后写数据不变、写选通不变。
    assign qsc_wr_rty = pend_wr ? qsc_pend_rty :
                        {qpc_sq_psn(qpc_last_write), qpc_sq_psn(qpc_last_write),
                         qpc_retry(qpc_last_write), qpc_rnr_rty(qpc_last_write)};
    wire             ctx_wr = wb_x || (qsc_wr_v && qsc_wr_init);
    wire             rty_wr = wb_x || qsc_wr_v;
    wire             rsp_wr = wb_x;                       // rsp 组只由包尾写回更新（qsc 不碰，与原实现一致）
    wire [QP_LW-1:0] wr_qp  = wb_x ? qp_lidx : qsc_wr_qp;
    wire qpr_ctx_t   wr_ctx;
    wire qpr_rty_t   wr_rty;
    wire qpr_rsp_t   wr_rsp;
    assign wr_ctx = wb_x ? {tx_offset, tx_started, recover_psn, ack_counter} : qsc_wr_ctx;
    assign wr_rty = wb_x ? {next_psn, unacked_psn, retry_left, rnr_retry_left} : qsc_wr_rty;
    assign wr_rsp = {rsp_last};

    always @(posedge clk) begin
        if (ctx_wr) qp_ctx_ram[wr_qp] <= wr_ctx;
        if (rty_wr) qp_rty_ram[wr_qp] <= wr_rty;
        if (rsp_wr) qp_rsp_ram[wr_qp] <= wr_rsp;
    end

    // 上一拍落盘的 qsc 写：装载时用来盖掉「同址读写同沿读旧值」的那次读出。
    reg              qsc_wr_d_v;
    reg  [QP_LW-1:0] qsc_wr_d_qp;
    reg              qsc_wr_d_init;
    qpr_ctx_t        qsc_wr_d_ctx;
    qpr_rty_t        qsc_wr_d_rty;
    always @(posedge clk) begin
        qsc_wr_d_v    <= qsc_wr_v && !rst;
        qsc_wr_d_qp   <= qsc_wr_qp;
        qsc_wr_d_init <= qsc_wr_init;
        qsc_wr_d_ctx  <= qsc_wr_ctx;
        qsc_wr_d_rty  <= qsc_wr_rty;
        if (rst) begin
            qsc_pend_v   <= 1'b0;
            qpr_ctx_init <= '0;
            qpr_rty_init <= '0;
        end else begin
            if (pend_wr) qsc_pend_v <= 1'b0;
            if (qsc_here && !fresh_wr) begin        // 写口被占：新到的 qsc 进待写槽
                qsc_pend_v    <= 1'b1;
                qsc_pend_qp   <= qsc_qp;
                qsc_pend_init <= qsc_init;
                qsc_pend_ctx  <= {32'd0, 1'b0, qpc_sq_psn(qpc_last_write), 6'd0};
                qsc_pend_rty  <= {qpc_sq_psn(qpc_last_write), qpc_sq_psn(qpc_last_write),
                                  qpc_retry(qpc_last_write), qpc_rnr_rty(qpc_last_write)};
            end
            if (ctx_wr) qpr_ctx_init[wr_qp] <= 1'b1;
            if (rty_wr) qpr_rty_init[wr_qp] <= 1'b1;
        end
    end

    // REQ_LOAD 装载用的值：上一拍（IDLE，也就是读那一拍）的 qsc 写若撞了同一 QP，用写数据盖掉读出值。
    //   ctx 组被 qsc 写只在「新状态 ≤ INIT」时发生；其余情形读出值即当前值。
    wire             qpr_byp = qsc_wr_d_v && (qsc_wr_d_qp == qp_lidx);
    wire qpr_ctx_t   qpr_load_ctx;
    wire qpr_rty_t   qpr_load_rty;
    wire qpr_rsp_t   qpr_load_rsp;
    assign qpr_load_ctx = (qpr_byp && qsc_wr_d_init) ? qsc_wr_d_ctx :
                          (qpr_ctx_init[qp_lidx] ? qpr_ctx_q : qpr_ctx_t'(0));
    // 未写过的项：retry 组读 {7,7}（原复位值），PSN 组读 0（原复位值 next_psn = unacked_psn = 0）。
    assign qpr_load_rty = qpr_byp ? qsc_wr_d_rty :
                          (qpr_rty_init[qp_lidx] ? qpr_rty_q : qpr_rty_t'({24'd0, 24'd0, 3'd7, 3'd7}));
    assign qpr_load_rsp = qpr_rsp_q;

    // ---- next_psn / unacked_psn 的寄存影子（原来四处 lane 宽并行读 RAM 阵列）
    //   更新点与 RAM 写同一沿（rty_wr / wr_qp / wr_rty），所以与原寄存器组逐拍等价：
    //   两个 PSN 只在 qsc（无条件）和包尾写回时变，影子跟着同一批事件变，中间一拍都不差。
    //   qsc 那一路另用 qsc_here 提前一拍更新：写口被包尾写回占用时 qsc 进待写槽、RAM 晚一拍落地，
    //   而原寄存器组是当拍落地；PSN 两项在 qsc 下恒相等、窗口恒满足，提前一拍正好等于原语义。
    //   （寄存器声明在「主状态机拥有的每 QP 状态」段，定时器块在上面。）
    always @(posedge clk) begin
        if (rst) begin
            psn_eq_q   <= '1;      // 复位两项都是 0
            txwin_ok_q <= '1;      // 窗口 0 < 2048
        end else begin
            if (rty_wr) begin
                psn_eq_q[wr_qp]   <= (wr_rty.next_psn == wr_rty.unacked_psn);
                txwin_ok_q[wr_qp] <= (24'(wr_rty.next_psn - wr_rty.unacked_psn) < 24'd2048);
            end
            // qsc 无条件把两项写成同一个值（新状态 ≤ INIT 与否都一样）：相等、窗口满足
            if (qsc_here) begin
                psn_eq_q[qsc_qp]   <= 1'b1;
                txwin_ok_q[qsc_qp] <= 1'b1;
            end
        end
    end

    // synthesis translate_off
    always @(posedge clk) begin
        // 待写槽只有一个：同一拍又来一次 qsc、而槽里的那次这一拍既没补写也没被同一 QP 的写回让出
        //   写口，新到的会被槽里那次盖掉。主机 CSR 写不会这么密，真出现就报出来（要加深待写槽）。
        if (!rst && qsc_here && qsc_pend_v && !pend_wr)
            $fatal(1, "roce_req: QP 状态写撞上未落盘的待写槽（qsc_pend），待写槽要加深");
        // LOAD 拍装载的必须是本 QP 的数据：核对上一次发出的读地址
        if (!rst && (state == REQ_LOAD) && (qpr_rd_idx_q != qp_lidx))
            $fatal(1, "roce_req: 每 QP 上下文 RAM 读地址 %0d 与装载的 QP %0d 不一致", qpr_rd_idx_q, qp_lidx);
    end
    // synthesis translate_on

    // synthesis translate_off
    // 仿真镜像：PSN 已进 qp_rty_ram，这几个台子（roce_sys / req_ctx_ram / req_ready_queue /
    //   req_err_flush）直接层次引用 dut.qp_next_psn[…] / dut.qp_unacked_psn[…] 做核对，这里留一份
    //   只给仿真看的镜像，驱动与 RAM 写口同沿（rst 清 0、其余按 rty_wr）。不参与综合。
    reg  [23:0] qp_next_psn    [LANE_QPS];
    reg  [23:0] qp_unacked_psn [LANE_QPS];
    always @(posedge clk) begin
        if (rst) begin
            for (int lq = 0; lq < LANE_QPS; lq++) begin
                qp_next_psn[lq]    <= 24'd0;
                qp_unacked_psn[lq] <= 24'd0;
            end
        end else if (rty_wr) begin
            qp_next_psn[wr_qp]    <= wr_rty.next_psn;
            qp_unacked_psn[wr_qp] <= wr_rty.unacked_psn;
        end
    end
    // synthesis translate_off
    // 仿真镜像：deadline 表已进 M20K（armed 拆成 dl_armed 位图），台子 req_retx_recover 直接层次
    //   引用 dut.dl_mem[q][22] 判「本 QP 的重传定时器已 armed」。这里按原布局留一份只给仿真看的镜像，
    //   与写口同沿更新。不参与综合。
    reg [22:0] dl_mem [LANE_QPS];
    always @(posedge clk) begin
        if (rst) begin
            for (int lq = 0; lq < LANE_QPS; lq++) dl_mem[lq] <= 23'd0;
        end else begin
            for (int lq = 0; lq < LANE_QPS; lq++)
                dl_mem[lq][22] <= dl_armed[lq] & ~dl_hold_lane[lq];
            if (dl_arm_go) dl_mem[dl_arm_qp][21:0] <= dl_dead[dl_arm_qp];
        end
    end
    // synthesis translate_on

    wire [3:0]   wqe_opcode   = wqe_read_data[3:0];
    wire         wqe_signaled  = wqe_read_data[8];
    wire         wqe_solicited   = wqe_read_data[9];
    wire [31:0]  wqe_length  = wqe_read_data[63:32];
    wire [31:0]  wqe_lkey = wqe_read_data[95:64];
    wire [31:0]  wqe_immediate  = wqe_read_data[127:96];
    wire [63:0]  wqe_local_address  = wqe_read_data[191:128];
    wire [63:0]  wqe_remote_address  = wqe_read_data[255:192];
    wire [31:0]  wqe_rkey = wqe_read_data[287:256];
    // UD（WQE_UD_SEND / WQE_UD_SEND_IMM）从 rsvd[7] 区取两个新字段（sq_wqe_layout 契约）：
    //   dw9[23:0]  = remote_qpn  → BTH Dest QP（UD 的目的 QPN，与 RC 的 QPC dqpn 无关）
    //   dw10[31:0] = remote_qkey → DETH Q_Key（主机序）
    // 这两片在 RC 下恒 0（provider 写 0），不影响既有 RC 路径。
    wire [23:0]  wqe_ud_qpn  = wqe_read_data[9*32 +: 24];
    wire [31:0]  wqe_ud_qkey = wqe_read_data[10*32 +: 32];
    wire         wqe_is_read   = (wqe_opcode == WQE_READ);
    // UD 发送：不分片、单包、无 ACK/PSN。WQE 编码 5/6（roce_pkg），线上 opcode 0x64/0x65。
    wire         wqe_is_ud     = (wqe_opcode == WQE_UD_SEND) || (wqe_opcode == WQE_UD_SEND_IMM);
    wire [3:0]   path_mtu_shift  = 4'(qpc_pmtu(qp_context)) + 4'd7;
    wire [12:0]  path_mtu   = pmtu_bytes(qpc_pmtu(qp_context));
    wire [23:0]  meta_psn_start = meta_read_data[47:24];
    wire [23:0]  meta_packet_count  = meta_read_data[23:0];
    // B6503 簇 A：原来这里还有 meta_psn_end 这个组合 wire（= meta_psn_start + meta_packet_count），
    //   被 REQ_WALK_DECIDE / REQ_RESTART / REQ_RESP_FINISH 消费。现在这三处的消费者一律读
    //   寄存版 meta_psn_end_q（在 REQ_WALK_WAIT2 打拍），故组合 wire 删除。留着只会被
    //   lint 与综合工具会报 unused，并且诱使后来者再接回关键路径。
    wire [31:0]  tx_remaining     = wqe_length - tx_offset;
    wire [23:0]  first_packet_count = (wqe_length == 32'd0) ? 24'd1 : 24'((wqe_length + {19'd0, path_mtu} - 32'd1) >> path_mtu_shift);

    function automatic [7:0] wc_opcode_of(input [3:0] wqe_op);
        // UD 也报 WC_SEND（IBV_WC_SEND）——落进下面的默认分支即可，
        // 这里显式写一行是为了让「UD 的完成码是 SEND、不是 WRITE/READ」在代码里可见。
        wc_opcode_of = (wqe_op == WQE_READ) ? WC_RDMA_READ :
                (wqe_op == WQE_WRITE || wqe_op == WQE_WRITE_IMM) ? WC_RDMA_WRITE : WC_SEND;
    endfunction
    function automatic [7:0] tx_opcode_of(input [3:0] wqe_op, input is_first, input is_last);
        case (wqe_op)
            WQE_WRITE:     tx_opcode_of = (is_first && is_last) ? OP_WRITE_ONLY : is_first ? OP_WRITE_FIRST :
                                   is_last ? OP_WRITE_LAST : OP_WRITE_MIDDLE;
            WQE_WRITE_IMM: tx_opcode_of = (is_first && is_last) ? OP_WRITE_ONLY_IMM : is_first ? OP_WRITE_FIRST :
                                   is_last ? OP_WRITE_LAST_IMM : OP_WRITE_MIDDLE;
            WQE_SEND:      tx_opcode_of = (is_first && is_last) ? OP_SEND_ONLY : is_first ? OP_SEND_FIRST :
                                   is_last ? OP_SEND_LAST : OP_SEND_MIDDLE;
            WQE_SEND_IMM:  tx_opcode_of = (is_first && is_last) ? OP_SEND_ONLY_IMM : is_first ? OP_SEND_FIRST :
                                   is_last ? OP_SEND_LAST_IMM : OP_SEND_MIDDLE;
            // UD 只有一个包（IBTA §9.8.5 的 SEND_ONLY 形态）：不看 is_first/is_last，
            // 恒 0x64/0x65。不做 FIRST/MIDDLE/LAST——UD 没有分片重组语义。
            WQE_UD_SEND:     tx_opcode_of = OP_SEND_ONLY_UD;
            WQE_UD_SEND_IMM: tx_opcode_of = OP_SEND_ONLY_UD_IMM;
            default:       tx_opcode_of = OP_READ_REQ;
        endcase
    endfunction

    // B6439：本包 opcode（REQ_TX_PUSH 拍不变），派生长度全部由它派生
    wire [7:0]  push_opcode = tx_opcode_of(wqe_opcode, packet_first, packet_last);

    // 响应包分类：退休门限 retire_psn（结束 PSN <= retire_psn 的 WQE 都已完成）
    wire [2:0]  rx_event_kind = (header.opcode != OP_ACK)              ? EVENT_READ_RESPONSE :
                          (header.aeth_syndrome[7:5] == 3'b000)       ? EVENT_ACK  :
                          (header.aeth_syndrome[7:5] == 3'b001)       ? EVENT_RNR_NAK  :
                          (header.aeth_syndrome == AETH_NAK_SEQ)      ? EVENT_NAK_SEQUENCE : EVENT_NAK_ERROR;
    wire [23:0] rx_retire_psn    = (rx_event_kind == EVENT_ACK) ? header.psn + 24'd1 : header.psn;
    // B0118 时序：越界判据原来是 aeth_syndrome 译码 → 选 psn / psn+1 → 减 unacked_psn → 比窗口，
    // 串成 6 级进 retire_psn 的装载使能。两种退休点的距离都只由寄存器算好，事件类型只做最后的 2 选 1，
    // 与 (rx_retire_psn - unacked_psn) > window 逐位等价（psn+1-u = (psn-u)+1，模 2^24）。
    wire [23:0] rx_retire_window = 24'(next_psn - unacked_psn);
    wire [23:0] rx_dist_psn      = header.psn - unacked_psn;
    wire [23:0] rx_dist_psn1     = header.psn + 24'd1 - unacked_psn;
    wire        rx_retire_stale  = (rx_event_kind == EVENT_ACK) ? (rx_dist_psn1 > rx_retire_window)
                                                                : (rx_dist_psn  > rx_retire_window);
    // 本 READ 响应 PSN ≤ 上一个响应（rsp_last − psn 的符号位为 0）。两个寄存器的 13 位减法，与 rx_retire_stale 并列，
    // 只进 rsp_back_q 这一个新寄存器。
    wire [12:0] rsp_back_diff    = rsp_last - header.psn[12:0];

    assign translate_valid = (state == REQ_TX_TRANSLATE) || (state == REQ_RESP_TRANSLATE);
    assign translate_protection_domain    = qpc_pd(qp_context);
    // B0118 时序：payload_forward 原来是 state 的组合译码，经 dma_write_valid 进 u_arb 的按 owner 选路
    // （u_req|state → u_arb|write_owner，−0.154）。改成寄存的标志：只在进入 REQ_RESP_WRITE_DATA
    // （REQ_RESP_WRITE_REQUEST 握手那拍）置位、离开（末拍）与复位时清，时时等于 state == REQ_RESP_WRITE_DATA，
    // 下面的仿真断言逐拍核对。
    // B0123 时序：REQ_DRAIN 的译码同样改成寄存的镜像位 payload_drain（u_req|state → rx_payload_ready → u_disp →
    // u_pay_eng_skid 的 2305 位装载使能，B0122 core_clk 余量 0 的簇 A）。在每个进入 REQ_DRAIN 的转移处置位
    // （含 REQ_CQE 回到 cqe_return_state == REQ_DRAIN），离开 REQ_DRAIN 与复位时清，同样逐拍断言。
    reg    payload_forward;
    reg    payload_drain;
    // synthesis translate_off
    // 进展点（REQ_WALK_DECIDE / REQ_RESP_FINISH / 快路径的 REQ_RESP_WRITE_REQUEST 执行的那拍）距上一次 REQ_LOAD 执行的拍数；最小值给台子打印
    wire   sim_adp_exec    = !rst && !(ctx_pending && !ctx_ready);
    wire   sim_adp_prog_pt = sim_adp_exec && (state == REQ_WALK_DECIDE || state == REQ_RESP_FINISH);   // 快路径的进展点另在 rc_fast_rd 声明之后查
    int    sim_adp_ld_age = 1000;
    int    sim_adp_prog_min_age = 1000;
    reg    [1:0] sim_adp_dec_d = 2'd0;
    reg    [4:0] sim_adp_min_d = 5'd0;
    wire   sim_adp_cfg_stable = (sim_adp_dec_d == adp_dec_q) && (sim_adp_min_d == adp_min_q);
    // 接收匹配包那拍，dbg_arm_q 必须已经是当前 LFSR 的比较结果（上一步已走完）；不符的次数给台子查
    int    sim_dbg_arm_bad = 0;
    int    sim_dbg_take = 0;
    always @(posedge clk) begin
        if (sim_adp_exec && state == REQ_IDLE && rx_header_valid && !rx_header_ready && !(tx_any && prefer_tx) &&
            dbg_type_q != 3'd0 && dbg_type_hit(rx_header, dbg_type_q)) begin
            sim_dbg_take <= sim_dbg_take + 1;
            if (dbg_step_q || dbg_arm_q != (dbg_lfsr <= dbg_rate_q)) sim_dbg_arm_bad <= sim_dbg_arm_bad + 1;
        end
    end
    always @(posedge clk) begin
        sim_adp_ld_age <= (sim_adp_exec && state == REQ_LOAD) ? 1 : ((sim_adp_ld_age < 1000) ? sim_adp_ld_age + 1 : 1000);
        if (sim_adp_prog_pt && sim_adp_ld_age < sim_adp_prog_min_age) sim_adp_prog_min_age <= sim_adp_ld_age;
        sim_adp_dec_d <= adp_dec_q;
        sim_adp_min_d <= adp_min_q;
    end
    always @(posedge clk) begin
        if (!rst && (payload_forward != (state == REQ_RESP_WRITE_DATA)))
            $fatal(1, "roce_req: payload_forward=%0d 与 state=%0d 不一致", payload_forward, state);
        if (!rst && (payload_drain != (state == REQ_DRAIN)))
            $fatal(1, "roce_req: payload_drain=%0d 与 state=%0d 不一致", payload_drain, state);
        if (!rst && (state == REQ_WALK_DECIDE) && (walk_psn_off_q != 24'(retire_psn - meta_psn_start_q)))
            $fatal(1, "roce_req: walk_psn_off_q=%0h 与 retire_psn - meta_psn_start_q=%0h 不一致",
                   walk_psn_off_q, 24'(retire_psn - meta_psn_start_q));
        // 进展点用的 adp_lvl_prog_q 必须已是本轮装载值的回落结果（DEC / MIN 改动当拍与下一拍不查）
        if (!rst && sim_adp_prog_pt && sim_adp_cfg_stable &&
            (adp_lvl_prog_q != adp_prog_f(adp_lvl_ld, adp_dec_q, adp_min_q)))
            $fatal(1, "roce_req: adp_lvl_prog_q=%0d 与 f(adp_lvl_ld=%0d)=%0d 不一致", adp_lvl_prog_q, adp_lvl_ld,
                   adp_prog_f(adp_lvl_ld, adp_dec_q, adp_min_q));
        if (!rst && sim_adp_prog_pt && (sim_adp_ld_age < 2))
            $fatal(1, "roce_req: 进展点距 REQ_LOAD 只有 %0d 拍（adp_lvl_prog_q 还没跟上 adp_lvl_ld）", sim_adp_ld_age);
        // WAIT2 寄存的 old_nak_q 在 DECIDE 那拍必须等于现算值（WAIT2 → DECIDE 之间 retire_psn / recover_psn 不变）
        if (!rst && (state == REQ_WALK_DECIDE) &&
            (old_nak_q != ($signed(retire_psn - recover_psn) <= 0)))
            $fatal(1, "roce_req: old_nak_q=%0d 与现算值不一致（retire_psn=%0h recover_psn=%0h）",
                   old_nak_q, retire_psn, recover_psn);
    end
    // synthesis translate_on
    assign dma_write_valid = payload_forward && rx_payload_valid;
    assign dma_write_data  = rx_payload_data;
    assign rx_payload_ready  = payload_forward ? dma_write_ready : (payload_drain && !payload_consumed);   // 已收完就不能再接下一包的数据

    // ------------------------------------------------------------ 包间流水（B6458）
    // 问题：单 QP、MTU 1024 在板上是 13.13 拍/包，
    //   而 roce_tx 的组包结构上限是 9 拍/包（1 PREP + 8 payload）。台子 `tx_payload_supply`
    //   直接喂 roce_tx 的 job 口能跑到 9.00 拍，说明 rd_align + roce_tx 两级本身够用。
    //   改前实测（定向台子 test/sim/req_tx_pipeline，基线 13.000 拍/包恒定为 13）：
    //     IDLE 1 + LOAD 1 + TX_ADDRESS 1 + TX_WAIT 1 + TX_COMPUTE 1 + TX_TRANSLATE 1 +
    //     TX_TRANSLATE_WAIT 4（翻译 3 级流水，响应在第 4 拍）+ TX_PUSH 2（valid 寄存一拍
    //     再握手）+ WRITE_BACK 1 = 13，
    //   即当前包的 payload 在 roce_tx 里建包的那 8~9 拍内，FSM 完全不能准备下一包。
    // 做法：**同一个 WQE 内**，TX_PUSH 把任务交给 roce_tx 之后直接回 TX_ADDRESS 准备下一包，
    //   跳过 WRITE_BACK / IDLE / LOAD 三拍 → 每包 9 拍（上面 13 减 3、再减掉 TX_WAIT 那 1 拍），
    //   加上每 16 包一次回 IDLE 的 3 拍 = 9.19 拍/包，与 roce_tx 的 9 拍基本持平。
    //   工作副本（tx_offset / next_psn / ack_counter 等）已经在 TX_PUSH 那一拍按本包结果更新完，
    //   下一拍进 TX_ADDRESS 读到就是下一包的状态，与「写回 qp_* 数组、回 IDLE、LOAD 再读回来」
    //   逐位相同；不需要任何新缓冲。WQE 内 tx_index 不变，所以 WQE 环与 meta 环的读地址也不变。
    // 为什么只跨到「同一 WQE 内」：跨 WQE 要重新做派遣资格（PFC / DCQCN / local_error /
    //   PSN 窗口 / 取指是否到齐），那是 tx_eligible_q 与 tx_self_eligible_q 的语义，
    //   本轮不动。WQE 内继续发送本来就不受这些门控：PFC 与 DCQCN 都只挡「新 WQE 派发」，
    //   已派发的包要发完（见 tx_pfc_blocked_q / tx_rate_ready 的注释）。
    // 以下任一条成立就照原路回 REQ_WRITE_BACK（写回工作副本、回 IDLE 重新仲裁）：
    //   1) packet_last —— 本包是 WQE 末包，下一包属于新 WQE；
    //   2) 有 RX 报头到达 / 有超时或 RNR 到期 —— 这三类在 IDLE 里优先级高于发送，
    //      不能因为流水把它们压住（ACK 饿死会退化成超时重传）；
    //   3) 本 QP 已不在 RTS、或 local_error / rnr_waiting 置起。**必须用当拍的 qp_is_rts**：
    //      qp_context 里的 state 是 REQ_LOAD 时的快照，流水期间不刷新，TX_COMPUTE 那句
    //      qpc_state(qp_context) 检查在流水期间看不到主机改状态；
    //   4) 在途 PSN 窗口（next_psn - unacked_psn < 2048）已满 —— 这条原来由 tx_eligible_q
    //      **逐包**把关（改前每包都是一次派遣），流水必须照样逐包判，否则 MTU 256 下 1 MB 的
    //      WQE 是 4096 包，一路流水会把在途 PSN 推出 2048 的软窗口（多出来的包全靠对端缓冲兜，
    //      掉包就退化成 go-back-N）。用**工作副本**的值判，与 tx_eligible_q 用数组值在派遣拍
    //      逐位相同；
    //   5) 连发满 PIPE_BURST 包 —— 回 IDLE 让 round-robin 重新仲裁，保住多 QP 的公平性
    //      （1 MB WQE 在 MTU 1024 下是 1024 包，若一路流水，同 lane 别的 QP 会被压住约 36 us）。
    //      代价 3 拍 / 16 包 ≈ 0.19 拍/包，单 QP 等效 9.19 拍/包。
    // 流水期间 qp_* 数组保持写回前的值，影响面已核过：
    //   fetch 的「环有空槽」判据用 qp_fetch_issued - qp_unacked_index，二者在 WQE 内都不变；
    //   tx_eligible_q 只在 IDLE 用，流水期间不进 IDLE；
    //   定时器用数组里的 unacked_psn/next_psn，与「两个包之间的写回值」相比只在 WQE 内滞后
    //   （最多 PIPE_BURST 包），而第 2 条保证超时一出现就回 IDLE 处理。
    //   **任何离开流水的路径都经过 REQ_WRITE_BACK**，所以进 IDLE 时数组一定是新鲜的
    //   （RX 报头只在 IDLE 接收、只在 LOAD 读数组，不会读到流水中的旧值）。
    localparam int PIPE_BURST = 16;
    reg  [3:0]  tx_pipe_count;           // 本轮已连发的包数（进 IDLE / WRITE_BACK 清零）
    wire        tx_pipe_pending = rx_header_valid || (|timer_expired) || (|rnr_expired);
    wire        tx_pipe_ok      = !packet_last && !tx_pipe_pending && qp_is_rts[qp_lidx] &&
                                  !local_error && !rnr_waiting &&
                                  (24'(next_psn - unacked_psn) < 24'd2048) &&
                                  (tx_pipe_count != 4'(PIPE_BURST - 1));
    always @(posedge clk) begin
        if (rst || (state == REQ_IDLE) || (state == REQ_WRITE_BACK))
            tx_pipe_count <= 4'd0;
        else if ((state == REQ_TX_PUSH) && tx_job_valid && tx_job_ready && tx_pipe_ok)
            tx_pipe_count <= tx_pipe_count + 4'd1;
    end

    // ------------------------------------------------------------ 发送页缓存
    // 问题（定向台子 test/sim/req_tx_pipeline +XLAT=4 实测）：流水后单 QP 仍是 10.188 拍/包，
    //   其中 TX_TRANSLATE 1 + TX_TRANSLATE_WAIT 5 = 6 拍，是每包串行开销的 59%。
    //   roce_tx 加宽到 2048 位后组包只要 5 拍/包，roce_req 成了单 QP 的唯一瓶颈。
    // 做法：同一个 WQE 的连续包地址线性推进，一次真翻译就给出相邻两页的物理基址
    //   （roce_tbl 的 page1 恒为 MTT[idx+1]）。把它们存下来，后续落在这两页内的包直接拼地址，
    //   跳过 6 拍翻译。MTU 1024 下每 8 KB（8 包）只真翻译一次。
    //
    // 安全性（与 roce_resp 页缓存的区别：这里命中也**不绕过范围检查**）：
    //   * 首包恒走真翻译（tx_started=0 不命中），它校验了 WQE 起点在 MR 内、key/PD/权限；
    //   * 多包 WQE 在首包翻译后再翻译一次「末字节」（VA = local + length − 1，长度 1），
    //     校验 WQE 终点在 MR 内。MR 的虚拟区间连续，两端都在 → 整段都在，
    //     之后命中的每个包都在已校验区间内；page1 也只会在包确实落进下一页时被用到，
    //     那一页属于 MR，MTT[idx+1] 必然有效。末字节越界 → 与逐包翻译出错同一个 CQE（LOC_PROT_ERR）；
    //   * 缓存项按 {QP, tx_index} 打标签，只服务当前 WQE；每个 WQE 的首包都会重填，旧项不可能被新 WQE 命中；
    //   * MPT 表写 / QP 状态变化 / 翻译出错一律作废（与 roce_resp 同判据）。
    //
    // 命中判定放在 TX_ADDRESS 那一拍算好寄存（xc_hit_q），COMPUTE 只读一个寄存器：
    //   只用 tx_offset 与缓存项里的寄存器，不碰 WQE RAM 输出、不碰 qp_context，
    //   所以不在 COMPUTE 的关键路径上加逻辑，PIPE_BURST 回 IDLE 再派发也照样能命中。
    reg              xc_valid, xc_range_ok, xc_endchk;
    reg  [QP_LW-1:0] xc_qp;
    reg  [15:0]      xc_index;
    reg  [31:0]      xc_fill_off;           // 填缓存那包的 tx_offset
    reg  [11:0]      xc_va_lo;              // 那包 VA 的页内偏移
    reg  [12:0]      xc_mtu;                // 填缓存时的 path_mtu（第 1 页项的不跨页判据用，不读当拍 qp_context）
    reg  [51:0]      xc_pa0, xc_pa1;        // 第 0 页 / 第 1 页物理基址
    // 当前包在「第 0 页坐标」里的位置 pos = va_lo + (tx_offset − fill_off)，有符号（go-back-N 会往回走）。
    wire [32:0]      xc_delta  = {1'b0, tx_offset} - {1'b0, xc_fill_off};
    wire [33:0]      xc_pos    = {xc_delta[32], xc_delta} + 34'(xc_va_lo);
    wire             xc_pos_ok = !xc_pos[33] && (xc_pos[32:13] == 20'd0);           // 0..8191
    wire             xc_in0    = xc_pos_ok && !xc_pos[12];                           // 第 0 页（跨页用 pa1）
    wire             xc_in1    = xc_pos_ok &&  xc_pos[12] &&                         // 第 1 页且不跨页
                                 ({1'b0, xc_pos[11:0]} + xc_mtu <= 13'd4096);
    wire             xc_tag    = xc_valid && xc_range_ok && tx_started &&
                                 (xc_qp == qp_lidx) && (xc_index == tx_index);
    reg              xc_hit_q;
    reg  [63:0]      xc_hit_pa0, xc_hit_pa1;
    always @(posedge clk) begin
        xc_hit_q   <= xc_tag && (xc_in0 || xc_in1);
        xc_hit_pa0 <= {(xc_in0 ? xc_pa0 : xc_pa1), xc_pos[11:0]};
        xc_hit_pa1 <= {xc_pa1, 12'd0};      // 只有第 0 页项会用到（包跨进第 1 页）
    end
    wire             xc_inval  = (table_request && table_write_enable && (table_select == TBL_MPT)) ||
                                 qp_state_change_valid;   // = 原 |qp_state_change（只有本 lane 的位会置）
    // 填缓存时：同一 WQE 的范围校验结果沿用，换了 WQE 就要重新校验。
    wire             xc_same_wqe = xc_valid && (xc_qp == qp_lidx) && (xc_index == tx_index);

    // ------------------------------------------------------------ READ 响应快路径
    // 问题（板上 B0141 单 QP client read_bw 93.06 Gb/s = 250 MHz 下 22.0 拍 / 响应包；定向台子 test/sim/req_rx_resp_pipeline
    //   复现 20.85 拍）：每个 READ 响应都走完整的慢路径 IDLE ×2 → LOAD → RX_CLASSIFY → WALK_START / WAIT1 / WAIT2 / DECIDE
    //   （读 WQE 与 meta 环，算本包目的 VA）→ RESP_TRANSLATE + TRANSLATE_WAIT（lkey 翻译，板上约 6.8 拍）→ WRITE_REQUEST ×2
    //   → WRITE_DATA ×4 → FINISH → WRITE_BACK。同一个 READ 的续包目的地址线性推进、WQE 不变，WALK 与翻译是重复劳动。
    // 做法（每 lane 一项，记「正在收响应的那个 READ」）：
    //   * 慢路径收到某 READ 的一个按序响应、且后面至少还有一个中间包时填项：{QP, WQE 序号, PSN 起止, 下一包 PSN / VA, lkey,
    //     MTU, 本包翻译给出的第 0 / 1 页物理基址}。换 WQE 填项时（只在 WQE 的首包或项空时接管）补一次「末字节」翻译
    //     （VA = local + length − 1，长度 1，LOCAL_WRITE），校验 WQE 终点也在 MR 内——MR 虚拟区间连续，两端都在则整段都在，
    //     之后命中的包都落在已校验区间内（与发送页缓存 xc_* 同一论证）。末字节越界只是不开快路径（rc_range_ok = 0），
    //     不报错：逐包慢路径会在真正越界的那个包上报 LOC_PROT_ERR，语义与改前逐位相同。
    //   * 快路径（RX_CLASSIFY 直接到 RESP_WRITE_REQUEST，且 DMA 写请求在 RX_CLASSIFY 就拉起）：本包是该 READ 的下一个按序
    //     MIDDLE、长度 = MTU、不是最后一包、目的 VA 落在缓存的两页内（第 1 页项要求不跨页）。
    //   * 中路径（RX_CLASSIFY 直接到 RESP_TRANSLATE）：同上但页没命中——跳过 WALK，只做一次翻译，翻译结果重填两页。
    //   * 其余（首包、末包、乱序、重复、recovering、长度不是 MTU、不是 MIDDLE …）照旧走慢路径，行为逐位不变。
    //   * 一致性：命中要求每 QP 阵列里该 QP 的 unacked_index / unacked_psn 正好等于项里记的 WQE 序号 / 下一包 PSN、
    //     不在 recovering、无 local_error、该 WQE 已发出（tx_index ≠ 序号）。这一判定（rc_coh_q）按项里的 QP 号读阵列、
    //     每拍寄存，不经过 qp_lidx 的选路；阵列只在 REQ_WRITE_BACK 与主机改状态时变：WRITE_BACK 沿写入 → 至少经过 REQ_IDLE、
    //     REQ_LOAD 两拍才到下一包的 RX_CLASSIFY（RX_CLASSIFY 的仿真断言逐次与现算值核对）；
    //     主机改状态那一拍同时作废本项（xc_inval），不会用到清零前的寄存值。
    //   * 作废：复位、MPT 表写、任何 QP 状态变化（同 xc_inval）、REQ_RESTART、翻译出错、该 READ 收完最后一包。
    //     作废时在途的翻译（rc_xlat_stale）不填项，作废之后第一次新发出的翻译才能填（MPT 表写之后不再沿用旧映射）。
    //   * 包间不做前视：u_req 与 disp 之间隔着 roce_engine 的透传 skid（空时 route_header_ready[1] 恒 1），disp 给 port 1
    //     提前 valid 会让 skid 先存下这个头、disp 却没握手，u_req 取走后 skid 又把同一个头存一遍（重复处理）。
    //     disp 在 done 之后的下一拍才握手、u_req 同拍在 REQ_IDLE 接，每包 WRITE_BACK + IDLE 各 1 拍。
    //   * FINISH 对「本包正是项里的下一包」的情形（不论走的哪条路）把下一包 PSN +1、VA + MTU。
    // RSP_FAST = 0：不填项、不命中，等于改前（台子做阴性对照用）。
    reg              rc_valid, rc_range_ok, rc_endchk;
    // 作废之后、下一次 REQ_RESP_TRANSLATE 发出之前在途的那次翻译是作废前的结果：本包照用（与改前同语义），
    // 但不能拿它填项（否则 MPT 表写之后同一 READ 的后续包还在用旧映射）。复位 / 作废置 1，RESP_TRANSLATE 发出时清。
    reg              rc_xlat_stale;
    reg  [QP_LW-1:0] rc_qp;
    reg  [15:0]      rc_index;                // WQE 序号（unacked_index）
    reg  [23:0]      rc_psn_end;              // WQE 的结束 PSN（起点 + 包数）
    reg  [23:0]      rc_psn_start;
    reg  [23:0]      rc_psn_next;             // 下一个期望的响应 PSN
    reg  [63:0]      rc_va_next;              // 下一包的目的 VA = local + (rc_psn_next − 起点) × MTU
    reg  [31:0]      rc_lkey, rc_len;
    reg  [12:0]      rc_mtu;
    reg  [51:0]      rc_page_va;              // 第 0 页项的虚拟页号
    reg  [51:0]      rc_page_va_p1;           // rc_page_va + 1（每拍跟着算，用的时候早已稳定）
    reg  [51:0]      rc_pa0, rc_pa1;          // 第 0 / 1 页物理基址
    // 每拍寄存的判定（只看寄存器，RX_CLASSIFY 只读这几个触发器）
    reg              rc_pg0_q, rc_pg1_q;      // 下一包落在第 0 页（可跨进第 1 页）/ 第 1 页且不跨页
    reg              rc_nl_q;                 // 下一包不是 WQE 的最后一包
    reg              rc_coh_q;                // 每 QP 阵列与项一致（见上）
    reg              fp_hdr_q;                // REQ_LOAD 算好：本包头与项吻合（QP、PSN、MIDDLE、长度 = MTU、头合法）
    reg              rc_tag_q;                // REQ_RESP_WRITE_DATA 算好：本包正是项里的下一包（FINISH 推进项）
    reg              rc_same_q, rc_take_q, rc_multi_q;   // REQ_RESP_TRANSLATE 算好（慢路径填项用）
    reg              rc_fast_rd;              // 本轮走的是快 / 中路径（只给仿真断言与调试）
    reg  [23:0]      rc_psn_inc_q;            // rc_psn_next + 1（每拍跟着算，快 / 中路径在 RX_CLASSIFY 一次推进项用）
    reg  [63:0]      rc_va_inc_q;             // rc_va_next + MTU
    always @(posedge clk) begin
        rc_psn_inc_q  <= rc_psn_next + 24'd1;
        rc_va_inc_q   <= rc_va_next + {51'd0, rc_mtu};
        rc_page_va_p1 <= rc_page_va + 52'd1;
        rc_pg0_q <= (rc_va_next[63:12] == rc_page_va);
        rc_pg1_q <= (rc_va_next[63:12] == rc_page_va_p1) && ({1'b0, rc_va_next[11:0]} + rc_mtu <= 13'd4096);
        rc_nl_q  <= (rc_psn_next + 24'd1 != rc_psn_end);
        rc_coh_q <= (qp_unacked_index[rc_qp] == rc_index) && (qpr_rty_q.unacked_psn == rc_psn_next) &&
                    !qp_recovering[rc_qp] && !qp_local_error[rc_qp] && (qp_tx_index[rc_qp] != rc_index);
    end
    wire rc_hit_base = RSP_FAST && rc_valid && rc_range_ok && fp_hdr_q && rc_coh_q && rc_nl_q;
    // synthesis translate_off
    // 快 / 中路径在 REQ_RESP_WRITE_REQUEST 装进展档位（adp_lvl_prog_q），与 WALK_DECIDE / RESP_FINISH 同样要求
    //   adp_lvl_prog_q 已是本轮装载值的回落结果、距 REQ_LOAD ≥ 2 拍（LOAD → RX_CLASSIFY → WRITE_REQUEST 正好 2 拍）。
    //   sim_adp_prog_fast_n 记执行次数给台子打印（+XRD 用它确认快路径真的走到了）。
    int sim_adp_prog_fast_n = 0;
    always @(posedge clk) begin
        if (sim_adp_exec && state == REQ_RESP_WRITE_REQUEST && rc_fast_rd) begin
            if (dma_write_request_valid && dma_write_request_ready) sim_adp_prog_fast_n <= sim_adp_prog_fast_n + 1;
            if (sim_adp_cfg_stable && (adp_lvl_prog_q != adp_prog_f(adp_lvl_ld, adp_dec_q, adp_min_q)))
                $fatal(1, "roce_req 快路径：快路径进展点 adp_lvl_prog_q=%0d 与 f(adp_lvl_ld=%0d)=%0d 不一致", adp_lvl_prog_q, adp_lvl_ld,
                       adp_prog_f(adp_lvl_ld, adp_dec_q, adp_min_q));
            if (sim_adp_ld_age < 2)
                $fatal(1, "roce_req 快路径：快路径进展点距 REQ_LOAD 只有 %0d 拍", sim_adp_ld_age);
        end
    end
    // 仿真核对：命中那拍所有「寄存的判定」与现算一致，且命中的包确实就是 WALK 会走到「按序 READ 响应」分支的那一个；
    // 项里的 VA 与「WQE 本地地址 + (PSN − 起点) × MTU」一致（rc_local_sim 是填项时的 WQE 本地地址，只在仿真里存）。
    // 按 QP 各存一份：同一 lane 有多个 READ 请求方 QP 时，别的 QP 走慢路径翻译不能覆盖项所属 QP 的参照值。
    reg [63:0] rc_local_sim [LANE_QPS];
    always @(posedge clk) begin
        if (!rst && (state == REQ_RESP_TRANSLATE_WAIT) && translate_response && !rc_endchk && !rc_fast_rd)
            rc_local_sim[qp_lidx] <= wqe_local_address;
        if (!rst && state == REQ_RX_CLASSIFY && rc_hit_base && !(header.bad || !header.qp_valid || qpc_state(qp_context) != QPS_RTS)) begin
            if (rc_pg0_q != (rc_va_next[63:12] == rc_page_va) ||
                rc_pg1_q != ((rc_va_next[63:12] == rc_page_va + 52'd1) && ({1'b0, rc_va_next[11:0]} + rc_mtu <= 13'd4096)) ||
                rc_nl_q  != (rc_psn_next + 24'd1 != rc_psn_end))
                $fatal(1, "roce_req 快路径：RX_CLASSIFY 那拍寄存的页 / 末包判定与现算不一致");
            if (header.psn != unacked_psn || rc_index != unacked_index || recovering || local_error ||
                tx_index == unacked_index || rc_qp != qp_lidx || header.opcode != OP_READ_RESP_MID ||
                header.payload_length != path_mtu)
                $fatal(1, "roce_req 快路径：快路径命中了不该命中的包（psn %0h/%0h idx %0d/%0d rec %0d err %0d tx %0d）",
                       header.psn, unacked_psn, rc_index, unacked_index, recovering, local_error, tx_index);
            if (rc_va_next != rc_local_sim[rc_qp] + ({40'd0, 24'(header.psn - rc_psn_start)} << path_mtu_shift))
                $fatal(1, "roce_req 快路径：项里的 VA 0x%0h 与 local + (psn − 起点) × MTU = 0x%0h 不一致", rc_va_next,
                       rc_local_sim[rc_qp] + ({40'd0, 24'(header.psn - rc_psn_start)} << path_mtu_shift));
        end
    end
    // synthesis translate_on

    // ------------------------------------------------------------ 处理中被主机改状态
    // 主状态机从 REQ_LOAD 读出某 QP 的每 QP 状态到工作副本，到 REQ_WRITE_BACK 再写回。期间主机若改了这个
    //   QP 的状态（destroy_qp / modify_qp 写 QPC，qp_state_change 打一拍、每 QP 状态清零），改前的写回会把
    //   清零前的工作副本（local_error / recovering / PSN / retry_left …）原样写回去，QP 带着旧状态「复活」；
    //   这次处理里产生的 CQE 与置错也会落在主机已经 RESET / ERR 的 QP 上。板上完成风暴「重载驱动停不下来」
    //   就是这样：风暴期间状态机每 9 拍有 7 拍在处理那个 QP，destroy_qp 的 RESET 几乎必然落在窗口里被写回覆盖。
    // 做法：proc_abort_q 记「这一轮处理开始后（REQ_LOAD 那拍起）当前 QP 有过状态变化」，回 IDLE 清零。置位后：
    //   * REQ_WRITE_BACK 不写回每 QP 状态（保留清零后的值）；写回同拍到的变化由清零块排在 case 之后保证清零优先；
    //   * REQ_CQE 不再拉 cqe_valid、直接走 cqe_return_state（roce_cq 的输入级只在 valid&&ready 时锁存，撤 valid 无副作用）；
    //   * qp_set_error 端口被挡（见文件开头 gen_global_out）。
    //   RX 包的 payload 照常排空、done 照常给，READ RESP 的数据写回照常走完，不影响 RX 流水。
    // 判据只用寄存器：qp_state_change 本 lane 切片（one-hot，主机一次只写一个 QP）编码成 5 位与 qp_lidx 比较，
    //   结果只进 proc_abort_q 这一个触发器；主状态机与端口只看 proc_abort_q。
    wire [LANE_QPS-1:0] qsc_lane;
    genvar qsc_gen;
    generate
        for (qsc_gen = 0; qsc_gen < LANE_QPS; qsc_gen = qsc_gen + 1) begin : gen_qsc_lane
            assign qsc_lane[qsc_gen] = qsc_l[qsc_gen];
        end
    endgenerate
    logic [QP_LW-1:0] qsc_enc;
    always_comb begin
        qsc_enc = '0;
        for (int i = 0; i < LANE_QPS; i++)
            if (qsc_lane[i]) qsc_enc = qsc_enc | QP_LW'(i);
    end
    always @(posedge clk) begin
        if (rst || (state == REQ_IDLE))
            proc_abort_q <= 1'b0;
        else if ((|qsc_lane) && (qsc_enc == qp_lidx))
            proc_abort_q <= 1'b1;
    end

    // 写回使能（块内阻塞中间量，不是寄存器）：REQ_WRITE_BACK 且本轮没被主机改状态时为 1。
    // 每 QP 阵列的写回与「主机改状态清零」在主状态机块末尾的同一个循环里按「清零 > 写回」逐项二选一，
    // 每个元素每拍只有一处非阻塞赋值。不能写成「case 里写回、case 后再清零」靠语句先后定胜负：
    // 实测 Verilator 5.032 对同一非打包数组元素的两处非阻塞赋值不保证按源码顺序提交，
    // 三个分支合起来的 roce_req 上实测写回盖掉了清零（retry_left 留成 6）。
    logic wb_go;

    always @(posedge clk) begin
        wb_go = 1'b0;
        rx_header_ready         <= 1'b0;
        done            <= 1'b0;
        qp_set_error_v          <= 1'b0;     // 原 qp_set_error_l <= '0（_li 保持，只在 _v 时有意义）
        timer_restart         <= '0;
        rnr_load          <= '0;
        // rq 状态在 rq 专用 always 块里复位（该块独立处理 rst）
        meta_write_enable         <= 1'b0;
        event_rx_ack       <= 1'b0;
        event_rx_nak       <= 1'b0;
        event_rx_rnr       <= 1'b0;
        event_rx_cnp       <= 1'b0;
        event_retransmit_timeout <= 1'b0;
        event_retransmit_nak     <= 1'b0;
        event_adp_retx           <= 1'b0;
        event_adp_retx_to        <= 1'b0;
        event_dbg_rx_drop        <= 1'b0;
        dbg_step_q               <= 1'b0;
        rtx_epoch_valid          <= 1'b0;     // B6461：只在 REQ_RESTART 那拍拉高
        tx_writeback_d <= !rst && (state == REQ_WRITE_BACK);
        if (!rst && ctx_pending && ctx_ready) begin
            qp_context[511:3] <= qpc_rd0_data;
            ctx_pending       <= 1'b0;
        end
        if (rst) begin
            state       <= REQ_IDLE;
            payload_forward <= 1'b0;
            payload_drain   <= 1'b0;
            ctx_pending <= 1'b0;
            // B6503 簇 A：meta 派生量的寄存版也归零。功能上它们每进一次 REQ_WALK_WAIT2 就重装，
            // 且所有消费者都在那次重装之后；这里清只是为了让复位后的波形/仿真初值确定
            // （Quartus 若不允许多个初值会给上电值，波形上难分辨）。
            meta_psn_start_q    <= 24'd0;
            meta_psn_end_q      <= 24'd0;
            cur_ring            <= '0;
            tx_round_robin      <= '0;
            prefer_tx     <= 1'b0;
            tx_job_valid  <= 1'b0;
            cqe_valid  <= 1'b0;
            dma_write_request_valid <= 1'b0;
            xc_endchk   <= 1'b0;
            rc_endchk   <= 1'b0;          // 只在复位清（作废不能清它，见文件下方「作废」）
            rsp_done_sent <= 1'b0;
            // 每 QP 状态必须在这里清，不能只靠 qp_state_change。
            // qp_state_change 只在主机写 QPC 且状态**发生变化**时打一拍；kill -9 之后
            // 新进程重建 QP 时 roce_tbl 的 qp_state_store 已被复位成 RESET，主机再写
            // RESET 不构成变化 → 没有脉冲 → qp_local_error / qp_rnr_waiting /
            // qp_recovering 这些"卡住"标志与 PSN、WQE 索引全部原样留存，数据面再也起不来。
            // 软复位要等效于一次 JTAG 重烧，所有逐 QP 状态一律归零。
            for (int lq = 0; lq < LANE_QPS; lq++) begin     // lane 局部域
                qp_tx_index[lq]        <= 16'd0;
                qp_unacked_index[lq]   <= 16'd0;
                // qp_next_psn / qp_unacked_psn 在 qp_rty_ram 里，这里不扫内容——清有效位
                //   qpr_rty_init 后未写过的项读 0，与原复位值（两项都是 0）逐位相同。
                qp_reads_outstanding[lq] <= 5'd0;
                qp_local_error[lq]     <= 1'b0;
                qp_rnr_waiting[lq]     <= 1'b0;
                qp_recovering[lq]      <= 1'b0;
                rto_hold_q[lq]         <= 1'b0;
                qp_rtx_epoch[lq]       <= '0;      // B6461：软复位要等效于一次 JTAG 重烧
                qp_adp_lvl[lq]         <= adp_init_q;  // 初值（CSR 不随数据通路软复位，adp_init_q 有效；同 lane 同一拍取同一值）
                // dl_armed / rnr_armed / dl_dead / rnr_dead 只在定时器块里驱动（含 rst），这里不写。
                // qp_tx_offset / qp_tx_started / qp_retry_left / qp_rnr_retry_left / qp_ack_counter /
                //   qp_recover_psn / qp_rsp_last 已进 M20K：这里不扫内容，改清「有效位」qpr_ctx_init /
                //   qpr_rty_init（在那边的时钟块里做），有效的项仍读 0 / {7,7}，与原复位值逐位相同。
                // qp_sq_producer / qp_fetch_issued / qp_fetch_done 不在这里清：
                // 它们只由上面的取指块驱动，两个时钟块同时赋值会触发
                // Error (13264) Can't resolve multiple constant drivers。
            end
        end else if (ctx_pending && !ctx_ready) begin
            // 读口数据不可用（只在读那一沿撞上 QPC 写时发生）：整个状态机停一拍，下一拍重读
        end else case (state)
            REQ_IDLE: begin
                if (rx_header_valid && !rx_header_ready && !(tx_any && prefer_tx)) begin
                    rx_header_ready <= 1'b1;
                    header       <= rx_header;
                    dbg_drop_q   <= dbg_arm_q && dbg_type_hit(rx_header, dbg_type_q);
                    dbg_step_q   <= dbg_type_hit(rx_header, dbg_type_q);
                    qp_lidx       <= rx_header.qp_index[QP_W-1:LANE_BITS];
                    dispatch_reason     <= 2'd1;
                    prefer_tx    <= 1'b1;
                    state      <= REQ_LOAD;
                end else if (|timer_expired) begin
                    // B6501：lane 局部遍历，选中的就是局部下标本身（全局号读时才拼 LANE_IDX）
                    for (int lq = LANE_QPS - 1; lq >= 0; lq--)
                        if (timer_expired[lq]) qp_lidx <= QP_LW'(lq);
                    dispatch_reason <= 2'd2;
                    state  <= REQ_LOAD;
                end else if (|rnr_expired) begin
                    for (int lq = LANE_QPS - 1; lq >= 0; lq--)
                        if (rnr_expired[lq]) qp_lidx <= QP_LW'(lq);
                    dispatch_reason <= 2'd3;
                    state  <= REQ_LOAD;
                end else if (rq_head_eligible || tx_any) begin
                    // tx_pick 就是 lane 局部下标，直接寄存；全局号由 {qp_lidx, LANE_IDX} 现拼
                    // 就绪队列队头优先（事件驱动派发）。队头必须已满足 tx_candidates——
                    //   rq 只改变选取顺序、不放宽资格（取指未完成 / PFC / RNR 等待时队头挂起，
                    //   其它 QP 仍由 tx_any 兜底，不会头阻塞发送）。rq 空或队头未就绪时退化用原
                    //   rr_pick 路径（行为等价）。出队只在真从队头派发的那拍推进。
                    //   没有活的队头不会一直挂着：本次派发离开 IDLE 后由 rq_mdrop 在队头丢掉。
                    if (rq_head_eligible) begin
                        qp_lidx                 <= rq_head_qp;
                        // rq_rp / rq_in_queue 由入队 always 块统一驱动（rq_deq wire），见下。
                    end else begin
                        qp_lidx        <= tx_pick;
                        tx_round_robin <= tx_pick + QP_LW'(1);
                    end
                    dispatch_reason <= 2'd0;
                    prefer_tx <= 1'b0;
                    state  <= REQ_LOAD;
                end
                // 队头被 PFC / 环回挡住、其余资格都够 → 本拍只把队头移进停放队，
                //   不派发（状态机留 IDLE）。入队 always 块里 rq_park 负责写停放队 + 推进 rq_rp。
                //   与上面那条分支互斥：rq_head_eligible 走 tx_candidates（含 !tx_pfc_blocked_q）。
            end
            REQ_LOAD: begin
                qp_context[2:0] <= qp_state_l[qp_lidx*3 +: 3];   // qp_index 恒属本 lane，取本 lane 向量的 qp_lidx 项与原全局切片逐位相同
                ctx_pending     <= 1'b1;
                cur_ring        <= qp_ring[qp_lidx];
                tx_index   <= qp_tx_index[qp_lidx];   unacked_index  <= qp_unacked_index[qp_lidx];
                next_psn   <= qpr_load_rty.next_psn;  unacked_psn    <= qpr_load_rty.unacked_psn;   // PSN 从 rty RAM 装载
                tx_offset  <= qpr_load_ctx.tx_offset;  tx_started <= qpr_load_ctx.tx_started;
                retry_left <= qpr_load_rty.retry_left; rnr_retry_left <= qpr_load_rty.rnr_retry_left;
                reads_outstanding  <= qp_reads_outstanding[qp_lidx]; local_error <= qp_local_error[qp_lidx]; rnr_waiting <= qp_rnr_waiting[qp_lidx];
                recovering <= qp_recovering[qp_lidx];
                rto_hold   <= rto_hold_q[qp_lidx];
                ack_counter <= qpr_load_ctx.ack_counter;
                recover_psn <= qpr_load_ctx.recover_psn;
                rsp_last    <= qpr_load_rsp.rsp_last;
                adp_lvl     <= qp_adp_lvl[qp_lidx];
                adp_lvl_ld  <= qp_adp_lvl[qp_lidx];      // 本轮派发开始时的档位（进展回落按它算，见 adp_lvl_prog_q）
                adp_rto     <= qp_rto_exp[qp_lidx];
                adp_q       <= qp_q_eff[qp_lidx];        // 有效 Q（含下限）
                rsp_back_q  <= 1'b0;                     // 只有 REQ_RX_CLASSIFY 的 READ 响应会置它（超时 / RNR 到期不经过那里）
                // 本包头与快路径项是否吻合（header / qp_lidx 在 IDLE 已寄存，rc_* 在 FINISH / TRANSLATE_WAIT 之后不再变）
                fp_hdr_q    <= (dispatch_reason == 2'd1) && (rc_qp == qp_lidx) && (header.psn == rc_psn_next) &&
                               (header.opcode == OP_READ_RESP_MID) && (header.payload_length == rc_mtu) &&
                               !header.bad && header.qp_valid;
                rc_tag_q    <= 1'b0;
                rc_fast_rd  <= 1'b0;
                handling_rx  <= (dispatch_reason == 2'd1);
                payload_consumed <= (dispatch_reason != 2'd1) || (header.payload_length == 13'd0);
                case (dispatch_reason)
                    2'd0: state <= REQ_TX_ADDRESS;
                    2'd1: state <= REQ_RX_CLASSIFY;
                    2'd2: begin event_kind <= EVENT_TIMEOUT;  retire_psn <= qpr_load_rty.unacked_psn; state <= REQ_WALK_START; end
                    default: begin event_kind <= EVENT_RNR_DONE; retire_psn <= qpr_load_rty.unacked_psn; rnr_waiting <= 1'b0; state <= REQ_WALK_START; end
                endcase
            end
            // ---------------- 发送一个包
            // B6458：删掉 TX_WAIT 这一拍。M20K 的读是寄存读，原来 TX_ADDRESS 末尾才把槽地址写进
            //   寄存器，所以 TX_ADDRESS 那一沿读到的是**旧槽**，必须再停一拍（TX_WAIT）才拿到本槽
            //   数据。现在读口那一拍直接用组合地址 tx_slot_address（见「WQE / meta 环的读口」），
            //   TX_ADDRESS 的下一拍就是本槽数据，TX_WAIT 不再需要。
            //   每包省 1 拍：改前单 QP 每包 13 拍（ADDRESS/WAIT/COMPUTE/TRANSLATE/
            //   TRANSLATE_WAIT(4)/PUSH(2)/WRITE_BACK/IDLE/LOAD），改后 12 拍，包间流水再省 3 拍。
            //   REQ_TX_WAIT 的编码保留（debug_state 的译码表不挪位），但已不可达。
            //   寄存器 ram_read_address 仍然照写：流水期间的后续包与 walk 路径都靠它。
            REQ_TX_ADDRESS:  begin ram_read_address <= tx_slot_address; state <= REQ_TX_COMPUTE; end
            REQ_TX_WAIT:  state <= REQ_TX_COMPUTE;    // 不可达（保留状态编码）
            REQ_TX_COMPUTE:  begin
                if (local_error || qpc_state(qp_context) != QPS_RTS) begin
                    state <= REQ_WRITE_BACK;
                /* QP 类型校验：WQE opcode 是 UD 就必须发在 UD QP 上，反之亦然。
                 * 只看 WQE opcode 不够——驱动侧已没有 UD/RC 开关（2026-11-21 起），运行期全靠这一位：
                 * RC QP 里混一条 UD WQE 会直接发出 0x64（对端若按 RC 解释就是未知 opcode）；
                 * UD QP 里混 RC WQE 则会把 UD 的「无 ACK/无 PSN」语义带进 RC 的重传逻辑。
                 * 报 Local Operation Error 并置 QP error，与下面的长度闸同形。 */
                end else if (wqe_is_ud != qpc_is_ud(qp_context)) begin
                    cqe_status <= WCS_LOC_OP_ERR; cqe_wqe_index <= tx_index; cqe_opcode <= wc_opcode_of(wqe_opcode);
                    cqe_length <= 32'd0; cqe_signaled <= 1'b1; local_error <= 1'b1;
                    begin qp_set_error_v <= 1'b1; qp_set_error_li <= qp_lidx; end
                    cqe_return_state <= REQ_WRITE_BACK;
                    state   <= REQ_CQE;
                /* UD 只在「本 QP 没有未退休的 RC WQE」时才允许就地退休。
                 * UD 没有 ACK，发包当拍就要推进 unacked_index（否则本 WQE 永远停在未退休窗口）；
                 * 但若同一个 SQ 里前面还有未 ACK 的 RC WQE，这一推会让 unacked_index 越过它，
                 * 该 RC WQE 的 CQE 之后才按 cursor_wqe_index 报出——**顺序反了**，而 provider
                 * 的 sq_consumer 是按 CQE 的 wqe_index 跳跃推进的，会把中间 WQE 一次性全退休。
                 * 判据：unacked_index == tx_index 表示「此前发出的都已被 ACK 退休」。
                 * 这只是一个运行期兜底，正解仍是「UD QP 只发 UD WQE」（上面的类型闸已保证）。 */
                end else if (wqe_is_ud && (unacked_index != tx_index)) begin
                    cqe_status <= WCS_LOC_OP_ERR; cqe_wqe_index <= tx_index; cqe_opcode <= wc_opcode_of(wqe_opcode);
                    cqe_length <= 32'd0; cqe_signaled <= 1'b1; local_error <= 1'b1;
                    begin qp_set_error_v <= 1'b1; qp_set_error_li <= qp_lidx; end
                    cqe_return_state <= REQ_WRITE_BACK;
                    state   <= REQ_CQE;
                end else if (wqe_is_ud && (wqe_length > {19'd0, path_mtu})) begin
                    // UD 只能单包：WQE length 超过 path_mtu 时**不能切包**（UD 没有 FIRST/MIDDLE/LAST，
                    // 对端也不会重组），必须按 §IBTA C9-96 报 Local Length Error。
                    // RC 之所以不需要这道闸，是因为 REQ_TX_COMPUTE 的 chunk_length 恒 <= path_mtu，
                    // 切包本身就保证了单包不超 MTU；UD 走同一段代码却只发一包，所以必须单独挡。
                    // 与 translate_error 的处理同形：出错误 CQE + 置 QP error + local_error 兜住本 QP
                    // 后续所有 WQE（下次进本状态走第一个分支直接 WRITE_BACK）。
                    cqe_status <= WCS_LOC_LEN_ERR; cqe_wqe_index <= tx_index; cqe_opcode <= wc_opcode_of(wqe_opcode);
                    cqe_length <= 32'd0; cqe_signaled <= 1'b1; local_error <= 1'b1;
                    begin qp_set_error_v <= 1'b1; qp_set_error_li <= qp_lidx; end
                    cqe_return_state <= REQ_WRITE_BACK;
                    state   <= REQ_CQE;
                end else if (!tx_started && wqe_is_read && (reads_outstanding >= {1'b0, qpc_max_rd(qp_context)} + 5'd1 ||
                                                            (qp_lb_cur && lbrd_full_q))) begin
                    state <= REQ_WRITE_BACK;                                  // 在途 READ 已满（本机目的另受本 lane 总数上限）
                end else begin
                    wqe_psn_start <= tx_started ? meta_psn_start : next_psn;
                    wqe_packet_count   <= tx_started ? meta_packet_count  : first_packet_count;
                    packet_first <= !tx_started;
                    if (wqe_is_read) begin
                        chunk_length  <= 13'd0;
                        packet_last <= 1'b1;
                    end else begin
                        chunk_length  <= (tx_remaining > {19'd0, path_mtu}) ? path_mtu : tx_remaining[12:0];
                        packet_last <= (tx_remaining <= {19'd0, path_mtu});
                    end
                    translate_key <= wqe_lkey;
                    translate_virtual_address  <= wqe_local_address + {32'd0, tx_offset};
                    translate_length <= (tx_remaining > {19'd0, path_mtu}) ? path_mtu : tx_remaining[12:0];
                    translate_access <= 4'd0;
                    xc_endchk        <= 1'b0;
                    // 发送页缓存命中（见上方「发送页缓存」）：地址直接拼好，跳过 TRANSLATE + TRANSLATE_WAIT。
                    // xc_valid 再与一次：防止 TX_ADDRESS 那拍恰好有作废写入。
                    physical_address0    <= (xc_hit_q && xc_valid) ? xc_hit_pa0 : '0;
                    physical_page1    <= (xc_hit_q && xc_valid) ? xc_hit_pa1 : '0;
                    // B0118 时序：tx_remaining != 0 写成 wqe_length != tx_offset（模 2^32 下 a-b≠0 ⇔ a≠b），
                    // wqe_length 来自 wqe_ram 的 M20K 输出，等值比较不走 32 位减法的进位链。
                    state     <= (!wqe_is_read && (wqe_length != tx_offset) && !(xc_hit_q && xc_valid)) ? REQ_TX_TRANSLATE : REQ_TX_PUSH;
                end
            end
            REQ_TX_TRANSLATE:  if (translate_ready) state <= REQ_TX_TRANSLATE_WAIT;
            REQ_TX_TRANSLATE_WAIT: if (translate_response) begin
                        // 末字节校验那一次的结果不是本包地址，不能覆盖（本包地址是上一次翻译填的）。
                        if (!xc_endchk) begin
                            physical_address0 <= translate_physical_address0;
                            physical_page1 <= translate_physical_page1;
                        end
                        xc_endchk <= 1'b0;
                        if (translate_error) begin
                            xc_valid    <= 1'b0;
                            xc_range_ok <= 1'b0;
                            cqe_status <= WCS_LOC_PROT_ERR; cqe_wqe_index <= tx_index; cqe_opcode <= wc_opcode_of(wqe_opcode);
                            cqe_length <= 32'd0; cqe_signaled <= 1'b1; local_error <= 1'b1;
                            begin qp_set_error_v <= 1'b1; qp_set_error_li <= qp_lidx; end
                            cqe_return_state <= REQ_WRITE_BACK;
                            state   <= REQ_CQE;
                        end else if (xc_endchk) begin
                            // 末字节在 MR 内：整个 WQE 的区间已校验，后续包可以命中缓存。
                            xc_range_ok <= 1'b1;
                            state <= REQ_TX_PUSH;
                        end else begin
                            // 填缓存（本包的真翻译结果：第 0 页 + 第 1 页）。
                            xc_valid    <= 1'b1;
                            xc_qp       <= qp_lidx;
                            xc_index    <= tx_index;
                            xc_fill_off <= tx_offset;
                            xc_va_lo    <= translate_virtual_address[11:0];
                            xc_mtu      <= path_mtu;
                            xc_pa0      <= translate_physical_address0[63:12];
                            xc_pa1      <= translate_physical_page1[63:12];
                            if (!(xc_same_wqe && xc_range_ok)) xc_range_ok <= 1'b0;
                            // 多包 WQE、且本 WQE 还没校验过末字节：先补一次末字节翻译再交本包。
                            // 单包 WQE（packet_last）不需要——它不会命中缓存，逐包翻译已经完整校验。
                            if (!packet_last && !(xc_same_wqe && xc_range_ok)) begin
                                xc_endchk                 <= 1'b1;
                                translate_virtual_address <= wqe_local_address + {32'd0, wqe_length} - 64'd1;
                                translate_length          <= 13'd1;
                                state <= REQ_TX_TRANSLATE;
                            end else
                                state <= REQ_TX_PUSH;
                        end
                    end
            REQ_TX_PUSH:  begin
                tx_job_valid           <= 1'b1;
                tx_job             <= '0;
                tx_job.qp_index          <= qp_index;
                tx_job.opcode      <= push_opcode;
                // UD 不参与 PSN 逻辑（无 ACK、无重传、无 RNR）：PSN 字段恒 0、AckReq 恒 0。
                // BTH 的 AckReq 位对 UD 无意义（对端不会回 ACK），置 1 只会让对端丢弃/报错。
                tx_job.psn         <= wqe_is_ud ? 24'd0 : next_psn;
                tx_job.ack_request      <= !wqe_is_ud && (packet_last || (ack_counter == 6'd63));
                tx_job.solicited          <= packet_last && wqe_solicited;
                tx_job.reth_virtual_address     <= wqe_remote_address + (wqe_is_read ? {32'd0, tx_offset} : 64'd0);   // READ 重发从断点续读
                tx_job.reth_rkey   <= wqe_rkey;
                tx_job.reth_length    <= wqe_length - (wqe_is_read ? tx_offset : 32'd0);
                tx_job.immediate         <= wqe_immediate;
                tx_job.payload_length         <= chunk_length;
                // B6439：派生长度在任务产生时算好（与 roce_tx 内旧的组合写法逐位等价）
                tx_job.header_length    <= tx_header_length(push_opcode);
                tx_job.header_skip      <= 7'd128 - tx_header_length(push_opcode);
                tx_job.ip_total_length  <= tx_ip_total_length(push_opcode, chunk_length);
                tx_job.frame_length     <= tx_frame_length(push_opcode, chunk_length);
                // B6439 加派生长度时曾误把这行替换掉，载荷首地址恒 0，上板带宽腰斩
                tx_job.physical_address0      <= physical_address0;
                tx_job.physical_page1         <= physical_page1;
                // 组头字段随任务带给 roce_tx（qp_context 在 REQ_LOAD 已装载、本拍稳定）
                tx_job.tos       <= qpc_tos(qp_context);
                tx_job.vlan_sb   <= qpc_vlan_sb(qp_context);        // {vlan_en, eth_prio, vid}（QPC dw14）
                tx_job.ttl       <= qpc_ttl(qp_context);
                tx_job.dmac      <= qpc_dmac(qp_context);
                tx_job.dip       <= qpc_dip(qp_context);
                tx_job.sport     <= qpc_sport(qp_context);
                tx_job.dqpn      <= wqe_is_ud ? wqe_ud_qpn : qpc_dqpn(qp_context);
                tx_job.csum_base <= ip_csum_base(qpc_dip(qp_context), qpc_ttl(qp_context), local_ip);
                // UD 的 DETH：Q_Key 来自 WQE dw10（per-WR 的 AH，不能放 QPC——
                // 同一 UD QP 允许发往不同目的 QPN/Q_Key）；源 QPN 是本端全局 QPN。
                // 全局 QPN = QPN_BASE(128) + qp_index，编码与 roce_top 的 RX 侧 qp_index 反解一致
                // （roce_pkg 的 QPN_BASE 是 QP_NUM 的整数倍，故低 QP_W 位恰为 qp_index）。
                // **不是** lane 局部索引 qp_lidx——线上写的是 24 bit 全局号。
                // RC 恒 0（IBTA：非 UD 报文的 DETH 不存在）。
                tx_job.deth_qkey   <= wqe_is_ud ? wqe_ud_qkey : 32'd0;
                tx_job.deth_src_qp <= wqe_is_ud ? (24'(QPN_BASE) + 24'(qp_index)) : 24'd0;   // 不写死 17 位填充
                // B6461：重传代际。recovering=1 的整个重发批次都算「重传任务」——它们重发的是
                // [unacked, …) 里已经被发过一遍的 PSN，下一轮 restart 一定会从更高或相等的起点
                // 重新覆盖，所以可以整批作废。recovering=0（首次发送）恒 rtx=0，roce_tx 永不会丢它。
                tx_job.rtx       <= recovering;
                tx_job.rtx_epoch <= qp_rtx_epoch[qp_lidx];
                if (tx_job_valid && tx_job_ready) begin
                    tx_job_valid <= 1'b0;
                    if (wqe_is_ud) begin
                        // ---------------- UD 完成（单包即整个 WQE）
                        // UD 没有 ACK：不能像 RC 那样等 ACK 把 unacked_index 推过这个 WQE
                        // （那会让本 WQE 永远停在未退休窗口里，CQE 永远不出、QP 卡死）。
                        // 所以发包被取走当拍就地退休：tx_index 与 unacked_index 一起 +1。
                        //   * 不写 meta_ram（{psn_start, packet_count} 只服务于 go-back-N 重发，
                        //     UD 无重传；而 unacked_index 已越过它，REQ_WALK 也不会再读）；
                        //   * 不动 next_psn / unacked_psn：两者保持相等 → 重传定时器永不触发，
                        //     后续 RC WQE 仍从 next_psn 起编 PSN，不会被 UD 吃掉 PSN 空间。
                        //   * tx_started / tx_offset 归零，WQE 视为整体完成。
                        // 完成码：WC_SEND + WCS_SUCCESS，length 报 WQE 的字节数（不是包长）。
                        // 与 REQ_WALK_DECIDE 的成功分支同形，只是触发条件是「发完」而不是「ACK 到」。
                        unacked_index  <= unacked_index + 16'd1;
                        tx_index   <= tx_index + 16'd1;
                        tx_offset  <= 32'd0;
                        tx_started <= 1'b0;
                        ack_counter <= 6'd0;
                        cqe_opcode    <= wc_opcode_of(wqe_opcode);
                        cqe_length <= wqe_length;
                        cqe_wqe_index   <= tx_index;
                        cqe_status  <= WCS_SUCCESS;
                        cqe_signaled   <= wqe_signaled;
                        cqe_return_state <= REQ_WRITE_BACK;
                        state   <= wqe_signaled ? REQ_CQE : REQ_WRITE_BACK;
                    end else begin
                        // B6460：重传包交给 TX 这一拍才是 RTO 的起点（rto_hold 置起期间
                        // 定时器被按住不动，见定时器块）。非重传路径 rto_hold 恒 0，
                        // 这里退化成原来的"unacked==next 时起跑"。
                        if (rto_hold || unacked_psn == next_psn) timer_restart[qp_lidx] <= 1'b1;
                        rto_hold <= 1'b0;
                        next_psn <= wqe_is_read ? wqe_psn_start + wqe_packet_count : next_psn + 24'd1;
                        ack_counter <= packet_last ? 6'd0 : ack_counter + 6'd1;
                        if (packet_first) begin
                            meta_write_enable <= 1'b1;
                            meta_write_address <= {cur_ring, tx_index[4:0]};
                            meta_write_data <= {next_psn, wqe_packet_count};
                            tx_started    <= 1'b1;
                        end
                        if (packet_last) begin
                            tx_index   <= tx_index + 16'd1;
                            tx_offset  <= 32'd0;
                            tx_started <= 1'b0;
                            if (wqe_is_read) reads_outstanding <= reads_outstanding + 5'd1;
                        end else
                            tx_offset <= tx_offset + {19'd0, chunk_length};
                        // B6458：同一个 WQE 还有后续包时直接回 TX_ADDRESS 准备下一包（省 WRITE_BACK/IDLE/LOAD
                        // 三拍），条件与理由见上方「包间流水」。不满足则照原路写回、回 IDLE 重新仲裁。
                        state <= tx_pipe_ok ? REQ_TX_ADDRESS : REQ_WRITE_BACK;
                    end
                end
            end
            // ---------------- 收到响应包：分类 + 窗口检查
            REQ_RX_CLASSIFY: begin
                if (header.bad || !header.qp_valid || qpc_state(qp_context) != QPS_RTS) begin
                    state <= REQ_DRAIN;
                    payload_drain <= 1'b1;
                end else if (op_is_cnp(header.opcode)) begin
                    // CNP：不参与 PSN 逻辑（PSN 恒 0、没有 AETH），只上报。RP 侧（DCQCN）
                    // 会据此把该 QP 的速率降下来；现在只计数，务必别让它走下面的
                    // EVENT_READ_RESPONSE 分支——那个分支会用 psn=0 去推进退休指针。
                    event_rx_cnp    <= 1'b1;
                    event_rx_cnp_li <= qp_lidx;          // 原 one-hot LANE_QPS'(1) << qp_lidx
                    state <= REQ_DRAIN;
                    payload_drain <= 1'b1;
                end else if (dbg_drop_q) begin
                    // 调试开关：当作线上丢了——不计 RX_ACK / RX_NAK / RX_RNR_NAK，不碰 PSN、retry、定时器，只计 DBG_RX_DROP
                    event_dbg_rx_drop <= 1'b1;
                    state <= REQ_DRAIN;
                    payload_drain <= 1'b1;
                end else if (rx_retire_stale) begin
                    state <= REQ_DRAIN;                                   // 过期或越界
                    payload_drain <= 1'b1;
                end else begin
                    event_kind <= rx_event_kind;
                    retire_psn    <= rx_retire_psn;
                    nak_syndrome <= header.aeth_syndrome;
                    // READ 响应 PSN 回落判定（每个收到的包只经过这里一次，所以在这里更新 rsp_last；
                    // DECIDE 在 WALK 循环里可能走好几遍，不能在那边改）。
                    rsp_back_q <= READ_REGRESS && (rx_event_kind == EVENT_READ_RESPONSE) && !rsp_back_diff[12];
                    if (rx_event_kind == EVENT_READ_RESPONSE) rsp_last <= header.psn[12:0];
                    if (rx_event_kind == EVENT_ACK) event_rx_ack <= 1'b1;
                    else if (rx_event_kind == EVENT_RNR_NAK) event_rx_rnr <= 1'b1;
                    else if (rx_event_kind != EVENT_READ_RESPONSE) event_rx_nak <= 1'b1;
                    // READ 响应快 / 中路径（见「READ 响应快路径」）。命中只看寄存器：rc_hit_base（LOAD 与每拍寄存的判定）、
                    //   两个页命中位；rc_hit_base 已含「MIDDLE、PSN = 下一包 = unacked_psn、WQE = 队头」，
                    //   所以 WALK 会走到的必然是 DECIDE 的「按序 READ 响应 → 翻译」分支，这里直接接上，跳过 WALK。
                    if (rc_hit_base && (rc_pg0_q || rc_pg1_q)) begin
                        // 快路径：地址由两页缓存拼出，DMA 写请求本拍就拉起（RESP_WRITE_REQUEST 第一拍即可握手）
                        physical_address0         <= {rc_pg0_q ? rc_pa0 : rc_pa1, rc_va_next[11:0]};
                        physical_page1            <= {rc_pa1, 12'd0};          // 只有第 0 页项会用到（包跨进第 1 页）
                        dma_write_request_valid   <= 1'b1;
                        dma_write_request_address <= {rc_pg0_q ? rc_pa0 : rc_pa1, rc_va_next[11:0]};
                        dma_write_request_page1   <= {rc_pa1, 12'd0};
                        dma_write_request_length  <= header.payload_length;
                        meta_psn_start_q <= rc_psn_start;
                        meta_psn_end_q   <= rc_psn_end;
                        rc_fast_rd       <= 1'b1;
                        rc_psn_next      <= rc_psn_inc_q;      // 项推进到下一包（本包不是末包，见 rc_nl_q）
                        rc_va_next       <= rc_va_inc_q;
                        state <= REQ_RESP_WRITE_REQUEST;
                    end else if (rc_hit_base) begin
                        // 中路径：页没命中，跳过 WALK、只翻译本包（结果在 TRANSLATE_WAIT 重填两页）
                        translate_key             <= rc_lkey;
                        translate_virtual_address <= rc_va_next;
                        translate_length          <= header.payload_length;
                        translate_access          <= ACC_LOCAL_WRITE;
                        meta_psn_start_q <= rc_psn_start;
                        meta_psn_end_q   <= rc_psn_end;
                        // 翻译出错时的 CQE 字段（慢路径由 DECIDE 填）
                        cqe_opcode    <= WC_RDMA_READ;
                        cqe_length    <= rc_len;
                        cqe_wqe_index <= unacked_index;
                        cqe_signaled  <= 1'b1;
                        rc_fast_rd       <= 1'b1;
                        rc_psn_next      <= rc_psn_inc_q;      // 翻译用的是推进前的 rc_va_next（同沿非阻塞）
                        rc_va_next       <= rc_va_inc_q;
                        state <= REQ_RESP_TRANSLATE;
                    end else
                        state <= REQ_WALK_START;
                end
            end
            // ---------------- 从队头依次退休
            REQ_WALK_START: begin
                if (unacked_index == tx_index && !tx_started) begin                        // 没有在途 WQE
                    if (event_kind == EVENT_ACK && $signed(retire_psn - unacked_psn) > 0) unacked_psn <= retire_psn;
                    state <= (event_kind == EVENT_READ_RESPONSE) ? REQ_DRAIN : REQ_WRITE_BACK;
                    payload_drain <= (event_kind == EVENT_READ_RESPONSE);
                end else begin
                    ram_read_address <= {cur_ring, unacked_index[4:0]};
                    state     <= REQ_WALK_WAIT1;
                end
            end
            // B6503 簇 A：本拍 meta_read_data 才有效——REQ_WALK_START 那沿才把地址写进
            //   ram_read_address，同一沿 meta_read_data 取的是**旧地址**；新地址的数据在
            //   REQ_WALK_WAIT2 这一拍才出现在输出上（与 REQ_TX 侧 TX_ADDRESS→TX_WAIT 同构，
            //   那里也是 WAIT 之后才用）。所以采样点只能是 WAIT2，不能在 WAIT1。
            //   本拍原本就只是空转到 DECIDE，寄存不增加任何拍数。
            REQ_WALK_WAIT1: state <= REQ_WALK_WAIT2;
            REQ_WALK_WAIT2: begin
                // start 是对 M20K 输出的纯位选（RAM Tco → flop）；
                // end = start + count 在这一拍做（RAM 输出 → 一级 24 位加法 → flop）。
                // 判定拍因此只剩「减法 + 看符号」，不再有 RAM 输出 → 两级加法 → mux 的锥。
                meta_psn_start_q    <= meta_read_data[47:24];
                meta_psn_end_q      <= meta_read_data[47:24] + meta_read_data[23:0];
                // B0118 时序：READ 续读地址要用 retire_psn - meta_psn_start，原来在 DECIDE 里现减、再按
                // path_mtu 移位、再做 64 位加法（retire_psn → translate_virtual_address，8 级、−0.033）。
                // DECIDE 只能从本状态进入，且本状态不写 retire_psn，所以这里先减好、DECIDE 只做移位与加法。
                walk_psn_off_q      <= retire_psn - meta_read_data[47:24];
                // 「旧 NAK」判定挪到这里寄存（retire_psn / recover_psn 在 WAIT2 → DECIDE 之间不变；
                // DECIDE 只能从本状态进入，WALK 循环每轮都重算）：PSN 不比本轮起点新（B6460 原条件，24 位有符号减法 + 判零）。
                // 同 PSN 的 NAK-SEQ 也在这里面：IBTA 应答方每个缺口只 NAK 一次，recovering 中再来同 PSN 的 NAK 只能是重复包，丢弃
                // （同 Linux rxe 的 started_retry）。DECIDE 只看这一个寄存器，比原来在 DECIDE 里现算 24 位比较浅。
                old_nak_q           <= ($signed(retire_psn - recover_psn) <= 0);
                // 超时的 ADP 分类也在这里寄存（adp_rto / adp_lvl / qp_context 在 WAIT2 → DECIDE 之间不变）。
                //   短超时 ⇔ 有效指数 < Q（此时有效指数 = lvl）；升 STEP 档到 Q 的那一次视为「累计满 1 个 Ttr」。
                adp_short_q         <= adp_short_now;
                adp_lvl_up_q        <= adp_reach_now ? adp_q_now : adp_lvl_sum[4:0];
                //   retry_left / recovering / event_kind 在 WAIT2 → DECIDE 之间也不变（DECIDE 只能从本状态进入），
                //   NAK / 超时分支的判定与扣完之后的值一并寄存：升到有效 Q 的那一次扣 2（retry_left ≤ 1 时报错）。
                rty_exc_q           <= adp_promote_now ? (retry_left <= 3'd1) : ((retry_left == 3'd0) && !adp_free_now);
                rty_dec_q           <= !(event_kind == EVENT_NAK_SEQUENCE && recovering) && !adp_free_now;
                rty_next_q          <= retry_left - (adp_promote_now ? 3'd2 : 3'd1);
                state <= REQ_WALK_DECIDE;
            end
            REQ_WALK_DECIDE: begin
                cqe_opcode    <= wc_opcode_of(wqe_opcode);
                cqe_length <= wqe_length;
                cqe_wqe_index   <= unacked_index;
                cqe_signaled   <= wqe_signaled;
                if ($signed(retire_psn - meta_psn_end_q) >= 0 && (unacked_index != tx_index)) begin   // 整个 WQE 都在门限前
                    if (wqe_is_read && recovering && !rsp_back_q) begin     // 已在重发，等进展或超时
                        state <= handling_rx ? REQ_DRAIN : REQ_WRITE_BACK;
                        payload_drain <= handling_rx;
                    end else if (wqe_is_read) begin // READ 的响应丢了（或续读这一轮的头又丢了）
                        if (retry_left == 3'd0) begin
                            cqe_status <= WCS_RETRY_EXC; cqe_signaled <= 1'b1; local_error <= 1'b1;
                            begin qp_set_error_v <= 1'b1; qp_set_error_li <= qp_lidx; end cqe_return_state <= REQ_DRAIN; state <= REQ_CQE;
                        end else begin
                            // implied NAK：首个缺口与 PSN 回落后的续读都扣一次 retry 配额（IBTA retry_count 语义，进展处回满）
                            retry_left <= retry_left - 3'd1;
                            event_retransmit_nak <= 1'b1;
                            retire_psn   <= meta_psn_start_q;
                            state  <= REQ_RESTART;
                        end
                    end else begin
                        unacked_index  <= unacked_index + 16'd1;
                        unacked_psn <= meta_psn_end_q;
                        retry_left <= qpc_retry(qp_context); recovering <= 1'b0;
                        rto_hold <= 1'b0;
                        timer_restart[qp_lidx] <= 1'b1;
                        adp_lvl <= adp_lvl_prog_q;           // 进展按 DEC_MODE 回落（复位值 = 不回落）
                        cqe_status  <= WCS_SUCCESS;
                        cqe_return_state <= REQ_WALK_START;
                        state   <= wqe_signaled ? REQ_CQE : REQ_WALK_START;
                    end
                end else case (event_kind)
                    EVENT_ACK: begin
                        if ($signed(retire_psn - unacked_psn) > 0) begin
                            unacked_psn <= retire_psn; retry_left <= qpc_retry(qp_context); timer_restart[qp_lidx] <= 1'b1;
                            recovering <= 1'b0; rto_hold <= 1'b0;
                            adp_lvl <= adp_lvl_prog_q;       // 进展按 DEC_MODE 回落
                        end
                        state <= REQ_WRITE_BACK;
                    end
                    EVENT_NAK_SEQUENCE, EVENT_TIMEOUT: begin
                        // B6460：recovering 期间**只丢旧的** NAK-SEQ——即 PSN 不比本轮重发起点
                        // 更新的那些（重发前发出的包引起的、或重发还没到就重复报的同一个洞）。
                        // 比起点新的 NAK 是进展信息：对端已经收到起点之后、新洞之前的全部包，
                        // 原来的实现在这里无条件丢弃，于是只能等 RTO 到期、再把整段从
                        // unacked_psn 重发一遍（空烧 + 回退），7 次后报 12。
                        // 与本轮起点同 PSN 的 NAK-SEQ 同样丢：IBTA 应答方每个缺口只 NAK 一次，recovering 中再来同 PSN 的 NAK
                        // 只能是重复包（Linux rxe 的 started_retry 同样不为它再起一轮）。判定在 WAIT2 寄存成 old_nak_q。
                        if (event_kind == EVENT_NAK_SEQUENCE && recovering && old_nak_q) begin
                            state <= REQ_WRITE_BACK;                 // 本轮起点或更早的旧 NAK
                        end else if (rty_exc_q) begin                // = retry_left == 0 且非 ADP 免扣（WAIT2 寄存）
                            cqe_status <= WCS_RETRY_EXC; cqe_signaled <= 1'b1; local_error <= 1'b1;
                            begin qp_set_error_v <= 1'b1; qp_set_error_li <= qp_lidx; end cqe_return_state <= REQ_WRITE_BACK; state <= REQ_CQE;
                        end else begin
                            // 采纳「更新的洞」的 NAK 属进展信息（对端已收到上一段），不扣重传
                            // 配额；否则一次 16 包突发里对端逐洞回 NAK，7 次配额被烧完、回到
                            // status=12，等于换个方式复现原症状（代码审查发现）。超时照常扣。
                            // ADP 短超时（未升到 ack_timeout）不扣——retry_count 按「累计约 1 个 Ttr 无进展扣 1 次」计（见文件头）。
                            if (rty_dec_q)                           // WAIT2 寄存的扣 retry 条件与扣完之后的值（升到 Q 那次扣 2）
                                retry_left <= rty_next_q;
                            if (event_kind == EVENT_TIMEOUT) begin
                                if (adp_short_q) event_adp_retx <= 1'b1;
                                else             event_retransmit_timeout <= 1'b1;
                                adp_lvl <= adp_lvl_up_q;             // 连续超时升档（封顶 ack_timeout）
                            end else               event_retransmit_nak <= 1'b1;
                            state <= REQ_RESTART;
                        end
                    end
                    EVENT_RNR_NAK: begin
                        unacked_psn <= retire_psn;
                        if (rnr_retry_left == 3'd0) begin
                            cqe_status <= WCS_RNR_RETRY_EXC; cqe_signaled <= 1'b1; local_error <= 1'b1;
                            begin qp_set_error_v <= 1'b1; qp_set_error_li <= qp_lidx; end cqe_return_state <= REQ_WRITE_BACK; state <= REQ_CQE;
                        end else begin
                            if (rnr_retry_left != 3'd7) rnr_retry_left <= rnr_retry_left - 3'd1;
                            rnr_waiting        <= 1'b1;
                            rnr_load[qp_lidx]  <= 1'b1;
                            rnr_load_value    <= rnr_timer_ticks(nak_syndrome[4:0]);
                            state          <= REQ_WRITE_BACK;
                        end
                    end
                    EVENT_RNR_DONE: state <= REQ_RESTART;
                    EVENT_NAK_ERROR: begin
                        cqe_status  <= (nak_syndrome == AETH_NAK_INV)    ? WCS_REM_INV_REQ :
                                (nak_syndrome == AETH_NAK_ACCESS) ? WCS_REM_ACCESS : WCS_REM_OP_ERR;
                        cqe_signaled <= 1'b1; local_error <= 1'b1; begin qp_set_error_v <= 1'b1; qp_set_error_li <= qp_lidx; end
                        cqe_return_state <= REQ_WRITE_BACK; state <= REQ_CQE;
                    end
                    default: begin                                   // EVENT_READ_RESPONSE
                        if (!wqe_is_read || retire_psn != unacked_psn) begin
                            // implied NAK（响应 PSN 超前）：续读、扣一次 retry 配额。recovering 期间原来一律等超时（旧一轮的积压响应
                            // 也是超前的，不能每个都续读）；PSN 回落（rsp_back_q）说明续读这一轮的头丢了，同样续读、同样扣配额。
                            // retry_left = 0 时不续读，走下面的丢弃，等超时报 RETRY_EXC。
                            if (wqe_is_read && $signed(retire_psn - unacked_psn) > 0 && retry_left != 3'd0 && (!recovering || rsp_back_q)) begin
                                retry_left <= retry_left - 3'd1;
                                event_retransmit_nak <= 1'b1;
                                retire_psn   <= meta_psn_start_q;
                                cqe_return_state <= REQ_DRAIN;
                                state  <= REQ_RESTART;
                            end else begin
                                state <= REQ_DRAIN;
                                payload_drain <= 1'b1;
                            end
                        end else begin
                            translate_key <= wqe_lkey;
                            translate_virtual_address  <= wqe_local_address + ({8'd0, walk_psn_off_q} << path_mtu_shift);
                            translate_length <= header.payload_length;
                            translate_access <= ACC_LOCAL_WRITE;
                            state     <= (header.payload_length != 13'd0) ? REQ_RESP_TRANSLATE : REQ_RESP_FINISH;
                        end
                    end
                endcase
            end
            // ---------------- go-back-N：从队头 WQE 内的 PSN retire_psn 重发（READ 从 unacked_psn 续读）
            REQ_RESTART: begin
                rc_valid   <= 1'b0;                     // go-back-N 后快路径项作废，等下一次慢路径重填
                recovering <= 1'b1;
                tx_index   <= unacked_index;
                ack_counter <= 6'd0;
                // B6461：新一轮重发开始 → 本 QP 的代际 +1，并当场告诉 roce_tx。
                // 从这一拍起，在途 FIFO 里还排着的上一批重传任务全部作废（roce_tx 出队时丢弃），
                // 不会与下面这批新的叠加。**必须在 REQ_RESTART 就发**：新批次任务要到
                // WRITE_BACK → IDLE → 派发 → TX_PUSH 好几个状态之后才入队，而那之前旧批次
                // 已经在 FIFO 里等着被弹出了。
                rtx_epoch_valid <= 1'b1;
                rtx_epoch_qp    <= qp_lidx;
                rtx_epoch_value <= qp_rtx_epoch[qp_lidx] + RTX_EPOCH_W'(1);
                qp_rtx_epoch[qp_lidx] <= qp_rtx_epoch[qp_lidx] + RTX_EPOCH_W'(1);
                // B6460：RTO 不在这里重启——此刻还没有任何重传包交给 TX（见 rto_hold 的声明）。
                // 起点改为 REQ_TX_PUSH 的握手拍；在此之前定时器被 rto_hold 按住。
                rto_hold   <= 1'b1;
                recover_psn <= retire_psn;
                // tx_started=0 时重发的第一个包会按 FIRST 组包，因此只在偏移非 0 时置位；
                // 否则从消息头重发会被对端当作 MIDDLE（is_send_first 为假）回 NAK-Invalid。
                if (wqe_is_read) begin                      // 从第一个没收到的响应 PSN 续读（对端按重复 READ 重做）
                    next_psn <= unacked_psn;
                    tx_offset  <= {8'd0, 24'(unacked_psn - meta_psn_start_q)} << path_mtu_shift;
                    tx_started <= (unacked_psn != meta_psn_start_q);
                    reads_outstanding  <= 5'd0;            // 重发时 REQ_TX_PUSH 会再加 1
                end else begin
                    next_psn <= retire_psn;
                    tx_offset  <= {8'd0, 24'(retire_psn - meta_psn_start_q)} << path_mtu_shift;
                    tx_started <= (retire_psn != meta_psn_start_q);
                    reads_outstanding  <= 5'd0;
                end
                state <= REQ_WRITE_BACK;
            end
            // ---------------- READ RESP 数据写回本地 MR
            REQ_RESP_TRANSLATE:  begin
                       // 慢路径填项的判定先寄存（TRANSLATE_WAIT 只读寄存器）：
                       //   rc_same_q  项里就是这个 WQE、且末字节已校验过 → 只刷新，不再校验；
                       //   rc_take_q  项空，或本包是 WQE 的首包 → 可以接管（换 WQE 要补末字节校验）；
                       //   rc_multi_q 本包之后至少还有一个中间包（end − psn ≥ 3），否则填了也命中不了。
                       rc_same_q  <= rc_valid && rc_range_ok && (rc_qp == qp_lidx) && (rc_index == unacked_index);
                       rc_take_q  <= !rc_valid || (retire_psn == meta_psn_start_q);
                       rc_multi_q <= (24'(meta_psn_end_q - retire_psn) > 24'd2);
                       if (translate_ready) begin
                           state         <= REQ_RESP_TRANSLATE_WAIT;
                           rc_xlat_stale <= 1'b0;          // 同拍作废时块末尾再置 1（作废优先）
                       end
                   end
            REQ_RESP_TRANSLATE_WAIT: if (translate_response) begin
                       if (rc_endchk) begin
                           // 末字节校验的结果不是本包地址，不覆盖 physical_address0 / page1（本包地址是上一次翻译填的）；
                           // 越界只是不开快路径，不报错——逐包慢路径会在真正越界的那个包上报 LOC_PROT_ERR。
                           rc_endchk <= 1'b0;
                           if (!translate_error) rc_range_ok <= 1'b1;
                           state <= REQ_RESP_WRITE_REQUEST;
                       end else begin
                       physical_address0 <= translate_physical_address0;
                       physical_page1 <= translate_physical_page1;
                       if (translate_error) begin
                           rc_valid <= 1'b0;
                           cqe_status <= WCS_LOC_PROT_ERR; cqe_signaled <= 1'b1; local_error <= 1'b1;
                           begin qp_set_error_v <= 1'b1; qp_set_error_li <= qp_lidx; end cqe_return_state <= REQ_DRAIN; state <= REQ_CQE;
                       end else if (RSP_FAST && rc_fast_rd) begin
                           // 中路径：本包的真翻译结果重填两页（项的其余字段不变）
                           rc_page_va <= translate_virtual_address[63:12];
                           rc_pa0     <= translate_physical_address0[63:12];
                           rc_pa1     <= translate_physical_page1[63:12];
                           state <= REQ_RESP_WRITE_REQUEST;
                       end else if (RSP_FAST && !rc_xlat_stale && rc_multi_q && (rc_same_q || rc_take_q)) begin
                           // 慢路径填项：本包 = 项里的「下一包」，FINISH 收完本包后推进到下一包
                           rc_valid     <= 1'b1;
                           rc_qp        <= qp_lidx;
                           rc_index     <= unacked_index;
                           rc_psn_start <= meta_psn_start_q;
                           rc_psn_end   <= meta_psn_end_q;
                           rc_psn_next  <= retire_psn;
                           rc_va_next   <= translate_virtual_address;
                           rc_lkey      <= wqe_lkey;
                           rc_len       <= wqe_length;
                           rc_mtu       <= path_mtu;
                           rc_page_va   <= translate_virtual_address[63:12];
                           rc_pa0       <= translate_physical_address0[63:12];
                           rc_pa1       <= translate_physical_page1[63:12];
                           if (rc_same_q)
                               state <= REQ_RESP_WRITE_REQUEST;
                           else begin
                               // 换了 WQE：先补一次末字节翻译（key / access / PD 不变），校验通过才开快路径
                               rc_range_ok <= 1'b0;
                               rc_endchk   <= 1'b1;
                               translate_virtual_address <= wqe_local_address + {32'd0, wqe_length} - 64'd1;
                               translate_length          <= 13'd1;
                               state <= REQ_RESP_TRANSLATE;
                           end
                       end else
                           state <= REQ_RESP_WRITE_REQUEST;
                       end
                   end
            REQ_RESP_WRITE_REQUEST: begin
                       // 快 / 中路径不进 REQ_RESP_FINISH：本包一定是按序、非末包、WQE 已发出且不在 recovering（rc_hit_base），
                       // FINISH 里只剩这几项（与 FINISH 逐项相同；qp_context 在本态已装齐，重复赋同值无副作用）。
                       if (rc_fast_rd) begin
                           unacked_psn <= retire_psn + 24'd1;
                           retry_left  <= qpc_retry(qp_context);
                           recovering  <= 1'b0; rto_hold <= 1'b0;
                           timer_restart[qp_lidx] <= 1'b1;
                           adp_lvl     <= adp_lvl_prog_q;   // 与 FINISH 相同，进展按 DEC_MODE 回落（复位 3 = 不回落；不能写死回 MIN）
                       end
                       dma_write_request_valid <= 1'b1;
                       dma_write_request_address  <= physical_address0;
                       dma_write_request_page1 <= physical_page1;
                       dma_write_request_length   <= header.payload_length;
                       if (dma_write_request_valid && dma_write_request_ready) begin
                           dma_write_request_valid <= 1'b0;
                           state       <= REQ_RESP_WRITE_DATA;
                           payload_forward <= 1'b1;
                       end
                   end
            REQ_RESP_WRITE_DATA: begin
                   // 本包是不是项里的「下一包」（不论走的哪条路），FINISH 据此推进项（这几个寄存器在本态内不变）
                   rc_tag_q <= !rc_fast_rd && rc_valid && (rc_qp == qp_lidx) && (rc_index == unacked_index) && (rc_psn_next == retire_psn);
                   if (rx_payload_valid && dma_write_ready && rx_payload_last) begin
                       payload_consumed <= 1'b1;
                       payload_forward <= 1'b0;
                       if (rc_fast_rd) begin
                           // 快 / 中路径：FINISH 的事已在 WRITE_REQUEST 做完，末拍就放 disp、直接写回
                           done          <= 1'b1;
                           rsp_done_sent <= 1'b1;
                           state         <= REQ_WRITE_BACK;
                       end else
                           state       <= REQ_RESP_FINISH;
                   end
                   end
            REQ_RESP_FINISH: begin
                // payload 已收完（WRITE_DATA 末拍或零长度），这里就放 disp 去取下一个头，省掉 WRITE_BACK 之后 IDLE 白等的一拍
                // （原来 done 在 WRITE_BACK 才给）。WRITE_BACK 看 rsp_done_sent 不再重复给。
                done          <= RSP_FAST && handling_rx;
                rsp_done_sent <= RSP_FAST && handling_rx;
                if (rc_tag_q) begin
                    if (retire_psn + 24'd1 == meta_psn_end_q) rc_valid <= 1'b0;          // 收完最后一包
                    else begin
                        rc_psn_next <= retire_psn + 24'd1;
                        rc_va_next  <= rc_va_next + {51'd0, rc_mtu};
                    end
                end
                unacked_psn <= retire_psn + 24'd1;
                retry_left <= qpc_retry(qp_context);
                recovering <= 1'b0; rto_hold <= 1'b0;
                timer_restart[qp_lidx] <= 1'b1;
                adp_lvl <= adp_lvl_prog_q;                   // READ 响应落地 = 进展，按 DEC_MODE 回落
                // 重发还没发出（tx_index 仍指向本 READ）时收到了迟到的原响应：重发起点跟着后移，
                // 本 READ 全部收齐则取消重发，保证 next_psn 不落在 unacked_psn 之前
                if (tx_index == unacked_index && tx_started) begin
                    if (retire_psn + 24'd1 == meta_psn_end_q) begin
                        tx_index   <= unacked_index + 16'd1;
                        tx_started <= 1'b0;
                        tx_offset  <= 32'd0;
                        next_psn   <= meta_psn_end_q;
                    end else begin
                        next_psn   <= retire_psn + 24'd1;
                        tx_offset  <= {8'd0, 24'(retire_psn + 24'd1 - meta_psn_start_q)} << path_mtu_shift;
                    end
                end
                if (retire_psn + 24'd1 == meta_psn_end_q) begin                        // 最后一个响应包
                    unacked_index  <= unacked_index + 16'd1;
                    reads_outstanding  <= (reads_outstanding != 5'd0) ? reads_outstanding - 5'd1 : 5'd0;
                    cqe_status  <= WCS_SUCCESS;
                    cqe_return_state <= REQ_WRITE_BACK;
                    state   <= wqe_signaled ? REQ_CQE : REQ_WRITE_BACK;
                end else
                    state <= REQ_WRITE_BACK;
            end
            // ---------------- CQE
            REQ_CQE: if (proc_abort_q) begin
                // 本轮处理期间主机改了这个 QP 的状态，这条 CQE 作废（见「处理中被主机改状态」）。
                cqe_valid     <= 1'b0;
                state         <= cqe_return_state;
                payload_drain <= (cqe_return_state == REQ_DRAIN);
            end else begin
                cqe_valid <= 1'b1;
                cqe_cq_index    <= qpc_scq(qp_context);
                cqe_data   <= {96'd0,                              // dw5..dw7 = 0（只有 UD 接收带 IPv4 信息）
                               32'd0,                              // dw4 = 0（RC 无 src_qp）
                               32'd0, cqe_length, 16'(qp_index),          // dw1[31:16] qp_idx（16 位；QP < 256 时 [31:24] 为 0，与 8 位 ABI 逐位相同）
                            16'(cqe_wqe_index & ((16'd1 << qpc_sq_lg(qp_context)) - 16'd1)),
                            1'b0, 13'd0, 1'b0, 1'b0, cqe_status, cqe_opcode};
                if (cqe_valid && cqe_ready) begin
                    cqe_valid <= 1'b0;
                    state      <= cqe_return_state;
                    payload_drain <= (cqe_return_state == REQ_DRAIN);
                end
            end
            REQ_DRAIN: if (payload_consumed || (rx_payload_valid && rx_payload_last)) begin
                         payload_consumed <= 1'b1;
                         state       <= REQ_WRITE_BACK;
                         payload_drain <= 1'b0;
                     end
            REQ_WRITE_BACK: begin
                if (handling_rx && !payload_consumed) begin
                    state <= REQ_DRAIN;
                    payload_drain <= 1'b1;
                end else begin
                    // 每 QP 状态的写回在块末尾的循环里做（与主机改状态的清零逐项二选一，见 wb_go 的说明）。
                    // 本轮处理期间主机改过这个 QP 的状态 → 不写回（清零后的值保留）。
                    wb_go = !proc_abort_q;
                    done <= handling_rx && !rsp_done_sent;     // FINISH 已经给过的不再给
                    rsp_done_sent <= 1'b0;
                    state   <= REQ_IDLE;
                end
            end
            default: state <= REQ_IDLE;
        endcase
        // 每 QP 状态：主机改状态的清零 > REQ_WRITE_BACK 写回，逐项二选一（每个元素每拍只有这一处非阻塞赋值）。
        // 只遍历本 lane 的 32 项；全局号 (lq<<LANE_BITS)|LANE_ID 是常量表达式，对 qp_state_change / qp_state_i
        // 的访问仍为静态切片；写回的选通 (qp_lidx == lq) 与原来 qp_X[qp_lidx] <= … 推断出的译码相同。
        // 原来清零在 case 之前、写回在 case 里，同拍写同一 QP 时写回覆盖清零；更早到达的变化由 proc_abort_q
        // 挡住写回（wb_go = 0）。D 端仍是「清零值 / 写回值 / 保持」三选一，选路级数不变。
        if (!rst)
            for (int lq = 0; lq < LANE_QPS; lq++)
                if (qsc_l[lq]) begin
                    if (qp_state_l[lq*3 +: 3] <= QPS_INIT) begin
                        qp_tx_index[lq] <= 16'd0; qp_unacked_index[lq] <= 16'd0;
                        qp_reads_outstanding[lq] <= 5'd0; qp_local_error[lq] <= 1'b0; qp_rnr_waiting[lq] <= 1'b0; qp_recovering[lq] <= 1'b0;
                        rto_hold_q[lq] <= 1'b0;
                    end
                    // qp_state_change 只由主机写 QPC 产生、一次一个 QP，与 qpc_last_write 同拍有效
                    // qp_next_psn / qp_unacked_psn 的无条件 qsc 写已并入 qp_rty_ram 的写数据
                    //   （qsc_wr_rty，写选通 rty_wr 与原语义逐拍相同）。
                    qp_adp_lvl[lq]     <= adp_init_q;            // 新建 / 改状态从初值起（MIN + 随机 & SPAN）
                end else if (wb_go && (qp_lidx == QP_LW'(lq))) begin
                    qp_tx_index[lq]   <= tx_index;   qp_unacked_index[lq]  <= unacked_index;  // PSN 同上，随 rty RAM 写回
                    qp_reads_outstanding[lq]  <= reads_outstanding;  qp_local_error[lq] <= local_error; qp_rnr_waiting[lq] <= rnr_waiting;
                    qp_recovering[lq] <= recovering;
                    rto_hold_q[lq] <= rto_hold;
                    qp_adp_lvl[lq]  <= adp_lvl;
                end
        // 发送页缓存作废（放在最后：与同拍的填缓存冲突时作废优先）。复位同样清空。
        if (rst || xc_inval) begin
            xc_valid    <= 1'b0;
            xc_range_ok <= 1'b0;
        end
        // READ 响应快路径项作废：判据同发送页缓存（MPT 表写 / 任何 QP 状态变化），作废优先于同拍的填项。
        // rc_endchk 不在这里清：末字节校验在途时清掉它，TRANSLATE_WAIT 会把校验结果当成本包地址写进 physical_address0。
        // 校验回来后置 rc_range_ok 也无害——命中先要 rc_valid，而下一次填项（接管）会先把 rc_range_ok 清掉。
        if (rst || xc_inval) begin
            rc_valid      <= 1'b0;
            rc_range_ok   <= 1'b0;
            rc_xlat_stale <= 1'b1;
        end
    end
    // synthesis translate_off
    // ------------------------------------------------------------ 活跃槽位前提的不变式监视（只给仿真，不综合）
    // 每 lane 32 个活跃槽的改造靠下面几条成立，这里在现行 RTL 上逐拍取证：
    //   (a) 定时器 armed（RTO：dl_armed && tmo_en；RNR：qp_rnr_waiting / rnr_ld_v）的 QP 一定不 quiescent；
    //   (b) quiescent 能否由本模块的寄存器一拍算出，方案定义缺哪些项；
    //   (c) 每 lane 同时非 quiescent 的 QP 数峰值（契约 ≤ ACTIVE_QPS_LANE）；
    //   (d) 就绪队 / 停放队的峰值占用（含指针回绕期间）。
    // 每拍对每个 QP 算 16 个「非 quiescent 理由」r[15:0]：
    //   0 unacked != next（psn_eq_q 影子）  1 RTO armed 且定时器开  2 等 RNR 或 RNR 装载在队
    //   3 在途 READ 非 0  4 有未取 WQE（producer != issued）  5 取指在途（issued != done）  6 在就绪 / 停放队
    //   —— 0..6 是方案「quiescent」定义里列出的项；下面是 RTL 里另外还会按 QP 号引用的在途状态 ——
    //   7 已取未发（done != tx_index）  8 已发未退休（unacked_index != tx_index）  9 主状态机正在处理它
    //   10 取指三级流水 / WQE 环写口上有它  11 sqd 状态机非 IDLE 或 record 读 / epoch 写在途
    //   12 rto_hold_q  13 定时器重启待写（timer_restart / dl_rst_pend）  14 qp_recovering
    //   15 上下文 RAM 的 qsc 待写槽里是它
    // 只计数、不报错：台子按层次名取 sim_inv_*，或加 +REQ_INV_REPORT 在仿真结束时打印一段汇总。
    localparam int SIM_INV_NT = 16;
    localparam int SIM_INV_ND = 7;
    longint sim_inv_cyc = 0;
    longint sim_inv_a_tmr = 0;              // RTO armed 而除定时器外全空（QP·拍）
    int     sim_inv_a_tmr_run = 0;          // 上面这种情形的最长连续拍数（写回让 psn 相等后 dl_armed 晚一拍清）
    longint sim_inv_a_tmr_first = -1;
    int     sim_inv_a_tmr_qp = -1;
    longint sim_inv_a_rnr = 0;              // 等 RNR 而除定时器外全空（QP·拍）
    longint sim_inv_a_rnr_first = -1;
    int     sim_inv_a_rnr_qp = -1;
    longint sim_inv_rnr_sticky = 0;         // rnr_armed 仍为 1 而该 QP 已完全 quiescent（QP·拍）
    longint sim_inv_gap [SIM_INV_NT];       // 方案定义判 quiescent、完整定义判非 quiescent：按理由计 QP·拍
    longint sim_inv_gap_first [SIM_INV_NT];
    int     sim_inv_gap_qp [SIM_INV_NT];
    longint sim_inv_exit [SIM_INV_NT];      // 由 quiescent 变为非 quiescent 的那一拍，各理由出现的次数
    longint sim_inv_exit_n = 0;
    int     sim_inv_nq_max = 0;             // 每拍非 quiescent 的 QP 数峰值（完整定义）
    longint sim_inv_nq_max_cyc = 0;
    int     sim_inv_nqd_max = 0;            // 同上（方案定义）
    longint sim_inv_nq_hist [9];            // 完整定义的非 quiescent 数分布：0-3, 4-7, …, 28-31, ≥32
    int     sim_inv_used = 0;               // 仿真期间非 quiescent 过的 QP 个数
    int     sim_inv_rq_max = 0, sim_inv_pk_max = 0, sim_inv_rqpk_max = 0;   // 按指针差取模的峰值
    int     sim_inv_a_run [LANE_QPS];
    reg  [LANE_QPS-1:0] sim_inv_deep_d = '1;
    reg  [LANE_QPS-1:0] sim_inv_used_v = '0;
    initial begin
        for (int k = 0; k < SIM_INV_NT; k++) begin
            sim_inv_gap[k] = 0; sim_inv_gap_first[k] = -1; sim_inv_gap_qp[k] = -1; sim_inv_exit[k] = 0;
        end
        for (int k = 0; k < 9; k++) sim_inv_nq_hist[k] = 0;
        for (int lq = 0; lq < LANE_QPS; lq++) sim_inv_a_run[lq] = 0;
    end
    always @(posedge clk) begin : sim_inv_mon
        logic [SIM_INV_NT-1:0] r;
        logic [SIM_INV_NT-1:0] tmr_mask, rnr_mask;
        logic                  dq, deep;
        int                    nq, nqd, occ_rq, occ_pk;
        tmr_mask = '0; tmr_mask[1] = 1'b1; tmr_mask[13] = 1'b1;
        rnr_mask = tmr_mask; rnr_mask[2] = 1'b1;
        if (rst) begin
            sim_inv_deep_d <= '1;
        end else begin
            sim_inv_cyc = sim_inv_cyc + 1;
            nq = 0; nqd = 0;
            for (int lq = 0; lq < LANE_QPS; lq++) begin
                r     = '0;
                r[0]  = !psn_eq_q[lq];
                r[1]  = dl_armed[lq] && tmo_en_q[lq];
                r[2]  = qp_rnr_waiting[lq] || rnr_ld_v[lq];
                r[3]  = (qp_reads_outstanding[lq] != 5'd0);
                r[4]  = (qp_sq_producer[lq] != qp_fetch_issued[lq]);
                r[5]  = (qp_fetch_issued[lq] != qp_fetch_done[lq]);
                r[6]  = rq_in_queue[lq];
                r[7]  = (qp_fetch_done[lq] != qp_tx_index[lq]);
                r[8]  = (qp_unacked_index[lq] != qp_tx_index[lq]);
                r[9]  = (state != REQ_IDLE) && (qp_lidx == QP_LW'(lq));
                r[10] = (fetch_sel_valid && (fetch_sel_qp == QP_LW'(lq))) ||
                        (fetch_req_valid && (fetch_req_qp == QP_LW'(lq))) ||
                        (fetch_fired_d && (fetch_fired_qp_d == QP_LW'(lq))) ||
                        (wqe_write_enable && qp_ring_v[lq] &&
                         (wqe_write_address[WQE_ADDR_W-1:5] == qp_ring[lq]));
                r[11] = (sqd_state[lq] != SQD_IDLE) || sqd_rd_busy[lq] || sqd_arm_busy[lq] || sqd_arm_pend_q[lq] ||
                        (sqd_aw_pick && (sqd_aw_qp == QP_LW'(lq)));
                r[12] = rto_hold_q[lq];
                r[13] = dl_rst_pend[lq] || timer_restart[lq];
                r[14] = qp_recovering[lq];
                r[15] = qsc_pend_v && (qsc_pend_qp == QP_LW'(lq));
                dq    = (r[SIM_INV_ND-1:0] == '0);
                deep  = (r == '0);
                // (a) 定时器 armed 时，除定时器本身以外的理由必须至少有一个
                if (r[1] && ((r & ~tmr_mask) == '0)) begin
                    sim_inv_a_tmr = sim_inv_a_tmr + 1;
                    sim_inv_a_run[lq] = sim_inv_a_run[lq] + 1;
                    if (sim_inv_a_run[lq] > sim_inv_a_tmr_run) sim_inv_a_tmr_run = sim_inv_a_run[lq];
                    if (sim_inv_a_tmr_first < 0) begin sim_inv_a_tmr_first = sim_inv_cyc; sim_inv_a_tmr_qp = lq; end
                end else
                    sim_inv_a_run[lq] = 0;
                if (r[2] && ((r & ~rnr_mask) == '0)) begin
                    sim_inv_a_rnr = sim_inv_a_rnr + 1;
                    if (sim_inv_a_rnr_first < 0) begin sim_inv_a_rnr_first = sim_inv_cyc; sim_inv_a_rnr_qp = lq; end
                end
                if (rnr_armed[lq] && deep) sim_inv_rnr_sticky = sim_inv_rnr_sticky + 1;
                // (b) 方案定义与完整定义的差：按缺的那一项计
                if (dq && !deep)
                    for (int k = SIM_INV_ND; k < SIM_INV_NT; k++)
                        if (r[k]) begin
                            sim_inv_gap[k] = sim_inv_gap[k] + 1;
                            if (sim_inv_gap_first[k] < 0) begin sim_inv_gap_first[k] = sim_inv_cyc; sim_inv_gap_qp[k] = lq; end
                        end
                if (sim_inv_deep_d[lq] && !deep) begin
                    sim_inv_exit_n = sim_inv_exit_n + 1;
                    for (int k = 0; k < SIM_INV_NT; k++) if (r[k]) sim_inv_exit[k] = sim_inv_exit[k] + 1;
                end
                if (!deep) begin nq = nq + 1; sim_inv_used_v[lq] = 1'b1; end
                if (!dq) nqd = nqd + 1;
                sim_inv_deep_d[lq] <= deep;
            end
            // (c)
            if (nq > sim_inv_nq_max) begin sim_inv_nq_max = nq; sim_inv_nq_max_cyc = sim_inv_cyc; end
            if (nqd > sim_inv_nqd_max) sim_inv_nqd_max = nqd;
            sim_inv_nq_hist[(nq >= 32) ? 8 : nq / 4] = sim_inv_nq_hist[(nq >= 32) ? 8 : nq / 4] + 1;
            sim_inv_used = $countones(sim_inv_used_v);
            // (d) 指针差按 RQ_PTR_W 位取模（回绕期间也算对）
            occ_rq = int'(RQ_PTR_W'(rq_wp - rq_rp));
            occ_pk = int'(RQ_PTR_W'(pk_wp - pk_rp));
            if (occ_rq > sim_inv_rq_max) sim_inv_rq_max = occ_rq;
            if (occ_pk > sim_inv_pk_max) sim_inv_pk_max = occ_pk;
            if (occ_rq + occ_pk > sim_inv_rqpk_max) sim_inv_rqpk_max = occ_rq + occ_pk;
        end
    end
    final begin
        if ($test$plusargs("REQ_INV_REPORT")) begin
            $display("[REQ_INV] lane=%0d QP_NUM=%0d LANE_QPS=%0d 拍=%0d", LANE_ID, QP_NUM, LANE_QPS, sim_inv_cyc);
            $display("[REQ_INV] (a) RTO armed 而其余全空 %0d QP·拍（最长连续 %0d 拍，首次 拍 %0d QP %0d）；等 RNR 而其余全空 %0d（首次 拍 %0d QP %0d）；rnr_armed 粘住且已 quiescent %0d QP·拍",
                     sim_inv_a_tmr, sim_inv_a_tmr_run, sim_inv_a_tmr_first, sim_inv_a_tmr_qp,
                     sim_inv_a_rnr, sim_inv_a_rnr_first, sim_inv_a_rnr_qp, sim_inv_rnr_sticky);
            for (int k = SIM_INV_ND; k < SIM_INV_NT; k++)
                $display("[REQ_INV] (b) 方案定义漏项 r%0d：%0d QP·拍（首次 拍 %0d QP %0d）", k, sim_inv_gap[k],
                         sim_inv_gap_first[k], sim_inv_gap_qp[k]);
            $display("[REQ_INV] (b) 退出 quiescent %0d 次，各理由：r0 %0d r1 %0d r2 %0d r3 %0d r4 %0d r5 %0d r6 %0d r7 %0d r8 %0d r9 %0d r10 %0d r11 %0d r12 %0d r13 %0d r14 %0d r15 %0d",
                     sim_inv_exit_n, sim_inv_exit[0], sim_inv_exit[1], sim_inv_exit[2], sim_inv_exit[3], sim_inv_exit[4],
                     sim_inv_exit[5], sim_inv_exit[6], sim_inv_exit[7], sim_inv_exit[8], sim_inv_exit[9], sim_inv_exit[10],
                     sim_inv_exit[11], sim_inv_exit[12], sim_inv_exit[13], sim_inv_exit[14], sim_inv_exit[15]);
            $display("[REQ_INV] (c) 非 quiescent 峰值 %0d（拍 %0d；方案定义 %0d）；非 quiescent 过的 QP %0d 个；分布 0-3:%0d 4-7:%0d 8-11:%0d 12-15:%0d 16-19:%0d 20-23:%0d 24-27:%0d 28-31:%0d >=32:%0d",
                     sim_inv_nq_max, sim_inv_nq_max_cyc, sim_inv_nqd_max, sim_inv_used,
                     sim_inv_nq_hist[0], sim_inv_nq_hist[1], sim_inv_nq_hist[2], sim_inv_nq_hist[3], sim_inv_nq_hist[4],
                     sim_inv_nq_hist[5], sim_inv_nq_hist[6], sim_inv_nq_hist[7], sim_inv_nq_hist[8]);
            $display("[REQ_INV] (d) 就绪队峰值 %0d、停放队峰值 %0d、合计 %0d（每半区深 %0d）；按 int 差取的旧计数 %0d / %0d",
                     sim_inv_rq_max, sim_inv_pk_max, sim_inv_rqpk_max, RQ_DEPTH, sim_rq_max_occ, sim_pk_max_occ);
        end
    end
    // synthesis translate_on
    assign debug_state = {tx_offset, 18'd0, ack_counter, unacked_psn, next_psn, 4'(qp_index),   // [23:20] 只 4 位
                          local_error, recovering, reads_outstanding, {2'b00, retry_left},
                          {1'b0, dispatch_reason}, state};
endmodule
`default_nettype wire
