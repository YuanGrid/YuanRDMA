// d2h_tlp_pad.sv（2026-12-02）
// D2H（eth0 收，qdma_top → MCDMA AXI-ST D2H）帧尾补 4 字节，绕开 MCDMA IP 的帧长规则：
//   交给 MCDMA 的帧长 L（不含 FCS）满足 L % 512 ∈ 1..4 时，MCDMA 把帧的最后一个 TLP 生成成 Length = 1 DW、FirstBE = F、
//   LastBE = 1/3/7/F（1 DW 的 TLP LastBE 必须为 0）→ root port 记 MalfTLP，BIOS 默认（致命）下平台复位。
//   板上 ping 帧长扫描 60..1514 只有 513–516、1025–1028 出错（8 中 8）。MPS = 512、RX 缓冲 4 KB 对齐，所以按帧内偏移 512 周期。
//   用户手册对 D2H 帧尾长度没有任何限制——这条只是板上归纳，没有厂商文档背书。
// 做法：这种帧的末拍多给 4 个字节（empty − 4，补的字节清 0），最后一个 TLP 变成 2 DW（FirstBE = F、LastBE = 1/3/7/F，合法；
//   L % 512 ∈ 5..8 的帧板上本来就正常）。拍数不变（末拍只有 1..4 字节，补完 ≤ 8 字节），valid / ready / eof / 通道号原样透传。
//   驱动 RX 缓冲 4096 B（512 的倍数），帧长 ≤ 缓冲时补完也 ≤ 缓冲；多描述符帧按整帧偏移算，同样成立。
//   代价：这 8/512 的帧长在主机侧多 4 个 0 字节（IPv4 / IPv6 / ARP 按自身长度裁掉；tcpdump / packet socket 看得到；rx_bytes 多计 4）。
// 时序（pcie_app_clk 500 MHz）：纯组合 + 2 位拍计数，接在 qdma 输出寄存器与 u_d2h_pre_slice 的输入寄存器之间（同在 qdma 出口一侧，
//   不在到 MCDMA 的长线上）。pad = eof & (sof | 拍号 % 4 == 0) & empty[6:2] 全 1；
//   empty[2] 与数据字节 1..7 各是 data / empty[1:0] / pad 项的 1 级 LUT，合计 2 级（empty[6:2] 全 1 & eof 一级，其余并进第二级）。
`default_nettype none
`timescale 1ns/1ps
module d2h_tlp_pad #(
    parameter int DW = 1024,                     // 只支持 1024（128 B/拍，512 B = 4 拍）
    parameter int EW = 7
)(
    input  wire          clk,
    input  wire          rst,
    input  wire          s_valid,
    input  wire          s_ready,                // 下游（u_d2h_pre_slice）的 ready，只用来数拍
    input  wire          s_sof,
    input  wire          s_eof,
    input  wire [EW-1:0] s_empty,                // 末拍空字节数 0..127
    input  wire [DW-1:0] s_data,
    output wire [EW-1:0] m_empty,
    output wire [DW-1:0] m_data,
    output wire          pad_fire                // 补了一帧（握手那拍），给计数器
);
    // 拍号 % 4：下一拍（若不是 sof）在帧内的序号 % 4。sof 拍强制当 0，eof 后清 0。
    reg  [1:0] beat_mod4;
    always @(posedge clk) begin
        if (rst)
            beat_mod4 <= 2'd0;
        else if (s_valid && s_ready)
            beat_mod4 <= s_eof ? 2'd0 : (s_sof ? 2'd1 : beat_mod4 + 2'd1);
    end
    wire tail_1to4 = s_eof && (&s_empty[EW-1:2]);         // 末拍只有 1..4 个有效字节（empty 124..127）
    wire pad       = tail_1to4 && (s_sof || (beat_mod4 == 2'd0));
    assign pad_fire = s_valid && s_ready && pad;

    // empty 124..127 → 120..123：只有 bit 2 由 1 变 0
    assign m_empty = {s_empty[EW-1:3], s_empty[2] & ~pad, s_empty[1:0]};
    // 补的 4 个字节（有效字节之后，落在字节 1..7）清 0：字节 j 要清 ⇔ j ≥ 128 − empty ⇔ j + empty[1:0] ≥ 4
    genvar j;
    generate
        for (j = 0; j < DW / 8; j = j + 1) begin : g_byte
            if (j >= 1 && j <= 7) begin : g_pad
                wire clr = pad && ((j + s_empty[1:0]) >= 4);
                assign m_data[j*8 +: 8] = clr ? 8'd0 : s_data[j*8 +: 8];
            end else begin : g_pass
                assign m_data[j*8 +: 8] = s_data[j*8 +: 8];
            end
        end
    endgenerate
endmodule
`default_nettype wire
