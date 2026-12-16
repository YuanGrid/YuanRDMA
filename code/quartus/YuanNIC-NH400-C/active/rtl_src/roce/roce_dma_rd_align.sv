// roce_dma_rd_align.sv
// BAS 读数据整形：把 128 B 对齐的 1024 bit 读回拍，按请求的 addr[6:0]/transfer_length 转成
// 从第 0 字节开始的 1024 bit 流（tkeep 只在最后一拍不满），每个请求以 tlast 结束。
//
// 1024 bit 版本（B6386）：输入一拍 128 B、输出一拍 128 B，输入输出同宽，一拍一段。
// 旧版输出 512 bit，需要 half_index[0] 把每个 128 B 读回拍拆成两个 64 B 半拍，in_ready
// 每两拍才拉高一次，成了 TX 取 payload 的限速点（2 拍/128 B）。
// 因为 start offset s < 128 = BEAT_BYTES，首拍一定有用，不需要 first_useful_beat；
// 跨拍拼接用 {in_data, previous_beat} 的 2048 位桶形移位完成，与 roce_skip_align 同构。
//
// DW 参数化：DW=2048 时输入是 pcie 域拼好的「256 B 对齐双拍」，
// 起点偏移 s = addr[7:0]（0..255，8 位移位，LUT6 下与 7 位同为 4 级），输出一拍 256 B。
// 拍数公式与 DW=1024 同构：beat_count = ceil((s + length) / BEAT_BYTES)。
// DW=1024（默认）与参数化之前逐位等价。
//
// 请求间零空泡（B6415）：
// B6414 及以前每个请求固定多 3 拍——c0 装 meta（meta_ready = !request_active，必须等上一请求
// 完全结束）、c1 首拍只存不出（拼接要上一拍）、末尾单独一拍 finish 清 request_active。
// 1 KB 对齐请求 11 拍只出 8 拍（占空 0.727），是 server read_bw 单 lane 的墙
// （125 MHz 下理论 93.1 Gb/s，实测 89.81）。现在：
//   1. 预取寄存器 next_*：meta_ready = !next_valid（纯寄存器，不吃 out_ready 那条长组合链），
//      当前请求结束的同一拍（request_done）就把下一请求装进来，下一拍直接取它的首拍；
//      空闲时 meta 直接旁路进当前请求，不多一拍延迟。
//   2. byte_shift == 0 时不需要拼接：每取一拍就出一拍（out_data = in_data），没有首拍只存、
//      也没有末尾 flush。1 KB 对齐 = 8 拍/请求。
//   3. byte_shift != 0 仍按原拼接：读回 N = ceil((s+L)/128) 拍，首拍只存；
//      N == ceil(L/128) 时末尾还要一拍 flush。1 KB 非对齐 = 9 拍/请求。
//   4. out_tag / out_error 与当前请求的 cur_tag / error_seen 分开：请求切换与末拍输出同拍发生，
//      末拍还在输出寄存器里等 out_ready 时，cur_tag 已经是下一请求的了。
//
// 计数比较改寄存标志（core_clk 时序）：
//   原 core_clk 关键路径：bytes_remaining → 13 位或（!= 0）→ emit_on_consume → 输出 / bytes_remaining 写使能，
//   6 级逻辑；emit_on_consume 要扇出到 2048 位 out_data 的装载使能，被拉到离源很远的位置，要走两段长线。
//   现在 beats_left / bytes_remaining 的四个比较都由寄存标志给出，与计数器在同一组条件下同拍装载：
//     need_beat   = (beats_left != 0)          last_beat   = (beats_left == 1)
//     br_nz       = (bytes_remaining != 0)     last_output = (bytes_remaining <= BEAT_BYTES)
//     br_hi       = (bytes_remaining > BEAT_BYTES/2)（out_hi 的来源）
//   emit_on_consume / request_done 只剩 1 位寄存器与 out_ready / in_valid 的与或；output_bytes（13 位取小）也不用了：
//   last_output ? bytes_remaining : BEAT_BYTES，所以 bytes_remaining − output_bytes = last_output ? 0 : bytes_remaining − BEAT_BYTES。
//   逐拍等价：标志与计数器只在下面同一个 always 块、同一组条件下写（推进 / flush / 请求切换），写入值按定义从写入前的值推出；
//   复位不碰计数器也不碰标志。上电后到第一次装载之前两者可能不一致，但那段时间 request_active = 0，标志没人读
//   （所有读点都与 request_active 相与，out_* 只在推进 / flush 时装载）。test/sim/rd_align_flags 逐拍核对全部输出脚。
`default_nettype none
`timescale 1ns/1ps
module roce_dma_rd_align #(
    parameter int TAG_W = 4,
    parameter int DW    = 1024,
    parameter int AW    = $clog2(DW/8)          // meta_address_low 位宽 = 拍内字节偏移
)(
    input  wire               clk,
    input  wire               rst,
    // 请求元数据（与 AR 同序）
    input  wire               meta_valid,
    output wire               meta_ready,
    input  wire  [AW-1:0]     meta_address_low,
    input  wire  [12:0]       meta_length,        // 1..4096
    input  wire  [TAG_W-1:0]  meta_tag,
    // BAS 读回拍（已过 CDC）
    input  wire               in_valid,
    output wire               in_ready,
    input  wire  [DW-1:0]     in_data,
    input  wire               in_error,
    // 输出
    output reg                out_valid,
    input  wire               out_ready,
    output reg   [DW-1:0]     out_data,
    output reg   [DW/8-1:0]   out_keep,
    output reg                out_last,
    output reg   [TAG_W-1:0]  out_tag,
    output reg                out_error,
    // out_keep 高半（字节 DW/16 及以上）是否有 1 = |out_keep[DW/8-1:DW/16]，与 out_keep 同拍装载的寄存器。
    // 给下游 roce_dma_rd_narrow 判「要不要拆拍」用，省掉它对 keep 高半的 128 位或（B0138 core_clk
    // out_keep → u_rd_narrow reduce_or → s_ready → 本模块 can_advance → 输出寄存器使能，lv6，+0.025；
    // bytes_remaining → u_rd_narrow reduce_or，lv7，+0.040）。out_keep 只在下面两处装 low_bits_mask(output_bytes)，
    // 其高半非 0 ⇔ output_bytes > BEAT_BYTES/2 ⇔ bytes_remaining > BEAT_BYTES/2（output_bytes = min(bytes_remaining, BEAT_BYTES)）。
    output reg                out_hi
);
    localparam int BEAT_BYTES = DW / 8;             // 128 / 256
    localparam int SHIFT_W    = AW;                 // 7 / 8
    localparam int BYTE_W     = AW + 1;             // 可表示 0..BEAT_BYTES
    localparam [12:0] BEAT_BYTES_V = 13'(BEAT_BYTES);

    // ---------------------------------------------------------------- 当前请求
    reg                request_active;
    reg  [6:0]         beats_left;                  // 还要从上游取几拍（1..33）
    reg                need_beat;                   // = (beats_left != 0)
    reg                last_beat;                   // = (beats_left == 1)
    reg  [SHIFT_W-1:0] byte_shift;
    reg                shift_zero;                  // byte_shift == 0：直出，不拼接
    reg  [12:0]        bytes_remaining;             // 还要输出几个字节
    reg                br_nz;                       // = (bytes_remaining != 0)
    reg                last_output;                 // = (bytes_remaining <= BEAT_BYTES)：本拍输出是本请求末拍
    reg                br_hi;                       // = (bytes_remaining > BEAT_BYTES/2)
    reg  [TAG_W-1:0]   cur_tag;
    reg                error_seen;
    reg                have_previous_beat;
    reg  [DW-1:0]      previous_beat;

    // ---------------------------------------------------------------- 预取的下一请求
    reg                next_valid;
    reg  [6:0]         next_beats;
    reg  [SHIFT_W-1:0] next_shift;
    reg                next_shift_zero;
    reg  [12:0]        next_length;
    reg  [TAG_W-1:0]   next_tag;
    reg                next_need, next_last_beat, next_nz, next_last_out, next_hi;   // 同上五个标志，按 next_beats / next_length 算

    // 一拍装下整个 skip 范围（s < 128），所以 beat_count = ceil((s + length) / 128)
    wire [13:0]  meta_end_offset = 14'(meta_address_low) + {1'b0, meta_length};
    wire [13:0]  meta_beat_count = (meta_end_offset + 14'(BEAT_BYTES - 1)) >> SHIFT_W;
    // meta 装入时的五个标志（与 beats_left <= meta_beat_count[6:0]、bytes_remaining <= meta_length 对应）。
    // meta_beat_count == 0 ⇔ 偏移与长度都为 0（14 位和不溢出），直接用或，不经加法器。
    wire          meta_need      = (meta_address_low != '0) || (meta_length != 13'd0);
    wire          meta_last_beat = (meta_beat_count[6:0] == 7'd1);
    wire          meta_nz        = (meta_length != 13'd0);
    wire          meta_last_out  = (meta_length <= BEAT_BYTES_V);
    wire          meta_hi        = (meta_length > 13'(BEAT_BYTES / 2));

    wire          can_advance  = !out_valid || out_ready;

    // 取一拍；取到的这一拍能不能马上出一拍：对齐时总能，非对齐时要有上一拍可拼。
    wire          consume_beat = request_active && can_advance && need_beat && in_valid;
    wire          emit_on_consume = consume_beat && (shift_zero || have_previous_beat) && br_nz;
    // 请求结束的三种方式（都要求 can_advance，与原来的 finish_request 同条件）：
    //   a) 取最后一拍的同时出最后一拍（对齐；或非对齐且读回拍数 = 输出拍数 + 1）
    //   b) 上游已取完，还剩 previous_beat 里的尾巴 → flush 出最后一拍
    //   c) 长度为 0 的退化请求：不出拍，直接结束（保持原行为）
    wire          done_on_consume = emit_on_consume && last_beat && last_output;
    wire          flush_previous  = request_active && can_advance && !need_beat && br_nz;
    wire          finish_empty    = request_active && can_advance && !need_beat && !br_nz;
    wire          request_done    = done_on_consume || flush_previous || finish_empty;
    wire          current_free    = !request_active || request_done;

    assign in_ready   = request_active && can_advance && need_beat;
    assign meta_ready = !next_valid;
    wire          meta_take = meta_valid && !next_valid;

    function automatic [BEAT_BYTES-1:0] low_bits_mask(input [BYTE_W-1:0] count);
        low_bits_mask = (count >= BYTE_W'(BEAT_BYTES)) ? {BEAT_BYTES{1'b1}}
                                                       : (({{(BEAT_BYTES-1){1'b0}}, 1'b1} << count) - 1);
    endfunction

    function automatic [DW-1:0] shift_right_bytes(input [2*DW-1:0] value, input [SHIFT_W-1:0] shift);
        shift_right_bytes = DW'(value >> {shift, 3'b000});
    endfunction

    // 本拍输出的 keep：末拍按剩余字节数（last_output 时 bytes_remaining ≤ BEAT_BYTES，低 BYTE_W 位就是全值），否则整拍
    wire [BEAT_BYTES-1:0] out_keep_next = last_output ? low_bits_mask(bytes_remaining[BYTE_W-1:0]) : {BEAT_BYTES{1'b1}};
    // 推进一拍后的剩余字节与标志（非末拍时 bytes_remaining > BEAT_BYTES，减完仍非 0）
    wire [12:0]   br_after_emit   = last_output ? 13'd0 : (bytes_remaining - BEAT_BYTES_V);
    wire          lo_after_emit   = last_output || (bytes_remaining <= 13'(2 * BEAT_BYTES));
    wire          hi_after_emit   = !last_output && (bytes_remaining > 13'(BEAT_BYTES + BEAT_BYTES / 2));

    always @(posedge clk) begin
        if (rst) begin
            request_active <= 1'b0;
            next_valid     <= 1'b0;
            out_valid      <= 1'b0;
        end else begin
            if (out_valid && out_ready)
                out_valid <= 1'b0;

            // ---------------------------------------------------- 当前请求推进
            if (consume_beat) begin
                beats_left         <= beats_left - 7'd1;
                need_beat          <= !last_beat;                    // 减 1 后非 0 ⇔ 原来 != 1
                last_beat          <= (beats_left == 7'd2);          // 减 1 后 == 1 ⇔ 原来 == 2
                error_seen         <= error_seen | in_error;
                have_previous_beat <= 1'b1;            // previous_beat 本身在下面单独装（不受 rst 门控）
                if (emit_on_consume) begin
                    out_valid <= 1'b1;
                    out_data  <= shift_zero ? in_data
                                            : shift_right_bytes({in_data, previous_beat}, byte_shift);
                    out_keep  <= out_keep_next;
                    out_hi    <= br_hi;
                    out_last  <= last_output;
                    out_tag   <= cur_tag;
                    out_error <= error_seen | in_error;
                    bytes_remaining <= br_after_emit;
                    br_nz           <= !last_output;
                    last_output     <= lo_after_emit;
                    br_hi           <= hi_after_emit;
                end
            end else if (flush_previous) begin
                // 输入已取完但还有字节没输出：最后一拍靠 previous_beat 右移补齐（只有非对齐会走到）
                out_valid <= 1'b1;
                out_data  <= shift_right_bytes({{DW{1'b0}}, previous_beat}, byte_shift);
                out_keep  <= out_keep_next;
                out_hi    <= br_hi;
                out_last  <= 1'b1;
                out_tag   <= cur_tag;
                out_error <= error_seen;
                bytes_remaining <= 13'd0;
                br_nz           <= 1'b0;
                last_output     <= 1'b1;
                br_hi           <= 1'b0;
            end

            // ---------------------------------------------------- 请求切换（写在后面，覆盖上面的推进）
            // 当前请求本拍结束（或本来就空）时，优先装预取的那个；预取为空就把输入口的 meta 直接装进来。
            if (current_free) begin
                if (next_valid) begin
                    request_active     <= 1'b1;
                    beats_left         <= next_beats;
                    need_beat          <= next_need;
                    last_beat          <= next_last_beat;
                    bytes_remaining    <= next_length;
                    br_nz              <= next_nz;
                    last_output        <= next_last_out;
                    br_hi              <= next_hi;
                    cur_tag            <= next_tag;
                    error_seen         <= 1'b0;
                    have_previous_beat <= 1'b0;
                    next_valid         <= 1'b0;
                end else if (meta_valid) begin
                    request_active     <= 1'b1;
                    beats_left         <= meta_beat_count[6:0];
                    need_beat          <= meta_need;
                    last_beat          <= meta_last_beat;
                    bytes_remaining    <= meta_length;
                    br_nz              <= meta_nz;
                    last_output        <= meta_last_out;
                    br_hi              <= meta_hi;
                    cur_tag            <= meta_tag;
                    error_seen         <= 1'b0;
                    have_previous_beat <= 1'b0;
                end else begin
                    request_active     <= 1'b0;
                end
            end

            // 当前请求还在跑：meta 先停在预取寄存器（beat 数提前算好，切换时只搬寄存器）
            if (meta_take && !current_free) begin
                next_valid      <= 1'b1;
                next_beats      <= meta_beat_count[6:0];
                next_shift      <= meta_address_low[SHIFT_W-1:0];
                next_shift_zero <= (meta_address_low == '0);
                next_length     <= meta_length;
                next_tag        <= meta_tag;
                next_need       <= meta_need;
                next_last_beat  <= meta_last_beat;
                next_nz         <= meta_nz;
                next_last_out   <= meta_last_out;
                next_hi         <= meta_hi;
            end
        end
    end

    // 移位量 byte_shift / shift_zero（时序）：装载条件与上面「请求切换」两支相同，但不受 rst 门控。
    // 原来复位进了 2048 位桶形移位控制寄存器的装载使能：扇出几百的 rst_dma 走长线到 byte_shift 的装载使能，
    //   再扇出到各个 byte_shift 复制品，是 core_clk 上余量较小的一类路径。
    // 逐拍等价：二者只在 request_active = 1 时被读（consume_beat / flush_previous 都要求它），而 request_active
    //   复位后只能经「请求切换」置 1，那一拍 rst = 0、这里以同一条件装入同一个值；复位期间这里多装的值没人读。
    // previous_beat（core_clk 时序）：原来在上面的 else 支里随 consume_beat 装，装载使能 = !rst & consume_beat，
    //   rst_dma → u_rd_align previous_beat（DW 位）余量很小：复位进了 DW 位数据寄存器的使能。
    //   逐拍等价：previous_beat 只在 have_previous_beat = 1（emit_on_consume 的拼接）或 flush_previous 时被读，两者都要求
    //   request_active = 1 且本请求里已经取过至少一拍（flush 要 need_beat 被取到 0）；复位把 request_active 清 0，之后的请求装载
    //   清 have_previous_beat，所以复位后第一次被读之前一定有一拍复位外的 consume_beat 以同一条件装入同一个值。
    //   复位第一拍（request_active 还没清）里的 consume_beat 会让这里多装一拍，没人读（test/sim/rd_align_flags 逐拍 + 内部核对）。
    always @(posedge clk) begin
        if (consume_beat)
            previous_beat <= in_data;
    end

    always @(posedge clk) begin
        if (current_free) begin
            if (next_valid) begin
                byte_shift <= next_shift;
                shift_zero <= next_shift_zero;
            end else if (meta_valid) begin
                byte_shift <= meta_address_low[SHIFT_W-1:0];
                shift_zero <= (meta_address_low == '0);
            end
        end
    end
endmodule
`default_nettype wire
