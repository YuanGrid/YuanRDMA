// roce_resp.sv
// 响应方（对端发来的请求）：PSN 检查、WRITE/SEND 落地（rkey/RQ WQE）、READ 请求入队、
// ACK/NAK、接收 CQE。回包（ACK/NAK、READ RESP）经同一个有序队列，保证按 PSN 顺序发出：
//   主状态机（每个请求包一次）-> rq 队列 -> 输出状态机（ACK 一包；READ 按 PMTU 拆包、
//   逐包翻译 rkey）-> TX 任务。
// v1 简化：重复的 WRITE/SEND 回 ACK(expected_psn-1)；重复 READ 重新执行；超前包回一次 NAK-SEQ；
// 回过 NAK-SEQ 或 RNR NAK 之后，超前包静默丢弃，直到 ePSN 的包到达（每次出错只回一个 NAK）；
//   这是 IBTA 的规定（与 Linux rxe 的 sent_psn_nak、hfi1 的 r_nak_state 同语义），go-back-N 重发首包又丢时
//   也不在这里补发 NAK。
// ACK 合并：AckReq、Last/Only 或每 ACK_EVERY 包回一次。
// 本机环回的 READ 响应（LB_RESP_GATE）：目的是本机（QPC 的 dmac / dip 等于本机 MAC / IP）的回包进单独的 lb FIFO；
//   输出状态机对 lb 的 READ 每个 chunk 先看 lb_xoff（环回 FIFO 过 XOFF 水位），挡住时不出这个 chunk、线路回包照走。
//   见下方「回包 FIFO」与「输出状态机」两段的说明。
// 本机环回的 ACK / NAK：本机目的 QP 在 lb FIFO 里没有条目时，它的 ACK / NAK 进单独的 lb ACK FIFO（不门控、
//   优先于 lb FIFO），不排在别的 QP 被挡住的 READ 后面；有条目时照旧进 lb FIFO、排在自己的条目后面（同一 QP 按 PSN 序）。
// 重复请求的回包顺序（IBTA Vol 1 R1.4 C9-110）：收到 PSN 早于「本轮队尾」的重复请求（请求方新一轮 go-back-N 重发），
//   该 QP 的读响应代号 +1；输出状态机对代号不符的 READ 条目——排队的直接丢、正在回的在包边界中止——不再发旧读响应，
//   重复 READ 的 FIRST 在受理后最多一包（已进 EMIT 的那包）之后就出。ACK / NAK 条目不丢。见「读响应代号」一段。
// 中途重发的重复 READ：重复 READ 的 PSN 落在原 READ 中间（请求方从缺口 PSN 起部分重发）时，回包首包是 MIDDLE
//   （只剩一包时 LAST），起点重发照旧 FIRST / ONLY。CX7 与 Linux rxe 作应答方都这样回；请求方在期望 PSN 上等的是
//   MIDDLE / LAST，收到 FIRST 按意外 opcode 报 Bad response、QP 进 Error。AETH MSN 用 QP 当前 MSN（与 CX7 相同，
//   不回原 READ 的 MSN——那会比已经发出过的 MSN 小）。是不是中途靠每 QP 最近 8 条 READ 的历史判，见「READ 历史」一段与 MAIN_DUP_RD。
`default_nettype none
`timescale 1ns/1ps
module roce_resp
    import roce_pkg::*;
#(
    parameter int ACK_EVERY = 16,
    // 本实例拥有的 QP = 全局 qp_index[LANE_BITS-1:0] == LANE_ID（交错归属）。
    // 只影响 lane 局部阵列的归属判断（qp_state_change 循环）；索引换算走 qp_local()。
    parameter int LANE_ID = 0,
    // RX payload 拍宽（1024 / 2048）。WRITE/SEND 的 payload 原样转给 DMA 写客户端，所以 dma_write_data
    // 与 rx_payload_data 同宽、同拍数（ceil(len / (RX_DW/8))），每拍收一个 payload 拍；
    // 本模块不按字节数数拍，只看 last，目的地址对齐与 wstrb 都在 roce_dma 里做。
    parameter int RX_DW = 1024,
    // LB_RESP_GATE：本机环回 READ 响应受环回信用（lb_xoff）门控。1 = 本机目的的回包走 lb FIFO、READ 响应逐 chunk 看 lb_xoff；
    // 0 = 改前行为（只有一条回包 FIFO、不门控），只给台子做阴性对照。
    parameter bit LB_RESP_GATE = 1'b1,
    // lb FIFO 深度（条目）。请求方每 lane 本机目的 QP 的在途 READ 总数封顶 16（roce_req LB_RD_LANE_MAX），4 个请求 lane
    // 最坏全打到同一个应答 lane 也只有 64 条 READ 条目；另一半留给排在自己 QP 的 READ 后面的 ACK / NAK（同一个 QP 既读又写时；
    // 别的本机 QP 的 ACK / NAK 走 lb ACK FIFO）。真满了才走逃生（会丢帧，见输出状态机）。
    // 条目 372 位（347 + rd_gen 8 + vlan_sb 16 + rd_mid 1）、RAM 指定 M20K（512 × 40），
    // 深度 ≤ 512 都是每 lane 10 块，128 不比 64 多占。
    parameter int LB_FIFO_DEPTH = 128,
    // lb ACK FIFO 深度（条目）。只放「本机目的、且该 QP 在 lb FIFO 里没有条目」的 ACK / NAK，不受环回信用门控，
    // 输出状态机优先于 lb FIFO 取。同样是 372 位 × M20K，深度 ≤ 512 每 lane 10 块；取 128 让它在输出状态机忙着回一整条
    // 不被挡的 READ（线路或环回，最长 1 MiB）时也能多攒些 ACK，少让主状态机等。
    parameter int LB_ACK_FIFO_DEPTH = 128,
    // 重复请求按 C9-110 停旧读响应。1 = 完整修法（默认，上板用这个）；其余只给台子做改前 / near-miss 对照：
    //   0 = 改前（不记代号，旧读响应全部照发）；2 = 只丢排队条目、不中止已发出过包的在途流；
    //   3 = 每个重复 READ 都当新一轮（不认同一轮 go-back-N 的后续请求）；4 = 只在 READ_CHUNK 中止、TRANSLATE_WAIT 不查。
    parameter int DUP_RD_CEASE = 1,
    // 中途重发（重复 READ 的 PSN 不在原 READ 的起点）的首包 opcode。1 = MIDDLE / LAST（默认，上板用这个，与 CX7 / rxe 相同）；
    //   0 = FIRST / ONLY（改前，只给台子做对照：不建 READ 历史、不进 MAIN_DUP_RD，行为与改前逐拍相同）。
    //   两种取值的 AETH MSN 都是 QP 当前 MSN。
    parameter int DUP_RD_MID = 1,
    // 重复 READ 复用（默认开，上板用这个）。0 = 原规则（重复 READ 一律开新一轮、整轮作废），只给台子做阴性对照。
    // 1 = 两条一起用：
    //   1) 作废范围收窄：旧条目只作废「下一包 PSN ≥ 该 QP 最近一轮的起点」的部分（输出状态机的 out_stale_q 里多一个
    //      `out_psn >= qp_rd_start` 判据：按下一包 PSN），新一轮不会重新生成、请求方还在等的包照发；
    //   2) 复用：重复 READ 的 PSN 落在该 QP 的窗口 [qlo, qhi)（已受理、还没发出的响应 PSN 连续区间）里时直接用排队的那一份，
    //      不入队、不换读响应代号、不回 ACK。请求方超时补发不会再把整轮排队响应作废——板上 16 QP × 1 MiB 丢整条消息、
    //      implied NAK 自持的那一环就断在这里。见「读响应窗口」一段。
    // 只在 DUP_RD_CEASE != 0 时生效（DUP_RD_CEASE = 0 的对照保持改前行为）。
    parameter int DUP_RD_REUSE = 1
)(
    input  wire                    clk,
    input  wire                    rst,
    input  wire  [31:0]            local_ip,       // 回包任务的 IP 校验和静态部分要用
    input  wire  [47:0]            local_mac,      // 判回包目的是不是本机，判据与 roce_loopback / roce_req 的 qp_lb_q 相同
    input  wire                    lb_xoff,        // 环回 FIFO 过 XOFF 水位（core 域，roce_loopback 已两级同步）
    // 当前包已装载的 QPC 工作副本。约定：头部握手那一拍（rx_header_ready=1）它一定已是本包的
    // QPC——MAIN_IDLE 装载与拉 ready 同拍，握手在下一拍。roce_engine 在那一拍锁存 CNP 的组头字段。
    output wire  [511:0]           qp_context_o,
    // QPC 读 roce_tbl 的 M20K 寄存读口 2（给地址，下一拍出数据 + 产生数据的地址 + 读那一沿无写入）
    output wire  [15:0]            qpc_rd_addr,
    input  wire  [508:0]           qpc_rd_data,
    input  wire  [15:0]            qpc_rd_addr_q,
    input  wire                    qpc_rd_fresh,
    input  wire  [511:0]           qpc_last_write, // 与 qp_state_change_valid 同拍：触发它的那次 QPC 写入值
    // 本 lane 的 QP 状态向量（LANE_QPS 项，下标 = lane 局部索引；原来是 QP_NUM 位全局下标）
    input  wire  [LANE_QPS*3-1:0]  qp_state_l,     // QPC 的 [2:0] 单独引出，见 roce_tbl.sv
    // QP 状态变化事件（有效 + 全局下标；原 QP_NUM 位 one-hot），内部解码成本 lane one-hot qsc_l
    input  wire                    qp_state_change_valid,
    input  wire  [QP_W-1:0]        qp_state_change_qp,
    // 两路置错事件（原两路 one-hot 按位或成 QP_NUM 位）：[0] 主状态机、[1] 输出状态机，下标是全局 QP 号
    output wire  [1:0]             qp_set_error_valid,
    output wire  [2*QP_W-1:0]      qp_set_error_qp,
    input  wire                    doorbell_rq_valid,
    input  wire  [31:0]            doorbell_data,
    // 表命令总线（用于 MPT 写作废页缓存）
    input  wire                    table_request,
    input  wire                    table_write_enable,
    input  wire  [3:0]             table_select,
    // RX 头部 / payload（由 dispatcher 分配给本模块的包）
    input  wire                    rx_header_valid,
    output reg                     rx_header_ready,
    input  rx_hdr_t                rx_header,
    input  wire                    rx_payload_valid,
    output wire                    rx_payload_ready,
    input  wire  [RX_DW-1:0]       rx_payload_data,
    input  wire                    rx_payload_last,
    output wire                    done,          // 本包处理完（payload 已全部收下）
    // 地址翻译（主状态机 0、输出状态机 1）
    output wire  [1:0]             translate_valid,
    input  wire  [1:0]             translate_ready,
    output wire  [63:0]            translate_key,
    output wire  [127:0]           translate_virtual_address,
    output wire  [25:0]            translate_length,
    output wire  [7:0]             translate_access,
    output wire  [31:0]            translate_protection_domain,
    input  wire  [1:0]             translate_response,
    input  wire  [63:0]            translate_physical_address0,
    input  wire  [63:0]            translate_physical_page1,
    input  wire                    translate_error,
    // DMA 读（RQ WQE）。B6460 起由 RQ 预取环独占驱动（原来是主状态机在 MAIN_RQ_FETCH 里现发），
    // 所以 valid/address 从 reg 改成 wire，由下方预取器 assign。
    output wire                    dma_read_request_valid,
    input  wire                    dma_read_request_ready,
    output wire  [63:0]            dma_read_request_address,
    output wire  [63:0]            dma_read_request_page1,
    output wire  [12:0]            dma_read_request_length,
    input  wire                    dma_read_valid,
    output wire                    dma_read_ready,
    input  wire  [1023:0]          dma_read_data,
    // DMA 写（payload 落地）
    output reg                     dma_write_request_valid,
    input  wire                    dma_write_request_ready,
    output reg   [63:0]            dma_write_request_address,
    output reg   [63:0]            dma_write_request_page1,
    output reg   [12:0]            dma_write_request_length,
    output wire                    dma_write_valid,
    input  wire                    dma_write_ready,
    output wire  [RX_DW-1:0]       dma_write_data,
    // CQE
    output reg                     cqe_valid,
    input  wire                    cqe_ready,
    output reg   [CQ_W-1:0]        cqe_cq_index,
    // CQE 32 B 全宽（dw0..dw7）。dw4[24:0] = {src_qp_valid, src_qp}；UD 接收时 dw0[19] = ipv4_valid，
    // dw5 = IPv4 源、dw6 = IPv4 目的（本端）、dw7 = {TOS, TTL}，provider 据此合成 GRH（见 MAIN_CQE）。
    output reg   [255:0]           cqe_data,
    // TX 任务
    output reg                     tx_job_valid,
    input  wire                    tx_job_ready,
    output tx_job_t                tx_job,
    // 计数
    output reg                     event_duplicate,
    output reg                     event_sequence_error,
    output reg                     event_tx_ack,
    output reg                     event_tx_nak,
    output reg                     event_rnr_nak,
    output reg                     event_access_error,
    output reg                     event_drop,
    // 最近一次 access error 快照（B6433）
    output wire  [8*32-1:0]        dbg_access_snapshot,
    input  wire                    dbg_access_snapshot_clr,
    // 页缓存命中/未命中（B6390）：用来在板上直接验收「首包也走缓存」是否生效。
    // 未命中只统计 WRITE 路径（SEND 走 ACC_LOCAL_WRITE，语义不同，不进这条缓存）。
    output reg                     event_page_hit,
    output reg                     event_page_miss,
    // 调试：{out_state[2:0], main_state[3:0]}，布局见 roce_debug.sv 0x0564
    output wire  [6:0]             debug_state
);
    // 本 lane 编号（截到 LANE_BITS 位，供 qp_owned 用）。LANE_ID 是 int 参数，
    // 直接当实参传进 qp_owned 会带 32 位宽度，这里先截好，比较只剩 2 位。
    localparam logic [PKG_LANE_W-1:0] LANE_IDX = PKG_LANE_W'(LANE_ID & ((1 << LANE_BITS) - 1));
    // 访问错快照的 qp 字段拆成 {[223:216]=qp[16:9], dw0[21:20]=qp[8:7], dw0[19:13]=qp[6:0]}，
    // 共 17 位，可表示到 65535（目标 QP 65536 的 qp_index 最大值）。QP_W 超过 16 才是真的放不下。
    initial if (QP_W > 16) $fatal(1, "roce_resp: QP_W=%0d 超过访问错快照 qp 字段的 16 位", QP_W);
    // 状态变化事件解码成本 lane one-hot（= 原 qp_state_change 的本 lane 切片；第 lq 项的全局下标是常量）。
    wire [LANE_QPS-1:0] qsc_l;
    genvar qsc_gen;
    generate
        for (qsc_gen = 0; qsc_gen < LANE_QPS; qsc_gen = qsc_gen + 1) begin : gen_qsc_l
            assign qsc_l[qsc_gen] = qp_state_change_valid && (qp_state_change_qp == {QP_LW'(qsc_gen), LANE_IDX});
        end
    endgenerate
    // QP 重建（qsc 且新状态 ≤ INIT）的本 lane one-hot。预取环复位、预取槽清位、主状态机清
    // producer / consumer / message_active 三处都看它，原来各自展开一份「3 位比较 + 与」，这里只算一份。
    // 以后按槽重索引时，这一份改成按槽命中生成即可，三个使用点不用再分别改。
    wire [LANE_QPS-1:0] qsc_clr_l;
    genvar qsc_clr_gen;
    generate
        for (qsc_clr_gen = 0; qsc_clr_gen < LANE_QPS; qsc_clr_gen = qsc_clr_gen + 1) begin : gen_qsc_clr_l
            assign qsc_clr_l[qsc_clr_gen] = qsc_l[qsc_clr_gen] && (qp_state_l[qsc_clr_gen*3 +: 3] <= QPS_INIT);
        end
    endgenerate
    // MAIN_IDLE 按 rx_header.qp_index 装载 state。原来取 QP_NUM 位全局总线，非属主项恒 RESET；
    //   非法 QPN 的帧（qp_valid = 0）进 lane 0 时下标可能不属本 lane，这里照样给 RESET，与原来逐位相同。
    wire [2:0] rx_state_l = qp_owned(rx_header.qp_index, LANE_IDX) ?
                            qp_state_l[rx_header.qp_index[QP_W-1:LANE_BITS]*3 +: 3] : QPS_RESET;
    // ------------------------------------------------------------ access error 快照（B6433）
    // B6432 上 server send_bw 约 50% 轮次报 remote access error：现有计数只有总数，看不到哪个 QP、
    // 哪一段游标、哪个 key/地址越界。这里在复位后**第一次** access error 时锁存上下文（sticky，不覆盖），
    // 计数饱和；窗口在 roce_top 的 0x0C00 + lane*0x20，第 7 个字是事件总数，写窗口基址清快照与计数。
    //   0 {opcode, bad, qp_valid, qp_index, payload_length}
    //   1 psn  2 翻译 key（SEND=RQ WQE 的 lkey，WRITE=首包 rkey/cursor_key）  3 VA[31:0]
    //   4 {translate_length, rq_consumer}  5 cursor_offset  6 cursor_remaining  7 事件计数
    reg  [7*32-1:0] dbg_access_shot;      // 7 个字，第 8 个字是事件计数（单独寄存）
    reg             acc_err_seen;
    reg  [31:0]     acc_err_cnt;
    // 清除与计数放进主状态机那个 always 块（Quartus 13264：同一寄存器两个 always 块 = 多驱动）。
    // 那里 rst 分支清 acc_err_cnt，常规分支开头清 acc_err_seen；见 MAIN_ 之外的那段「快照维护」。
    assign dbg_access_snapshot = {acc_err_cnt, dbg_access_shot};

    // ------------------------------------------------------------ 每 QP 状态
    // 本 lane 只持有自己的 1/4 项（LANE_BITS=2，LANE_QPS = QP_NUM >> 2，当前 128 QP 下为 32）。
    // 索引一律用 lane 局部位 qp[QP_W-1:LANE_BITS]，与 roce_pkg 的 qp_local() 等价。
    // **不能拿全局 qp_index 直接下标**：数组只有 LANE_QPS 项，全局索引越界后回绕到
    // 别的 QP，是静默数据错（Verilator 只报 SELRANGE，-Wno-fatal 下不拦）。
    // 索引写成裸 part-select 而不是 qp_local(...)：Verilator 对「NBA 写 + 函数调用下标」
    // 偶发 Internal Error（V3Delayed: Multiple Write refs on LHS of NBA），裸位选不会。
    // 全局总线（qp_set_error_main/out、qp_state_change）仍是 QP_NUM 位，见下。
    //
    // 每 QP 的 265 位状态从寄存器组搬进 M20K，工作副本做上下文切换——
    // 每包 MAIN_IDLE 读一次（读口地址 = rx_header.qp_index 的 lane 局部位，与 QPC 预读同拍发出，
    // 下游仍是**一拍装载**，不额外加拍）、包尾写一次（fin_fast_path / MAIN_WRITE_BACK），
    // 包中间不碰 RAM。原来 263 位 × LANE_QPS 的寄存器和 MAIN_IDLE 的 32:1 选路都消失。
    // 两组分开存，按 QP 状态变化（qsc）是否整体重写来分，qsc 因此不需要读回：
    //   ACK 组  64 位：expected_psn / msn / ack_counter / nak_sent / dup_act / rdh_wp / rdh_cnt
    //                  （qsc 时整体置成 {新 QPC 的 rq_psn, 其余 0}）
    //   CUR 组 200 位：cursor_key / cursor_address / cursor_remaining / cursor_offset /
    //                  cursor_wqe_index / dup_end（qsc 保持旧值）
    // 留在寄存器里的：rq_producer / rq_consumer（预取器每拍按当前 QP 变址读）、message_active
    // （qsc 只在状态 ≤ INIT 时清，条件写不适合整字重写）、rd_gen（输出状态机按条目变址读）、
    // 预取环自己的 idx / gen / hold。合计约 42 位/QP，1024 QP 时约 4.3 万触发器（4 lane）。
    localparam int RDH_N  = 8;
    localparam int RDH_AW = 3;                   // $clog2(RDH_N)
    localparam int RDH_W  = 48;                  // {psn[23:0], npk[23:0]}
    localparam int RD_GEN_W = 8;
    typedef struct packed {
        logic [23:0]      expected_psn;
        logic [23:0]      msn;
        logic [4:0]       ack_counter;
        logic             nak_sent;
        logic             dup_act;
        logic [RDH_AW-1:0] rdh_wp;
        logic [RDH_AW:0]   rdh_cnt;
    } qpd_ack_t;
    typedef struct packed {
        logic [31:0] cursor_key;
        logic [63:0] cursor_address;
        logic [31:0] cursor_remaining;
        logic [31:0] cursor_offset;
        logic [15:0] cursor_wqe_index;
        logic [23:0] dup_end;
    } qpd_cur_t;
    localparam int QPD_ACK_W = $bits(qpd_ack_t);   // 64
    localparam int QPD_CUR_W = $bits(qpd_cur_t);   // 200
    (* ramstyle = "no_rw_check,m20k" *) reg [QPD_ACK_W-1:0] qp_ack_ram [LANE_QPS];
    (* ramstyle = "no_rw_check,m20k" *) reg [QPD_CUR_W-1:0] qp_cur_ram [LANE_QPS];
    reg  [15:0] qp_rq_producer  [LANE_QPS];
    reg  [15:0] qp_rq_consumer  [LANE_QPS];
    // B0143：逐 QP 数组（下面这一组 32 项 × 约 300 位 ≈ 9.6k 位）的复位用本地寄存副本。
    // B0142 core_clk：rst（roce_engine 的 rst_resp，综合报扇出 10769、只复制了 2 份）→ qp_cursor_remaining 的复位组合端（lane 3 走 59 列）
    // → Mux_349 → retimer 推过读口的寄存器，−0.038；→ qp_rq_consumer 复位端 → 预取 Mux_79 → 减法 → pf_room → pf_req_qp，−0.033（lv8）。
    // 数组有了自己的复位寄存器，fitter 可以把它（及其自动复制品）摆在数组旁边，retimer 在复位支路上也多一个可挪的寄存器。
    // 等价性（数组复位整体晚 1 拍）：
    //   - 复位脉宽 ≥ 2 拍（上电复位、软复位 SOFT_RST_HOLD 都远大于 2，下面断言守住），所以 rst 撤销之前数组已经被清过；
    //   - rst 撤销后的第一拍（rst = 0、rst_qa = 1）再清一次。这一拍主状态机刚出复位、必在 MAIN_IDLE，
    //     fin_fast_path / MAIN_WRITE_BACK 的写回不可能发生；只有门铃（qp_rq_producer）与 QP 状态写（qp_state_change）
    //     会在任意拍写数组，它们来自主机 CSR 写，不会落在复位撤销那一拍（下面断言守住）；
    //   - rst 的第一拍数组还没清（rst_qa = 0），这一拍主状态机在复位里、不读数组；读数组的组合输出只在复位期间不同。
    (* dont_merge *) reg rst_qa;
    always @(posedge clk) rst_qa <= rst;
    // synthesis translate_off
    reg rst_d1, rst_d2;
    always @(posedge clk) begin
        rst_d1 <= rst;
        rst_d2 <= rst_d1;
        if (rst_d1 && !rst && !rst_d2)
            $fatal(1, "roce_resp: rst 只有 1 拍，rst_qa（逐 QP 数组复位晚 1 拍）的等价前提不成立");
        if (rst_qa && !rst && (doorbell_rq_valid || qp_state_change_valid))
            $fatal(1, "roce_resp: rst 撤销那一拍来了门铃 / QP 状态写，会被 rst_qa 的数组清零盖掉");
    end
    // synthesis translate_on
    reg         qp_message_active  [LANE_QPS];   // 有进行中的 SEND（已取 RQ WQE）或 WRITE 消息
    // ---- 读响应代号（IBTA C9-110）
    // 问题：重复 READ 原来排在回包 FIFO 队尾，正在回的旧流与排着的旧 READ 全部回完才轮到它（板上 16 个 1 MiB 约 1.5 ms）；
    //   请求方（CX7）在这期间超时再发一次，旧的那份重复响应流就会在请求方新的期望 PSN 上先出 MIDDLE → Bad response。
    // 规则：每 QP 记「本轮队尾」q_end = 最近受理的请求（含重复）之后的 PSN——上一个受理的是重复请求时为 qp_dup_end，
    //   否则就是 ePSN（新请求总是按 ePSN 受理）。重复请求的 PSN（逻辑上）早于 q_end = 请求方开了新一轮 go-back-N 重发：
    //   qp_rd_gen + 1。等于 q_end 是同一轮的后续请求（R0' 之后接着 R1'…），晚于 q_end 是同一轮中间丢了请求，都不加。
    //   新一轮的起点就是请求方的期望响应 PSN：此前的旧响应 PSN 更小的请求方已收过、不再要，更大的它会在这一轮里重新请求，
    //   所以全部作废是安全的（C9-110：被打断的请求不要求续回，由请求方重发）。
    // 条目入队时带当时的代号；输出状态机对代号不符的 READ 条目：排队的丢掉、正在回的在包边界中止（见输出状态机）。
    // 位宽 8：同一 QP 的条目只进一条 FIFO（线路 32 / lb 128 深），每次 +1 都伴随一个重复请求条目排在旧条目之后，
    //   旧条目还在时代号最多前进 128 + 1 次（lb FIFO 满 + 主状态机手里一个），256 不会绕回撞上。
    reg  [RD_GEN_W-1:0] qp_rd_gen  [LANE_QPS];   // 留在寄存器：输出状态机按条目变址读（见输出状态机的 out_stale_q）
    // ---- 读响应窗口（DUP_RD_REUSE）
    // 每个 QP 一个「已受理、还没发出」的读响应 PSN 连续区间 [qlo, qhi)。重复 READ 的 PSN 落在里面 = 请求方要的那一份
    // 还在排队，直接复用它：不入队第二份、不换读响应代号、不作废任何条目。
    //   qlo   = 最小未发 PSN。输出状态机每发一包 READ 响应、且发到的 PSN 正好是 qlo 时 +1（回卷后排在队里的旧跨度
    //           可能从更高的 PSN 先发，那些 PSN 归补发的条目，qlo 不动）。重开一轮时回卷到重复请求的 PSN。
    //   qhi   = 区间末端，直接用工作副本 dup_end（CUR 组 RAM 里的那个字段，MAIN_IDLE 装载、包尾整字写回），
    //           不再另存一份。重开一轮 / 窗口从新请求重新起算 = 该请求的 PSN + 包数；
    //           受理的 READ 起点正好是 qhi 时延伸（真的连续）、跨过空洞（中间的 SEND / WRITE 或被作废的跨度）不延伸。
    //           某一跨度的最后一包发出后 qlo = qhi（窗口关闭），再来同一条 READ 的重复请求就走「新一轮」，
    //           与改前一致：请求方已经收过的东西不会再回一遍。
    //   qstart= 最近一次重开轮的起点 PSN，只给输出状态机用：只中止起点 PSN ≥ qstart 的旧条目，起点更早的照发。
    // qlo / qstart 在寄存器里：分类 / 输出状态机都按 32 项变址读；写只在主状态机那块（输出侧给组合脉冲），单驱动。
    // qsc（QP 状态变化）不清这两项：旧窗口要等该 QP 排队的响应发完（qlo 追上 qhi）才自然失效，期间最坏是多丢一条
    //   请求方重发的响应，它再重发一次、等队列排空就命中不了旧窗口了——自愈，不挂死。
    reg  [23:0] qp_rd_qlo   [LANE_QPS];
    reg  [23:0] qp_rd_start [LANE_QPS];
    // 本包 QP 的 qlo 工作副本，装载拍（MAIN_IDLE / MAIN_LOAD 受理头部那一拍）按 rx_header 的局部号取好，MAIN_CLASSIFY 只读它。
    //   原 core_clk 余量很小的一组（qp_index → qp_rd_qlo 32 选 1 → 减法 → 比较 → dup_end / rd_dup_dp 一带）；
    //   改后 rd_win_len / rd_dup_dp 的两个操作数都是寄存器，32 选 1 挪到装载拍（与 rd_gen <= qp_rd_gen[qpd_idx] 同一做法）。
    //   MAIN_CLASSIFY 总是紧跟装载拍、只停 1 拍，所以只要「装载那一沿之后的数组值」= 副本即可：那一沿数组上能落的写只有
    //   输出侧的 qlo 前移（out_rd_pkt_q 命中同一 QP）和 rst_qa 清零（主状态机自己的写都在 MAIN_CLASSIFY），副本装载时把这两样算进去。
    //   仿真里在 MAIN_CLASSIFY 对数组断言（见 rd_dup_hit 下面）。
    reg  [23:0] qlo_w;
    // 窗口只能盖住「会发出读响应」的 PSN：qlo 只在发出 PSN == qlo 的读响应时前移，盖住一个永远等不到读响应的 PSN，
    //   qlo 就停在那里，窗口再也关不上，之后落在窗口里的重复 READ 都被判成「还在排队」，不入队、不回包。
    //   dup_end 对所有重复请求都前移（记轮要用），下面两种重复请求要把 qlo 跟着挪：
    //   - 重复的非 READ 请求（WRITE / SEND 的 ACK 丢了、请求方重发）：它的 PSN 没有读响应，qlo = PSN + 1（窗口关在它之后）。
    //     不挪的后果（roce_sys test_loss 中第 8 个 READ 报 RETRY_EXC_ERR）：重复 WR_L 49 重开轮把 qlo 设成 49、dup_end 设成 50；
    //     紧接的新 READ 50 起点等于 dup_end，按「连续」延伸成 [49, 60)；50～59 发出时都不等于 qlo，qlo 停在 49；
    //     末包 59 丢了被续读，59 落在窗口里被判成「还在排队」，请求方重试耗尽。
    //   - 不重开轮、PSN 晚于 dup_end 的重复 READ（同一轮中间丢了请求）：跳过的那段没有条目，qlo = 这条 READ 的 PSN
    //     （与新请求不连续时同一做法）。
    //   窗口之外、还在排队的旧条目照发，只是不再参与复用（最坏多回一份重复响应）。
    // 时序：MAIN_CLASSIFY 只把（QP、新 qlo）打进这三个寄存器，下一拍在主块开头写数组（32 选 1 译码与写数据选择不跟分类逻辑串在
    //   一拍里），dup_end / dup_restart 只是被读。晚一拍无妨：这一拍主状态机在 MAIN_ACK / MAIN_DUP_RD，不写 qlo、不装载下一包
    //   （下一包最早在 MAIN_WRITE_BACK 之后的 MAIN_IDLE 装载）；本 QP 新入队的读响应要到 MAIN_ACK 之后才会发出。
    //   仿真里 MAIN_CLASSIFY 的 qlo_w 断言同样覆盖它。
    reg         qlo_fix_v;
    reg  [QP_LW-1:0] qlo_fix_qp;
    reg  [23:0] qlo_fix_psn;
    // 输出状态机报给主状态机的「刚刚真正发出去一包读响应」（OUT_EMIT 握手那一拍寄存一拍）。主状态机据此把 qlo 往前推。
    // 寄存一拍是为了单向：qlo 只在主状态机那一块写，输出块只读 entry / out_psn。
    reg              out_rd_pkt_q;
    reg  [QP_LW-1:0] out_rd_qp_q;
    reg  [23:0]      out_rd_psn_q;
    // ---- READ 历史（判重复 READ 是不是中途重发）
    // 每 QP 记最近 RDH_N（8）条受理的新 READ：{起始 PSN, 包数}，环形写（qp_rdh_wp），qp_rdh_cnt = 有效条数（饱和 8）。
    // 8 够用：本端 max_dest_rd_atomic ≤ 8（驱动 clamp，与 RDH_N 同源，改一处必须改另一处），请求方在途 READ 不超过它；
    //   会被重发的 READ 都还在途，而在途的就是应答方最近受理的那几条（READ 完成按序）。查不到（历史被冲掉 / 请求不合法）
    //   就按起点重发回 FIRST（改前行为）。
    // 存在 M20K（lane 内 32 QP × 8 = 256 项 × 48 位，1 块）：每个新 READ 写一项（MAIN_FINISH），重复 READ 在 MAIN_DUP_RD 里逐项扫。
    // qp_rdh_wp / qp_rdh_cnt 本身在 ACK 组 RAM 里（随包尾整字写回；qsc 时整体清 0，历史作废）。
    // DUP_RD_MID = 0 时不写不读，综合掉。
    // 置错事件（有效 + 全局下标）。原来是 QP_NUM 位 one-hot，每拍清零、只在一处按 qp_index 置一位，
    //   所以「有效 + 下标」逐拍等价；roce_tbl 按下标判属主（非属主下标不理，与原 one-hot 的非属主位相同）。
    reg               qp_set_error_main_v;
    reg  [QP_W-1:0]   qp_set_error_main_qp;

    // 工作副本
    rx_hdr_t    header;
    reg  [QP_W-1:0] qp_index;
    reg  [511:0] qp_context;
    assign qp_context_o = qp_context;
    // 读口地址恒为 rx_header.qp_index（预读）。头部在上游等待期间数据总线是稳定的，
    // 所以到 MAIN_IDLE 看见 valid 时读口通常已经给出这个 QP 的 QPC（qpc_hit），仍是一拍装载；
    // 只有头部「刚到达」或读那一沿撞上 QPC 写时才进 MAIN_LOAD 多等一拍（此时不拉 ready，
    // 保证 roce_engine 依赖的「握手那拍 qp_context 已是本包 QPC」不变）。
    assign qpc_rd_addr = 16'(rx_header.qp_index);
    wire   qpc_hit     = qpc_rd_fresh && (qpc_rd_addr_q[QP_W-1:0] == rx_header.qp_index);
    // B6441：path_mtu 与它自己那个 3 位编码一起寄存，和 qp_context 在 MAIN_IDLE 那一拍同时装上。
    // 原来 path_mtu = pmtu_bytes(qpc_pmtu(qp_context)) 是组合展开的 128<<code 桶形移位，
    // 它的下游 read_packet_count 又是一个按 qpc_pmtu 移位的桶形移位，两段串在一条链上：
    // B6440 的 core 第三大户（99 个端点，最差 −0.125）就是
    //   u_resp|qp_context[5](= pmtu[2]) → path_mtu → read_packet_count → fin_expected_psn
    //   → qp_expected_psn[*][23]，6 级逻辑 / IC 2.0 / cell 1.79
    // 两者都是 qp_context 的纯函数、而 qp_context 在这一拍之后的整包内不变，
    // 所以寄存一份与现算逐位等价，**不加拍**（消费者本来就在 MAIN_CLASSIFY 及以后）。
    reg  [12:0] path_mtu_q;
    reg  [2:0]  pmtu_code_q;
    wire [12:0] path_mtu    = path_mtu_q;
    wire [2:0]  pmtu_code   = pmtu_code_q;
    reg  [23:0] expected_psn, msn;
    reg  [4:0]  ack_counter;
    reg         nak_sent, message_active;
    reg  [15:0] rq_consumer;
    reg  [31:0] cursor_key, cursor_remaining, cursor_offset;
    reg  [63:0] cursor_address;
    reg  [15:0] cursor_wqe_index;
    reg  [RD_GEN_W-1:0] rd_gen;                   // 工作副本：MAIN_IDLE 装，MAIN_CLASSIFY 新一轮时 +1，入队条目带它
    reg         dup_act;
    reg  [23:0] dup_end;
    reg  [RDH_AW-1:0] rdh_wp;                     // 工作副本：MAIN_IDLE 装
    reg  [RDH_AW:0]   rdh_cnt;

    // ------------------------------------------------------------ 每 QP 存储器端口
    // 读口：地址恒 = rx_header.qp_index 的 lane 局部位（与 QPC 预读同源、同拍发出），寄存读一拍出数据。
    // 写口：包尾整字写（每包一次）。qsc（QP 状态变化）另一路写 ACK 组，经 qsc_pend 让出写口。
    // 透传：上一拍的包尾写、未落盘的 qsc 态，在 MAIN_IDLE 装载时直接盖在预读数据上——
    //   同一 QP 的下一包紧接着来时（WRITE 流稳态）不多停一拍，与原来寄存器组的装载时刻逐拍相同。
    wire [QP_LW-1:0] qpd_idx = rx_header.qp_index[QP_W-1:LANE_BITS];
    qpd_ack_t            qpd_ack_q;      // 寄存读：拍 T 给地址，T+1 出数据
    qpd_cur_t            qpd_cur_q;
    reg  [QP_LW-1:0]     qpd_rd_idx_q;   // 上一拍读的地址
    reg                  qpd_rd_ok;      // 上一拍那次读没有撞上同址写（no_rw_check 同沿读给旧值）
    reg                  qpd_we;         // 包尾写（单拍）
    reg  [QP_LW-1:0]     qpd_wa;
    qpd_ack_t            qpd_wd_ack;
    qpd_cur_t            qpd_wd_cur;
    reg                  qpd_we_d;       // 上一拍的包尾写：同址读的透传
    reg  [QP_LW-1:0]     qpd_wa_d;
    qpd_ack_t            qpd_wd_ack_d;
    qpd_cur_t            qpd_wd_cur_d;
    reg                  qsc_pend;       // qsc 的 ACK 组重写待落盘（写口空出来那一拍写）
    reg  [QP_LW-1:0]     qsc_pend_qp;
    qpd_ack_t            qsc_pend_wd;
    wire                 qsc_here = qp_state_change_valid &&
                                    (qp_state_change_qp[LANE_BITS-1:0] == LANE_IDX);
    wire [QP_LW-1:0]     qsc_qp   = qp_state_change_qp[QP_W-1:LANE_BITS];
    wire                 qsc_we   = qsc_pend && !qpd_we;
    // qsc 待写槽与包尾写撞同一 QP：原来两者都是同一沿的非阻塞数组写，包尾写在块里靠后、赢 ePSN/msn/ack_counter/
    // nak_sent，但 dup_act / rdh_* 只有 qsc 写（包尾写不写这三项），所以最终态 = 包尾字 + 这三项清 0。
    // 这里把 qsc 合并进包尾字一次写掉（qsc_pend 撤销），与原来那一沿的结果逐位相同。
    wire                 qsc_pkt_hit = qsc_pend && qpd_we && (qpd_wa == qsc_pend_qp);
    wire [QPD_ACK_W-1:0] qpd_wd_ack_m = qsc_pkt_hit
        ? {qpd_wd_ack.expected_psn, qpd_wd_ack.msn, qpd_wd_ack.ack_counter, qpd_wd_ack.nak_sent,
           1'b0, {RDH_AW{1'b0}}, {(RDH_AW+1){1'b0}}}
        : qpd_wd_ack;
    // 复位后没写过的项读出全 0（旧寄存器组复位就是全 0）；RAM 内容不扫，省 LANE_QPS 拍。
    reg  [LANE_QPS-1:0]  qpd_init_ack, qpd_init_cur;

    always @(posedge clk) begin
        qpd_ack_q    <= qp_ack_ram[qpd_idx];
        qpd_cur_q    <= qp_cur_ram[qpd_idx];
        qpd_rd_idx_q <= qpd_idx;
        qpd_rd_ok    <= !((qpd_we && (qpd_wa == qpd_idx)) || (qsc_we && (qsc_pend_qp == qpd_idx)));
        qpd_we_d     <= qpd_we;
        qpd_wa_d     <= qpd_wa;
        qpd_wd_ack_d <= qpd_wd_ack_m;
        qpd_wd_cur_d <= qpd_wd_cur;
        if (rst) begin
            qsc_pend <= 1'b0;
            qpd_init_ack <= '0;
            qpd_init_cur <= '0;
        end else begin
            if (qsc_we || qsc_pkt_hit) qsc_pend <= 1'b0;
            if (qsc_here) begin
                qsc_pend             <= 1'b1;
                qsc_pend_qp          <= qsc_qp;
                qsc_pend_wd.expected_psn <= qpc_rq_psn(qpc_last_write);   // 与 qsc 同拍的 QPC 写入值
                qsc_pend_wd.msn          <= 24'd0;
                qsc_pend_wd.ack_counter  <= 5'd0;
                qsc_pend_wd.nak_sent     <= 1'b0;
                qsc_pend_wd.dup_act      <= 1'b0;
                qsc_pend_wd.rdh_wp       <= '0;
                qsc_pend_wd.rdh_cnt      <= '0;
            end
            if (qpd_we) begin
                qpd_init_ack[qpd_wa] <= 1'b1;
                qpd_init_cur[qpd_wa] <= 1'b1;
            end
            if (qsc_we) qpd_init_ack[qsc_pend_qp] <= 1'b1;
        end
    end

    always @(posedge clk) begin
        if (qpd_we) qp_ack_ram[qpd_wa] <= qpd_wd_ack_m;
        if (qsc_we) qp_ack_ram[qsc_pend_qp] <= qsc_pend_wd;
        if (qpd_we) qp_cur_ram[qpd_wa] <= qpd_wd_cur;
    end

    // MAIN_IDLE 装载用的值（见上「透传」）
    // 三段旁路，缺一段就会读到旧值：
    //   qpd_w0byp —— 包尾写在**本拍**置起（fin_fast_path 那一拍），RAM 要到下一沿才落盘。
    //     包尾拍下一拍 FSM 已在 MAIN_IDLE，可以立刻受理同 QP 的下一包（WRITE 流稳态），
    //     装载与落盘落在同一沿，寄存读给的还是旧值、qpd_we_d 也还没跟上，必须直接取待写数据。
    //     寄存器组时代没有这一段：记进去的值下一沿就能组合读到，装载天然晚一拍。
    //   qpd_wbyp  —— 上一拍的包尾写：那一沿的读撞了写（no_rw_check 给旧值），这一拍用写值盖掉。
    //   qpd_qbyp  —— qsc 待写槽（写口让给包尾写、还没落盘的那次 QP 状态重写）。
    wire                 qpd_w0byp = qpd_we && (qpd_wa == qpd_idx);
    wire                 qpd_wbyp  = qpd_we_d && (qpd_wa_d == qpd_idx);
    wire                 qpd_qbyp  = qsc_pend && (qsc_pend_qp == qpd_idx);
    // 注意：结构体类型的 net 不能用「声明处赋初值」的写法。Verilator 会把
    // `qpd_ack_t qpd_load_ack = <表达式>;` 当成变量初始化（只在 0 时刻算一次），
    // 于是 load 恒为 0、而 hit 正常——第一包（0 字节、ePSN 本来就是 0）看不出，
    // 第二包起 ePSN 装载成 0 → 判成 PSN 落后 → NAK，写全部不发。必须显式 assign。
    wire qpd_ack_t       qpd_load_ack;
    wire qpd_cur_t       qpd_load_cur;
    assign qpd_load_ack = qpd_w0byp ? qpd_wd_ack_m :
                          qpd_wbyp  ? qpd_wd_ack_d :
                          qpd_qbyp  ? qsc_pend_wd :
                          (qpd_init_ack[qpd_idx] ? qpd_ack_q : '0);
    assign qpd_load_cur = qpd_w0byp ? qpd_wd_cur :
                          qpd_wbyp  ? qpd_wd_cur_d :
                          (qpd_init_cur[qpd_idx] ? qpd_cur_q : '0);
    wire                 qpd_hit      = qpd_w0byp || qpd_wbyp || qpd_qbyp ||
                                        (qpd_rd_ok && (qpd_rd_idx_q == qpd_idx));
    // synthesis translate_off
    // 待写槽只有一个：同一拍又来一个 qsc、而槽里的那个这一拍既没落盘（qsc_we）也没并进包尾写（qsc_pkt_hit），
    // 槽里的那次状态变化就会被盖掉。主机 CSR 写不会这么密，仿真里真出现就报出来。
    always @(posedge clk) if (!rst && qsc_here && qsc_pend && !qsc_we && !qsc_pkt_hit)
        $fatal(1, "roce_resp: QP 状态写撞上未落盘的待写槽（qsc_pend），待写槽要加深");
    // synthesis translate_on

    // ------------------------------------------------------------ 页级翻译缓存
    // 一条 WRITE 消息的连续包地址线性推进，同一个 4 KB 页内的多个包共享同一条 MTT 映射。
    // 翻译流水是 TRANSLATE + TRANSLATE_WAIT = 5 拍（仿真实测 TRANSLATE_WAIT 恰好 4.00 拍/包），
    // 命中缓存即可整段跳过，是当前 RX 每包串行开销里最大的一项。
    //
    // 命中条件三选一全部满足：key 相同（同一 MR）、虚拟地址的高位（页号）相同、
    // 且本包是 continuation 包（首包必须走真翻译，建立映射）。
    // 映射在一条消息内不会变——同一 QP 的消息在 RESP 上是串行的——所以同一 key 同一页
    // 的命中是安全的。qp_state_change（含 reset）与错误路径都会作废缓存。
    reg          page_valid;
    reg  [31:0]  page_key;
    reg  [15:0]  page_pd;           // 填缓存时该 QP 的 PD：命中路径必须自己校验（见下）
    reg  [51:0]  page_va_base;      // 命中页的虚拟页号（address[63:12]）
    reg  [51:0]  page_pa0_base;     // 对应物理页基址
    reg  [51:0]  page_pa1_base;     // page1 的物理页基址（表里已算好 next page）
    // ------------------------------------------------------------ 下一页缓存项（B6398）
    // 为什么加：一次真翻译本来就把**相邻两页**的基址都算出来了（translate_physical_page0/1），
    // 但过去只存了第 0 页，于是下一页的第一包又要重走一次 5 拍翻译。1 KB MTU 下每 4 个包
    // 跨一页，实测 PAGE_MISS / RX_PKTS = 28,881,920 / 115,527,680 = 25.0%，
    // TRANSLATE_WAIT 2.14 拍/包就是这么来的。存下第 1 页后 miss 减半到 12.5%。
    //
    // 只存物理页基址，**不存 pa1**：第 1 页的「下一页」是第 2 页，翻译结果里没有。
    // 所以这一项只在**不跨页**的包上命中（跨页要用到 page1，那是未知的）。
    // 1 KB / 4 KB MTU 下包都不会跨 4 KB 页（末地址 = 4096 时判据是 > 4096），所以实际上
    // 这一项覆盖了全部线性写流；2 KB MTU 从偏移 3072 起的包才回落到慢路径。
    reg          page_next_valid;
    reg  [51:0]  page_next_pa0_base; // page_va_base + 1 这一页的物理基址
    // ------------------------------------------------------------ SEND 续包的页缓存项（B0125）
    // RC SEND 的续包（SEND_MIDDLE / SEND_LAST）原来每包都走 TRANSLATE + TRANSLATE_WAIT：板上 B0122 server send
    // 每包 RESP 非 IDLE 约 12 拍，server write（续包命中页缓存）约 6.75 拍。SEND 的目的地址也是线性推进
    // （cursor_address 按包长前进），同一条 RQ WQE 的 lkey 不变，与 WRITE 的续包同构。
    // **单独一组缓存项，不与 WRITE 共用**：两类翻译的访问类型不同（SEND 是 ACC_LOCAL_WRITE + 本端 lkey，
    // WRITE 是 ACC_REMOTE_WRITE + 远端 rkey），共用一项要么让 WRITE 命中 SEND 填的项、绕过远端写权限检查，
    // 要么在同一 lane 上 SEND / WRITE 混跑时互相驱逐，让原本命中的 WRITE 退回慢路径。
    // 作废时机、PD 校验、跨页判据与 WRITE 项完全相同；下一页的虚拟页号在填充时寄存，命中比较不做加法。
    reg          spage_valid;
    reg          spage_next_valid;
    reg  [31:0]  spage_key;
    reg  [15:0]  spage_pd;
    reg  [51:0]  spage_va_base;
    reg  [51:0]  spage_va_next;      // spage_va_base + 1（填充时算好）
    reg  [51:0]  spage_pa0_base;
    reg  [51:0]  spage_pa1_base;
    reg  [51:0]  spage_next_pa0_base;

    // 命中条件：key 相同（同一 MR）、虚拟页号相同、PD 相同、且本包是 WRITE 包。
    //
    // B6390：**首包也允许命中**（原来只有 continuation 包能命中）。依据是 B6389 的实测：
    // 1 KB 单包消息每包都是首包，命中不了页缓存，固定开销
    // 16.000 拍里有 4.42 拍是 WRITE_REQUEST 拉起时机、2.72 拍是 TRANSLATE_WAIT，合计约
    // 7 拍纯粹因为"必须先翻译再发请求"。而 perftest 反复写同一缓冲区时 key/VA 完全重复，
    // 这是一次白付。
    //
    // 首包的 key/VA 来自头部 RETH，continuation 包来自 cursor_*，所以比较源要分开取。
    //
    // **PD 必须自己比**：真翻译路径由 roce_tbl 校验 `mpt_flags[31:16] == protection_domain`
    // （roce_tbl.sv:208），而命中路径整段绕过翻译，缓存项又是跨 QP 全局共享的。少了这一项，
    // 不同 PD 的 QP 只要知道 rkey 就能绕过保护域检查写远端内存。访问权限位（flags[4:1]）
    // 不必在这里比：那是 MR 属性、与 QP 无关，且 MPT 表写会作废缓存。
    //
    // 其余安全性不变：缓存项由真翻译结果填充，MPT 表写与 qp_state_change（含 MR 注销/重注册）
    // 都会作废它；命中意味着同一 rkey 同一 4 KB 虚拟页，物理页必然相同。
    // 带 Imm 的包仍排除——它们要占 RQ 槽、走 MAIN_RQ_FETCH，不走这条捷径。
    wire [31:0]  page_cmp_key = is_write_first ? header.reth_rkey : cursor_key;
    wire [63:0]  page_cmp_va  = is_write_first ? header.reth_virtual_address : cursor_address;
    // B6393：零长度守卫。payload_length=0 时 has_payload=0、roce_skip_align 一拍都不出，
    // 而 MAIN_WRITE_DATA 的唯一出口要 rx_payload_valid && last → done 永不拉高 →
    // disp.busy 永久挂住 → 整条 RX 停摆。零字节 RDMA WRITE 是合法的（IBA §9.3.1），
    // 不能 NAK；直接走慢路径（MAIN_TRANSLATE → MAIN_TRANSLATE_WAIT → MAIN_FINISH）即可。
    // 把守卫并进名字而不是加 `else if (page_hit && length!=0)`：全文件只此一处使用 page_hit，
    // 写进名字保证日后新增使用点不会重犯；单独加 else if 则电气等价但语义分散。
    // 命中项选择：优先第 0 页（有 pa1，逻辑最简单），其次第 1 页（要求本包不跨页）。
    // 不跨页判据与 roce_dma 的 write_crosses_page 同口径：页内末地址 = 偏移 + 长度。
    // 等于 4096 不算跨页（一页正好写满），与 roce_dma.sv 的 `> 4096` 保持一致。
    wire [12:0] page_end_in_page = {1'b0, page_cmp_va[11:0]} + header.payload_length;
    wire        page_crosses    = (page_end_in_page > 13'd4096);
    wire        page_hit0 = page_valid &&
                            (page_cmp_key == page_key) &&
                            (page_cmp_va[63:12] == page_va_base) &&
                            (qpc_pd(qp_context) == page_pd) &&
                            (is_write_first || is_write_continue) && !is_write_with_immediate &&
                            (header.payload_length != 13'd0);
    wire        page_hit1 = page_next_valid &&
                            (page_cmp_key == page_key) &&
                            (page_cmp_va[63:12] == page_va_base + 52'd1) &&
                            (qpc_pd(qp_context) == page_pd) &&
                            (is_write_first || is_write_continue) && !is_write_with_immediate &&
                            (header.payload_length != 13'd0) && !page_crosses;
    wire        page_hit  = page_hit0 || page_hit1;
    // 命中第 1 页时用的物理基址（第 0 页就是 page_pa0_base）
    wire [51:0] page_hit_pa0_base = page_hit0 ? page_pa0_base : page_next_pa0_base;
    // 命中第 1 页时 pa1 未知：本包已保证不跨页，dma_write_request_page1 不会被用到，
    // 但仍必须给一个确定值（MAIN_WRITE_REQUEST 会重新驱动它），填成本页基址 + 1 页。
    wire [51:0] page_hit_pa1_base = page_hit0 ? page_pa1_base : (page_next_pa0_base + 52'd1);
    // SEND 续包（B0125）：比较源与 WRITE 续包相同（cursor_key / cursor_address），只在 RC 的
    // SEND_MIDDLE / SEND_LAST 上命中；SEND 首包要先取 RQ WQE，UD 每包一条新 WQE，都不走这里。
    wire        spage_hit0 = spage_valid &&
                             (cursor_key == spage_key) &&
                             (cursor_address[63:12] == spage_va_base) &&
                             (qpc_pd(qp_context) == spage_pd) &&
                             is_send_continue && !is_ud_send &&
                             (header.payload_length != 13'd0);
    wire        spage_hit1 = spage_next_valid &&
                             (cursor_key == spage_key) &&
                             (cursor_address[63:12] == spage_va_next) &&
                             (qpc_pd(qp_context) == spage_pd) &&
                             is_send_continue && !is_ud_send &&
                             (header.payload_length != 13'd0) && !page_crosses;
    wire        spage_hit  = spage_hit0 || spage_hit1;
    wire [51:0] spage_hit_pa0_base = spage_hit0 ? spage_pa0_base : spage_next_pa0_base;
    wire [51:0] spage_hit_pa1_base = spage_hit0 ? spage_pa1_base : (spage_next_pa0_base + 52'd1);

    // ------------------------------------------------------------ RQ WQE 预取环（B6460）
    // 为什么加：UD 一个包就是一条消息，每包都要取一条 RQ WQE。原来 MAIN_RQ_FETCH/MAIN_RQ_WAIT
    // 是「发一次 DMA 读、原地等回来」的串行结构，PCIe 读往返（板上 ~248 拍）整个暴露在包与包之间，
    // 服务端被钉在 0.92 Mpps。台子 test/sim/ud_rx_fetch 在改前量到
    // RTT=248 时 273 拍/包、MAIN_RQ_WAIT 占 busy 91.2%，与本文件的推演一致。
    //
    // 结构照抄 roce_req 的 SQ 取指环（WQE_SLOTS / owner FIFO / 三级发射），但**不做跨 QP 轮询**：
    // 只给「当前包所属的 QP」（qp_index / qp_context）连续发射。别的 QP 的槽位按 {qp, idx[3:0]}
    // 分开存，交错到达的包写不到它，所以不需要 roce_req 那套 fetch_eligible_q + rr_pick。
    //
    // 两条链解耦（这是收益的来源）：
    //   消费链：rq_consumer 每包 +1，只看槽位有效位与 index 标签；
    //   发射链：qp_pf_idx 每次 DMA 握手 +1，只看 producer 与槽位余量。
    // 环里不再有任何 PCIe 应答，所以 L 拍不再进入每包的关键路径。
    //
    // 错位只会退化为串行，绝不会消费错条目：消费判据是
    //   pf_valid[slot] && (pf_rd_addr_q == slot) && (pf_rd_data 里的 16 位 index 标签 == rq_consumer)。
    // 任何记账错位都让 pf_hit=0，状态机原地重读槽位等预取器补，行为等于今天的串行路径。
    localparam int PF_SLOTS        = 16;      // 每 QP 槽位 = 每 QP 预取深度
    localparam int PF_AW           = 4;       // $clog2(PF_SLOTS)
    localparam int PF_ENTRY_W      = 144;     // {idx[15:0], len[31:0], va[63:0], key[31:0]}
    localparam int PF_OWNER_DEPTH  = 64;      // 已发射未返回（最多 32 在途，留一倍余量）
    localparam int PF_INFLIGHT_MAX = 32;      // 全局在途上限（远小于 DMA read_credit 的 480）
    localparam int PF_BLOCK_CYCLES = 1024;    // 模块复位后吞旧代返回的窗口（≈4 us @250 MHz）
    // QP 重建保持（B6461）：QP 重建（INIT/RESET）后，qp_context 里还是**旧 QPC**。主机通常会先补投 WQE
    // 再发包，这段窗口里若开放预取，就会按旧 QPC 的 rq_base 发读——读到的是已被释放/复用的
    // 旧 RQ 内存（严重时返回的数据还会被写进槽位）。所以每 QP 一位保持，直到该 QP 的下一个
    // MAIN_IDLE（那一拍才把新 QPC 装进 qp_context）。
    reg  [LANE_QPS-1:0] qp_pf_hold;
    // MAIN_RQ_WAIT 的等待兜底（B6461）。预取环某一格「已发射但返回被吞」时该格永不重补
    // （消费判据要求该格的 pf_valid 与 index 标签都对上），主状态机原来会永远停在 RQ_WAIT——
    // 一条 lane 只有一个主状态机，32 个 QP 一起挂死。这里给 4096 拍上限（≈16 us @250 MHz，
    // 板上 WQE 读往返实测 ~248 拍，留 16 倍余量）：超时按丢包处理 + 计数，状态机回 DRAIN，
    // 该 QP 的格仍然是空的（要真修得重排取指环），但 lane 不再被拖死。
    localparam int RQ_WAIT_TMO_CYCLES = 4096;

    // P2 环池：预取槽不再按 QP 固定分（LANE_QPS*PF_SLOTS），而是 PF_RINGS 个 16 槽环，
    // QP 要预取时从空闲队列绑一个环，排空/池耗尽被驱逐时归还。槽内仍按 rq_consumer 低 4 位定址，
    // 行号 = 环号。PF_RINGS == LANE_QPS（PF_POOLED=0）时不起空闲队列：环号静态 = QP 局部号，
    // 槽位编码与改前逐位相同。
    (* ramstyle = "no_rw_check,m20k" *) reg [PF_ENTRY_W-1:0] pf_ram [PF_RINGS*PF_SLOTS];
    reg  [PF_RINGS*PF_SLOTS-1:0] pf_valid;    // 每 (ring, slot) 一位
    reg  [PF_RING_W-1:0] qp_pf_ring [LANE_QPS];  // QP -> 预取环号（只在预取块里改）
    reg  [LANE_QPS-1:0]  qp_pf_ring_v;
    reg  [PF_RING_W-1:0] pf_ring_fifo [PF_RINGS];
    reg  [PF_RING_W:0]   pf_ring_wp, pf_ring_rp;
    wire                 pf_ring_any  = (pf_ring_wp != pf_ring_rp);
    wire [PF_RING_W-1:0] pf_ring_head = pf_ring_fifo[pf_ring_rp[PF_RING_W-1:0]];
    reg  [6:0]           pf_ring_infl [PF_RINGS];   // 环上在途读个数（不由 QP 复位清，归零才可收回）
    reg  [QP_LW-1:0]     pf_rel_ptr;                // 收回扫描指针（每拍看一个 QP）
    reg  [15:0] qp_pf_idx [LANE_QPS];         // 该 QP 下一个要发射的 WQE 下标（与 rq_consumer 同编码）
    // 每 QP 一代：qp_state_change 落到 INIT/RESET 时翻转。在途返回带回发射时的代，代不相等就丢弃。
    // 这一条专治「QP 级复位但 DMA 没复位」——那种返回一定会来，必须吞掉，否则会写回槽位。
    reg         qp_pf_gen [LANE_QPS];
    // 条目 = {gen_g, gen_q, qp_local[15:0], idx[15:0]}。QP 号固定留 16 位（目标 QP 65536）：
    // 以前打包成 qp_local[4:0]，QP_LW 从 5 涨到 8 时就静默截断，QP ≥ 32 的返回写错槽位。
    // 16 位与 LANE_QPS 大小无关，以后扩 QP 不用再动这条 FIFO 的位段。
    localparam int PF_OWNER_QP_W = 16;
    localparam int PF_OWNER_W    = 1+1+PF_RING_W+PF_OWNER_QP_W+16;
    reg  [PF_OWNER_W-1:0] pf_owner_fifo [PF_OWNER_DEPTH];
    reg  [6:0]  pf_ow_ptr, pf_or_ptr;
    reg  [5:0]  pf_inflight;
    reg         pf_gen_g = 1'b0;              // 模块复位代（每次复位翻转，见下）
    reg         pf_rst_seen = 1'b0;           // 本次复位是否已翻过代
    reg  [10:0] pf_block;                     // >0：模块复位后的吞返回窗口
    reg  [12:0] rq_wait_tmr;                  // >0：MAIN_RQ_WAIT 剩余等待拍数，0 = 超时
    // 等待兜底的后半：超时后重同步该 QP 的预取环（一拍脉冲）。没有它，超时只是把「整条 lane 挂死」
    // 换成「该 QP 每包再等 4096 拍」——主状态机是 32 个 QP 共享的，持续打这个坏 QP 就能把
    // 整条 lane 压到 ~61 kpps。重同步后失败是一次性的：下标退回 consumer、清槽、翻代吞在途返回。
    reg         pf_resync_q;                  // 一拍脉冲（主状态机块驱动）
    reg  [QP_LW-1:0] pf_resync_qp;            // 被重同步的 QP（lane 局部索引）

    reg                   pf_req_valid;
    reg  [QP_LW-1:0]      pf_req_qp;
    reg  [63:0]           pf_req_addr;
    reg  [PF_ENTRY_W-1:0] pf_rd_data;
    reg  [PF_RING_W+PF_AW-1:0] pf_rd_addr_q;
    reg  [PF_RING_W+PF_AW-1:0] pf_rd_addr;
    wire                  pf_hit;

    wire [QP_LW-1:0] pf_q    = qp_index[QP_W-1:LANE_BITS];
    // 发射判据全部是寄存器输入，组合深度 = 一次 16 位减法比较 + 一次与/或，可打一拍。
    wire             pf_ctx_ok = (qpc_state(qp_context) == QPS_RTR) || (qpc_state(qp_context) == QPS_RTS);
    wire             pf_fire   = pf_req_valid && dma_read_request_ready;
    // 同一拍「上一请求握手 + 装下一请求」时，本 QP 的下标已经前进了 1，装载必须用前进后的值，
    // 否则同一个 WQE 会被发两遍（qp_pf_idx 多走一格 → 消费侧永远等不到那一格）。
    wire             pf_bump   = pf_fire && (pf_req_qp == pf_q);
    wire [15:0]      pf_idx_q  = qp_pf_idx[pf_q] + 16'(pf_bump);
    // B0118 时序：pf_more / pf_room 原来按 pf_idx_q 现算，pf_fire（经 DMA 仲裁的 ready）要先走 16 位
    // 加法再走两组 16 位比较，到 pf_req_qp 的装载使能是 10~11 级。现在两种情况（本拍前进 / 不前进）
    // 都只由寄存器算好，pf_bump 只做最后的 2 选 1，与原式逐位等价：
    //   e = producer - idx：idx != producer ⇔ e != 0；idx + 1 != producer ⇔ e != 1
    //   d = idx - consumer：d < 16；(idx + 1) - consumer = d + 1 < 16 ⇔ d < 15 或 d == 16'hFFFF（+1 回绕到 0）
    wire [15:0]      pf_e      = qp_rq_producer[pf_q] - qp_pf_idx[pf_q];
    wire [15:0]      pf_d      = qp_pf_idx[pf_q] - qp_rq_consumer[pf_q];
    wire             pf_more   = pf_bump ? (pf_e != 16'd1) : (pf_e != 16'd0);
    wire             pf_room   = pf_bump ? ((pf_d < 16'(PF_SLOTS - 1)) || (pf_d == 16'hFFFF))
                                         : (pf_d < 16'(PF_SLOTS));
    wire             pf_owner_ok = ((pf_ow_ptr - pf_or_ptr) < 7'(PF_OWNER_DEPTH));
    // 下一包如果是别的 QP（dispatcher 已经把新头挂上来了），先别替旧 QP 抢发射槽
    wire             pf_same_qp = !(rx_header_valid && (rx_header.qp_index != qp_index));
    // QP 重建保持：只挡住「这一格 QP 刚重建、新 QPC 还没装进 qp_context」的发射，别的 QP 不受影响。
    // 判据用 pf_q（当前包所属 QP 的 lane 局部号），不是全 lane 的或——否则一个被销毁的 QP
    // 会把同 lane 其它 QP 的预取一起按死。
    // 环池：本 QP 已绑环，或空闲队列里有环可绑（绑环在本拍装载请求时完成）。
    wire             pf_ring_ok = qp_pf_ring_v[pf_q] || pf_ring_any;
    wire             pf_can    = pf_ctx_ok && pf_same_qp && pf_more && pf_room && pf_owner_ok &&
                                 !qp_pf_hold[pf_q] && pf_ring_ok &&
                                 (pf_inflight < 6'(PF_INFLIGHT_MAX)) && (pf_block == 11'd0);
    // 装载（发出下一笔预取请求）与绑环同拍：pf_q 还没有环就从空闲队列头拿一个。
    wire             pf_load    = pf_can && (!pf_req_valid || dma_read_request_ready);
    wire             pf_bind_go = pf_load && !qp_pf_ring_v[pf_q];
    // 池耗尽：当前 QP 想预取但没有环、也没有空闲环（需求回退时才驱逐占环的别的 QP）。
    wire             pf_want_ring = pf_ctx_ok && pf_same_qp && pf_more && pf_room && pf_owner_ok &&
                                    !qp_pf_hold[pf_q] && !qp_pf_ring_v[pf_q] && !pf_ring_any &&
                                    (pf_inflight < 6'(PF_INFLIGHT_MAX)) && (pf_block == 11'd0);
    // 返回出队：三处（吞窗口 / FIFO 空 / 正常弹）在同一个 always 里，用一根线统一表达，
    // 避免「同拍 +1 与 -1 两次赋值、后写覆盖」——那样 in-flight 会一路减到 0 再回绕到 63，
    // 预取器被 pf_inflight < 32 永久挡住（B6460 开发中就是这么锁死的）。
    wire             pf_pop    = dma_read_valid && (pf_block == 11'd0) && (pf_ow_ptr != pf_or_ptr);

    // 返回写槽 / 消费清位 / QP 复位清位：三处都写 pf_valid，必须同一个 always 块
    // （Quartus 13264 多驱动；roce_req 的门铃/取指三兄弟同一个坑）。
    wire [PF_RING_W+PF_AW-1:0] pf_slot = {qp_pf_ring[pf_q], rq_consumer[PF_AW-1:0]};
    // 收回扫描：PF_POOLED 时每拍看一个 QP（pf_rel_ptr），满足之一就解绑并归还环——
    //   (a) 排空：index == consumer == producer 且该环没有有效槽；
    //   (b) 驱逐：当前 QP 要环而池已空（pf_want_ring），把别的 QP 的预取槽作废换环。
    // 排除：当前包所属 QP（主状态机可能在等它的槽）、有待发请求、环上还有在途读、同拍 qsc。
    wire [PF_RING_W-1:0] pf_rel_ring = qp_pf_ring[pf_rel_ptr];
    wire                 pf_rel_drained = (qp_pf_idx[pf_rel_ptr] == qp_rq_consumer[pf_rel_ptr]) &&
                                          (qp_pf_idx[pf_rel_ptr] == qp_rq_producer[pf_rel_ptr]) &&
                                          (pf_valid[pf_rel_ring*PF_SLOTS +: PF_SLOTS] == '0);
    wire                 pf_rel_cand = PF_POOLED && qp_pf_ring_v[pf_rel_ptr] &&
                                       (pf_rel_ptr != pf_q) &&
                                       !(pf_req_valid && (pf_req_qp == pf_rel_ptr)) &&
                                       !(pf_fire && (pf_req_qp == pf_rel_ptr)) &&
                                       !qsc_clr_l[pf_rel_ptr] &&
                                       (pf_ring_infl[pf_rel_ring] == 7'd0) &&
                                       (pf_want_ring || pf_rel_drained);
    wire                 pf_rel_go = pf_rel_cand;
    wire [LANE_QPS-1:0]  pf_bind_mask = pf_bind_go ? (LANE_QPS'(1) << pf_q) : LANE_QPS'(0);
    wire [LANE_QPS-1:0]  pf_rel_mask  = pf_rel_go  ? (LANE_QPS'(1) << pf_rel_ptr) : LANE_QPS'(0);
    // pf_hit 的表达式里要用 main_state（下面才声明），所以这里只声明、赋值放到状态编码之后。

    always @(posedge clk) begin
        if (rst) begin
            pf_req_valid <= 1'b0;
            pf_req_qp    <= '0;
            pf_req_addr  <= 64'd0;
            pf_ow_ptr    <= 7'd0;
            pf_or_ptr    <= 7'd0;
            pf_inflight  <= 6'd0;
            // 代必须**翻转**而不是清 0：复位前在途的读返回回来时若代相等，会被当成有效
            // 返回弹掉新 owner、把旧数据写进槽位（代码审查发现）。pf_rst_seen 保证每次复位只翻
            // 一次——复位保持多拍时不会每拍都翻、末值回到原值而失效。
            if (!pf_rst_seen) begin
                pf_gen_g    <= ~pf_gen_g;
                pf_rst_seen <= 1'b1;
            end
            pf_block     <= 11'(PF_BLOCK_CYCLES);
            pf_ring_wp   <= (PF_RING_W+1)'(PF_RINGS);
            pf_ring_rp   <= '0;
            // 非池化（PF_POOLED=0）：环号静态钉成 QP 局部号，槽位编码 {qp, idx} 与改前逐位相同，
            // 连 pf_rd_addr 复位后的旧值都能与改前对上拍（否则默认环 0 会让第一个绑环的 QP 在
            // 进入 RQ_WAIT 第一拍就提前命中，比改前少 1 拍）。池化时由空闲 FIFO 动态绑环。
            qp_pf_ring_v <= PF_POOLED ? '0 : {LANE_QPS{1'b1}};
            pf_rel_ptr   <= '0;
            for (int r = 0; r < PF_RINGS; r++) begin
                pf_ring_fifo[r] <= PF_RING_W'(r);
                pf_ring_infl[r] <= 7'd0;
            end
            for (int lq = 0; lq < LANE_QPS; lq++) begin
                qp_pf_idx[lq] <= 16'd0;
                qp_pf_gen[lq] <= 1'b0;
                qp_pf_ring[lq] <= PF_POOLED ? '0 : PF_RING_W'(lq);
            end
        end else begin
            pf_rst_seen <= 1'b0;
            // 模块复位后 DMA 也会一起复位（roce_engine 里 rst_dma / rst_resp 同源），在途读一般
            // 不会回来；但真回来就会把旧代数据写进刚清空的环，所以留一个有限窗口统一吞掉。
            // 窗口是**有界**的：即使一条返回都不来，1024 拍后预取器也自动恢复，不会把通道卡死。
            if (pf_block != 11'd0) pf_block <= pf_block - 11'd1;
            // 第 2/3 级：握手时记录 owner、推进该 QP 的发射下标
            if (pf_fire) begin
                pf_owner_fifo[pf_ow_ptr[5:0]] <= {pf_gen_g, qp_pf_gen[pf_req_qp],
                                                  qp_pf_ring[pf_req_qp],
                                                  PF_OWNER_QP_W'(pf_req_qp),
                                                  qp_pf_idx[pf_req_qp]};
                pf_ow_ptr    <= pf_ow_ptr + 7'd1;
                qp_pf_idx[pf_req_qp] <= qp_pf_idx[pf_req_qp] + 16'd1;
            end
            // 环池：绑环 / 收回 / 在途计数 / 扫描指针
            if (pf_bind_go) begin
                qp_pf_ring[pf_q] <= pf_ring_head;
                pf_ring_rp       <= pf_ring_rp + (PF_RING_W+1)'(1);
            end
            qp_pf_ring_v <= (qp_pf_ring_v | pf_bind_mask) & ~pf_rel_mask;
            if (pf_rel_go) begin
                pf_ring_fifo[pf_ring_wp[PF_RING_W-1:0]] <= pf_rel_ring;
                pf_ring_wp <= pf_ring_wp + (PF_RING_W+1)'(1);
                qp_pf_idx[pf_rel_ptr] <= qp_rq_consumer[pf_rel_ptr];
            end
            if (PF_POOLED) pf_rel_ptr <= pf_rel_ptr + QP_LW'(1);
            for (int r = 0; r < PF_RINGS; r++) begin
                pf_ring_infl[r] <= pf_ring_infl[r]
                    + ((pf_fire && (qp_pf_ring[pf_req_qp] == PF_RING_W'(r))) ? 7'd1 : 7'd0)
                    - ((pf_pop  && (pf_owner_ring    == PF_RING_W'(r))) ? 7'd1 : 7'd0);
            end
            // 同一拍的发射与返回必须合到一个表达式里
            pf_inflight <= pf_inflight + 6'(pf_fire) - 6'(pf_pop);
            if (pf_load) begin
                pf_req_valid <= 1'b1;
                pf_req_qp    <= pf_q;
                pf_req_addr  <= qpc_rq_base(qp_context) +
                                {43'd0, pf_idx_q & ((16'd1 << qpc_rq_lg(qp_context)) - 16'd1), 5'd0};
            end else if (pf_fire) begin
                pf_req_valid <= 1'b0;
            end
            // QP 重建保持：待发请求如果属于「刚重建、新 QPC 还没装上」的 QP，它的地址是用旧 QPC 算的，
            // 直接作废（下一拍按新上下文重算）。放在装载分支之后：同一拍 pf_req_valid=0 时
            // 装载分支会写 pf_req_valid=1、pf_req_qp=pf_q（必未被保持），这里不会覆盖它。
            if (pf_req_valid && !pf_fire && qp_pf_hold[pf_req_qp])
                pf_req_valid <= 1'b0;
            // 返回：按 owner FIFO 顺序写槽。端口 ready 恒 1（见下），所以不会堵住别的读客户。
            if (pf_pop) pf_or_ptr <= pf_or_ptr + 7'd1;
            // QP 级复位：清该 QP 的槽位与发射下标，并翻代让在途返回作废（不动别的 QP 的账）
            // QP 重建保持：同时立起该 QP 的保持位——qp_context 这一刻还是旧 QPC，等下一个 MAIN_IDLE
            // 把新 QPC 装进来再放开（那一拍在 MAIN_IDLE/MAIN_LOAD 的装载分支里清）。
            for (int lq = 0; lq < LANE_QPS; lq++)   // 只遍历本 lane（原按 QP_NUM 展开、qp_owned 折叠）
                if (qsc_clr_l[lq]) begin
                    qp_pf_idx[lq] <= 16'd0;
                    qp_pf_gen[lq] <= ~qp_pf_gen[lq];
                    // 保持位在**主状态机那个 always 块**里置起/清掉（同一个寄存器只能有一个驱动块，
                    // Quartus 13264 多驱动；roce_req 的门铃/取指三兄弟踩过同一个坑）。
                end
            // 等待兜底的后半：超时重同步。放在本块**最后**，同一拍若恰好有 pf_fire，以重同步为准
            // （那一拍发射用的是要作废的下标）。下标退回已提交的 consumer，槽位清空由
            // pf_valid 那个 always 块按同一脉冲完成；翻代让在途返回全部作废（含刚发出的那条）。
            if (pf_resync_q) begin
                qp_pf_idx[pf_resync_qp] <= qp_rq_consumer[pf_resync_qp];
                qp_pf_gen[pf_resync_qp] <= ~qp_pf_gen[pf_resync_qp];
                if (pf_req_valid && (pf_req_qp == pf_resync_qp))
                    pf_req_valid <= 1'b0;
            end
        end
    end

    // 返回写槽：owner FIFO 队头（组合），代不相等就丢弃（QP 级复位后的旧代返回）。
    // 位段与写入口一致：{gen_g, gen_q, ring[PF_RING_W], qp[15:0], idx[15:0]}，高位在左。
    wire [PF_OWNER_W-1:0] pf_owner_head = pf_owner_fifo[pf_or_ptr[5:0]];
    // 位段方向必须与声明一致（降序）：写成 [15:0+PF_OWNER_QP_W] 时 Quartus 报
    // Error(13437) 方向相反，Verilator 只告警并把选择截窄，**取到的不是这两个字节**
    // （静默取错位：pf_owner_qp 会把 idx 的高位拼进来）。
    wire [PF_OWNER_QP_W-1:0] pf_owner_qp = pf_owner_head[16+PF_OWNER_QP_W-1:16];   // [31:16]
    wire [15:0]              pf_owner_idx = pf_owner_head[15:0];
    wire [PF_RING_W-1:0]     pf_owner_ring = pf_owner_head[16+PF_OWNER_QP_W +: PF_RING_W];
    wire                     pf_owner_gen_q = pf_owner_head[16+PF_OWNER_QP_W+PF_RING_W];   // 队头条目自带
    wire        pf_ret_gen_ok = (pf_owner_head[17+PF_OWNER_QP_W+PF_RING_W] == pf_gen_g) &&
                                (pf_owner_gen_q == qp_pf_gen[pf_owner_qp[QP_LW-1:0]]);
    // QP 重建保持：属主 QP 在保持期内也不许回写槽位（qp_pf_gen 的翻代已经拦掉绝大多数旧代返回，
    // 这里再挡一层，防止「INIT 与发射同一拍」那种边角情形把旧 QPC 的数据塞进新槽位）。
    // 环已被收回（qp_pf_ring_v 清）的旧代返回也靠翻代拦：收回只在环上无在途读时发生。
    wire        pf_ret_write  = pf_pop && pf_ret_gen_ok && !qp_pf_hold[pf_owner_qp[QP_LW-1:0]];
    wire [PF_RING_W+PF_AW-1:0] pf_ret_slot = {pf_owner_ring, pf_owner_idx[PF_AW-1:0]};
    wire [PF_ENTRY_W-1:0]  pf_ret_data = {pf_owner_idx, dma_read_data[31:0],
                                          dma_read_data[127:64], dma_read_data[63:32]};

    always @(posedge clk) begin
        if (pf_ret_write) pf_ram[pf_ret_slot] <= pf_ret_data;
    end
    // 有效位必须比 RAM 写**晚一拍**：no_rw_check 的寄存读口在同沿读写同地址时给出旧值，
    // 若有效位与写入同沿置起，消费侧会在写入后的第一拍读到全 0 的旧条目——而全 0 条目的
    // 16 位标签正好是 0，与 rq_consumer=0 相等，形成**假命中**（B6460 第一版首包就栽在这：
    // 读到 len=0 → LOCAL_LEN_ERR，之后 QP 被 message_active 卡死）。晚一拍后数据与有效位
    // 才同时可见，判据 `{addr_q, valid, tag}` 三者一致才有意义。
    reg                   pf_ret_write_d;
    reg  [PF_RING_W+PF_AW-1:0] pf_ret_slot_d;
    always @(posedge clk) begin
        // 复位沿上不能把上一代的写脉冲带过来（否则复位刚清的 pf_valid 会被重新置起）
        pf_ret_write_d <= pf_ret_write && !rst;
        pf_ret_slot_d  <= pf_ret_slot;
    end

    always @(posedge clk) begin
        pf_rd_data   <= pf_ram[pf_rd_addr];
        pf_rd_addr_q <= pf_rd_addr;
    end

    always @(posedge clk) begin
        if (rst) pf_valid <= '0;
        else begin
            if (pf_ret_write_d) pf_valid[pf_ret_slot_d] <= 1'b1;
            if (pf_hit)      pf_valid[pf_slot]    <= 1'b0;   // 消费清位（同拍有返回写则以返回为准）
            for (int lq = 0; lq < LANE_QPS; lq++)   // 只遍历本 lane（原按 QP_NUM 展开、qp_owned 折叠）
                if (qsc_clr_l[lq] && qp_pf_ring_v[lq])
                    pf_valid[qp_pf_ring[lq]*PF_SLOTS +: PF_SLOTS] <= '0;
            // 等待兜底的后半：超时重同步清该 QP 的槽位（放在循环之后，同一拍以重同步为准）
            // 没绑环的 QP 没有槽位可清；不能按默认 ring 0 清，那会清掉别的 QP 的环。
            if (pf_resync_q && qp_pf_ring_v[pf_resync_qp])
                pf_valid[qp_pf_ring[pf_resync_qp]*PF_SLOTS +: PF_SLOTS] <= '0;
            // 环池收回 / 驱逐：整环清有效位（放在最后，同拍以收回为准）
            if (pf_rel_go)
                pf_valid[pf_rel_ring*PF_SLOTS +: PF_SLOTS] <= '0;
        end
    end

    // ------------------------------------------------------------ 回包队列
    typedef struct packed {
        logic [QP_W-1:0] qp_index;
        logic        is_read;
        logic [23:0] psn;
        logic [7:0]  syndrome;
        logic [23:0] msn;
        logic [63:0] virtual_address;
        logic [31:0] rkey;
        logic [31:0] payload_length;
        // 回包所需的 QPC 字段在入队时从 qp_context 带上，输出状态机不再按 qp_index 查 QPC
        logic [2:0]  pmtu;
        logic [15:0] pd;
        logic [7:0]  tos;
        logic [7:0]  ttl;
        logic [47:0] dmac;
        logic [31:0] dip;
        logic [15:0] sport;
        logic [23:0] dqpn;
        logic [15:0] vlan_sb;           // {vlan_en, eth_prio, vid}（QPC dw14）
        logic [RD_GEN_W-1:0] rd_gen;   // 入队时该 QP 的读响应代号（只对 READ 条目有意义）
        logic        rd_mid;            // 中途重发的重复 READ，首包回 MIDDLE / LAST（DUP_RD_MID = 0 时恒 0）
    } response_entry_t;
    response_entry_t       response_in, response_out;
    reg         response_in_valid;
    // 条目已在 response_in 描述（还没交出去）——覆盖 response_in_valid 与「快路径把条目留在 FIFO 入口、
    // 自己去 MAIN_WRITE_BACK 了」那个空档（resp_pending）。窗口延伸 / 复用判据要用它（见「读响应窗口」）。
    reg         response_in_desc;
    always @(posedge clk) response_in_desc <= !rst && (response_in_valid || resp_pending);
    // 本模块自己压进回包 FIFO、尚未被接收的条目。FINISH 快路径会在回包还没走掉时就回到 IDLE，
    // 所以 MAIN_ACK 不能再靠 response_in_valid 判断「是不是我的回包」——那可能是上一包的在途响应。
    reg         resp_pending;
    // 本包在 MAIN_ACK 里压进 FIFO 的那一条：置 1 到它被 FIFO 接收为止。resp_pending 在 FIFO 满时可能是上一包的
    // （上一个条目 valid 一直挂着），拿它判「本包已交接」会让本条根本不入队、直接去 WRITE_BACK（整条读响应被
    // 跳过，板上 16 QP 满队列时丢整条 1 MiB 消息的形态）。
    reg         ack_enq;
    // ---- 回包 FIFO（两条：线路与本机环回）
    // 线路回包进 u_response_fifo（原来那条），本机目的（环回）回包进 u_lb_response_fifo。为什么拆：
    //   本机环回的 READ 响应要受环回信用门控（输出状态机每个 chunk 看 lb_xoff）。只有一条 FIFO 时，被挡住的环回 READ
    //   会让排在后面的线路 QP 回包一起等（HOL），线路 QP 就被环回信用挡住了；拆开后输出状态机可以在环回 READ 被挡时
    //   先服务线路 FIFO。同一个 QP 的回包只会进同一条 FIFO（判据只看 QPC），各自按序，PSN 顺序不变。
    // response_in_lb：本条目是否本机目的，与 response_in 的字段同一个装载块、同样只在 response_in_valid = 0 时跟随，
    //   valid 期间保持，所以 response_in_ready 选哪条 FIFO 在整个握手期间不变。
    // ---- lb ACK FIFO（第三条）
    // 为什么：lb FIFO 的条目做完才弹出，被环回信用挡住的 READ 留在队头时，排在它后面的 ACK / NAK 一个也出不去（队头阻塞）。
    //   本机环回 READ 与本机环回 WRITE 共用一个应答 lane 时（板上实测：环回 ib_read_bw ∥ 环回 ib_write_bw），WRITE 每 16 包 /
    //   每条消息末包一个 ACK，很快把 lb FIFO 积满 → 主状态机等着压条目、RX 停 → 逃生（lb_esc_q）把门控关掉，READ 响应照 TX
    //   速率出，环回 FIFO 一边不排、一边猛灌（B0143 板上 30 s 丢 120 万帧；台子 resp_lb_hol / roce_sys test_lb_read RW）。
    // 怎么分：本机目的的非 READ 条目（ACK / NAK），若该 QP 此刻在 lb FIFO 里**没有条目**，进 lb ACK FIFO；否则照旧进 lb FIFO。
    //   READ 条目总是进 lb FIFO。lb ACK FIFO 不看 lb_xoff（ACK / NAK 是单拍帧，一直不挡），线路回包与它照旧按条目轮流。
    // 同一 QP 的回包仍按 PSN 序：
    //   - 进 lb ACK FIFO 的条目，该 QP 更早的条目要么在 lb ACK FIFO 里排在它前面，要么已经从 lb FIFO 弹出——lb FIFO 的条目
    //     是做完（任务已交给 roce_tx）才弹出的，所以都已发出；
    //   - 之后同一 QP 的 READ 进 lb FIFO：输出状态机在 OUT_IDLE 选 lb 一侧时 lb ACK FIFO 有条目就先取它（严格优先），
    //     两条 FIFO 同构（同一个 axis_async_fifo、同步用法），先压进去的先露出队头，所以 READ 开始前它前面那个 ACK 已经取走；
    //   - 该 QP 在 lb FIFO 里有条目时它的 ACK / NAK 排进 lb FIFO 自己条目的后面（与改前相同）。
    //   「在 lb FIFO 里有没有条目」按 QP 计数（lbq_cnt：压进 lb FIFO +1、弹出 −1），装载块里按本条目的 QP 查 lbq_nz。
    //   计数只会在装载之后、压入之前减（弹出）：查到「有」而压入时已经没了，进 lb FIFO 也只是保守，不会乱序；
    //   查到「没有」之后不可能再加（只有本模块的主状态机往 lb FIFO 压，response_in 正被这个条目占着）。
    // 被挡住的 lb READ 在 OUT_READ_CHUNK 存进度、让 lb ACK FIFO 先走（与让线路同一套 lbp_*），所以 ACK 不再被堵；
    //   lb FIFO 里只剩 READ 条目与「自己 QP 有 READ 在排」的 ACK / NAK，正常走不到满、走不到逃生。
    reg         response_in_lb;
    reg         response_in_ack;     // 本条目进 lb ACK FIFO（只在 response_in_lb = 1 时有意义）
    wire        line_in_ready, lb_in_ready, lback_in_ready;
    wire        response_in_ready = !response_in_lb ? line_in_ready : response_in_ack ? lback_in_ready : lb_in_ready;
    wire        response_out_valid;
    reg         response_out_ready;
    axis_async_fifo #(
        .DEPTH(32), .DATA_WIDTH($bits(response_entry_t)), .KEEP_ENABLE(0), .LAST_ENABLE(0), .USER_ENABLE(0)
    ) u_response_fifo (
        .s_clk(clk), .s_rst(rst),
        .s_axis_tdata(response_in), .s_axis_tkeep('0), .s_axis_tvalid(response_in_valid && !response_in_lb), .s_axis_tready(line_in_ready),
        .s_axis_tlast(1'b1), .s_axis_tid(8'd0), .s_axis_tdest(8'd0), .s_axis_tuser(1'b0),
        .m_clk(clk), .m_rst(rst),
        .m_axis_tdata(response_out), .m_axis_tkeep(), .m_axis_tvalid(response_out_valid), .m_axis_tready(response_out_ready),
        .m_axis_tlast(), .m_axis_tid(), .m_axis_tdest(), .m_axis_tuser(),
        .s_pause_req(1'b0), .s_pause_ack(), .m_pause_req(1'b0), .m_pause_ack(),
        .s_status_depth(), .s_status_depth_commit(), .s_status_overflow(),
        .s_status_bad_frame(), .s_status_good_frame(),
        .m_status_depth(), .m_status_depth_commit(), .m_status_overflow(),
        .m_status_bad_frame(), .m_status_good_frame()
    );
    // lb FIFO：条目在做完之前一直留在队头（输出状态机做完才弹出，见 lb_out_ready），READ 做到一半让给线路 / lb ACK FIFO 时只另存进度。
    response_entry_t       lb_out;
    wire        lb_out_valid;
    reg         lb_out_ready;
    axis_async_fifo #(
        .DEPTH(LB_FIFO_DEPTH), .DATA_WIDTH($bits(response_entry_t)), .KEEP_ENABLE(0), .LAST_ENABLE(0), .USER_ENABLE(0)
    ) u_lb_response_fifo (
        .s_clk(clk), .s_rst(rst),
        .s_axis_tdata(response_in), .s_axis_tkeep('0), .s_axis_tvalid(response_in_valid && response_in_lb && !response_in_ack),
        .s_axis_tready(lb_in_ready),
        .s_axis_tlast(1'b1), .s_axis_tid(8'd0), .s_axis_tdest(8'd0), .s_axis_tuser(1'b0),
        .m_clk(clk), .m_rst(rst),
        .m_axis_tdata(lb_out), .m_axis_tkeep(), .m_axis_tvalid(lb_out_valid), .m_axis_tready(lb_out_ready),
        .m_axis_tlast(), .m_axis_tid(), .m_axis_tdest(), .m_axis_tuser(),
        .s_pause_req(1'b0), .s_pause_ack(), .m_pause_req(1'b0), .m_pause_ack(),
        .s_status_depth(), .s_status_depth_commit(), .s_status_overflow(),
        .s_status_bad_frame(), .s_status_good_frame(),
        .m_status_depth(), .m_status_depth_commit(), .m_status_overflow(),
        .m_status_bad_frame(), .m_status_good_frame()
    );
    // lb ACK FIFO：与线路 FIFO 一样装进输出状态机当拍就弹出（ACK / NAK 一拍做完，没有进度要留）。
    response_entry_t       lback_out;
    wire        lback_out_valid;
    reg         lback_out_ready;
    axis_async_fifo #(
        .DEPTH(LB_ACK_FIFO_DEPTH), .DATA_WIDTH($bits(response_entry_t)), .KEEP_ENABLE(0), .LAST_ENABLE(0), .USER_ENABLE(0)
    ) u_lb_ack_fifo (
        .s_clk(clk), .s_rst(rst),
        .s_axis_tdata(response_in), .s_axis_tkeep('0), .s_axis_tvalid(response_in_valid && response_in_lb && response_in_ack),
        .s_axis_tready(lback_in_ready),
        .s_axis_tlast(1'b1), .s_axis_tid(8'd0), .s_axis_tdest(8'd0), .s_axis_tuser(1'b0),
        .m_clk(clk), .m_rst(rst),
        .m_axis_tdata(lback_out), .m_axis_tkeep(), .m_axis_tvalid(lback_out_valid), .m_axis_tready(lback_out_ready),
        .m_axis_tlast(), .m_axis_tid(), .m_axis_tdest(), .m_axis_tuser(),
        .s_pause_req(1'b0), .s_pause_ack(), .m_pause_req(1'b0), .m_pause_ack(),
        .s_status_depth(), .s_status_depth_commit(), .s_status_overflow(),
        .s_status_bad_frame(), .s_status_good_frame(),
        .m_status_depth(), .m_status_depth_commit(), .m_status_overflow(),
        .m_status_bad_frame(), .m_status_good_frame()
    );
    // 每 QP 在 lb FIFO 里的条目数（lane 局部 32 项 × 8 位）与「非零」位。
    //   +1：条目压进 lb FIFO（握手那拍，QP 取 response_in）；−1：lb FIFO 弹出（lb_out_ready 脉冲那拍，QP 取 entry——
    //   OUT_IDLE 要等 !lb_out_ready 才装下一个条目，弹出那拍 entry 还是被弹的那个）。同拍同 QP 加减抵消。
    //   lbq_nz 与计数一起寄存（次态算出来），装载块只查 1 位 × 32 选 1。复位用 rst_qa（与逐 QP 数组同，见 rst_qa 声明处：
    //   rst 期间与撤销后第一拍都没有压入 / 弹出，FIFO 本身随 rst 清空）。
    localparam int LBQ_CNT_W = $clog2(LB_FIFO_DEPTH + 1);
    reg  [LBQ_CNT_W-1:0] lbq_cnt [LANE_QPS];
    reg  [LANE_QPS-1:0]  lbq_nz;
    wire                 lbq_inc   = response_in_valid && response_in_lb && !response_in_ack && lb_in_ready;
    wire                 lbq_dec   = lb_out_valid && lb_out_ready;
    wire [QP_LW-1:0]     lbq_inc_q = response_in.qp_index[QP_W-1:LANE_BITS];
    wire [QP_LW-1:0]     lbq_dec_q;          // = entry.qp_index 的 lane 局部位（entry 在下面声明）
    always @(posedge clk) begin
        for (int k = 0; k < LANE_QPS; k++) begin
            if (lbq_inc && (lbq_inc_q == QP_LW'(k)) && !(lbq_dec && (lbq_dec_q == QP_LW'(k))))
                lbq_cnt[k] <= lbq_cnt[k] + 1'b1;
            else if (lbq_dec && (lbq_dec_q == QP_LW'(k)) && !(lbq_inc && (lbq_inc_q == QP_LW'(k))))
                lbq_cnt[k] <= lbq_cnt[k] - 1'b1;
            // 次态非零：本拍加了，或原来 > 1，或原来 = 1 且本拍没减
            lbq_nz[k] <= (lbq_inc && (lbq_inc_q == QP_LW'(k))) || (lbq_cnt[k] > LBQ_CNT_W'(1)) ||
                         ((lbq_cnt[k] == LBQ_CNT_W'(1)) && !(lbq_dec && (lbq_dec_q == QP_LW'(k))));
        end
        if (rst_qa) begin
            for (int k = 0; k < LANE_QPS; k++) lbq_cnt[k] <= '0;
            lbq_nz <= '0;
        end
    end
    // synthesis translate_off
    // 计数与 lb FIFO 实际占用逐拍对账；进 lb ACK FIFO 时该 QP 在 lb FIFO 里必须没有条目。
    // 断言要等见过一次复位再查（上电值不满足不变式）。
    reg lbq_rst_seen = 1'b0;
    int lbq_occ = 0;
    always @(posedge clk) begin
        automatic int sum = 0;
        if (rst) lbq_rst_seen <= 1'b1;
        lbq_occ <= (rst || rst_qa) ? 0 : lbq_occ + (lbq_inc ? 1 : 0) - (lbq_dec ? 1 : 0);
        for (int k = 0; k < LANE_QPS; k++) sum += int'(lbq_cnt[k]);
        if (lbq_rst_seen && !rst && !rst_qa) begin
            if (sum != lbq_occ)
                $fatal(1, "roce_resp: lbq_cnt 合计 %0d ≠ lb FIFO 占用 %0d", sum, lbq_occ);
            for (int k = 0; k < LANE_QPS; k++)
                if (lbq_nz[k] != (lbq_cnt[k] != '0))
                    $fatal(1, "roce_resp: lbq_nz[%0d]=%0d 与 lbq_cnt=%0d 不符", k, lbq_nz[k], lbq_cnt[k]);
            if (response_in_valid && response_in_lb && response_in_ack && lback_in_ready && (lbq_cnt[lbq_inc_q] != '0))
                $fatal(1, "roce_resp: QP 局部 %0d 在 lb FIFO 里还有 %0d 个条目，ACK / NAK 却进了 lb ACK FIFO（会越过自己的条目）",
                       lbq_inc_q, lbq_cnt[lbq_inc_q]);
        end
    end
    // synthesis translate_on
    // ------------------------------------------------------------ 主状态机
    localparam [3:0] MAIN_IDLE = 4'd0, MAIN_LOAD = 4'd1, MAIN_CLASSIFY = 4'd2, MAIN_RQ_FETCH = 4'd3, MAIN_RQ_WAIT = 4'd4,
                     MAIN_TRANSLATE = 4'd5, MAIN_TRANSLATE_WAIT = 4'd6, MAIN_WRITE_REQUEST = 4'd7, MAIN_WRITE_DATA = 4'd8, MAIN_FINISH = 4'd9,
                     MAIN_CQE = 4'd10, MAIN_ACK = 4'd11, MAIN_DRAIN = 4'd12, MAIN_WRITE_BACK = 4'd13,
                     MAIN_DUP_RD = 4'd14;          // 重复 READ 查 READ 历史（见下）
    reg  [3:0]  main_state;
    // 包进行中同一 QP 来了 QP 状态写（qsc）——原来 qsc 直接清数组里的 dup_act / rdh_*，
    // 而包尾写（fin_fast_path / MAIN_WRITE_BACK）不写这几项，所以「qsc 之后包内没再写过」时写回要清 0。
    // qsc_mid：本包开始后有过同 QP 的 qsc；dup_wr_late / rdh_wr_late：那之后 MAIN_CLASSIFY / MAIN_FINISH
    // 又写过对应项（同拍时 qsc 循环在前、包里在后，算「写过」）。
    reg         qsc_mid, dup_wr_late, rdh_wr_late;
    wire        qsc_cur_qp = qsc_here && (qsc_qp == qp_index[QP_W-1:LANE_BITS]);
    // 槽位命中：地址寄存器对得上 && 有效位 && 16 位 index 标签等于队头 rq_consumer。
    // 三个判据缺一不可——这是本设计「错位只退化为串行、绝不写错主机地址」的唯一保证。
    assign pf_hit = (main_state == MAIN_RQ_WAIT) && qp_pf_ring_v[pf_q] &&
                    (pf_rd_addr_q == pf_slot) &&
                    pf_valid[pf_slot] && (pf_rd_data[PF_ENTRY_W-1:128] == rq_consumer);

    wire [7:0]  opcode       = header.opcode;
    // UD（0x64/0x65）：无 PSN 语义、无 ACK、无 RNR，一个包就是一条完整消息。
    // 单独一根线而不是并进 is_send_first：并进去会让下面 `is_send && !message_active` 的
    // 「首包」判断和 RQ 取指逻辑对 UD 误触发。
    wire        is_ud_send       = (opcode == OP_SEND_ONLY_UD) || (opcode == OP_SEND_ONLY_UD_IMM);
    wire        is_send_first    = (opcode == OP_SEND_FIRST) || (opcode == OP_SEND_ONLY) || (opcode == OP_SEND_ONLY_IMM) ||
                                   is_ud_send;
    wire        is_send_continue    = (opcode == OP_SEND_MIDDLE) || (opcode == OP_SEND_LAST) || (opcode == OP_SEND_LAST_IMM);
    wire        is_write_first    = (opcode == OP_WRITE_FIRST) || (opcode == OP_WRITE_ONLY) || (opcode == OP_WRITE_ONLY_IMM);
    wire        is_write_continue    = (opcode == OP_WRITE_MIDDLE) || (opcode == OP_WRITE_LAST) || (opcode == OP_WRITE_LAST_IMM);
    wire        is_read_request    = (opcode == OP_READ_REQ);
    wire        is_send  = is_send_first || is_send_continue;
    wire        is_write = is_write_first || is_write_continue;
    wire        is_message_end   = (opcode == OP_SEND_LAST) || (opcode == OP_SEND_LAST_IMM) || (opcode == OP_SEND_ONLY) ||
                           (opcode == OP_SEND_ONLY_IMM) || (opcode == OP_WRITE_LAST) ||
                           (opcode == OP_WRITE_LAST_IMM) || (opcode == OP_WRITE_ONLY) || (opcode == OP_WRITE_ONLY_IMM) ||
                           is_ud_send;
    wire        is_message_middle   = (opcode == OP_SEND_FIRST) || (opcode == OP_SEND_MIDDLE) ||
                           (opcode == OP_WRITE_FIRST) || (opcode == OP_WRITE_MIDDLE);
    wire        is_write_with_immediate    = (opcode == OP_WRITE_LAST_IMM) || (opcode == OP_WRITE_ONLY_IMM);
    wire        is_request   = is_send || is_write || is_read_request;
    // path_mtu / pmtu_code 已寄存（见 qpc_rd_addr 附近的说明），这里不再现算。
    // UD 无 PSN 语义：强制 delta=0，重复包/超前包两个分支整体短路（三处都靠这一个量）。
    wire [23:0] psn_delta     = is_ud_send ? 24'd0 : (header.psn - expected_psn);
    wire        qp_state_ok    = (qpc_state(qp_context) == QPS_RTR) || (qpc_state(qp_context) == QPS_RTS);
    wire        rq_is_empty = (rq_consumer == qp_rq_producer[qp_index[QP_W-1:LANE_BITS]]);
    // FIRST/MIDDLE 必须正好 PMTU；LAST/ONLY 1..PMTU（ONLY 可为 0）。
    // UD 不受 PMTU 约束（一个包就是一条消息，长度只由 RQ WQE 兜住）。
    wire        length_ok   = is_ud_send ? 1'b1 :
                              is_message_middle ? (header.payload_length == path_mtu) : (header.payload_length <= path_mtu);
    wire [23:0] read_packet_count  = (header.reth_length == 32'd0) ? 24'd1 :
                           24'((header.reth_length + {19'd0, path_mtu} - 32'd1) >> ({1'b0, pmtu_code} + 4'd7));
    // 重复请求是否开新一轮（见「读响应代号」）。输入全是 MAIN_IDLE 装好的工作副本与 header：
    //   q_end 二选一（1 级）→ 24 位减法取符号（进位链）→ qp_rd_gen / rd_gen 的写使能，只在 MAIN_CLASSIFY 用。
    wire [23:0] dup_q_end    = dup_act ? dup_end : expected_psn;
    wire [23:0] dup_q_delta  = header.psn - dup_q_end;
    wire        dup_restart  = (DUP_RD_CEASE == 3) ? is_read_request : dup_q_delta[23];
    // 本重复请求之后的 PSN：READ 占 read_packet_count 个（与 fin_expected_psn 同一个量），其余 1 个。
    wire [23:0] dup_req_end  = header.psn + (is_read_request ? read_packet_count : 24'd1);
    // 复用判据（见「读响应窗口」）：重复 READ 的 PSN 落在本 QP 的窗口 [qlo, qhi) 里 = 请求方要的那一份还在排队。
    // qhi 就是工作副本 dup_end（从 CUR 组 RAM 装进来，重开一轮 / 延伸时同拍更新）。差值按 24 位模算：正常窗口（不到
    //   2^23 包）为正；窗口已关（qlo == qhi）为 0；qlo 漂到 qhi 之后为巨值——用最高位挡掉，不会误判成命中。
    wire [QP_LW-1:0] dup_rd_qp  = qp_index[QP_W-1:LANE_BITS];
    // qlo 用装载拍取好的工作副本 qlo_w（见 qp_rd_qlo 声明处），与 qp_rd_qlo[dup_rd_qp] 在 MAIN_CLASSIFY 逐位相同。
    wire [23:0]      rd_win_len = dup_end - qlo_w;
    wire [23:0]      rd_dup_dp  = header.psn - qlo_w;
    wire             rd_dup_hit = (DUP_RD_REUSE != 0) && (DUP_RD_CEASE != 0) && is_read_request &&
                                  !rd_win_len[23] && (rd_dup_dp < rd_win_len);
    // 装载那一沿数组上会落的 qlo 前移（与主块开头那句同条件，且打到本包 QP 上）
    wire             qlo_ld_bump = (DUP_RD_REUSE != 0) && out_rd_pkt_q && (out_rd_psn_q == qp_rd_qlo[out_rd_qp_q]) &&
                                   (out_rd_qp_q == qpd_idx);
    // synthesis translate_off
    always @(posedge clk) begin
        if (!rst && main_state == MAIN_CLASSIFY && qlo_w !== qp_rd_qlo[dup_rd_qp])
            $fatal(1, "roce_resp: MAIN_CLASSIFY 时 qlo 工作副本 %h 与 qp_rd_qlo[%0d] = %h 不同", qlo_w, dup_rd_qp, qp_rd_qlo[dup_rd_qp]);
    end
    // synthesis translate_on

    // ------------------------------------------------------------ 包尾的下一值（组合）
    // FINISH / ACK / WRITE_BACK 三态的输入全部来自工作副本和 header，彼此没有先后依赖，
    // 所以包尾那一拍就能把「写回 per-QP 数组 + 打 done + 回 ACK」一次算完（原来要 3 拍）。
    // 唯一例外是 SEND / 带 Imm 的消息末包：CQE 字段要寄存后才能发，那条路径仍走 FINISH → CQE → ACK
    // → WRITE_BACK（每消息一次，不值得合并）。
    wire        fin_ack          = !is_read_request && !is_ud_send &&
                                   (header.ack_request || is_message_end || ack_counter == 5'(ACK_EVERY - 1));
    wire        fin_send_response = fin_ack || is_read_request;
    wire        fin_need_cqe     = is_message_end && (is_send || is_write_with_immediate);
    // UD 无 PSN：包尾不推进 expected_psn（否则会与同 QP 上共用的 RC 序号串互相污染）。
    wire [23:0] fin_expected_psn = expected_psn + (is_ud_send ? 24'd0 :
                                   (is_read_request ? read_packet_count : 24'd1));
    wire [23:0] fin_msn          = msn + ((is_read_request || (is_message_end && !is_ud_send)) ? 24'd1 : 24'd0);
    // 读请求不参与 ACK 合并计数（原 FINISH 对读请求完全不碰 ack_counter）。
    wire [4:0]  fin_ack_counter  = is_read_request ? ack_counter : (fin_ack ? 5'd0 : ack_counter + 5'd1);
    wire [31:0] fin_cursor_remaining = is_send          ? cursor_remaining - {19'd0, header.payload_length} :
                                       is_write_first   ? header.reth_length - {19'd0, header.payload_length} :
                                       is_write         ? cursor_remaining - {19'd0, header.payload_length} :
                                                          cursor_remaining;
    wire [31:0] fin_cursor_offset    = is_send      ? cursor_offset + {19'd0, header.payload_length} :
                                       is_write_first ? header.reth_length : cursor_offset;
    wire [63:0] fin_cursor_address   = is_send            ? cursor_address + {51'd0, header.payload_length} :
                                       is_write_first     ? header.reth_virtual_address + {51'd0, header.payload_length} :
                                       is_write           ? cursor_address + {51'd0, header.payload_length} :
                                                            cursor_address;
    wire        fin_message_active   = is_send  ? (is_message_end ? 1'b0 : message_active) :
                                       is_write ? !is_message_end : message_active;
    // 首包（WRITE_ONLY / WRITE_FIRST）要把 rkey 记进 cursor_key，后续 continuation 包靠它继续翻译。
    // 漏了这一项会让首包之后所有包拿旧 key 去查表 → 翻译失败 → NAK_ACCESS → 对端重传 → 挂死。
    wire [31:0] fin_cursor_key       = is_write_first ? header.reth_rkey : cursor_key;

    // B6391：包尾快路径可以执行的条件。两个例外 —— 要发 CQE（字段必须先寄存）与上一包回包
    // 还占着 FIFO 入口 —— 仍走 MAIN_FINISH，那里可以原地等。其余情况末拍就直接收尾回 IDLE。
    wire        fin_fast_ready = !fin_need_cqe && !(fin_send_response && response_in_valid);
    // done 只在收尾那一拍置位、下一拍落下。B6392 起它在 WRITE_DATA 末拍与 MAIN_FINISH
    // 两条路径上都走 fin_fast_path，条件完全相同（都是"payload 末拍握手成功"），所以
    // 单拍包与多拍包看到的行为一致。
    //
    // B6391 第一版曾把 done 做成组合输出（`done = done_reg || fin_now || fin_fin`），
    // 其中 fin_now 用上一拍寄存的 dma_write_ready_q 来截断时序路径。**那版是错的**：
    // 单拍包（payload 只有一拍，perftest write_lat 的 2~128 B 全是）在 WRITE_DATA 的第一拍
    // dma_write_ready_q 还是 0（WRITE_REQUEST 期间尚未受理），fin_now 不成立，于是状态机
    // 走 fin_fast_path 回了 IDLE，而 done 一拍都没拉高 → disp.busy 永挂 → 对端超时重传耗尽。
    // 多拍包末拍前一拍 dma_write_ready 已是 1，所以 1 KB / 1 M 看不出问题，仿真门禁当时
    // 只跑了多拍用例也没拦住。现在 done 一律寄存，与状态机同拍同条件，单拍多拍语义一致，
    // 同时把 dma_write_ready 组合出来的长路径彻底切断（它直通 FIFO gray 指针比较）。
    reg         done_reg;
    assign      done = done_reg;
    // 写回每 QP 状态（ACK 组 / CUR 组整字进 RAM + rq_consumer / message_active）+ 打 done + 回 ACK。
    // WRITE_DATA 末拍与 MAIN_FINISH 共用同一段逻辑，避免两处副本日后各自漂移。
    // 全部是寄存器写，不影响同拍的组合判断；RAM 写口在下一拍落盘，透传逻辑保证紧接着的同 QP 装载看到新值。
    task automatic fin_fast_path;
        done_reg <= 1'b1;
        qpd_we <= 1'b1;
        qpd_wa <= qp_index[QP_W-1:LANE_BITS];
        qpd_wd_ack.expected_psn <= fin_expected_psn;  qpd_wd_ack.msn <= fin_msn;
        qpd_wd_ack.ack_counter <= fin_ack_counter;    qpd_wd_ack.nak_sent <= nak_sent;
        qpd_wd_ack.dup_act     <= (qsc_mid && !dup_wr_late) ? 1'b0 : dup_act;
        qpd_wd_ack.rdh_wp      <= (qsc_mid && !rdh_wr_late) ? '0    : rdh_wp;
        qpd_wd_ack.rdh_cnt     <= (qsc_mid && !rdh_wr_late) ? '0    : rdh_cnt;
        qpd_wd_cur.cursor_key  <= fin_cursor_key;     qpd_wd_cur.cursor_address <= fin_cursor_address;
        qpd_wd_cur.cursor_remaining <= fin_cursor_remaining; qpd_wd_cur.cursor_offset <= fin_cursor_offset;
        qpd_wd_cur.cursor_wqe_index <= cursor_wqe_index;     qpd_wd_cur.dup_end <= dup_end;
        // 走到这里的 READ 一定是受理成功、已在下面入队的（翻译失败的 READ 走 ACK / DRAIN，不经这里），
        //   窗口末端跟上它的跨度。连续受理时 dup_end 原本就等于 header.psn，这只是延伸；不连续时分类那一拍已把
        //   窗口从这条 READ 重新起算，这里给出的正是它的末端。窗口与队列里的条目一一对应，不会出现「窗口说有、
        //   队列里没有」而把重复请求吃掉。
        if (DUP_RD_REUSE != 0 && is_read_request) begin
            dup_end            <= dup_req_end;
            qpd_wd_cur.dup_end <= dup_req_end;
        end
        qp_rq_consumer[qp_index[QP_W-1:LANE_BITS]] <= rq_consumer;
        qp_message_active[qp_index[QP_W-1:LANE_BITS]] <= fin_message_active;
        if (fin_send_response) begin
            response_in_valid <= 1'b1;            // 条目字段见下面的 response_in 装载块
            if (syndrome == AETH_ACK) event_tx_ack <= !(is_read_request && !fin_ack);
            else                      event_tx_nak <= 1'b1;
        end
    endtask

    reg         payload_consumed;       // payload 已被收下
    reg         need_cqe, need_ack, need_error;
    reg  [7:0]  syndrome;
    reg  [23:0] ack_psn;
    reg  [7:0]  cqe_opcode, cqe_status;
    reg  [31:0] cqe_length;
    reg         need_rq_wqe;        // 本包需要取 RQ WQE
    reg  [3:0]  translate_access_main;
    reg  [31:0] translate_key_main;
    reg  [63:0] translate_address_main;
    reg  [12:0] translate_length_main;
    reg  [63:0] physical_address0, physical_page1;
    // SEND 的 RQ WQE 缓冲不足（MAIN_RQ_WAIT 命中那拍寄存，MAIN_TRANSLATE 里处理；每包在 MAIN_IDLE 装载时清）
    reg         send_len_err;
    // 翻译口 0（主状态机）
    assign translate_valid[0] = (main_state == MAIN_TRANSLATE) && !send_len_err;
    assign translate_key[31:0]  = translate_key_main;
    assign translate_virtual_address[63:0]   = translate_address_main;
    assign translate_length[12:0]  = translate_length_main;
    assign translate_access[3:0]   = translate_access_main;
    assign translate_protection_domain[15:0]   = qpc_pd(qp_context);

    assign dma_read_request_page1 = dma_read_request_address + 64'd4096;
    assign dma_read_request_length   = 13'd32;
    // 预取器独占读口：valid/地址来自预取环第 3 级（寄存器输出）。
    assign dma_read_request_valid   = pf_req_valid;
    assign dma_read_request_address = pf_req_addr;
    // **dma_read_ready 必须恒 1**：roce_dma_arb.sv 明确写了「某客户端不接收会堵住其后所有读数据」，
    // 而预取环随时可能在收返回，不能反压。
    assign dma_read_ready = 1'b1;                 // 取指数据只有一拍，状态机随时能收
    // B0123 时序：payload_forward / payload_drop 原来是 main_state 的组合译码，经 rx_payload_ready → u_disp →
    // RX payload skid 的 2305 位装载使能（B0122 core_clk 余量 0 的簇 A，u_req|state → u_pay_eng_skid 的同类环）。
    // 改成寄存的镜像位：payload_forward 只在进入 MAIN_WRITE_DATA（WRITE_REQUEST 握手那拍）置位、离开（末拍）与
    // 复位时清；payload_drain 在每个进入 MAIN_DRAIN 的转移处置位、离开 MAIN_DRAIN 与复位时清。
    // 下面的仿真断言逐拍核对它们分别等于 main_state == MAIN_WRITE_DATA / MAIN_DRAIN。
    reg    payload_forward;
    reg    payload_drain;
    wire   payload_drop   = payload_drain && !payload_consumed;   // 已收完就不能再接下一包的数据
    // synthesis translate_off
    always @(posedge clk) begin
        if (!rst && (payload_forward != (main_state == MAIN_WRITE_DATA)))
            $fatal(1, "roce_resp: payload_forward=%0d 与 main_state=%0d 不一致", payload_forward, main_state);
        if (!rst && (payload_drain != (main_state == MAIN_DRAIN)))
            $fatal(1, "roce_resp: payload_drain=%0d 与 main_state=%0d 不一致", payload_drain, main_state);
    end
    // synthesis translate_on
    assign dma_write_valid = payload_forward && rx_payload_valid;
    assign dma_write_data  = rx_payload_data;
    assign rx_payload_ready  = payload_forward ? dma_write_ready : payload_drop;

    // 回包条目 response_in 的字段（B0123 时序）：response_in_valid=0 时每拍跟着下一值装载，两个入队点
    // （fin_fast_path、MAIN_ACK）只置 valid。原来字段在入队那拍装载，WRITE_DATA 末拍的入队条件里有
    // dma_write_ready（u_arb 从 u_write_data_skid 的 skid_valid 组合出来），约 400 位的装载使能挂在这条握手上
    // （B0122 core_clk 余量 0 的路径之一：u_write_data_skid|skid_valid → u_resp|response_in.dqpn）。
    // 现在使能只看本地的 response_in_valid。等价性：入队只发生在 response_in_valid=0 的拍（快路径要求
    // !(fin_send_response && response_in_valid)，MAIN_ACK 要求 !response_in_valid），那拍装进来的值与原来逐位相同；
    // valid=1 期间保持到握手撤 valid；u_response_fifo 只在握手时采 s_axis_tdata，空闲时跟着变的值不可见。
    // 两个入队点只有 is_read / msn 不同：MAIN_ACK 用 need_ack 与自增前的 msn，快路径（WRITE_DATA 末拍 /
    // MAIN_FINISH）用 fin_ack 与 fin_msn，按 main_state 二选一。
    // 注意：MAIN_ACK 用自增前的 msn，与快路径的 fin_msn（已 +1）不一致。本端 roce_req 不读 msn，自环测不出差异；
    // 接 CX7 跑 SEND 混合流量时两条路径回的 AETH msn 不同，可能暴露，待统一。
    wire response_at_ack = (main_state == MAIN_ACK);
    wire response_lb_hit = LB_RESP_GATE && (qpc_dmac(qp_context) == local_mac) && (qpc_dip(qp_context) == local_ip);
    always @(posedge clk) begin
        if (!response_in_valid) begin
            response_in.qp_index        <= qp_index;
            response_in.is_read         <= is_read_request && !(response_at_ack ? need_ack : fin_ack);
            response_in.psn             <= ack_psn;
            response_in.syndrome        <= syndrome;
            response_in.msn             <= response_at_ack ? msn : fin_msn;
            // rdh_mid 只在 MAIN_DUP_RD 置（DUP_RD_MID = 1 且查到中途），每包 MAIN_CLASSIFY 清。
            response_in.rd_mid          <= response_at_ack && rdh_mid;
            response_in.virtual_address <= header.reth_virtual_address;
            response_in.rkey            <= header.reth_rkey;
            response_in.payload_length  <= header.reth_length;
            response_in.pmtu            <= qpc_pmtu(qp_context);
            response_in.pd              <= qpc_pd(qp_context);
            response_in.tos             <= qpc_tos(qp_context);
            response_in.ttl             <= qpc_ttl(qp_context);
            response_in.dmac            <= qpc_dmac(qp_context);
            response_in.dip             <= qpc_dip(qp_context);
            response_in.sport           <= qpc_sport(qp_context);
            response_in.dqpn            <= qpc_dqpn(qp_context);
            response_in.vlan_sb         <= qpc_vlan_sb(qp_context);
            // 重复 READ 开新一轮时 rd_gen 在 MAIN_CLASSIFY 已 +1，MAIN_ACK 入队那拍装进来的是新值。
            response_in.rd_gen          <= rd_gen;
            // 80 位等值（qp_context 寄存器 vs 准静态的本机 MAC / IP，3 级 LUT）直接进寄存器，与上面各字段并列。
            response_in_lb              <= response_lb_hit;
            // 本机目的的非 READ 条目、且该 QP 此刻在 lb FIFO 里没有条目 → lb ACK FIFO。三个因子各自 ≤ 3 级
            // （80 位等值；is_read 同上一行；lbq_nz 32 选 1），末级 1 个 LUT。
            response_in_ack             <= response_lb_hit && !(is_read_request && !(response_at_ack ? need_ack : fin_ack)) &&
                                           !lbq_nz[qp_index[QP_W-1:LANE_BITS]];
        end
    end

    // ------------------------------------------------------------ READ 历史
    // 写：MAIN_FINISH 受理新 READ 那一拍寄存写口（rdh_we_q / waddr / wdata），下一拍写进 RAM；同一 QP 的下一个包
    //   最早 3 拍后才可能在 MAIN_DUP_RD 给读地址，读不到旧值。写使能只挂 MAIN_FINISH，不挂 WRITE_DATA 末拍的 dma_write_ready 握手。
    // 读：MAIN_DUP_RD 逐拍给地址 {qp_index 局部号, rdh_k}；RAM 寄存读一拍、再寄存一拍（rdh_rd_q2），后面的减法从寄存器起。
    // 扫描流水（rdh_v 是逐级有效位）：
    //   给地址（rdh_k） → [0] rdh_rd_q → [1] rdh_rd_q2 = 该项 → [2] rdh_dp = 重复请求 PSN − 起始 PSN（24 位减，模 2^24）
    //   → [3] rdh_cov = rdh_dp < 包数（24 位比较）、rdh_mid_c = rdh_dp ≠ 0 → 命中则记 rdh_mid、去 MAIN_ACK。
    //   每级至多一条进位链，起点都是寄存器；main_state 只多吃 rdh_v / rdh_cov / (rdh_k == rdh_cnt) 几个寄存器输入。
    //   最多 8 项 + 5 拍；没命中（历史里没有覆盖这个 PSN 的 READ）首包回 FIRST（与改前相同）。
    (* ramstyle = "no_rw_check,m20k" *) reg [RDH_W-1:0] rdh_ram [LANE_QPS*RDH_N];
    reg                     rdh_we_q;
    reg  [QP_LW+RDH_AW-1:0] rdh_waddr_q;
    reg  [RDH_W-1:0]        rdh_wdata_q;
    reg  [RDH_AW:0]         rdh_k;            // 下一个要读的槽位（0..rdh_cnt）
    reg  [RDH_W-1:0]        rdh_rd_q, rdh_rd_q2;
    reg  [3:0]              rdh_v;
    reg  [23:0]             rdh_dp, rdh_npk_s;
    reg                     rdh_cov, rdh_mid_c;
    reg                     rdh_mid;           // 本包（重复 READ）查到原 READ、且 PSN 在它中间：首包回 MIDDLE / LAST
    always @(posedge clk) begin
        if (rdh_we_q) rdh_ram[rdh_waddr_q] <= rdh_wdata_q;
        rdh_rd_q  <= rdh_ram[{qp_index[QP_W-1:LANE_BITS], rdh_k[RDH_AW-1:0]}];
        rdh_rd_q2 <= rdh_rd_q;
    end

    always @(posedge clk) begin
        rx_header_ready       <= 1'b0;
        done_reg      <= 1'b0;
        rdh_we_q      <= 1'b0;
        qpd_we        <= 1'b0;   // 包尾写是单拍脉冲（fin_fast_path / MAIN_WRITE_BACK 那一拍）
        // 回包 FIFO 入口的握手统一在这里清：FINISH 快路径压进条目后立刻回 IDLE，
        // 没有状态能替它撤 valid，所以清除逻辑必须与本状态机无关。
        if (response_in_valid && response_in_ready) begin
            response_in_valid <= 1'b0;
            resp_pending      <= 1'b0;
            ack_enq           <= 1'b0;
        end
        qp_set_error_main_v    <= 1'b0;
        event_duplicate        <= 1'b0;
        event_sequence_error    <= 1'b0;
        event_tx_ack     <= 1'b0;
        event_tx_nak     <= 1'b0;
        event_rnr_nak    <= 1'b0;
        event_access_error <= 1'b0;
        event_drop       <= 1'b0;
        event_page_hit   <= 1'b0;
        event_page_miss  <= 1'b0;
        pf_resync_q      <= 1'b0;
        // 等待兜底：MAIN_RQ_WAIT 等待计时的递减放在这里（每拍一次，与 pf_hit 无关）。
        // 判定只看 rq_wait_tmr==0，不进 pf_hit 的组合路径：正常包 1..2 拍就命中，这拍数完全没参与判据。
        if (main_state == MAIN_RQ_WAIT && !pf_hit && (rq_wait_tmr != 13'd0))
            rq_wait_tmr <= rq_wait_tmr - 13'd1;
        // MPT 写作废页缓存：MR 注销/重注册后同一 VA+rkey 可能指向新物理页，旧映射必须丢弃。
        // qp_state_change 只在 QP 状态确实变化时打脉冲（reset→reset 不产生），单靠它不足以覆盖
        // 「同一 QP 上先注销再注册 MR」这种状态不变的情形，所以这里直接盯 MPT 表写。
        if (table_request && table_write_enable && table_select == TBL_MPT) begin
            page_valid      <= 1'b0;
            page_next_valid <= 1'b0;
            spage_valid      <= 1'b0;
            spage_next_valid <= 1'b0;
        end
        if (doorbell_rq_valid) qp_rq_producer[doorbell_data[QP_W-1:LANE_BITS]] <= doorbell_data[31:16];   // 门铃 [QP_W-1:0] = qp_idx
        // 状态变化事件已在文件前部解码成本 lane one-hot qsc_l（原来按 QP_NUM 展开、qp_owned 折掉非属主轮），
        // 这里只遍历本 lane 的 LANE_QPS 项，lq 每一轮是常量。不用 (1<<qp) 变址移位，也不做 32 项动态选路。
        for (int lq = 0; lq < LANE_QPS; lq++)
            if (qsc_l[lq]) begin
                if (qsc_clr_l[lq]) begin
                    qp_rq_producer[lq] <= 16'd0;
                    qp_rq_consumer[lq] <= 16'd0;
                    qp_message_active[lq] <= 1'b0;
                    // QP 重建保持：QP 重建后 qp_context 还是旧 QPC，先按住该 QP 的预取，等下一个
                    // MAIN_IDLE 把新 QPC 装进来再放开（那里清）。这是本寄存器唯一的驱动块。
                    qp_pf_hold[lq] <= 1'b1;
                end
                // ACK 组（expected_psn / msn / ack_counter / nak_sent / dup_act / rdh_wp / rdh_cnt）
                // 由 qsc_pend 在「每 QP 存储器端口」那里整体重写进 RAM（CUR 组 cursor_* / dup_end 保持）；
                // 原来这里逐字段写寄存器组，语义相同：ePSN 取同拍的 QPC 写入值，其余清 0。
                // q_end 随 ePSN 重装；READ 历史作废（ePSN 随 QPC 重装）。
                page_valid      <= 1'b0;
                page_next_valid <= 1'b0;
                spage_valid      <= 1'b0;
                spage_next_valid <= 1'b0;
            end
        // 包进行中同 QP 的 qsc：dup_act / rdh_* 的「包内写过没有」从这一拍重新算（本段在 case 之前，
        // 同拍 CLASSIFY / FINISH 的写在后、会把它盖成「写过」，与原来同沿赋值后写者赢一致）。
        if ((main_state != MAIN_IDLE) && qsc_cur_qp) begin
            qsc_mid     <= 1'b1;
            dup_wr_late <= 1'b0;
            rdh_wr_late <= 1'b0;
        end
        if (rst) begin
            main_state        <= MAIN_IDLE;
            payload_forward   <= 1'b0;
            payload_drain     <= 1'b0;
            send_len_err      <= 1'b0;
            dma_write_request_valid  <= 1'b0;
            cqe_valid   <= 1'b0;
            response_in_valid <= 1'b0;
            resp_pending      <= 1'b0;
            ack_enq           <= 1'b0;
            page_valid  <= 1'b0;      // 页缓存随复位清空
            page_next_valid  <= 1'b0;
            spage_valid      <= 1'b0;
            spage_next_valid <= 1'b0;
            acc_err_cnt <= 32'd0;     // access error 快照计数（B6433；快照本体 sticky，复位不动也行，但一并清掉更直观）
            dbg_access_shot <= '0;
            // 逐 QP 数组的复位挪到本块末尾，用本地副本 rst_qa（B0143，见下）。
            // QP 重建保持：复位后 qp_context 里没有本代任何 QPC（该寄存器不复位，是上一代的残值），
            // 全部按住；哪个 QP 来包，就在那次 MAIN_IDLE 装好新 QPC 的同一拍放开它。
            qp_pf_hold <= '1;
            // 等待兜底：等待计时只在**本块**驱动（预取器块只读）——多驱动是 Quartus 13264。
            rq_wait_tmr <= 13'd0;
            qlo_fix_v   <= 1'b0;
        end else begin
            // access error 快照的「已锁存」标志：软件写窗口基址或复位清；与 capture 在同一 always 块里，
            // capture 分支（MAIN_TRANSLATE_WAIT）后写，优先级更高。
            if (dbg_access_snapshot_clr) acc_err_seen <= 1'b0;
            // 上一拍真正发出去了一包读响应，且它的 PSN 正好是窗口下界 → 下界前移一格。
            //   按到达顺序发出时 qlo 一路跟着走，发到最后正好等于 qhi（窗口自然关闭）；乱序 / 补发的跨度不动 qlo。
            //   本语句在 case 之前：同拍的重开轮（下面写 qlo）与块尾 rst_qa 都覆盖它。
            if (DUP_RD_REUSE != 0 && out_rd_pkt_q && (out_rd_psn_q == qp_rd_qlo[out_rd_qp_q]))
                qp_rd_qlo[out_rd_qp_q] <= out_rd_psn_q + 24'd1;
            // 上一拍 MAIN_CLASSIFY 判出的 qlo 挪动（见 qlo_fix_v 声明处），写在输出侧前移之后、盖过它。
            if (DUP_RD_REUSE != 0 && qlo_fix_v)
                qp_rd_qlo[qlo_fix_qp] <= qlo_fix_psn;
            qlo_fix_v <= 1'b0;
            case (main_state)
            // QPC 读 roce_tbl 的 M20K 寄存读口（地址 = rx_header.qp_index，恒发），装载拆成
            // 「命中就直接装 / 未命中先 MAIN_LOAD 一拍」两条路：
            //   qpc_hit = 读口数据就是本包 QP 且读那一沿没有 QPC 写入。头部从到达起一直保持
            //   valid 到被受理，地址提前一拍就发出去，所以稳态下 qpc_hit 恒成立，**仍是一拍装载**，
            //   与原来「IDLE 与 LOAD 合并」的拍数完全相同。
            //   代价（必须实测的那 1 拍）：头部**刚到达**的那一拍（上一拍总线上的 qp_index 还是
            //   别人）、或读那一沿正好有主机 QPC 写入时，多停一拍 MAIN_LOAD 重读。1024 B 包每包
            //   固定开销原先约 1 拍（≈6%），若每包都吃到这一拍会变成 2 拍。本改动实测：
            //   test_resp_profile 串行开销与改动前相同。
            // 原来的注释（保留作历史）：IDLE 与 LOAD 合并，省下的 1 拍在 1024 B 包上约占每包固定开销的 6%。
            MAIN_IDLE, MAIN_LOAD: if (rx_header_valid && !rx_header_ready && !(qpc_hit && qpd_hit)) begin
                        main_state   <= MAIN_LOAD;         // 预读未命中（QPC 或每 QP 状态）：读口下一拍就是这个 QP
                    end else if (rx_header_valid && !rx_header_ready) begin
                        rx_header_ready <= 1'b1;
                        header       <= rx_header;
                        qp_index      <= rx_header.qp_index;
                        qp_context    <= {qpc_rd_data, rx_state_l};   // 本 lane 向量 + 属主判定（见 rx_state_l）
                        // QP 重建保持：这一拍之后 qp_context 就是新 QPC 了，该 QP 的预取保持放开。
                        // （保持位只由本 lane 的属主轮置起，这里按 qp_index 的 lane 局部号清。）
                        qp_pf_hold[rx_header.qp_index[QP_W-1:LANE_BITS]] <= 1'b0;
                        // B6441：同一拍把 path_mtu 也装上（纯函数，与现算逐位等价，不加拍）
                        // **位偏移必须自己补**：qpc_rd_data 是 [508:0]，即 QPC 的 [511:3]（低 3 位 state
                        // 走另一条线，见上一行的拼接）。直接传给 qpc_xxx() 会被右对齐零扩展到 512 位，
                        // PMTU 取到的就是 QPC[8:6]（scq 的低位）而不是 QPC[5:3]——2026-11-14 凌晨
                        // 就是这么写错一版，导致所有多包 WRITE 报 REM_ACCESS_ERR（st=9）。
                        pmtu_code_q   <= qpc_pmtu({qpc_rd_data, 3'd0});
                        path_mtu_q    <= pmtu_bytes(qpc_pmtu({qpc_rd_data, 3'd0}));
                        // 每 QP 状态从 M20K 的工作字装（qpd_load_* 已含包尾写 / qsc 的透传）。
                        // 索引取 rx_header.qp_index 的 lane 局部位（qp_index 寄存器这一拍才装载，还不能用）。
                        expected_psn <= qpd_load_ack.expected_psn;  msn <= qpd_load_ack.msn;  ack_counter <= qpd_load_ack.ack_counter;
                        nak_sent <= qpd_load_ack.nak_sent;   rq_consumer <= qp_rq_consumer[qpd_idx]; message_active <= qp_message_active[qpd_idx];
                        cursor_key <= qpd_load_cur.cursor_key;  cursor_address <= qpd_load_cur.cursor_address;  cursor_remaining <= qpd_load_cur.cursor_remaining;
                        cursor_offset <= qpd_load_cur.cursor_offset;  cursor_wqe_index <= qpd_load_cur.cursor_wqe_index;
                        rd_gen  <= qp_rd_gen[qpd_idx];  dup_act <= qpd_load_ack.dup_act;
                        qlo_w   <= rst_qa ? 24'd0 : (qlo_ld_bump ? out_rd_psn_q + 24'd1 : qp_rd_qlo[qpd_idx]);
                        dup_end <= qpd_load_cur.dup_end;
                        rdh_wp  <= qpd_load_ack.rdh_wp;  rdh_cnt <= qpd_load_ack.rdh_cnt;
                        // 同拍来同 QP 的 qsc：RAM 这一沿被清 0，而工作副本读到的是清之前的旧值——
                        // 包尾写回时 dup_act / rdh_* 要按 qsc 的结果清掉（见 qsc_mid 声明处）。
                        qsc_mid     <= qsc_here && (qsc_qp == rx_header.qp_index[QP_W-1:LANE_BITS]);
                        dup_wr_late <= 1'b0;  rdh_wr_late <= 1'b0;
                        payload_consumed <= (rx_header.payload_length == 13'd0);
                        need_cqe <= 1'b0; need_ack <= 1'b0; need_error <= 1'b0; need_rq_wqe <= 1'b0;
                        send_len_err <= 1'b0;
                        main_state   <= MAIN_CLASSIFY;
                    end else begin
                        main_state   <= MAIN_IDLE;
                    end
            MAIN_CLASSIFY: begin
                syndrome     <= AETH_ACK;
                ack_psn <= header.psn;
                rdh_mid      <= 1'b0;                // 每包清，只有重复 READ 在 MAIN_DUP_RD 里置
                if (header.bad || !header.qp_valid || !qp_state_ok || !is_request) begin
                    event_drop <= 1'b1;
                    main_state      <= MAIN_DRAIN;
                    payload_drain   <= 1'b1;
                end else if (psn_delta != 24'd0 && psn_delta[23]) begin          // 重复包
                    event_duplicate <= 1'b1;
                    if (rd_dup_hit) begin
                        // 这一份还在排队（窗口 [qlo, qhi) 里）、迟早会按原顺序发出去——不再入队第二份、不换读响应
                        //   代号、不作废任何条目、不回 ACK，直接收尾。请求方的超时补发 / 完整一轮重发命中排队条目时
                        //   都走这里，整批在排队的响应不会被作废（板上 16 QP × 1 MiB 丢整条消息的那一环）。
                        // 不更新 dup_end / qlo：窗口保持原样，同一 PSN 的连续几个重复请求都还能命中。
                        // dup_act / dup_wr_late 也不动：本轮标记与包尾写回照原样。
                        done_reg    <= 1'b1;
                        main_state  <= MAIN_WRITE_BACK;
                    end else begin
                    // 记本轮队尾；早于队尾 = 新一轮重发，读响应代号 +1（数组直接写，输出状态机隔一拍就看得到）。
                    // rd_gen 工作副本同拍 +1，MAIN_ACK 入队的条目带新代号。
                    if (DUP_RD_CEASE != 0) begin
                        dup_act <= 1'b1;        // 工作副本：与原来写数组同时机，包尾随整字写回 RAM
                        dup_end <= dup_req_end;
                        dup_wr_late <= 1'b1;    // 本拍写 dup_act：同拍的 qsc 让位（见 qsc_mid 声明处）
                        if (dup_restart) begin
                            qp_rd_gen[qp_index[QP_W-1:LANE_BITS]] <= rd_gen + 1'b1;
                            rd_gen                                <= rd_gen + 1'b1;
                            // 新一轮的窗口 = [本请求 PSN, 本请求 PSN + 包数)。qhi 走 dup_end（上面已写）。
                            //   在 qlo 之前的条目（起点更早、请求方还在等的）不归这个窗口，由一个更早的 qstart 保护。
                            qp_rd_qlo[qp_index[QP_W-1:LANE_BITS]]   <= header.psn;
                            qp_rd_start[qp_index[QP_W-1:LANE_BITS]] <= header.psn;
                        end
                        // 窗口 [qlo, qhi) 只能盖住「会发出读响应」的 PSN（见 qlo_fix_v 声明处）：这两种重复请求要把 qlo 挪开，
                        //   打一拍后写（下一拍在主块开头落到数组上，盖过上面重开轮写的 qlo；qstart 照上面写）。
                        //   只读 dup_end / dup_restart，不改它们的输入锥。
                        if (DUP_RD_REUSE != 0 && (!is_read_request || (!dup_restart && header.psn != dup_end))) begin
                            qlo_fix_v   <= 1'b1;
                            qlo_fix_qp  <= dup_rd_qp;
                            qlo_fix_psn <= is_read_request ? header.psn : header.psn + 24'd1;
                        end
                    end
                    if (is_read_request) begin
                        // 重新执行 READ。先查 READ 历史判是不是中途重发（MAIN_DUP_RD），再入队。
                        main_state <= (DUP_RD_MID != 0) ? MAIN_DUP_RD : MAIN_ACK;
                        rdh_k      <= '0;
                        rdh_v      <= '0;
                    end else begin
                        need_ack  <= 1'b1;
                        ack_psn <= expected_psn - 24'd1;
                        main_state      <= MAIN_ACK;
                    end
                    end
                end else if (psn_delta != 24'd0) begin                       // 超前：NAK 一次
                    event_sequence_error <= 1'b1;
                    if (!nak_sent) begin
                        nak_sent    <= 1'b1;
                        need_ack  <= 1'b1;
                        syndrome     <= AETH_NAK_SEQ;
                        ack_psn <= expected_psn;
                        main_state      <= MAIN_ACK;
                    end else begin
                        main_state <= MAIN_DRAIN;
                        payload_drain <= 1'b1;
                    end
                end else begin
                    nak_sent <= 1'b0;
                    // 按 ePSN 来的请求（新请求）结束重发轮，q_end 回到 ePSN。只在确有变化时写，UD 的 delta 恒 0 也走这里，无害。
                    if (DUP_RD_CEASE != 0 && dup_act) dup_act <= 1'b0;
                    dup_wr_late <= 1'b1;    // 本拍写 dup_act（无论置 1 还是清 0）：同拍的 qsc 让位
                    // 新请求（PSN == ePSN）对窗口的影响。
                    //   READ 的起点正好接在 dup_end 上：真的连续，窗口在包尾延伸（见 fin_fast_path），这里不动。
                    //   READ 的起点不在 dup_end 上：中间夹过 SEND / WRITE 或被作废的跨度，窗口从这条 READ 重新起算
                    //     （不这样，旧窗口的 qlo 再也等不到同 PSN 的发出脉冲，窗口就永久挂住、复用对这条 QP 失效）。
                    //     qstart 同写：新窗口之前的条目不是这一轮要作废的（这里也不换代）。
                    //   非 READ（SEND / WRITE）：READ 跨度到此为止，窗口关掉（qlo = qhi）。
                    if (DUP_RD_REUSE != 0) begin
                        if (is_read_request) begin
                            if (header.psn != dup_end) begin
                                qp_rd_qlo[dup_rd_qp]   <= header.psn;
                                qp_rd_start[dup_rd_qp] <= header.psn;
                            end
                        end else if (qlo_w != dup_end)
                            qp_rd_qlo[dup_rd_qp] <= dup_end;
                    end
                    if (!length_ok && !is_read_request) begin
                        need_error <= 1'b1; need_ack <= 1'b1; syndrome <= AETH_NAK_INV;
                        main_state <= MAIN_ACK;
                    end else if (is_send && !message_active) begin
                        if (!is_send_first) begin
                            need_error <= 1'b1; need_ack <= 1'b1; syndrome <= AETH_NAK_INV;
                            main_state <= MAIN_ACK;
                        end else if (rq_is_empty) begin
                            // UD 没有 RNR 语义（对端不会重传）：RQ 空时静默丢包，不回首包 RNR_NAK。
                            // 回 NAK 反而会让对端把一条「不可靠」报文当可靠报文处理。
                            if (is_ud_send) begin
                                event_drop <= 1'b1;
                                main_state <= MAIN_DRAIN;
                                payload_drain <= 1'b1;
                            end else begin
                                event_rnr_nak <= 1'b1;
                                need_ack <= 1'b1; syndrome <= AETH_RNR_NAK | {3'd0, qpc_min_rnr(qp_context)};
                                main_state <= MAIN_ACK;
                            end
                        end else
                            main_state <= MAIN_RQ_FETCH;
                    end else if (is_send) begin
                        if (is_ud_send) begin
                            // UD 的 message_active 应该恒 0（每包都是一条完整消息）。真走到这里说明
                            // 同一 QP 上还有 RC 的 SEND 消息未收完——不报错、不毁 QP，静默丢这一包。
                            event_drop <= 1'b1;
                            main_state <= MAIN_DRAIN;
                            payload_drain <= 1'b1;
                        end else if (is_send_first || {19'd0, header.payload_length} > cursor_remaining) begin
                            need_error <= 1'b1; need_ack <= 1'b1; syndrome <= AETH_NAK_INV;
                            main_state <= MAIN_ACK;
                        end else if (spage_hit) begin
                            // B0125：SEND 续包命中页缓存，动作与下面 WRITE 的 page_hit 分支逐项相同
                            // （请求 valid / 地址当拍置起，physical_address0 / page1 一起写，偏移取 cursor_address[11:0]）。
                            // PAGE_HIT / PAGE_MISS 从 B0125 起也统计 SEND 续包。
                            event_page_hit            <= 1'b1;
                            physical_address0         <= {spage_hit_pa0_base, cursor_address[11:0]};
                            physical_page1            <= {spage_hit_pa1_base, 12'd0};
                            dma_write_request_valid   <= 1'b1;
                            dma_write_request_address <= {spage_hit_pa0_base, cursor_address[11:0]};
                            dma_write_request_page1   <= {spage_hit_pa1_base, 12'd0};
                            dma_write_request_length  <= header.payload_length;
                            main_state <= MAIN_WRITE_REQUEST;
                        end else begin
                            translate_key_main <= cursor_key; translate_address_main <= cursor_address; translate_length_main <= header.payload_length;
                            translate_access_main <= ACC_LOCAL_WRITE;
                            event_page_miss <= (header.payload_length != 13'd0);
                            main_state <= MAIN_TRANSLATE;
                        end
                    end else if (is_write_first || is_write_continue) begin
                        if (is_write_continue && (!message_active || {19'd0, header.payload_length} > cursor_remaining)) begin
                            need_error <= 1'b1; need_ack <= 1'b1; syndrome <= AETH_NAK_INV;
                            main_state <= MAIN_ACK;
                        end else if (is_write_first && ({19'd0, header.payload_length} > header.reth_length ||
                                               (opcode == OP_WRITE_ONLY || opcode == OP_WRITE_ONLY_IMM) &&
                                               {19'd0, header.payload_length} != header.reth_length)) begin
                            need_error <= 1'b1; need_ack <= 1'b1; syndrome <= AETH_NAK_INV;
                            main_state <= MAIN_ACK;
                        end else if (is_write_with_immediate && rq_is_empty) begin
                            event_rnr_nak <= 1'b1;
                            need_ack <= 1'b1; syndrome <= AETH_RNR_NAK | {3'd0, qpc_min_rnr(qp_context)};
                            main_state <= MAIN_ACK;
                        end else if (page_hit) begin
                            // 页缓存命中：同 key、同 4 KB 页的 WRITE 包（B6390 起含首包），映射必然相同。
                            // 直接拼出物理地址并跳过 MAIN_TRANSLATE + MAIN_TRANSLATE_WAIT 共 5 拍。
                            // pa1 用缓存里 page1 的基址，与翻译表输出的 {page1[63:12], 12'd0} 同构，
                            // 保证跨 4 KB 边界的包仍能正确写到下一页。
                            //
                            // 请求 valid 与地址在这里就置起来（与 TRANSLATE_WAIT 里的翻译路径同样做法）：
                            // 否则进 MAIN_WRITE_REQUEST 时 valid 还是 0，要多花一拍才拉起，
                            // 会把刚省下的翻译拍数吐回去（仿真实测 WRITE_REQUEST 1.00 → 1.73）。
                            //
                            // physical_address0/page1 也必须一起写：MAIN_WRITE_REQUEST 在握手未完成时
                            // 会用这两个寄存器**重新驱动** dma_write_request_*。只写 dma_write_request_*
                            // 的话，ready 晚一拍就会把地址覆盖成上一包的旧值（写错内存）。
                            //
                            // 偏移取 page_cmp_va[11:0] 而不是 cursor_address[11:0]：首包的 cursor 还是
                            // 上一消息的残值，用它会写错页内偏移。
                            event_page_hit            <= 1'b1;
                            physical_address0         <= {page_hit_pa0_base, page_cmp_va[11:0]};
                            physical_page1            <= {page_hit_pa1_base, 12'd0};
                            dma_write_request_valid   <= 1'b1;
                            dma_write_request_address <= {page_hit_pa0_base, page_cmp_va[11:0]};
                            dma_write_request_page1   <= {page_hit_pa1_base, 12'd0};
                            dma_write_request_length  <= header.payload_length;
                            main_state <= MAIN_WRITE_REQUEST;
                        end else begin
                            translate_key_main <= is_write_first ? header.reth_rkey : cursor_key;
                            translate_address_main  <= is_write_first ? header.reth_virtual_address   : cursor_address;
                            translate_length_main <= header.payload_length;
                            translate_access_main <= ACC_REMOTE_WRITE;
                            need_rq_wqe  <= is_write_with_immediate;
                            event_page_miss <= (header.payload_length != 13'd0); // 零长度包不计 miss：它根本没走缓存路径
                            main_state       <= is_write_with_immediate ? MAIN_RQ_FETCH : MAIN_TRANSLATE;
                        end
                    end else begin                                       // READ 请求
                        translate_key_main <= header.reth_rkey; translate_address_main <= header.reth_virtual_address; translate_length_main <= 13'd0;
                        translate_access_main <= ACC_REMOTE_READ;
                        main_state <= MAIN_TRANSLATE;
                    end
                end
            end
            MAIN_RQ_FETCH:  begin
                       // B6460：取指不再现发 DMA 读，改成「拉槽位 + 下一拍等标签命中」。
                       // 保留这个状态编码（roce_debug / yuancli 的译码表不挪位）。
                       pf_rd_addr <= {qp_pf_ring[pf_q], rq_consumer[PF_AW-1:0]};
                       rq_wait_tmr <= 13'(RQ_WAIT_TMO_CYCLES);      // 等待兜底：进入等待前装计时
                       main_state <= MAIN_RQ_WAIT;
                   end
            MAIN_RQ_WAIT: begin
                       // 每拍重发读口地址：槽位被预取器补上后，下一拍自然命中（冷启动多 1 拍）。
                       pf_rd_addr <= {qp_pf_ring[pf_q], rq_consumer[PF_AW-1:0]};
                       if (pf_hit) begin
                       rq_wait_tmr <= 13'(RQ_WAIT_TMO_CYCLES);
                       cursor_wqe_index <= rq_consumer;
                       rq_consumer <= rq_consumer + 16'd1;
                       // B0118 时序：pf_rd_data 是 M20K 输出，原来它同时进 16 位标签比较（pf_hit）和
                       // 32 位长度比较，两者一起选 main_state（6 级，−0.083）。长度不足（LOCAL_LEN_ERR）
                       // 改成先寄存 send_len_err、命中后一律进 MAIN_TRANSLATE，在那里不发翻译、转 MAIN_CQE。
                       // 正常包拍数不变；只有长度出错的包多 1 拍。
                       if (is_send) begin
                           message_active <= 1'b1;
                           cursor_key <= pf_rd_data[31:0];
                           cursor_address  <= pf_rd_data[95:32];
                           cursor_remaining <= pf_rd_data[127:96];
                           cursor_offset <= 32'd0;
                           send_len_err <= ({19'd0, header.payload_length} > pf_rd_data[127:96]);
                           translate_key_main <= pf_rd_data[31:0]; translate_address_main <= pf_rd_data[95:32];
                           translate_length_main <= header.payload_length; translate_access_main <= ACC_LOCAL_WRITE;
                       end
                       main_state <= MAIN_TRANSLATE;                                      // WRITE w/ Imm：只占 RQ 槽
                       end else if (rq_wait_tmr == 13'd0) begin
                           // 等待兜底：4096 拍还没等到这一格。预取环的记账已经不可信（该格若真的
                           // 已发射但返回被吞，它永远不会再被补），按丢包处理：不推进 rq_consumer、
                           // 不产生 CQE，本包数据在 DRAIN 里丢掉。RC 的对端会因为缺 PSN 重传，UD 直接丢。
                           // 不做的事件：不置 QP 错误（一个坏格不该毁 QP，与 UD 错误路径的口径一致）。
                           // 重同步：预取环的记账已经不可信（该格若已发射但返回被吞，永远不会再补），
                           // 只丢这一包的话后续每包都要再等 4096 拍，而主状态机由 32 个 QP 共享，
                           // 对端持续打这个坏 QP 会把整条 lane 压到 ~61 kpps。所以这里把该 QP 的
                           // 发射下标退回已提交的 consumer、清掉它的槽位、翻代吞掉在途返回——
                           // 代价从「永久 16 us/包」变成一次性，下一包按新路径重取。
                           // 计数口径：event_drop 进 CNT_RX_BAD_QP（roce_top 里 EV_BAD 的硬件计数器），
                           // 该计数器是全部 bad 包的合并，只有窗口内无其它丢包时才可近似当作超时次数。
                           // 没有单独新增 CNT 编号——那要同步改 rdmasw/include/yuanrdma_hw.h 的
                           // enum ynrdma_cnt（软件 ABI）。
                           event_drop     <= 1'b1;
                           pf_resync_q    <= 1'b1;
                           pf_resync_qp   <= pf_q;
                           main_state <= MAIN_DRAIN;
                           payload_drain <= 1'b1;
                       end
                   end
            MAIN_TRANSLATE:  if (send_len_err) begin
                       // SEND 的 RQ WQE 缓冲不够（MAIN_RQ_WAIT 里寄存的判定）：不发翻译，报 LOCAL_LEN_ERR。
                       need_cqe <= 1'b1; cqe_opcode <= WC_RECV; cqe_status <= WCS_LOC_LEN_ERR;
                       cqe_length <= 32'd0;
                       /* UD 没有 ACK/NAK 语义（IBTA §9.8.5）：出错只报本地 CQE，
                        * 不能回线上 NAK，否则对端会收到一个不该存在的 ACK/Nak。 */
                       if (!is_ud_send) begin
                           need_error <= 1'b1; need_ack <= 1'b1; syndrome <= AETH_NAK_INV;
                       end
                       main_state <= MAIN_CQE;
                   end else if (translate_ready[0]) main_state <= MAIN_TRANSLATE_WAIT;
            MAIN_TRANSLATE_WAIT: if (translate_response[0]) begin
                       physical_address0 <= translate_physical_address0;
                       physical_page1 <= translate_physical_page1;
                       if (translate_error) begin
                           event_access_error <= 1'b1;
                           acc_err_cnt <= acc_err_cnt + 32'd1;
                           if (!acc_err_seen) begin
                               acc_err_seen <= 1'b1;
                               // 布局与 QP 数无关。原来 [19:13] 放 QP_W'(qp_index)，QP_W 变大后其上所有字段
                               // 跟着上移；现在 [19:13] 固定放 qp_index[6:0]。
                               // 目标 QP 65536（QP_W=16）：完整下标拆成四段拼，
                               //   {[223:216] = qp[16:9], dw0[21:20] = qp[8:7], dw0[19:13] = qp[6:0]}，共 17 位，最高位恒 0。
                               // dw0[21:20] 原来是恒 0 的保留位（opcode[7:0]/bad/qp_valid 之后的 2'd0），借来放 qp[8:7]，位置不变、旧值仍是 0。
                               // 128 QP 时 qp[16:9] 与 dw0[21:20] 全是 0，与改前逐位相同。软件解析：qp = {shot[223:216] 低 8 位, dw0[21:20], dw0[19:13]}。
                               dbg_access_shot <= {8'(qp_index >> 9), cursor_remaining, cursor_offset,
                                                 {translate_length_main, 3'd0, rq_consumer},
                                                 translate_address_main[31:0], translate_key_main, header.psn,
                                                 {header.opcode, header.bad, header.qp_valid, 2'(qp_index >> 7), 7'(qp_index),
                                                  header.payload_length}};
                           end
                           /* 同上（UD 无 ACK/NAK 语义）：翻译失败只报 CQE，不回 NAK。 */
                           if (!is_ud_send) begin
                               need_error <= 1'b1; need_ack <= 1'b1; syndrome <= AETH_NAK_ACCESS;
                           end
                           if (is_send) begin
                               need_cqe <= 1'b1; cqe_opcode <= WC_RECV; cqe_status <= WCS_LOC_PROT_ERR;
                               cqe_length <= 32'd0;
                               main_state <= MAIN_CQE;
                           end else
                               main_state <= MAIN_ACK;
                       end else if (header.payload_length != 13'd0 && !is_read_request) begin
                           // 写请求与翻译结果同拍发出：地址直接取翻译输出，不再等 physical_address0
                           // 寄存一拍。MAIN_WRITE_REQUEST 只需等 ready 并撤 valid，省 1 拍。
                           dma_write_request_valid <= 1'b1;
                           dma_write_request_address  <= translate_physical_address0;
                           dma_write_request_page1 <= translate_physical_page1;
                           dma_write_request_length   <= header.payload_length;
                           // 填充页缓存，供本消息后续 continuation 包直接命中。
                           // 只对远端写（WRITE）填：SEND 走同一分支但用 ACC_LOCAL_WRITE，
                           // 访问类型不同，混进缓存会让 WRITE 绕过应有的权限语义。
                           if (!is_send) begin
                               page_valid     <= 1'b1;
                               page_key       <= translate_key_main;
                               page_pd        <= qpc_pd(qp_context);   // 命中时要用它挡跨 PD 访问
                               page_va_base   <= translate_address_main[63:12];
                               page_pa0_base  <= translate_physical_address0[63:12];
                               page_pa1_base  <= translate_physical_page1[63:12];
                               // 下一页缓存项：同一 key/PD，VA = 本页 + 1，物理基址就是本页的 page1。
                               // 表里已经把 next page 算好了，这里直接捡现成的，不需要额外翻译。
                               page_next_valid    <= 1'b1;
                               page_next_pa0_base <= translate_physical_page1[63:12];
                           end else if (!is_ud_send) begin
                               // B0125：RC SEND 填 SEND 项（首包取 RQ WQE 后的翻译也填，第二包起就能命中）。
                               spage_valid         <= 1'b1;
                               spage_key           <= translate_key_main;
                               spage_pd            <= qpc_pd(qp_context);
                               spage_va_base       <= translate_address_main[63:12];
                               spage_va_next       <= translate_address_main[63:12] + 52'd1;
                               spage_pa0_base      <= translate_physical_address0[63:12];
                               spage_pa1_base      <= translate_physical_page1[63:12];
                               spage_next_valid    <= 1'b1;
                               spage_next_pa0_base <= translate_physical_page1[63:12];
                           end
                           main_state <= MAIN_WRITE_REQUEST;
                       end else
                           main_state <= MAIN_FINISH;
                   end
            MAIN_WRITE_REQUEST:  begin
                       dma_write_request_valid <= 1'b1;
                       dma_write_request_address  <= physical_address0;
                       dma_write_request_page1 <= physical_page1;
                       dma_write_request_length   <= header.payload_length;
                       if (dma_write_request_valid && dma_write_request_ready) begin
                           dma_write_request_valid <= 1'b0;
                           main_state       <= MAIN_WRITE_DATA;
                           payload_forward  <= 1'b1;
                       end
                   end
            // B6391：快路径与末拍 payload 合并。fin_* 全部由 header 与工作副本组合得出，
            // 在 WRITE_DATA 期间就已有效，所以末拍这一拍就能把「写回 per-QP 数组 + 打 done
            // + 回 ACK」做完直接回 IDLE，不必先进 FINISH 再等一拍。省下的这 1 拍正好落在
            // 包间空档上（B6390 实测每包 15.000 拍里有 4 拍是 resp 空转）。
            // 两个例外仍进 FINISH：需要发 CQE（字段要先寄存）与上一包回包还占着 FIFO 入口。
            MAIN_WRITE_DATA:  if (rx_payload_valid && dma_write_ready && rx_payload_last) begin
                       payload_consumed <= 1'b1;
                       payload_forward  <= 1'b0;
                       if (fin_fast_ready) begin
                           fin_fast_path;
                           main_state <= MAIN_IDLE;
                       end else
                           main_state <= MAIN_FINISH;
                   end
            MAIN_FINISH: begin
                // 只有 fin_fast_ready 不成立的两种情况才进这里：要发 CQE（字段必须先寄存），
                // 或上一包回包还占着 response_in。走到末尾那个 else 时条件已经满足，
                // 仍复用 fin_fast_path，与 WRITE_DATA 末拍的语义完全一致。
                // 注意 working copy（cursor_*、expected_psn 等）在这些分支里不再更新——下一包的 MAIN_IDLE
                // 全部从 per-QP 数组重新装载，所以直接写数组与写副本再转存等价。
                if (fin_need_cqe) begin
                    // 慢路径：SEND / WRITE_IMM 末包要发 CQE，CQE 字段必须先寄存一拍，仍走 CQE→ACK→WRITE_BACK。
                    if (is_send) begin
                        cursor_remaining <= fin_cursor_remaining;
                        cursor_offset <= fin_cursor_offset;
                        cursor_address  <= fin_cursor_address;
                        need_cqe  <= 1'b1;
                        cqe_opcode  <= WC_RECV;
                        cqe_status  <= WCS_SUCCESS;
                        cqe_length <= fin_cursor_offset;
                    end else begin
                        // LAST_IMM 不改 cursor_key（与合并前一致），ONLY_IMM（is_write_first）才记 rkey
                        cursor_key <= fin_cursor_key;
                        cursor_address  <= fin_cursor_address;
                        cursor_remaining <= fin_cursor_remaining;
                        // LAST_IMM 不改 cursor_offset（与合并前一致），ONLY_IMM 置为 reth_length
                        cursor_offset <= fin_cursor_offset;
                        need_cqe  <= 1'b1;
                        cqe_opcode  <= WC_RECV_RDMA_IMM;
                        cqe_status  <= WCS_SUCCESS;
                        cqe_length <= is_write_first ? header.reth_length : cursor_offset;
                    end
                    message_active <= fin_message_active;
                    expected_psn <= is_read_request ? fin_expected_psn : expected_psn + 24'd1;
                    msn <= is_read_request ? msn + 24'd1 : (is_message_end ? msn + 24'd1 : msn);
                    if (fin_ack) begin need_ack <= 1'b1; ack_counter <= 5'd0; end
                    else ack_counter <= ack_counter + 5'd1;
                    main_state <= MAIN_CQE;
                end else if (fin_send_response && response_in_valid) begin
                    // 上一包的回包还占着 FIFO 入口：原地等位置，不更新任何状态。
                    // 工作副本不动，等下一拍 response_in_valid 落下后再走快路径，重算结果相同（幂等）。
                    // 不能转去 MAIN_ACK——那里分不清"在途的旧回包"和"本包的回包"。
                    main_state <= MAIN_FINISH;
                end else begin
                    fin_fast_path;
                    // 新 READ 记进 READ 历史。新 READ 一定从这里收尾（TRANSLATE_WAIT → MAIN_FINISH），
                    //   WRITE_DATA 末拍的快路径没有 READ，所以写使能不挂 dma_write_ready。
                    if (DUP_RD_MID != 0 && is_read_request) begin
                        rdh_we_q    <= 1'b1;
                        rdh_waddr_q <= {qp_index[QP_W-1:LANE_BITS], rdh_wp};
                        rdh_wdata_q <= {header.psn, read_packet_count};
                        rdh_wp  <= rdh_wp + 1'b1;
                        rdh_cnt <= rdh_cnt + {{RDH_AW{1'b0}}, !rdh_cnt[RDH_AW]};
                        // 同一拍把包尾写字的这两个字段改成前进后的值（原来直接写数组，RAM 也在这一沿落盘）
                        qpd_wd_ack.rdh_wp  <= rdh_wp + 1'b1;
                        qpd_wd_ack.rdh_cnt <= rdh_cnt + {{RDH_AW{1'b0}}, !rdh_cnt[RDH_AW]};
                        rdh_wr_late <= 1'b1;    // 本拍写 rdh_*：同拍的 qsc 让位（见 qsc_mid 声明处）
                    end
                    main_state <= MAIN_IDLE;
                end
            end
            MAIN_CQE: begin
                cqe_valid <= 1'b1;
                cqe_cq_index    <= qpc_rcq(qp_context);
                // dw4[24:0] = {src_qp_valid, src_qp[23:0]}：UD recv 时填 DETH 源 QPN；RC 时全 0。
                // UD 接收（2026-11-27）：dw0[19] = ipv4_valid，dw5..dw7 带收到的 IPv4 头信息——
                //   dw5 = 源 IP、dw6 = 目的 IP（rx_front 只收目的 IP == local_ip 的帧，直接用 local_ip），
                //   两者都是「网络序字节 0..3 放 [7:0]..[31:24]」（与 CSR IPV4 同口径，主机内存里就是网络序）；
                //   dw7 = {16'd0, TOS, TTL}。
                // 为什么要：RoCEv2 线上没有 GRH，IB 语义下带 IBV_WC_GRH 的 UD 完成要在接收缓冲前 40 B
                // 放 GRH，ibv_create_ah_from_wc 从那里取对端地址造回包 AH（udaddy 的 create_reply_ah）。
                // GRH 由 provider 按这三个 dw 合成（载荷落点由 provider 把 RQ 地址后移 40 B 让出），
                // RTL 不写 GRH，接收写通路不变。dw0[18]（旧契约的 has_grh）恒 0、已废弃。
                // dw0[17] = is_recv（recv CQE 恒 1，不能丢）。
                cqe_data   <= {16'd0, header.ip_tos, header.ip_ttl,               // dw7
                               (header.has_deth ? local_ip : 32'd0),               // dw6
                               {header.src_ip[7:0], header.src_ip[15:8],           // dw5（src_ip 是主机序，
                                header.src_ip[23:16], header.src_ip[31:24]},       //  字节倒成网络序）
                               7'd0, header.has_deth, header.deth_src_qp,          // dw4[31:0]
                               (header.has_immediate ? header.immediate : 32'd0), cqe_length,
                               16'(qp_index), cursor_wqe_index,               // dw1[31:16] qp_idx（16 位；QP < 256 时与 8 位 ABI 逐位相同）
                               1'b0, 11'd0, header.has_deth, 1'b0, 1'b1, header.has_immediate, cqe_status, cqe_opcode};
                if (cqe_valid && cqe_ready) begin
                    cqe_valid <= 1'b0;
                    main_state      <= MAIN_ACK;
                end
            end
            MAIN_ACK: begin
                // RNR NAK 之后与 NAK-SEQ 之后同样处理：置 nak_sent，后续超前包（PSN > ePSN）静默丢弃，
                // 直到 ePSN 的重发包到达（MAIN_CLASSIFY 的 psn_delta == 0 分支清 nak_sent）。
                // 原来 RNR 分支走「PSN 对上」那一支，nak_sent 被清成 0 写回，于是对端在途的下一包又触发
                // 一次 NAK-SEQ（PSN 同为 ePSN）：一次 RQ 用空回两个 NAK（板上 TX_NAK = 2 × TX_RNR_NAK）。
                // 那个多余的 NAK-SEQ 没有新信息，请求方却可能按「丢包」处理。本端 roce_req 作请求方时
                // （req_retx_recover 场景 R）：RNR 等待中采纳它、扣一次 transport retry 配额（RNR 重试本不该扣），
                // 重发仍等 RNR 定时器；之后 recovering 已置起，同 PSN 的 NAK-SEQ 按旧 NAK 丢弃，所以每个
                // RNR 段（两次 ACK 前进之间）只多扣一次、ACK 前进后回满，不逐轮累计；但 retry_cnt = 0 的 QP
                // 会因它直接报 RETRY_EXC。其他请求方（CX7 等）对它的反应未实测。
                // 放在这里而不是 MAIN_CLASSIFY 的 RNR 分支：syndrome 是寄存器，只多一个 3 位比较，
                // 不把 rq_is_empty（32 选 1 + 16 位比较）再接到 nak_sent 上；两条 RNR 路径都必经 MAIN_ACK，
                // 之后经 MAIN_DRAIN / MAIN_WRITE_BACK 写回 qp_nak_sent。syndrome 每包在 MAIN_CLASSIFY 先置 AETH_ACK，
                // 只有 RNR 分支会把 [7:5] 置成 001，所以别的路径不受影响；本态停留多拍时重复置 1 是幂等的。
                if (syndrome[7:5] == 3'b001) nak_sent <= 1'b1;
                // 入队判据只看「有没有本模块的条目还卡在 FIFO 入口」（resp_pending / response_in_valid），
                // 但收尾判据必须是**本包**压进去的那一条（ack_enq）。resp_pending 在 FIFO 满时属于上一包：上一包
                // FINISH 快路径把条目留在入口就回 IDLE 了，下一条的 MAIN_ACK 看到它 valid 就以为自己也交接完，
                // 本条不入队、不回 ACK，整条读响应被跳过（板上 16 QP × 1 MiB 满队列丢整条消息的那一环）。
                if ((need_ack || is_read_request) && !resp_pending && !response_in_valid) begin
                    response_in_valid <= 1'b1;            // 条目字段见 response_in 装载块（MAIN_ACK 取 need_ack / msn）
                    resp_pending      <= 1'b1;
                    ack_enq           <= 1'b1;
                    if (syndrome == AETH_ACK) event_tx_ack <= !(is_read_request && !need_ack);
                    else                 event_tx_nak <= 1'b1;
                end
                // 本条已进 FIFO 就算交接完成；FIFO 入口的 valid 由顶部统一撤。
                // ack_enq 在这里清：本条还卡在 FIFO 入口时就离开 MAIN_ACK，下一包的 MAIN_ACK 不能把它当成自己的。
                if (ack_enq) begin
                    ack_enq <= 1'b0;
                    // payload 已在 MAIN_WRITE_DATA 收完、且不需要置 QP 错误时，DRAIN 只是空转一拍，
                    // 直接进 WRITE_BACK。
                    main_state <= (payload_consumed && !need_error) ? MAIN_WRITE_BACK : MAIN_DRAIN;
                    payload_drain <= !(payload_consumed && !need_error);
                end else if (!(need_ack || is_read_request) && !resp_pending) begin
                    main_state <= (payload_consumed && !need_error) ? MAIN_WRITE_BACK : MAIN_DRAIN;
                    payload_drain <= !(payload_consumed && !need_error);
                end
            end
            MAIN_DUP_RD: begin
                // 在 READ 历史里找覆盖本重复请求 PSN 的那条原 READ（流水见「READ 历史」一段）。
                rdh_k     <= rdh_k + {{RDH_AW{1'b0}}, (rdh_k != rdh_cnt)};
                rdh_v     <= {rdh_v[2:0], (rdh_k != rdh_cnt)};
                rdh_dp    <= header.psn - rdh_rd_q2[47:24];
                rdh_npk_s <= rdh_rd_q2[23:0];
                rdh_cov   <= rdh_v[2] && (rdh_dp < rdh_npk_s);
                rdh_mid_c <= (rdh_dp != 24'd0);
                if (rdh_v[3] && rdh_cov) begin
                    rdh_mid    <= rdh_mid_c;
                    main_state <= MAIN_ACK;
                end else if (rdh_k == rdh_cnt && rdh_v == 4'd0)
                    main_state <= MAIN_ACK;                 // 没查到：按起点重发回 FIRST（改前行为）
            end
            MAIN_DRAIN: if (payload_consumed || (rx_payload_valid && rx_payload_last)) begin
                         // UD 的错误不把 QP 打进 ERR：UD 没有重传，一个坏包不该毁掉整个 QP。
                         // 错误本身仍按路径报（长度不符 → LOCAL_LEN_ERR CQE；翻译失败 → LOC_PROT_ERR）。
                         if (need_error && !is_ud_send) begin qp_set_error_main_v <= 1'b1; qp_set_error_main_qp <= qp_index; end
                         main_state <= MAIN_WRITE_BACK;
                         payload_drain <= 1'b0;
                     end
            MAIN_WRITE_BACK: begin
                // ACK 组 / CUR 组整字写回 RAM（dup_act / dup_end / rdh_* 在工作副本里已按原时机更新）
                qpd_we <= 1'b1;
                qpd_wa <= qp_index[QP_W-1:LANE_BITS];
                qpd_wd_ack.expected_psn <= expected_psn;  qpd_wd_ack.msn <= msn;
                qpd_wd_ack.ack_counter  <= ack_counter;   qpd_wd_ack.nak_sent <= nak_sent;
                qpd_wd_ack.dup_act      <= (qsc_mid && !dup_wr_late) ? 1'b0 : dup_act;
                qpd_wd_ack.rdh_wp       <= (qsc_mid && !rdh_wr_late) ? '0    : rdh_wp;
                qpd_wd_ack.rdh_cnt      <= (qsc_mid && !rdh_wr_late) ? '0    : rdh_cnt;
                qpd_wd_cur.cursor_key   <= cursor_key;    qpd_wd_cur.cursor_address <= cursor_address;
                qpd_wd_cur.cursor_remaining <= cursor_remaining;  qpd_wd_cur.cursor_offset <= cursor_offset;
                qpd_wd_cur.cursor_wqe_index <= cursor_wqe_index;  qpd_wd_cur.dup_end <= dup_end;
                qp_rq_consumer[qp_index[QP_W-1:LANE_BITS]] <= rq_consumer;
                qp_message_active[qp_index[QP_W-1:LANE_BITS]] <= message_active;
                done_reg <= 1'b1;
                main_state   <= MAIN_IDLE;
            end
            default: main_state <= MAIN_IDLE;
            endcase
        end
        // 同 roce_req：逐 QP 状态必须在硬/软复位时全部清空。
        // 只靠 qp_state_change 不够——它要求主机写的状态与 qp_state_store 不同，
        // 而复位后 qp_state_store 已是 RESET，新进程再写 RESET 不产生脉冲，
        // qp_message_active / qp_cursor_* 残留会让 RQ 从旧位置继续取 WQE。
        // 只清本 lane 的 32 项：非属主项本 lane 根本没有存储（按 lane 缩容），
        // 它们的状态在属主 lane 的复位里清，roce_top 对 4 个 lane 同时给 rst。
        // B0143：用本地寄存副本 rst_qa（比 rst 晚 1 拍），放在块尾、优先级最高。为什么与改前等价见 rst_qa 声明处。
        // ACK 组 / CUR 组已在 M20K 里，靠 qpd_init_ack / qpd_init_cur（rst 当拍清）让未写过的项读 0，
        // 不需要逐项清 RAM——复位后首次装载读到的是 0，与原数组被 rst_qa 清零等价。
        if (rst_qa) begin
            for (int lq = 0; lq < LANE_QPS; lq++) begin
                qp_rq_producer[lq]       <= 16'd0;
                qp_rq_consumer[lq]       <= 16'd0;
                qp_message_active[lq]    <= 1'b0;
                qp_rd_gen[lq]            <= '0;
                qp_rd_qlo[lq]            <= '0;      // 窗口随 QP 复位整体作废（dup_end 在 RAM 里由 qpd_init_cur 归零）
                qp_rd_start[lq]          <= '0;
            end
        end
    end
    // ------------------------------------------------------------ 输出状态机
    localparam [2:0] OUT_IDLE = 3'd0, OUT_ACK = 3'd1, OUT_READ_CHUNK = 3'd2, OUT_TRANSLATE = 3'd3, OUT_TRANSLATE_WAIT = 3'd4,
                     OUT_EMIT = 3'd5, OUT_NAK = 3'd6;
    reg  [2:0]   out_state;
    assign debug_state = {out_state, main_state};
    response_entry_t        entry;
    assign lbq_dec_q = entry.qp_index[QP_W-1:LANE_BITS];
    reg  [12:0]  out_path_mtu;
    reg  [15:0]  out_protection_domain;
    reg  [63:0]  out_address;
    reg  [31:0]  out_remaining;
    reg  [23:0]  out_psn;
    reg          out_first, out_last_chunk;
    reg  [12:0]  out_chunk_length;
    reg  [63:0]  out_physical_address0, out_physical_page1;
    reg               qp_set_error_out_v;     // 同主状态机那一路，见 qp_set_error_main_v
    reg  [QP_W-1:0]   qp_set_error_out_qp;
    assign qp_set_error_valid = {qp_set_error_out_v, qp_set_error_main_v};
    assign qp_set_error_qp    = {qp_set_error_out_qp, qp_set_error_main_qp};
    // ---- 本机环回 READ 响应的环回信用
    // 为什么要挡：本机环回的 READ 响应流由应答方按 TX 速率生成，而落地（请求方写主机）慢得多，环回 FIFO 满则丢；
    //   请求方的环回准入（roce_req LB_ADMIT）只挡本机目的的**请求**派发，一个 READ 请求带出整条消息的响应，挡不住（B0138 板上环回 read 1 QP
    //   LB_DROP 3302 万 / 10 s）。CX7 本机自环无损。
    // 怎么挡：lb FIFO 来的 READ，每个 chunk 在 OUT_READ_CHUNK 看 lb_hold（= lb_xoff 寄存一拍、且不在逃生），挡住就不出这个 chunk，
    //   等环回 FIFO 排到 XON 以下；已经交给 roce_tx 的 chunk 照常发完（与请求方准入同一个水位、同一份余量 LB_HI − LB_XOFF）。
    //   ACK / NAK（单拍帧）不挡。线路 FIFO 的回包不看 lb_xoff。
    // 线路回包不被挡（不 HOL）：lb 的 READ 被挡住时线路 FIFO 有条目，就把进度（地址 / 剩余 / PSN / 是否首包）存进 lbp_*、
    //   回 OUT_IDLE 先服务线路；lb 条目留在 lb FIFO 队头不弹出，恢复时从队头重装 entry、从 lbp_* 取进度。
    //   两边都能走时按条目轮流（out_last_lb），不让一边饿死；不被挡的 lb READ 与线路 READ 一样一口气发完。
    // lb ACK FIFO 算 lb 一侧，lb 一侧轮到时它有条目就先取它（严格优先于 lb FIFO，同一 QP 按 PSN 序靠这一条，
    //   见「lb ACK FIFO」一段）；被挡住的 lb READ 遇到 lb ACK FIFO 有条目时同样存进度让出去。
    // 死锁与逃生：挡住的 lb READ 等环回 FIFO 排空，排空要 RX 收下环回帧；RX 是按到达顺序的一条路（rx_demux 输入、
    //   每 lane 的 rx_disp 都会 HOL），若主状态机正等着往满的 lb FIFO 压条目，RX 就停了，环回 FIFO 永远排不到 XON——
    //   形成依赖环。这时（lb_esc_q）不挡，lb READ 照 TX 速率发（可能溢出丢帧，由 RC 重传恢复），只为活性。
    //   正常情况下走不到：请求方每 lane 本机目的 QP 的在途 READ 总数 ≤ 16（roce_req LB_RD_LANE_MAX），lb FIFO 128 条；
    //   别的 QP 的 ACK / NAK 走 lb ACK FIFO，不再排在被挡的 READ 后面积满 lb FIFO（改前环回 READ ∥ 环回 WRITE 就是这样走进逃生的）。
    //   lb ACK FIFO 满时主状态机也会等，但那不是环：lb ACK FIFO 不门控，被挡的 READ 会让它先走，排空只依赖 tx_job_ready。
    // 信用不另记账：门控只看 lb_xoff（环回 FIFO 的实时占用），没有要归还的东西——续读、重传、QP 出错 / flush 都不涉及信用回收。
    reg          out_is_lb;          // 当前上下文来自 lb FIFO（条目还在 lb FIFO 队头）
    reg          lbp_valid;          // lb 队头的 READ 做了一半、让给线路回包时存下的进度
    reg  [63:0]  lbp_address;
    reg  [31:0]  lbp_remaining;
    reg  [23:0]  lbp_psn;
    reg          lbp_first;
    reg          out_last_lb;        // 上一个开始服务的条目来自 lb（两边都能走时轮流）
    reg          lb_xoff_q, lb_esc_q;
    wire         lb_hold = lb_xoff_q && !lb_esc_q;
    // OUT_IDLE 的选择（全是寄存器输入：三条 FIFO 的 m_axis_tvalid、lbp_valid、lb_hold、out_last_lb）：
    //   lb 一侧能走 = lb ACK FIFO 有条目，或 lb 队头有条目且不是「做了一半、仍被挡」；线路能走 = 线路 FIFO 有条目，
    //   且轮到它或 lb 一侧不能走。lb 一侧里 lb ACK FIFO 优先。
    //   lb 队头没开始的 READ 即使被挡也装进来（到 OUT_READ_CHUNK 再等），这样线路 / lb ACK 来了能当场让。
    wire         lb_go     = lback_out_valid || (lb_out_valid && !(lbp_valid && lb_hold));
    wire         pick_line = response_out_valid && (out_last_lb || !lb_go);
    wire         pick_ack  = !pick_line && lback_out_valid;
    response_entry_t out_src;
    assign out_src = pick_line ? response_out : lback_out_valid ? lback_out : lb_out;
    // B6439：READ RESP 的 opcode 与派生长度共用（out_first/out_last_chunk 只在本状态机里改）
    wire [7:0]   out_emit_opcode = (out_first && out_last_chunk) ? OP_READ_RESP_ONLY :
                                   out_first ? OP_READ_RESP_FIRST :
                                   out_last_chunk  ? OP_READ_RESP_LAST : OP_READ_RESP_MID;
    // ---- 读响应代号的检查（见「读响应代号」）
    // out_stale_q：当前 entry 是 READ 且代号 ≠ 该 QP 现在的代号。全寄存：entry.qp_index 的 lane 局部 5 位选 32 项 × 8 位
    //   （32:1，3 级）→ 8 位不等比较（2 级）→ 寄存器，共 5 级，终点只有这一个触发器；状态机只多吃一个寄存器输入。
    //   代价是看到的代号晚一拍：主状态机 MAIN_CLASSIFY 那一沿写数组，下一拍算、再下一拍状态机用，即受理后第 2 拍起生效。
    // out_fresh：entry 刚在 OUT_IDLE 装进来的那一拍 out_stale_q 还是上一个条目的，不能用（等 1 拍）。
    // 中止点只有两处、都在包边界：OUT_READ_CHUNK（开始下一包之前，含 lb 被挡等待时）与 OUT_TRANSLATE_WAIT 收到翻译结果时
    //   （翻译口握手已完成，吃掉结果再走，不撤 valid）。已进 OUT_EMIT 的包 tx_job_valid 已拉起，不撤（AXI 握手不能撤），
    //   它与已交给 roce_tx 的任务一样算「已发出」。
    // 中止的动作：线路条目在装载时已弹出，直接回 OUT_IDLE；lb 条目还在 lb FIFO 队头，弹掉（lbp_valid 在恢复时已清）。
    reg          out_stale_q, out_fresh;
    // 作废范围收窄——按**下一包**的 PSN（out_psn）判：新一轮从 qstart 起会重新生成 ≥ qstart 的包，
    //   旧条目里这些包作废（含在途流的剩余部分，C9-110）；< qstart 的包新一轮不会再生成、请求方还在等，照发。
    //   READ_CHUNK 紧接 EMIT 那一拍 out_stale_q 还是刚发那一包的 PSN（晚一拍），跨 qstart 的那一包由
    //   OUT_TRANSLATE_WAIT 的中止点兜住，不会多出旧包。
    //   输出状态机只读 qp_rd_start（主状态机写）；DUP_RD_REUSE = 0 时退化成改前的「代号不符就作废」。
    wire [QP_LW-1:0] out_entry_qp = entry.qp_index[QP_W-1:LANE_BITS];
    always @(posedge clk)
        out_stale_q <= (DUP_RD_CEASE != 0) && entry.is_read &&
                       (qp_rd_gen[out_entry_qp] != entry.rd_gen) &&
                       ((DUP_RD_REUSE == 0) || (out_psn >= qp_rd_start[out_entry_qp]));
    // 模式 2（near-miss）：只在本条目一包都没发时丢（= 只丢排队条目），发过包的在途流照发。
    wire         rd_abort    = out_stale_q && !out_fresh && ((DUP_RD_CEASE != 2) || out_first);
    wire         rd_abort_tw = rd_abort && (DUP_RD_CEASE != 4);

    assign translate_valid[1]     = (out_state == OUT_TRANSLATE);
    assign translate_key[63:32]   = entry.rkey;
    assign translate_virtual_address[127:64]   = out_address;
    assign translate_length[25:13]   = out_chunk_length;
    assign translate_access[7:4]     = ACC_REMOTE_READ;
    assign translate_protection_domain[31:16]    = out_protection_domain;

    // 回包任务的组头字段 + 派生长度（QPC 寄存读改造与 B6439 加的字段在同一处装，避免两版各自漂移）
    task automatic fill_job_hdr(input logic [7:0] opcode, input logic [12:0] payload_length);
        tx_job.tos       <= entry.tos;
        tx_job.vlan_sb   <= entry.vlan_sb;
        tx_job.ttl       <= entry.ttl;
        tx_job.dmac      <= entry.dmac;
        tx_job.dip       <= entry.dip;
        tx_job.sport     <= entry.sport;
        tx_job.dqpn      <= entry.dqpn;
        tx_job.csum_base <= ip_csum_base(entry.dip, entry.ttl, local_ip);
        // B6439：头长随 opcode 变（ACK/NAK 58 B；READ RESP 70/58/62 B 视 RETH/AETH/IMM）
        tx_job.header_length   <= tx_header_length(opcode);
        tx_job.header_skip     <= 7'd128 - tx_header_length(opcode);
        tx_job.ip_total_length <= tx_ip_total_length(opcode, payload_length);
        tx_job.frame_length    <= tx_frame_length(opcode, payload_length);
    endtask
    always @(posedge clk) begin
        qp_set_error_out_v <= 1'b0;
        response_out_ready <= 1'b0;
        lb_out_ready       <= 1'b0;
        lback_out_ready    <= 1'b0;
        out_fresh          <= 1'b0;
        // 这一拍真正交出去一包读响应（OUT_EMIT 握手成功）→ 寄存 QP 与 PSN，主状态机下一拍据此推 qlo。
        out_rd_pkt_q <= !rst && (out_state == OUT_EMIT) && entry.is_read && tx_job_valid && tx_job_ready;
        out_rd_qp_q  <= lbq_dec_q;
        out_rd_psn_q <= out_psn;
        // lb_xoff 先在本模块寄存一拍（顶层同步器只扇出到各 lane 的 lb_xoff_q）；逃生 = 主状态机正等着往满的 lb FIFO 压条目。
        lb_xoff_q <= !rst && LB_RESP_GATE && lb_xoff;
        lb_esc_q  <= !rst && response_in_valid && response_in_lb && !response_in_ack && !lb_in_ready;
        if (rst) begin
            out_state      <= OUT_IDLE;
            tx_job_valid <= 1'b0;
            out_is_lb    <= 1'b0;
            lbp_valid    <= 1'b0;
            out_last_lb  <= 1'b0;
        end else case (out_state)
            // 三条 FIFO 的弹出脉冲都是寄存的：脉冲那一拍队头还是刚做完 / 刚装走的条目，不能再用（!xx_ready）。
            // 线路条目、lb ACK 条目装进来当拍就弹出（与改前线路相同）；lb 条目做完才弹出（OUT_ACK / OUT_NAK 握手、最后一个 chunk 握手）。
            OUT_IDLE: if (!response_out_ready && !lb_out_ready && !lback_out_ready && (pick_line || lb_go)) begin
                        response_out_ready <= pick_line;
                        lback_out_ready    <= pick_ack;
                        out_is_lb    <= !pick_line && !pick_ack;
                        out_last_lb  <= !pick_line;
                        entry      <= out_src;
                        out_path_mtu  <= pmtu_bytes(out_src.pmtu);
                        out_protection_domain    <= out_src.pd;
                        out_address    <= out_src.virtual_address;
                        out_remaining   <= out_src.payload_length;
                        out_psn   <= out_src.psn;
                        // 中途重发的重复 READ 首包回 MIDDLE / LAST（CX7 / rxe 口径）；DUP_RD_MID = 0 时恒 1，与改前相同
                        out_first <= (DUP_RD_MID == 0) || !out_src.rd_mid;
                        out_fresh <= 1'b1;                    // 下一拍 out_stale_q 还是上一个条目的
                        out_state     <= out_src.is_read ? OUT_READ_CHUNK : OUT_ACK;
                        // 恢复做了一半的 lb READ：entry 仍取 lb 队头（没弹出），进度取 lbp_*。
                        if (!pick_line && !pick_ack && lbp_valid) begin
                            lbp_valid     <= 1'b0;
                            out_address   <= lbp_address;
                            out_remaining <= lbp_remaining;
                            out_psn       <= lbp_psn;
                            out_first     <= lbp_first;
                        end
                    end
            OUT_ACK, OUT_NAK: begin
                        tx_job_valid        <= 1'b1;
                        tx_job          <= '0;
                        tx_job.qp_index       <= entry.qp_index;
                        tx_job.opcode   <= OP_ACK;
                        tx_job.psn      <= out_psn;
                        tx_job.aeth_syndrome <= (out_state == OUT_NAK) ? AETH_NAK_ACCESS : entry.syndrome;
                        tx_job.aeth_msn <= entry.msn;
                        fill_job_hdr(OP_ACK, 13'd0);
                        if (tx_job_valid && tx_job_ready) begin
                            tx_job_valid <= 1'b0;
                            out_state      <= OUT_IDLE;
                            lb_out_ready   <= out_is_lb;          // lb 条目做完才弹出
                        end
                    end
            OUT_READ_CHUNK:  if (rd_abort) begin
                        // 代号不符（请求方已开新一轮重发）——这个条目不再出包。排队条目在这里被丢，
                        // 在途流在这里（下一包之前）中止；lb 条目弹掉，被挡着等信用的也一样。
                        out_state     <= OUT_IDLE;
                        lb_out_ready  <= out_is_lb;
                    end else if (out_is_lb && lb_hold) begin
                        // 环回信用不够，这个 chunk 先不出。线路 FIFO 有回包就存下进度、先去服务线路（不 HOL）；
                        // lb ACK FIFO 有条目（别的本机 QP 的 ACK / NAK）同样让出去。
                        if (response_out_valid || lback_out_valid) begin
                            lbp_valid     <= 1'b1;
                            lbp_address   <= out_address;
                            lbp_remaining <= out_remaining;
                            lbp_psn       <= out_psn;
                            lbp_first     <= out_first;
                            out_state     <= OUT_IDLE;
                        end
                    end else begin
                        out_chunk_length <= (out_remaining > {19'd0, out_path_mtu}) ? out_path_mtu : out_remaining[12:0];
                        out_last_chunk <= (out_remaining <= {19'd0, out_path_mtu});
                        out_physical_address0  <= '0;
                        out_physical_page1  <= '0;
                        // 零长度 READ 不经翻译直接 EMIT，刚装载那拍代号还没查过，多等一拍再走（只有零长度 READ 多这一拍）。
                        out_state    <= (out_remaining != 32'd0) ? OUT_TRANSLATE :
                                        (out_fresh && DUP_RD_CEASE != 0) ? OUT_READ_CHUNK : OUT_EMIT;
                    end
            OUT_TRANSLATE:   if (translate_ready[1]) out_state <= OUT_TRANSLATE_WAIT;
            OUT_TRANSLATE_WAIT:  if (translate_response[1]) begin
                        out_physical_address0 <= translate_physical_address0;
                        out_physical_page1 <= translate_physical_page1;
                        if (rd_abort_tw) begin
                            // 翻译期间来了新一轮重复请求——结果吃掉、这包不发（翻译错也不置错、不回 NAK：旧条目作废）。
                            out_state    <= OUT_IDLE;
                            lb_out_ready <= out_is_lb;
                        end else if (translate_error) begin
                            begin qp_set_error_out_v <= 1'b1; qp_set_error_out_qp <= entry.qp_index; end
                            out_state <= OUT_NAK;
                        end else
                            out_state <= OUT_EMIT;
                    end
            OUT_EMIT: begin
                        tx_job_valid        <= 1'b1;
                        tx_job          <= '0;
                        tx_job.qp_index       <= entry.qp_index;
                        tx_job.opcode   <= out_emit_opcode;
                        tx_job.psn      <= out_psn;
                        tx_job.aeth_syndrome <= AETH_ACK;
                        tx_job.aeth_msn <= entry.msn;
                        tx_job.payload_length      <= out_chunk_length;
                        tx_job.physical_address0      <= out_physical_address0;
                        tx_job.physical_page1      <= out_physical_page1;
                        fill_job_hdr(out_emit_opcode, out_chunk_length);
                        if (tx_job_valid && tx_job_ready) begin
                            tx_job_valid <= 1'b0;
                            out_address     <= out_address + {51'd0, out_chunk_length};
                            out_remaining    <= out_remaining - {19'd0, out_chunk_length};
                            out_psn    <= out_psn + 24'd1;
                            out_first  <= 1'b0;
                            out_state      <= out_last_chunk ? OUT_IDLE : OUT_READ_CHUNK;
                            lb_out_ready   <= out_last_chunk && out_is_lb;   // lb 条目做完才弹出
                        end
                    end
            default: out_state <= OUT_IDLE;
        endcase
    end
endmodule
`default_nettype wire
