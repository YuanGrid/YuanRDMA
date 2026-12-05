// roce_vlan_rx.sv
// RoCE RX 入口的单层 802.1Q 剥 tag 与本机地址匹配（mac_clk 域，每路 rx_path_avst 输出一份，位于 roce_rx_front 的 stage0 之前）。
//
// 为什么在这里剥
//   RoCEv2 的 ICRC 从 IP 头算起、不含 L2（IBTA A17.3.3 CA17-22(b)），所以在 ICRC 校验之前把 4 B tag 去掉，
//   rx_front 的判据 / 帧长预留 / ICRC、rx_demux、rx_parse、resp / req 看到的都是不带 tag 的帧，偏移一个都不用改。
//   tag 里有用的信息（PCP、VID）在这里用完：VID 参与本机地址匹配，PCP 在 trust PCP 时当 PFC 优先级，作为边带交给 rx_front。
//
// 认什么
//   - 只认单层 C-tag：首拍字节 12..13 = 0x8100，且 cfg_rx_en = 1。0x88A8、0x9100、外层后面再跟 tag 的帧都不剥，
//     按不带 tag 处理（rx_front 的 EtherType 0x0800 判据自然不收，和改前一样）。
//   - 本机地址匹配 out_gid_hit（取代 rx_front 原来的「目的 IP == REG_IPV4」）：17 项 = GID 表 16 项 + REG_IPV4（第 16 项，
//     不带 VLAN，值为 0 时无效）。第 k 项命中 = 有效 && 目的 IP 相等 && VID 条件：
//       cfg_vid_strict = 1：该项 vlan_en = 1 → 帧带 tag 且 VID 相等；vlan_en = 0 → 帧不带 tag 或 VID 0（priority tag）。
//       cfg_vid_strict = 0：不看 VID。
//     strict 是 rxe 的语义（rxe_chk_dgid 按「目的 IP + 收包 VLAN 子接口」查 GID），CX7 是否核对 VID 尚未确认。
//   - 优先级 out_prio（rx_front 每优先级水位用）：trust PCP → 带 tag 取 PCP、不带取 0；trust DSCP → 剥后的 TOS[7:5]（= 改前口径）。
//
// 剥 tag（带 tag 的帧，输出比输入少 4 B）
//   输出第 0 拍 = {in0[0..11], in0[16..127], in1[0..3]}，第 k 拍 = {ink[4..127], in(k+1)[0..3]}。
//   每拍要等下一拍的头 4 字节，所以多一个前瞻寄存器 H：H 在「下一拍已到 / H 是末拍 / 本帧不带 tag」时送出。
//   输入没有反压、一拍至多来一拍；H 不能送出的唯一情形是「带 tag、非末拍、下一拍没来」，这时也没有新拍要进 H，所以不会溢出。
//   末拍只有 1..4 字节时它整个并进上一拍（输出少一拍），它的 MAC 错误位并进去。
//
// 流水（全部寄存）：in → I（纯输入寄存，B0143）→ P（目的 IP / VID 分段比较）→ H（前瞻；17 项命中向量、优先级）→ O（输出拍；17 输入或）。
//   不带 tag 的帧固定 4 拍延迟，带 tag 的帧多等下一拍。两路结构相同、延迟相同，帧间先后与 rx_path_avst 的交替关系不变。
//   I 级（B0143）：B0142 mac_clk 第 6 组 u6_rx_path|data_concat1_u|Mux_65 → u_vlan_rx|reduce_nor（−0.099，99 条，lv2）——
//   data_concat 的输出选择器直接进 P 级 17 项 × 4 段比较，选择器在 rx_path、比较器在 rx_front，两级 LUT + 长线。
//   I 级只寄存、不做逻辑：rx_path → I 是寄存器到寄存器，比较挪到 I → P 之间（本模块内）。代价：每路 1037 个触发器、整帧晚 1 拍。
//   每级逻辑 ≤ 2 级 LUT：P 级每个 32 位相等比较拆成两个 16 位（各 2 级）寄存；H 级「两段与 + VID 条件 + 选偏移」2 级；O 级 17 输入或 2 级。
//
// 复位：只接 mac_seq_rst（与 rx_path_avst 同一个 MAC 复位），不接 RoCE 软复位——本模块不丢帧、不拆帧，每帧恰好一个末拍，
//   rx_front 的每路帧序号（B6418）才能与 data_concat 的交替相位一直对齐。
`default_nettype none
`timescale 1ns/1ps
module roce_vlan_rx import roce_pkg::*; #(
    parameter int GID_N = GID_NUM               // 必须等于 roce_pkg::GID_NUM（gid_ne_valid 等函数按它定宽）
)(
    input  wire                  clk,             // mac_clk
    input  wire                  rst,             // mac_seq_rst
    // 配置（已在 mac 域，准静态）
    input  wire                  cfg_rx_en,
    input  wire                  cfg_vid_strict,
    input  wire                  cfg_trust_pcp,
    input  wire  [GID_N*32-1:0]  cfg_gid_ip,      // 第 k 项 [k*32 +: 32]，网络序字节 0 在 [7:0]（同 REG_IPV4）
    input  wire  [GID_N*12-1:0]  cfg_gid_vid,
    input  wire  [GID_N-1:0]     cfg_gid_vlan_en,
    input  wire  [GID_N-1:0]     cfg_gid_valid,
    input  wire  [31:0]          cfg_legacy_ip,   // REG_IPV4（旧驱动只写它）；0 = 无效
    // 输入（rx_path_avst 一路）
    input  wire                  in_valid,
    input  wire  [1023:0]        in_data,
    input  wire  [6:0]           in_last_bytes,   // 末拍有效字节数，0 表示 128
    input  wire  [2:0]           in_error,
    input  wire                  in_last,
    // 输出（同输入格式；边带整帧保持）
    output reg                   out_valid,
    output reg   [1023:0]        out_data,
    output reg   [6:0]           out_last_bytes,
    output reg   [2:0]           out_error,
    output reg                   out_last,
    output reg                   out_gid_hit,
    output reg   [2:0]           out_prio,
    output reg                   out_tagged,      // 观测：本帧剥过 tag
    output wire                  busy             // I / P / H 里还有拍（rx_front 空闲判定用）
);
    localparam int NE = GID_N + 1;                // + REG_IPV4
    // synthesis translate_off
    initial if (GID_N != GID_NUM) $fatal(1, "roce_vlan_rx: GID_N=%0d 与 roce_pkg::GID_NUM=%0d 不等", GID_N, GID_NUM);
    // synthesis translate_on

    // ---------------- 配置派生（准静态，寄存一拍；只依赖 CSR，与数据无关）
    // 每项命中：roce_pkg::gid_entry_hit（与 roce_loopback / roce_req 共用）；这里按项寄存类别 {u_ok, t_any, t_en, t_noen}
    reg  [NE*32-1:0] e_ip;
    reg  [NE*12-1:0] e_vid;
    reg  [NE-1:0]    c_u_ok, c_t_any, c_t_en, c_t_noen;
    wire [NE-1:0]    e_valid   = gid_ne_valid(cfg_gid_valid, cfg_legacy_ip);
    wire [NE-1:0]    e_vlan_en = gid_ne_vlan_en(cfg_gid_vlan_en);
    always @(posedge clk) begin
        e_ip     <= {cfg_legacy_ip, cfg_gid_ip};
        e_vid    <= {12'd0, cfg_gid_vid};
        for (int k = 0; k < NE; k++)
            {c_u_ok[k], c_t_any[k], c_t_en[k], c_t_noen[k]} <= gid_entry_class(e_valid[k], e_vlan_en[k], cfg_vid_strict);
    end
    reg rx_en_q, trust_pcp_q;
    always @(posedge clk) begin
        rx_en_q     <= cfg_rx_en;
        trust_pcp_q <= cfg_trust_pcp;
    end

    // ---------------- I：纯输入寄存（B0143，见文件头）。valid 与原 P 级一样在复位期间清零，其余不复位。
    reg              i_valid, i_last;
    reg  [1023:0]    i_data;
    reg  [6:0]       i_lb;
    reg  [2:0]       i_err;
    always @(posedge clk) begin
        i_valid <= in_valid && !rst;
        i_last  <= in_last;
        i_data  <= in_data;
        i_lb    <= in_last_bytes;
        i_err   <= in_error;
    end

    // ---------------- P：寄存 I + 分段比较（B0143 前 P 直接寄存输入，下面的逻辑只把 in_* 换成 i_*）
    reg              in_pkt;                      // 输入侧（I 级）：处在一帧中间
    wire             in_sop = i_valid && !in_pkt;
    always @(posedge clk) begin
        if (rst)          in_pkt <= 1'b0;
        else if (i_valid) in_pkt <= !i_last;
    end

    reg              p_valid, p_last, p_sop, p_small;
    reg  [1023:0]    p_data;
    reg  [6:0]       p_lb, p_lbp, p_lbm;      // p_lbp = 末拍字节 + 124、p_lbm = 末拍字节 − 4（提前算好，O 级只做选择）
    reg  [2:0]       p_err;
    reg              p_tag;                       // 仅 p_sop 拍有意义
    reg  [NE-1:0]    p_ip0_lo, p_ip0_hi, p_ip1_lo, p_ip1_hi, p_vid_eq;
    reg              p_vid_zero;
    reg  [2:0]       p_pcp, p_tos0, p_tos1;
    always @(posedge clk) begin
        p_valid <= i_valid && !rst;
        p_last  <= i_last;
        p_sop   <= in_sop;
        p_data  <= i_data;
        p_lb    <= i_lb;
        p_lbp   <= i_lb + 7'd124;
        p_lbm   <= i_lb - 7'd4;
        p_small <= (i_lb != 7'd0) && (i_lb <= 7'd4);
        p_err   <= i_err;
        p_tag   <= rx_en_q && (i_data[12*8 +: 16] == 16'h0081);      // 字节 12..13 = 0x81 0x00
        p_vid_zero <= ({i_data[14*8 +: 4], i_data[15*8 +: 8]} == 12'd0);
        p_pcp      <= i_data[14*8 + 5 +: 3];
        p_tos0     <= i_data[15*8 + 5 +: 3];
        p_tos1     <= i_data[19*8 + 5 +: 3];
    end
    for (genvar k = 0; k < NE; k++) begin : gen_cmp
        always @(posedge clk) begin
            p_ip0_lo[k] <= (i_data[30*8 +: 16] == e_ip[k*32 +: 16]);    // 不带 tag：目的 IP 在 30..33
            p_ip0_hi[k] <= (i_data[32*8 +: 16] == e_ip[k*32+16 +: 16]);
            p_ip1_lo[k] <= (i_data[34*8 +: 16] == e_ip[k*32 +: 16]);    // 带 tag：34..37
            p_ip1_hi[k] <= (i_data[36*8 +: 16] == e_ip[k*32+16 +: 16]);
            p_vid_eq[k] <= ({i_data[14*8 +: 4], i_data[15*8 +: 8]} == e_vid[k*12 +: 12]);
        end
    end

    // ---------------- H：前瞻寄存器
    reg              h_valid, h_last, h_first, h_tag;
    reg  [1023:0]    h_data;
    reg  [6:0]       h_lb, h_lbm;
    reg  [2:0]       h_err;
    reg  [NE-1:0]    h_hit;
    reg  [2:0]       h_prio;

    // H 送出条件与「P 是本帧末拍且只有 1..4 字节、整个并进 H 这一拍」
    wire             h_emit    = h_valid && (!h_tag || h_last || p_valid);
    wire             h_absorb  = h_valid && h_tag && !h_last && p_valid && p_last && p_small;

    // 本帧（P 是 SOP 时）的命中向量与优先级：P → H，2 级 LUT
    wire [NE-1:0]    sop_hit;
    for (genvar k = 0; k < NE; k++) begin : gen_hit
        assign sop_hit[k] = gid_entry_hit({c_u_ok[k], c_t_any[k], c_t_en[k], c_t_noen[k]},
                                          p_tag ? (p_ip1_lo[k] && p_ip1_hi[k]) : (p_ip0_lo[k] && p_ip0_hi[k]),
                                          p_tag, p_vid_eq[k], p_vid_zero);
    end
    wire [2:0]       sop_prio = trust_pcp_q ? (p_tag ? p_pcp : 3'd0) : (p_tag ? p_tos1 : p_tos0);

    always @(posedge clk) begin
        if (rst) begin
            h_valid <= 1'b0;
        end else if (p_valid && !h_absorb) begin
            h_valid <= 1'b1;                      // 能进就进：H 要么本拍送出，要么本来就空（见文件头）
        end else if (h_emit) begin
            h_valid <= 1'b0;
        end
        // 数据位只用 p_valid 作使能（1 输入）：并入（h_absorb）那拍 H 本来就要清空，装进去也无妨。
        if (p_valid) begin
            h_data  <= p_data;
            h_lb    <= p_lb;
            h_lbm   <= p_lbm;
            h_err   <= p_err;
            h_last  <= p_last;
            h_first <= p_sop;
            if (p_sop) begin
                h_tag  <= p_tag;
                h_hit  <= sop_hit;
                h_prio <= sop_prio;
            end
        end
    end

    // ---------------- O：输出拍
    // 带 tag：第 0 拍去掉字节 12..15，其余拍整体前移 4 B；空出的末 4 B 取下一拍（P）的头 4 B。
    wire [1023:0]    shift_first = {p_data[0 +: 32], h_data[16*8 +: 112*8], h_data[0 +: 12*8]};
    wire [1023:0]    shift_rest  = {p_data[0 +: 32], h_data[4*8 +: 124*8]};
    wire [1023:0]    tag_data    = h_first ? shift_first : shift_rest;
    // 末拍字节数（0 表示 128）：
    //   不带 tag → 原值；带 tag 且 H 是末拍 → m − 4（m = 0 即 128 时得 124）；
    //   带 tag 且并进下一拍的 1..4 字节 → 124 + p_lb（p_lb = 4 时得 128 → 0）；其余为非末拍。
    wire [6:0]       tag_lb      = h_last ? h_lbm : p_lbp;
    always @(posedge clk) begin
        if (rst) begin
            out_valid <= 1'b0;
        end else begin
            out_valid <= h_emit;
        end
        // 数据与边带每拍都装（不用使能，免得 h_emit 扇出到上千个寄存器）；下游只在 out_valid 时用。
        begin
            out_data       <= h_tag ? tag_data : h_data;
            out_last       <= h_tag ? (h_last || h_absorb) : h_last;
            out_last_bytes <= h_tag ? tag_lb : h_lb;
            out_error      <= h_err | (h_absorb ? p_err : 3'd0);
            out_gid_hit    <= |h_hit;
            out_prio       <= h_prio;
            out_tagged     <= h_tag;
        end
    end

    assign busy = i_valid || p_valid || h_valid;
endmodule
`default_nettype wire
