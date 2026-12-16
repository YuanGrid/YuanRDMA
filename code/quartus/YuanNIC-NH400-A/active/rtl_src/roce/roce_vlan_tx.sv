// roce_vlan_tx.sv
// RoCE 发送出口插单层 802.1Q C-tag（mac_clk 域）。位于 roce_loopback 的 tx_out 之后、u_tx_mux（与 QDMA 合流）之前：
// ICRC 已在 roce_tx_out 算完（ICRC 不覆盖 L2，IBTA A17.3.3 CA17-22(b)），环回判断也已做完（环回帧不带 tag），
// 这里只在以太网头里补 4 字节，帧内其余字节原样后移。
//
// 边带 s_sb = {vlan_en, pcp[2:0], vid[11:0]}，由 roce_tx 按 QP 的源 GID 填，**每拍相同**（整帧不变）：
//   vlan_en = 0 的帧原样通过（同样过一级输出 skid，多 1 拍延迟）；
//   vlan_en = 1 的帧：输出首拍 = {字节 0..11, 81 00 TCI_hi TCI_lo, 字节 12..123}，之后每拍 = {上一拍的字节 124..127, 字节 0..123}；
//   TCI = {PCP, DEI = 0, VID}。末拍字节数 m（0 = 128）：m + 4 ≤ 128 时本拍就是末拍、字节数 (m + 4) mod 128；
//   m ≥ 125 时本拍满 128 字节、不是末拍，下一拍补一拍（只有上一拍剩下的 m + 4 − 128 = 1..4 字节），补拍期间 s_ready = 0。
//
// 时序（415 MHz）：上游 roce_loopback 的 tx_out_* 是 roce_skid 的寄存器输出，这里不再加输入 skid；输出走 roce_skid，
//   m_* 与 s_ready 的来源都是寄存器（s_ready = skid 的寄存 ready & !extra）。数据每一位是 1 级 LUT，输入全是寄存器：
//   字节 16..127 = (extra | vlan) ? s[b-4] : s[b]（4 输入）；字节 4..11 = (extra | vlan & in_pkt) ? s[b-4] : s[b]（5 输入）；
//   字节 0..3 把 s[b-4] 换成 carry；字节 12..15 再多一个 tag 位（6 输入）。vlan 取自 s_sb[15]（上游寄存器），
//   in_pkt / extra 是本模块寄存器——三者各扇出约 1024 个 LUT，靠 Quartus 复制寄存器；末拍字节数 7 位加 4。
`default_nettype none
`timescale 1ns/1ps
module roce_vlan_tx #(
    parameter int DATA_W = 1024,
    parameter int LB_W   = 7,                  // 末拍字节数（0 = 满 128）
    parameter int SB_W   = 16                  // 边带 {vlan_en, pcp[2:0], vid[11:0]}
)(
    input  wire               clk,             // mac_clk
    input  wire               rst,
    input  wire               s_valid,
    output wire               s_ready,
    input  wire [DATA_W-1:0]  s_data,
    input  wire [LB_W-1:0]    s_last_bytes,
    input  wire               s_last,
    input  wire [SB_W-1:0]    s_sb,
    output wire               m_valid,
    input  wire               m_ready,
    output wire [DATA_W-1:0]  m_data,
    output wire [LB_W-1:0]    m_last_bytes,
    output wire               m_last,
    output wire               extra_beat       // 观测：本拍在送补拍
);
    localparam int NB = DATA_W / 8;

    reg              in_pkt;                   // 本帧首拍已收（下一拍是帧内非首拍）
    reg              extra;                    // 下一拍要送补拍
    reg  [31:0]      carry;                    // 上一拍的字节 124..127
    reg  [LB_W-1:0]  extra_lb;                 // 补拍字节数

    wire             vlan  = s_sb[SB_W-1];
    wire [15:0]      tci   = {s_sb[14:12], 1'b0, s_sb[11:0]};
    wire [31:0]      tag_b = {tci[7:0], tci[15:8], 8'h00, 8'h81};          // 线上字节 12..15 = 81 00 TCI_hi TCI_lo
    // 末拍放不下 4 B：m = 0（满 128）或 m ≥ 125
    wire             big   = s_last && ((s_last_bytes == '0) || (s_last_bytes >= LB_W'(NB - 3)));
    wire [LB_W-1:0]  lb4   = s_last_bytes + LB_W'(4);                       // (m + 4) mod 128：放得下 = 本拍字节数，放不下 = 补拍字节数

    wire             skid_ready;
    assign s_ready = skid_ready && !extra;
    wire             take    = s_valid && s_ready;
    wire             o_valid = extra || s_valid;

    wire [DATA_W-1:0] shifted   = {s_data[DATA_W-33:0], carry};                          // 字节 b ← s 字节 b-4，0..3 ← carry
    wire [DATA_W-1:0] first_ins = {s_data[DATA_W-33:12*8], tag_b, s_data[12*8-1:0]};     // 0..11 原样，12..15 tag，16.. ← s 字节 b-4
    wire [DATA_W-1:0] o_data    = extra ? shifted : (!vlan ? s_data : (in_pkt ? shifted : first_ins));
    wire              o_last    = extra ? 1'b1 : (vlan ? (s_last && !big) : s_last);
    wire [LB_W-1:0]   o_lb      = extra ? extra_lb : (vlan ? ((s_last && !big) ? lb4 : '0) : s_last_bytes);

    always @(posedge clk) begin
        if (rst) begin
            in_pkt <= 1'b0;
            extra  <= 1'b0;
        end else if (skid_ready) begin
            if (extra)
                extra <= 1'b0;                 // 补拍本拍送出
            else if (s_valid) begin
                in_pkt <= !s_last;
                extra  <= vlan && big;
            end
        end
    end
    always @(posedge clk) begin
        if (take) begin
            carry    <= s_data[DATA_W-32 +: 32];
            extra_lb <= lb4;
        end
    end
    assign extra_beat = extra && skid_ready;

    roce_skid #(.WIDTH(DATA_W + LB_W + 1)) u_skid (
        .clk(clk), .rst(rst),
        .s_valid(o_valid), .s_ready(skid_ready),
        .s_data({o_last, o_lb, o_data}),
        .m_valid(m_valid), .m_ready(m_ready),
        .m_data({m_last, m_last_bytes, m_data})
    );

    // synthesis translate_off
    // 边带必须整帧不变（roce_tx 每拍填同一个值）；帧内变了说明上游拼错帧
    reg [SB_W-1:0] sb_q;
    always @(posedge clk) begin
        if (take && !in_pkt) sb_q <= s_sb;
        if (!rst && take && in_pkt && s_sb != sb_q)
            $fatal(1, "roce_vlan_tx: 帧内边带变了 %h -> %h", sb_q, s_sb);
    end
    // synthesis translate_on
endmodule
`default_nettype wire
