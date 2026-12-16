// roce_skid.sv
// 两级 skid（全寄存器 register slice）：s 侧 ready 与 m 侧 valid/data 全部由寄存器驱动，
// 两侧的组合路径在这里彻底断开；m_ready 一直为 1 时吞吐 1 拍/拍，只多 1 拍固定延迟。
//
// 与 util/axi_stream_register_slice.sv 的 "full" 模式同构，区别只在：
//   - 数据寄存器不挂复位（只复位两个 valid 位）。挂同步复位会让 dp_rst 扇出到每一位
//     数据的 sclr，B6416 里 dp_rst 的扇出本身就是第二大违例组；
//   - 一个打平的 WIDTH 位数据口，调用方自己拼 {tag, last, keep, data}。
//
// 不变式：main 空时 skid 必空（只有 main 满且没被取走时才往 skid 里存）。
//
// RING（B0143，默认 0 = 上面的 main / skid 结构，逐字不变）：同一组端口换成 2 项环形缓冲实现。
//   端口上 roce_skid 本来就是深度 2 的 FIFO：s_ready = 「存了不到 2 拍」、m_valid = 「至少存了 1 拍」、m_data = 队头，
//   两种实现的 s_ready / m_valid 都是寄存器、按同一个 push = s_valid && s_ready、pop = m_valid && m_ready 推进，
//   所以逐拍相同；m_valid = 1 时 m_data 相同（队头同一拍数据）。m_valid = 0 时 m_data 不同（RING 的空项每拍跟着 s_data），
//   下游只在 m_valid 时用。
//   为什么要它：main / skid 结构里 main_data 的装载使能是 (!main_valid || m_ready)，下游组合出来的 m_ready 要驱动
//   WIDTH 位的使能。B0142 mac_clk 的 u_tx_out|u_split_skid（−0.113，m_ready 来自 u_pfc_egress 按队头优先级算的 hold，
//   末跳 LUT → 远端 ENA 0.886 ns）、u_loopback|u_ska（rx_demux 的 ready）、core_clk lane 3 的 u_pay_eng_skid ↔
//   u_write_data_skid 都是这一类。RING 里：
//     - m_ready 只进 pop → 读指针、两个占用位、两个端口寄存器（5 个触发器）；
//     - s_valid 只进 push → 写指针、两个占用位、两个端口寄存器；
//     - 第 k 项数据在「本项空闲」时每拍装 s_data（使能只看本项占用位 occ[k]，寄存器直出），push 那拍装进去的正是
//       那拍的 s_data，之后 occ[k] = 1 保持到被读走；
//     - m_data = 两项按读指针 2 选 1。代价：m_data 到下游多 1 级 LUT（读指针是寄存器，可复制）。
//   所以只给「m_ready / s_valid → 使能」是瓶颈、m_data 下游余量够的实例开。
`default_nettype none
`timescale 1ns/1ps
module roce_skid #(
    parameter int WIDTH = 64,
    parameter bit RING  = 1'b0
)(
    input  wire              clk,
    input  wire              rst,
    input  wire              s_valid,
    output wire              s_ready,
    input  wire [WIDTH-1:0]  s_data,
    output wire              m_valid,
    input  wire              m_ready,
    output wire [WIDTH-1:0]  m_data
);
    reg              main_valid, skid_valid;
    reg  [WIDTH-1:0] main_data,  skid_data;

    // RING=0 时端口就是这三个寄存器；RING=1 时这组寄存器照样按同一组握手推进（仿真里 test_platform 按名字读 main_valid /
    // skid_valid，值与 RING 的端口寄存器逐拍相同），但没有读者，综合时整组删掉。
    wire             ring_s_ready, ring_m_valid;
    wire [WIDTH-1:0] ring_m_data;
    assign s_ready = RING ? ring_s_ready : !skid_valid;
    assign m_valid = RING ? ring_m_valid : main_valid;
    assign m_data  = RING ? ring_m_data  : main_data;

    always @(posedge clk) begin
        if (rst) begin
            main_valid <= 1'b0;
            skid_valid <= 1'b0;
        end else if (!main_valid || m_ready) begin
            // main 本拍空出（或本来就空）：优先补 skid 里压着的那一拍，否则直接收上游
            if (skid_valid) begin
                main_valid <= 1'b1;
                skid_valid <= 1'b0;
            end else begin
                main_valid <= s_valid;
            end
        end else if (s_valid && !skid_valid) begin
            // main 满且没被取走，上游本拍又握手成功（s_ready = !skid_valid = 1）：压进 skid
            skid_valid <= 1'b1;
        end
    end

    // 数据通路不复位。main_data 与上面 valid 的分支一一对应；skid_data 只要 skid 空就每拍跟着 s_data 走，
    // 装载使能只看本地的 skid_valid，与 m_ready 无关（B0123）。skid_data 只在 skid_valid=1 时被读，而 skid_valid
    // 置位的那一沿 skid 必空、采到的正是同一拍的 s_data，所以端口行为逐拍不变。原来的使能带着 m_ready，
    // 下游组合出来的 ready 要同时驱动 main_data 与 skid_data 两组 WIDTH 位的使能（RX payload 2305 位时扇出翻倍）。
    always @(posedge clk) begin
        if (!main_valid || m_ready) begin
            if (skid_valid) main_data <= skid_data;
            else if (s_valid) main_data <= s_data;
        end
        if (!skid_valid) skid_data <= s_data;
    end

    generate
        if (RING) begin : g_ring
            // 端口寄存器：mv = 存了 ≥ 1 拍（m_valid），sr = 存了 ≤ 1 拍（s_ready）。三种状态：
            //   0 拍 = !mv；1 拍 = mv && sr；2 拍 = !sr。复位后 0 拍（mv = 0、sr = 1），与 g_main 复位后 skid_valid = 0 相同。
            reg              mv, sr;
            reg              wr_ptr, rd_ptr;
            reg  [1:0]       occ;
            reg  [WIDTH-1:0] ent0, ent1;

            assign ring_s_ready = sr;
            assign ring_m_valid = mv;
            assign ring_m_data  = rd_ptr ? ent1 : ent0;

            wire push = s_valid && sr;
            wire pop  = mv && m_ready;

            always @(posedge clk) begin
                if (rst) begin
                    mv     <= 1'b0;
                    sr     <= 1'b1;
                    wr_ptr <= 1'b0;
                    rd_ptr <= 1'b0;
                    occ    <= 2'b00;
                end else begin
                    if (!mv) begin                    // 0 拍
                        mv <= push;
                        sr <= 1'b1;
                    end else if (sr) begin            // 1 拍
                        mv <= push || !pop;
                        sr <= pop || !push;
                    end else begin                    // 2 拍（此时 push 恒 0）
                        mv <= 1'b1;
                        sr <= pop;
                    end
                    if (push) begin
                        wr_ptr      <= !wr_ptr;
                        occ[wr_ptr] <= 1'b1;
                    end
                    if (pop) begin
                        rd_ptr      <= !rd_ptr;
                        occ[rd_ptr] <= 1'b0;
                    end
                end
            end

            // 数据不复位、使能只看本项占用位。push 与 pop 同拍时两者指向不同的项（1 拍状态下 wr_ptr != rd_ptr），
            // 上面 occ 的两条赋值不冲突。
            always @(posedge clk) begin
                if (!occ[0]) ent0 <= s_data;
                if (!occ[1]) ent1 <= s_data;
            end

            // synthesis translate_off
            // 占用位与端口寄存器的一致性：mv = |occ，sr = !&occ；有数据时队头那项必占用。
            // 只在见过一次复位之后查：上电初值（仿真里全 0）下 sr = 0、occ = 00，复位前本来就不满足 sr = !&occ。
            reg rst_seen = 1'b0;
            always @(posedge clk) if (rst) rst_seen <= 1'b1;
            always @(posedge clk) begin
                if (rst_seen && !rst && ((mv != (|occ)) || (sr != !(&occ)) || (mv && !occ[rd_ptr])))
                    $fatal(1, "roce_skid RING：状态不一致 mv=%0d sr=%0d occ=%b rd=%0d wr=%0d", mv, sr, occ, rd_ptr, wr_ptr);
            end
            // synthesis translate_on
        end else begin : g_no_ring
            assign ring_s_ready = 1'b0;
            assign ring_m_valid = 1'b0;
            assign ring_m_data  = '0;
        end
    endgenerate
endmodule
`default_nettype wire
