// roce_avm_cdc.sv
// AVMM 单笔访问跨时钟：上游（slot 分流后，clk250m）-> RoCE CSR（core 时钟）。
// 协议同 avm_config：请求单拍、wait 拉高直到 read_valid/write_response。
// 用请求/应答翻转位握手，数据在翻转位同步期间保持不变。
//
// ADDR_LEAD（B0143，默认 0 = 原时序逐位不变）：下游先装 downstream_address / downstream_write_data，下一拍才发单拍
// downstream_read / downstream_write。效果是 core 域所有读源看到的地址比 avm_register 的 reg_en 早两拍（原来早一拍），
// roce_top 的外部读（debug / PFC / CNP / DCQCN / access 快照）因此可以拆成「各读源按地址先寄存 → 下一拍 5 选 1」两级。
// B0142 core_clk：u_avm_cdc|downstream_address → csr_ext_read_value_q −0.058（lv4-7，101 条 / 两个工况），
// 地址走 1.45 ns 到 lane 3 一带的 access 快照 32 选 1 / u_dcqcn 读 mux，再 1.19 + 0.62 ns 回到顶层 5 选 1，挤在一拍。
// 代价：每笔 CSR 访问多 1 个 core 拍（一笔本来就要经两次两级同步往返几十拍）。roce.sdc 的「地址 → u_csr|register_read_value
// 两周期」前提（reg_en 拍地址至少已保持一拍）只会更宽裕；roce_csr 的逐拍检查照常有效。
`default_nettype none
`timescale 1ns/1ps
module roce_avm_cdc #(
    parameter bit ADDR_LEAD = 1'b0
)(
    input  wire         upstream_clk,
    input  wire         upstream_rst_n,
    input  wire  [27:0] upstream_address,
    input  wire         upstream_read,
    input  wire         upstream_write,
    input  wire  [31:0] upstream_write_data,
    output reg          upstream_wait,
    output reg   [31:0] upstream_read_data,
    output reg          upstream_read_valid,
    output wire  [1:0]  upstream_response,
    output reg          upstream_write_response,
    input  wire         downstream_clk,
    input  wire         downstream_rst_n,
    output reg   [27:0] downstream_address,
    output reg          downstream_read,
    // 读访问「地址首拍」脉冲：ADDR_LEAD=1 时是 downstream_read 的前一拍（地址刚装好的那一拍），ADDR_LEAD=0 时就是 downstream_read。
    // 给按读触发副作用的读源（roce_debug 0x0538 读清零）用：它们的读值在这一拍被 roce_top 外部读的第一级取走，
    // 读清也必须在这一拍触发，「置位优先于读清」才能和改前一样不漏事件。
    output wire         downstream_read_lead,
    output reg          downstream_write,
    output reg   [31:0] downstream_write_data,
    input  wire         downstream_wait,
    input  wire  [31:0] downstream_read_data,
    input  wire         downstream_read_valid,
    input  wire         downstream_write_response
);
    assign upstream_response = 2'b00;

    // ---------------- 上游：锁存请求，翻转 request_toggle，等 ack_toggle 回来
    reg         request_toggle, request_is_write;
    reg  [27:0] request_address;
    reg  [31:0] request_data;
    reg  [31:0] response_data;
    reg         ack_toggle;
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    reg  [1:0]  ack_sync;
    reg         ack_seen;
    always @(posedge upstream_clk) begin
        upstream_read_valid     <= 1'b0;
        upstream_write_response <= 1'b0;
        ack_sync <= {ack_sync[0], ack_toggle};
        if (!upstream_rst_n) begin
            upstream_wait  <= 1'b0;
            request_toggle <= 1'b0;
            ack_seen       <= 1'b0;
        end else if (!upstream_wait && (upstream_read || upstream_write)) begin
            upstream_wait    <= 1'b1;
            request_is_write <= upstream_write;
            request_address  <= upstream_address;
            request_data     <= upstream_write_data;
            request_toggle   <= ~request_toggle;
        end else if (upstream_wait && ack_sync[1] != ack_seen) begin
            ack_seen                <= ack_sync[1];
            upstream_wait           <= 1'b0;
            upstream_read_data      <= response_data;
            upstream_read_valid     <= !request_is_write;
            upstream_write_response <= request_is_write;
        end
    end

    // ---------------- 下游：看到 request_toggle 变化就发一次访问，完成后翻转 ack_toggle
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    reg  [1:0]  request_sync;
    reg         request_seen, busy;
    reg         issue_pending, issue_is_write;     // ADDR_LEAD：地址已装、下一拍发读 / 写脉冲
    assign downstream_read_lead = ADDR_LEAD ? (issue_pending && !issue_is_write) : downstream_read;
    always @(posedge downstream_clk) begin
        downstream_read  <= 1'b0;
        downstream_write <= 1'b0;
        request_sync <= {request_sync[0], request_toggle};
        if (!downstream_rst_n) begin
            request_seen  <= 1'b0;
            busy          <= 1'b0;
            ack_toggle    <= 1'b0;
            issue_pending <= 1'b0;
        end else if (!busy && request_sync[1] != request_seen && !downstream_wait) begin
            request_seen          <= request_sync[1];
            busy                  <= 1'b1;
            downstream_address    <= request_address;
            downstream_write_data <= request_data;
            if (ADDR_LEAD) begin
                issue_pending  <= 1'b1;
                issue_is_write <= request_is_write;
            end else begin
                downstream_read  <= !request_is_write;
                downstream_write <= request_is_write;
            end
        end else if (ADDR_LEAD && issue_pending) begin
            // busy 期间地址 / 写数据保持；read_valid / write_response 只会在脉冲之后来，所以这一分支先于下面那条
            issue_pending    <= 1'b0;
            downstream_read  <= !issue_is_write;
            downstream_write <= issue_is_write;
        end else if (busy && (downstream_read_valid || downstream_write_response)) begin
            busy          <= 1'b0;
            response_data <= downstream_read_data;
            ack_toggle    <= ~ack_toggle;
        end
    end
endmodule
`default_nettype wire
