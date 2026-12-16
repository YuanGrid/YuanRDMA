// roce_slot_alloc.sv
// 活跃槽分配器，每 lane 一份。只维护「哪个 QP 占哪个槽」：
//   - N_SLOT 项 QPN → 槽 全相联 CAM（slot_qpn / slot_valid，也是给用槽方的 槽 → QPN 反查表）；
//   - 空闲位图（slot_free），取槽号最小的空槽；
//   - 每槽 AGE_W 位年龄（近似 LRU），每 2^AGE_TICK_LG 拍饱和加一，ensure 完成时清零；
//   - 换出 / 换入时给 N_BANK 个用槽 bank（按 slot 号的槽寄存器 + 按 QPN 的冷副本 RAM）的写回 / 装载握手。
// 槽里的状态本身不在这里，由各用槽模块按 slot 号自己存。
//
// N_SLOT 取每 lane 的 QP 数（roce_pkg.NSLOT = LANE_QPS = 32），槽号位宽与 QP_LW 相同；端口上的 QPN 是全局
// QPN（只用本 lane 属主的那些）。同一 lane 的活跃 QP 不会超过 N_SLOT，所以正常负载下总有空槽，换出与背压
// 只在参数配得更大或调试时走到——那条路径也必须正确（只背压、不丢）。
//
// ---- 请求口（N_REQ 路，轮转仲裁）
//   ens_valid[i] 拉起后必须保持、ens_qpn[i] / ens_alloc[i] 不变，直到 ens_ready[i]（AXI 式 valid / ready）。
//   ens_ready 只由本模块寄存器产生；ready 那拍 ens_hit / ens_slot 有效（所有口共用这两组线）。
//   alloc = 1（ensure）：命中 → 返回槽号（ens_hit = 1）；未命中 → 有空槽就用空槽，没有就换出一个可换出的最老槽
//                        （先写回、再装载），装好后返回（ens_hit = 0）。完成时该槽年龄清零、进入保护窗。
//   alloc = 0（probe）：只查不分配；未命中 ens_hit = 0、ens_slot 无意义。不动年龄 / 保护窗 / 统计。
// ---- 释放口（dea_*，同样 valid 保持到 dea_ready，优先于请求口）
//   命中：dea_wb = 0 直接释放；dea_wb = 1 先写回再释放。未命中：直接完成（冷副本由调用方自己作废）。
//   dea_hit 在 ready 那拍有效。释放不看 quiescent（它来自 QP 状态变化，用槽方自己清在途工作）。
//   同一拍释放与 ensure 都在：先释放；对同一 QPN，ensure 拿到的是释放之后的结果（未命中、重新装载）。
//
// ---- 换出规则（满了只背压、不丢）
//   只换出 slot_valid & quiescent & 保护窗已过 的槽，其中年龄最大、同龄槽号最小的一个。
//   一个都没有：本次请求不完成（valid 继续保持），该口记 stall，轮转让给其它口，之后再试。
//   其它口的命中照常服务，被挡住的只有要新槽的那个请求。
//   quiescent[s] 由用槽方给出（各模块 AND）：「这个槽现在被拿走不会丢任何东西」。
//   **用槽方的约定**：一个槽从 quiescent 变成忙，只能发生在对它的 ensure 完成之后 ACK_HOLD 拍以内
//   （完成那一拍的下一拍起算；第 ACK_HOLD 拍末之前 quiescent 必须已经是 0）。保护窗内本模块不会选它，
//   之后仍是 quiescent 就当真闲。没有 ensure 就自己变忙是违约：可能与一次已经开始的换出撞拍。
//   复核：最老槽筛选要 AGE_W + 1 拍，提交前按当拍的 quiescent 再查一次，不满足就放弃本次（计一次 stall）。
//
// ---- bank 握手
//   wb_valid[b] / fill_valid[b] 是电平，按 bank 各自保持到 wb_done[b] / fill_done[b]（同拍为 1 即该 bank 完成）。
//   wb_slot / wb_qpn、fill_slot / fill_qpn 在 valid 期间不变。先写回（旧 QPN）全部完成，才发装载（新 QPN），
//   所以同一个 QPN 的冷副本先写后读，不会读到旧值。用不到的 bank 把 done 接 1。
//   换出时被选中的槽在提交那拍就从 CAM 里拿掉（slot_valid = 0），装载完成、返回请求方那拍才以新 QPN 生效。
//
// ---- 时序（250 MHz）
//   拍 0：仲裁，锁存 QPN；拍 1：CAM 比较 / 空槽 / 可换出位图寄存；拍 2：命中、probe、释放未命中在这拍完成。
//   命中 2 拍；空槽装载 = 3 拍 + 装载握手 + 1；换出 = 3 + AGE_W + 2 拍 + 写回 + 装载 + 1。
//   一个请求完成的那一拍可以同时锁存别的口的下一个请求（同一个口要等下一拍）。
//   比较、优先编码、最老筛选都只吃寄存器（筛选每拍一位），组合深度按 4～5 级 LUT 设计。
//
// ---- 统计（SLOT_STATUS）
//   st_occ / st_peak：已分配槽数（含正在装载的）/ 峰值；st_hit / st_miss：ensure（alloc = 1）完成时命中 / 未命中次数；
//   st_evict：换出次数；st_stall_ev：被背压的请求个数（同一个请求只计一次）；st_stall_cyc：有请求被背压的拍数。
//   复位清零；计数器回绕。
`default_nettype none
`timescale 1ns/1ps
module roce_slot_alloc
    import roce_pkg::*;
#(
    parameter int N_SLOT      = NSLOT,
    parameter int QPN_W       = SLOT_QPN_W,
    parameter int N_REQ       = 2,
    parameter int N_BANK      = SLOT_BANKS,
    parameter int AGE_W       = SLOT_AGE_W,
    parameter int AGE_TICK_LG = SLOT_AGE_TICK_LG,
    parameter int ACK_HOLD    = SLOT_ACK_HOLD,
    parameter int CNT_W       = 32,
    // 派生，不要覆盖
    parameter int SW          = (N_SLOT > 1) ? $clog2(N_SLOT) : 1
)(
    input  wire                              clk,
    input  wire                              rst,
    // 请求口
    input  wire [N_REQ-1:0]                  ens_valid,
    input  wire [N_REQ-1:0][QPN_W-1:0]       ens_qpn,
    input  wire [N_REQ-1:0]                  ens_alloc,
    output wire [N_REQ-1:0]                  ens_ready,
    output wire                              ens_hit,
    output wire [SW-1:0]                     ens_slot,
    // 释放口
    input  wire                              dea_valid,
    input  wire [QPN_W-1:0]                  dea_qpn,
    input  wire                              dea_wb,
    output wire                              dea_ready,
    output wire                              dea_hit,
    // 用槽方给的「可以拿走」
    input  wire [N_SLOT-1:0]                 slot_quiescent,
    // 写回 / 装载握手
    output wire [N_BANK-1:0]                 wb_valid,
    output wire [SW-1:0]                     wb_slot,
    output wire [QPN_W-1:0]                  wb_qpn,
    input  wire [N_BANK-1:0]                 wb_done,
    output wire [N_BANK-1:0]                 fill_valid,
    output wire [SW-1:0]                     fill_slot,
    output wire [QPN_W-1:0]                  fill_qpn,
    input  wire [N_BANK-1:0]                 fill_done,
    // 槽表（寄存器直出）
    output wire [N_SLOT-1:0]                 slot_valid,
    output wire [N_SLOT-1:0][QPN_W-1:0]      slot_qpn,
    // SLOT_STATUS
    output wire [SW:0]                       st_occ,
    output wire [SW:0]                       st_peak,
    output wire [CNT_W-1:0]                  st_hit,
    output wire [CNT_W-1:0]                  st_miss,
    output wire [CNT_W-1:0]                  st_evict,
    output wire [CNT_W-1:0]                  st_stall_ev,
    output wire [CNT_W-1:0]                  st_stall_cyc
);
    localparam int PW  = (N_REQ > 1) ? $clog2(N_REQ) : 1;
    localparam int BW  = (AGE_W > 1) ? $clog2(AGE_W) : 1;
    localparam int HW  = (ACK_HOLD > 0) ? $clog2(ACK_HOLD + 1) : 1;
    localparam int TW  = (AGE_TICK_LG > 0) ? AGE_TICK_LG : 1;
    localparam logic [AGE_W-1:0]  AGE_MAX = {AGE_W{1'b1}};
    localparam logic [HW-1:0]     HOLD_INIT = HW'(ACK_HOLD);
    localparam logic [N_BANK-1:0] BANK_ALL = {N_BANK{1'b1}};

    // 状态编码：S_RES / S_FIN 是两个「完成」状态
    localparam logic [3:0] S_IDLE = 4'd0,   // 等请求
                           S_CMP  = 4'd1,   // CAM 比较结果寄存
                           S_RES  = 4'd2,   // 命中 / probe / 释放未命中完成；未命中分流
                           S_VSEL = 4'd3,   // 最老筛选，每拍一位（MSB 先）
                           S_VENC = 4'd4,   // 同龄取槽号最小，编码
                           S_VCHK = 4'd5,   // 按当拍 quiescent 复核、提交换出
                           S_WB   = 4'd6,   // 等各 bank 写回
                           S_FILL = 4'd7,   // 等各 bank 装载
                           S_FIN  = 4'd8;   // 装载 / 写回后的完成

    // 只有一路为 1 的位向量 → 槽号（CAM 命中向量按不变式唯一；空槽 / 最老先取最低位再编码）
    function automatic logic [SW-1:0] ohot_enc(input logic [N_SLOT-1:0] oh);
        logic [SW-1:0] r;
        r = '0;
        for (int i = 0; i < N_SLOT; i++)
            if (oh[i]) r = r | SW'(i);
        return r;
    endfunction
    function automatic logic [N_SLOT-1:0] lowest(input logic [N_SLOT-1:0] v);
        return v & (~v + N_SLOT'(1));
    endfunction

    // ------------------------------------------------------------ 寄存器
    reg  [3:0]                 state_q;
    reg                        op_dea_q;     // 当前请求：1 = 释放，0 = 请求口
    reg  [PW-1:0]              port_q;
    reg  [QPN_W-1:0]           qpn_q;
    reg                        flag_q;       // 请求口：alloc；释放口：wb
    reg                        hit_q;
    reg  [SW-1:0]              hslot_q;
    reg                        free_any_q;
    reg  [SW-1:0]              fslot_q;
    reg  [N_SLOT-1:0]          cand_q;       // 可换出位图 → 逐位筛选
    reg  [BW-1:0]              bit_q;
    reg  [SW-1:0]              vslot_q;      // 正在装载 / 写回的槽
    reg  [QPN_W-1:0]           wbqpn_q;
    reg  [N_BANK-1:0]          pend_q;
    reg  [PW-1:0]              rr_q;
    reg  [N_REQ-1:0]           blocked_q;

    reg  [N_SLOT-1:0]          valid_q;
    reg  [N_SLOT-1:0]          free_q;
    reg  [QPN_W-1:0]           sqpn_q [N_SLOT];
    reg  [AGE_W-1:0]           age_q  [N_SLOT];
    reg  [HW-1:0]              hold_q [N_SLOT];
    reg  [TW-1:0]              tick_q;

    reg  [SW:0]                occ_q, peak_q;
    reg  [CNT_W-1:0]           c_hit_q, c_miss_q, c_evict_q, c_stall_ev_q, c_stall_cyc_q;

    // ------------------------------------------------------------ 组合
    // CAM：锁存的 QPN 对 N_SLOT 项比较（只吃寄存器）
    logic [N_SLOT-1:0] match;
    logic [N_SLOT-1:0] hold_zero;
    logic [N_SLOT-1:0] evict_ok;
    logic [N_SLOT-1:0] plane;
    always @(*) begin
        for (int s = 0; s < N_SLOT; s++) begin
            match[s]     = valid_q[s] && (sqpn_q[s] == qpn_q);
            hold_zero[s] = (hold_q[s] == '0);
            evict_ok[s]  = valid_q[s] && slot_quiescent[s] && hold_zero[s];
            plane[s]     = age_q[s][bit_q];
        end
    end
    wire               hit_c      = |match;
    wire [SW-1:0]      hslot_c    = ohot_enc(match);
    wire               free_any_c = |free_q;
    wire [SW-1:0]      fslot_c    = ohot_enc(lowest(free_q));
    wire [N_SLOT-1:0]  cand_m     = cand_q & plane;
    wire [N_SLOT-1:0]  cand_nx    = (|cand_m) ? cand_m : cand_q;

    // 完成（ready 只由寄存器产生）
    wire st_res = (state_q == S_RES);
    wire st_fin = (state_q == S_FIN);
    wire ens_done_any = !op_dea_q && ((st_res && (hit_q || !flag_q)) || st_fin);
    wire dea_done     =  op_dea_q && ((st_res && (!hit_q || !flag_q)) || st_fin);
    genvar gp;
    generate
        for (gp = 0; gp < N_REQ; gp++) begin : g_rdy
            assign ens_ready[gp] = ens_done_any && (port_q == PW'(gp));
        end
    endgenerate
    assign ens_hit   = st_res ? hit_q   : 1'b0;
    assign ens_slot  = st_res ? hslot_q : vslot_q;
    assign dea_ready = dea_done;
    assign dea_hit   = st_res ? hit_q   : 1'b1;

    // ensure（alloc = 1）完成：年龄清零、进保护窗
    wire          touch_en   = ens_done_any && flag_q && (st_fin || hit_q);
    wire [SW-1:0] touch_slot = st_res ? hslot_q : vslot_q;

    // 仲裁：空闲或正在完成时接下一个；正在完成的那一路本拍的 valid 还是旧请求，排除掉
    wire               arb_en  = (state_q == S_IDLE) || ens_done_any || dea_done;
    wire               dea_req = dea_valid && !dea_done;
    wire [N_REQ-1:0]   ens_req = ens_valid & ~ens_ready;
    logic              gnt_ens;
    logic [PW-1:0]     gnt_port;
    always @(*) begin
        int idx;
        gnt_ens  = 1'b0;
        gnt_port = '0;
        for (int k = N_REQ - 1; k >= 0; k--) begin
            idx = int'(rr_q) + k;
            if (idx >= N_REQ) idx = idx - N_REQ;
            if (ens_req[idx]) begin
                gnt_ens  = 1'b1;
                gnt_port = PW'(idx);
            end
        end
    end
    wire [PW-1:0] rr_nx = (int'(gnt_port) == N_REQ - 1) ? '0 : gnt_port + PW'(1);

    wire [N_BANK-1:0] pend_wb_nx   = pend_q & ~wb_done;
    wire [N_BANK-1:0] pend_fill_nx = pend_q & ~fill_done;

    wire age_tick;
    generate
        if (AGE_TICK_LG > 0) begin : g_tick
            assign age_tick = (&tick_q) && (state_q != S_VSEL);
        end else begin : g_tick0
            assign age_tick = (state_q != S_VSEL);
        end
    endgenerate

    // ------------------------------------------------------------ 控制
    // 槽表的写使能（下面的槽表块按槽号译码）
    logic          inval_en;  logic [SW-1:0] inval_slot;   // 拿出 CAM（换出提交 / 释放命中）
    logic          free_en;   logic [SW-1:0] free_slot;    // 释放回空闲位图
    logic          rsv_en;                                 // 空槽被占（fslot_q）
    logic          inst_en;                                // 以新 QPN 生效（vslot_q）
    logic          fail;                                   // 本次换出没成（背压）
    always @(*) begin
        inval_en = 1'b0; inval_slot = hslot_q;
        free_en  = 1'b0; free_slot  = hslot_q;
        rsv_en   = 1'b0;
        inst_en  = 1'b0;
        fail     = 1'b0;
        case (state_q)
            S_RES: begin
                if (op_dea_q) begin
                    if (hit_q) begin
                        inval_en = 1'b1;
                        free_en  = !flag_q;
                    end
                end else if (!hit_q && flag_q) begin
                    if (free_any_q)        rsv_en = 1'b1;
                    else if (cand_q == '0) fail   = 1'b1;
                end
            end
            S_VCHK: begin
                if (evict_ok[vslot_q]) begin
                    inval_en   = 1'b1;
                    inval_slot = vslot_q;
                end else begin
                    fail = 1'b1;
                end
            end
            S_FIN: begin
                if (op_dea_q) begin
                    free_en   = 1'b1;
                    free_slot = vslot_q;
                end else begin
                    inst_en = 1'b1;
                end
            end
            default: ;
        endcase
    end

    always @(posedge clk) begin
        if (rst) begin
            state_q    <= S_IDLE;
            op_dea_q   <= 1'b0;
            port_q     <= '0;
            flag_q     <= 1'b0;
            hit_q      <= 1'b0;
            pend_q     <= '0;
            rr_q       <= '0;
            blocked_q  <= '0;
        end else begin
            // 状态推进
            case (state_q)
                S_CMP: begin
                    hit_q      <= hit_c;
                    hslot_q    <= hslot_c;
                    free_any_q <= free_any_c;
                    fslot_q    <= fslot_c;
                    cand_q     <= evict_ok;
                    state_q    <= S_RES;
                end
                S_RES: begin
                    if (op_dea_q) begin
                        if (hit_q && flag_q) begin
                            vslot_q <= hslot_q;
                            wbqpn_q <= qpn_q;
                            pend_q  <= BANK_ALL;
                            state_q <= S_WB;
                        end
                    end else if (!hit_q && flag_q) begin
                        if (free_any_q) begin
                            vslot_q <= fslot_q;
                            pend_q  <= BANK_ALL;
                            state_q <= S_FILL;
                        end else if (cand_q == '0) begin
                            state_q <= S_IDLE;
                        end else begin
                            bit_q   <= BW'(AGE_W - 1);
                            state_q <= S_VSEL;
                        end
                    end
                end
                S_VSEL: begin
                    cand_q <= cand_nx;
                    if (bit_q == '0) state_q <= S_VENC;
                    else             bit_q   <= bit_q - BW'(1);
                end
                S_VENC: begin
                    vslot_q <= ohot_enc(lowest(cand_q));
                    state_q <= S_VCHK;
                end
                S_VCHK: begin
                    if (evict_ok[vslot_q]) begin
                        wbqpn_q <= sqpn_q[vslot_q];
                        pend_q  <= BANK_ALL;
                        state_q <= S_WB;
                    end else begin
                        state_q <= S_IDLE;
                    end
                end
                S_WB: begin
                    pend_q <= pend_wb_nx;
                    if (pend_wb_nx == '0) begin
                        if (op_dea_q) begin
                            state_q <= S_FIN;
                        end else begin
                            pend_q  <= BANK_ALL;
                            state_q <= S_FILL;
                        end
                    end
                end
                S_FILL: begin
                    pend_q <= pend_fill_nx;
                    if (pend_fill_nx == '0) state_q <= S_FIN;
                end
                default: ;
            endcase

            // 仲裁（空闲 / 完成拍）：释放口优先，请求口轮转
            if (arb_en) begin
                if (dea_req) begin
                    op_dea_q <= 1'b1;
                    qpn_q    <= dea_qpn;
                    flag_q   <= dea_wb;
                    state_q  <= S_CMP;
                end else if (gnt_ens) begin
                    op_dea_q <= 1'b0;
                    port_q   <= gnt_port;
                    qpn_q    <= ens_qpn[gnt_port];
                    flag_q   <= ens_alloc[gnt_port];
                    rr_q     <= rr_nx;
                    state_q  <= S_CMP;
                end else begin
                    state_q  <= S_IDLE;
                end
            end

            // 背压标记：失败置位，该口完成时清
            for (int p = 0; p < N_REQ; p++) begin
                if (ens_ready[p])                     blocked_q[p] <= 1'b0;
                else if (fail && port_q == PW'(p))    blocked_q[p] <= 1'b1;
            end
        end
    end

    // ------------------------------------------------------------ 槽表
    always @(posedge clk) begin
        if (rst) begin
            valid_q <= '0;
            free_q  <= '1;
        end else begin
            for (int s = 0; s < N_SLOT; s++) begin
                if (inval_en && inval_slot == SW'(s))       valid_q[s] <= 1'b0;
                else if (inst_en && vslot_q == SW'(s))      valid_q[s] <= 1'b1;
                if (free_en && free_slot == SW'(s))         free_q[s]  <= 1'b1;
                else if (rsv_en && fslot_q == SW'(s))       free_q[s]  <= 1'b0;
            end
        end
    end
    // QPN / 年龄 / 保护窗不挂复位：只对 valid 的槽有意义，生效那拍一并写入
    always @(posedge clk) begin
        for (int s = 0; s < N_SLOT; s++) begin
            if (inst_en && vslot_q == SW'(s)) sqpn_q[s] <= qpn_q;
            if (touch_en && touch_slot == SW'(s))           age_q[s] <= '0;
            else if (age_tick && age_q[s] != AGE_MAX)       age_q[s] <= age_q[s] + AGE_W'(1);
            if (touch_en && touch_slot == SW'(s))           hold_q[s] <= HOLD_INIT;
            else if (!hold_zero[s])                         hold_q[s] <= hold_q[s] - HW'(1);
        end
    end
    generate
        if (AGE_TICK_LG > 0) begin : g_tick_cnt
            always @(posedge clk) begin
                if (rst) tick_q <= '0;
                else     tick_q <= tick_q + TW'(1);
            end
        end else begin : g_tick_cnt0
            always @(posedge clk) tick_q <= '0;
        end
    endgenerate

    // ------------------------------------------------------------ 统计
    wire         stall_new = fail && !blocked_q[port_q];
    always @(posedge clk) begin
        if (rst) begin
            occ_q         <= '0;
            peak_q        <= '0;
            c_hit_q       <= '0;
            c_miss_q      <= '0;
            c_evict_q     <= '0;
            c_stall_ev_q  <= '0;
            c_stall_cyc_q <= '0;
        end else begin
            if (rsv_en && !free_en)      occ_q <= occ_q + 1'b1;
            else if (free_en && !rsv_en) occ_q <= occ_q - 1'b1;
            if (occ_q > peak_q)          peak_q <= occ_q;
            if (touch_en &&  st_res)     c_hit_q   <= c_hit_q + 1'b1;
            if (touch_en &&  st_fin)     c_miss_q  <= c_miss_q + 1'b1;
            if (inval_en && state_q == S_VCHK) c_evict_q <= c_evict_q + 1'b1;
            if (stall_new)               c_stall_ev_q  <= c_stall_ev_q + 1'b1;
            if (blocked_q != '0)         c_stall_cyc_q <= c_stall_cyc_q + 1'b1;
        end
    end

    // ------------------------------------------------------------ 输出
    assign wb_valid   = (state_q == S_WB)   ? pend_q : '0;
    assign wb_slot    = vslot_q;
    assign wb_qpn     = wbqpn_q;
    assign fill_valid = (state_q == S_FILL) ? pend_q : '0;
    assign fill_slot  = vslot_q;
    assign fill_qpn   = qpn_q;
    assign slot_valid = valid_q;
    generate
        for (gp = 0; gp < N_SLOT; gp++) begin : g_sq
            assign slot_qpn[gp] = sqpn_q[gp];
        end
    endgenerate
    assign st_occ       = occ_q;
    assign st_peak      = peak_q;
    assign st_hit       = c_hit_q;
    assign st_miss      = c_miss_q;
    assign st_evict     = c_evict_q;
    assign st_stall_ev  = c_stall_ev_q;
    assign st_stall_cyc = c_stall_cyc_q;

    // ------------------------------------------------------------ 仿真检查
    // synthesis translate_off
    initial begin
        if (N_SLOT < 2 || AGE_W < 1 || ACK_HOLD < 1 || N_REQ < 1 || N_BANK < 1 || SW != $clog2(N_SLOT))
            $fatal(1, "roce_slot_alloc: 参数不合法 N_SLOT=%0d SW=%0d AGE_W=%0d ACK_HOLD=%0d N_REQ=%0d N_BANK=%0d",
                   N_SLOT, SW, AGE_W, ACK_HOLD, N_REQ, N_BANK);
        // 正式配置（N_SLOT = roce_pkg.NSLOT = LANE_QPS）下槽号位宽必须等于 lane 局部索引位宽，
        // 消费方才能按本地索引直接查 32 项表；改 QP_NUM / lane 数时这条先报。
        if (N_SLOT == NSLOT && SW != QP_LW)
            $fatal(1, "roce_slot_alloc: 槽号位宽 SW=%0d 与 QP_LW=%0d 不一致（NSLOT=LANE_QPS 时两者必须相同）", SW, QP_LW);
    end
    reg [N_REQ-1:0]            chk_ens_wait;
    reg [N_REQ-1:0][QPN_W-1:0] chk_ens_qpn;
    reg [N_REQ-1:0]            chk_ens_alloc;
    reg                        chk_dea_wait;
    reg [QPN_W-1:0]            chk_dea_qpn;
    reg                        chk_dea_wb;
    always @(posedge clk) begin
        if (rst) begin
            chk_ens_wait <= '0;
            chk_dea_wait <= 1'b0;
        end else begin
            // 请求方协议：valid 保持到 ready，QPN / alloc / wb 不变
            for (int p = 0; p < N_REQ; p++) begin
                if (chk_ens_wait[p] && (!ens_valid[p] || ens_qpn[p] != chk_ens_qpn[p] || ens_alloc[p] != chk_ens_alloc[p]))
                    $fatal(1, "roce_slot_alloc: 请求口 %0d 在 ready 之前撤销或改了请求", p);
                if (ens_ready[p] && !ens_valid[p])
                    $fatal(1, "roce_slot_alloc: 请求口 %0d 的 ready 没有对应的 valid", p);
                chk_ens_wait[p]  <= ens_valid[p] && !ens_ready[p];
                chk_ens_qpn[p]   <= ens_qpn[p];
                chk_ens_alloc[p] <= ens_alloc[p];
            end
            if (chk_dea_wait && (!dea_valid || dea_qpn != chk_dea_qpn || dea_wb != chk_dea_wb))
                $fatal(1, "roce_slot_alloc: 释放口在 ready 之前撤销或改了请求");
            if (dea_ready && !dea_valid)
                $fatal(1, "roce_slot_alloc: 释放口的 ready 没有对应的 valid");
            chk_dea_wait <= dea_valid && !dea_ready;
            chk_dea_qpn  <= dea_qpn;
            chk_dea_wb   <= dea_wb;
            // 结构不变式：CAM 里同一个 QPN 至多一项；valid 的槽一定不空闲；占用计数与空闲位图一致
            for (int a = 0; a < N_SLOT; a++) begin
                if (valid_q[a] && free_q[a])
                    $fatal(1, "roce_slot_alloc: 槽 %0d 同时 valid 与空闲", a);
                for (int b = a + 1; b < N_SLOT; b++)
                    if (valid_q[a] && valid_q[b] && sqpn_q[a] == sqpn_q[b])
                        $fatal(1, "roce_slot_alloc: 槽 %0d 与 %0d 是同一个 QPN %0d", a, b, sqpn_q[a]);
            end
            if (int'(occ_q) != N_SLOT - $countones(free_q))
                $fatal(1, "roce_slot_alloc: 占用计数 %0d 与空闲位图 %0d 不一致", occ_q, $countones(free_q));
        end
    end
    // synthesis translate_on
endmodule
`default_nettype wire
