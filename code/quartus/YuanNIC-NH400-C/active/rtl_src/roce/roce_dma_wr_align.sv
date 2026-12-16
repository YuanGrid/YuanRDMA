// roce_dma_wr_align.sv
// BAS 写数据整形：把从第 0 字节开始的 DW 位输入流，按 addr[6:0] 移位，
// 拼成以 128 B 对齐半拍为单位的写数据并生成 wstrb。请求跨页时由 roce_dma 拆成两个 burst，
// request_first_burst_beats 为第一个 burst 的 128 B 拍数（0 表示不跨页），在该拍也输出 write_last。
//
// 1024 bit 版本（B6386）：输入一拍 128 B、输出一拍 128 B，输入输出同宽，一拍一段。
// 旧版输入 512 bit，要把两个 64 B 半拍锁存进 low_half_data 才凑得出一条 1024 bit 写拍，
// take_input 每两拍才拉高一次，是 RX 写回 PCIe 的限速点（2 拍/128 B）。
//
// DW=2048：输入一拍 256 B、输出一拍 256 B（每个 core 拍吃 1 个输入拍）。输出拍由两个 128 B 半拍组成，
// 半拍 h 对应 BAS 的第 (2*beat_index + h) 个 W 拍；AW 仍按 128 B 拍生成（roce_dma 不变），
// 所以 burst 边界（头拍拆分、跨页）可能落在一个输出拍的中间：每个半拍各给一位 write_last，
// 请求总拍数为奇数时最后一个输出拍的高半拍不发（write_half_valid[1]=0）。pcie 域再拆回 1024 位。
//
// 记 s = addr[6:0]（AW 按 128 B 对齐，所以偏移粒度恒为 128 B，与 DW 无关）。第 k 个输出拍对应
// 输入字节 [BB*k - s, +BB)（BB = DW/8），即 {第 k 拍, 第 k-1 拍的高 128 B} 右移 (128-s) 字节
// （第 -1 拍视为 0；s < 128，所以上一拍只用得到高 128 B）。s==0 时右移 128 字节就是第 k 拍本身——
// 但右移量只取低 7 位时 128 变成 0，所以 s==0 单独旁路。DW=1024 时「上一拍的高 128 B」就是整拍，
// 与原来的写法逐位相同。最后一个输出拍可能不够 BB 字节，用 wstrb 截断。
//
// MCDMA BAS 两条板上规则（见 roce_dma.sv）：
//   request_tail_split（B1）：最后一个常规 burst 的末拍单独成 1 拍 burst——倒数第二个 128 B 半拍也打 write_last，数据 / wstrb 不变。
//   request_dw_split（B2）：单拍请求（s + L ≤ 128）在首个 DW 边界 mid = (s|3)+1 拆成两个 1 拍 burst——
//     同一输出拍发两次：第一次 wstrb = [s, mid)，第二次数据保持不变（不再取输入）、wstrb = [mid, s+L)，两次都打 write_last，
//     都只有低半拍（DW=2048 时 write_half_valid = 2'b01）。实现上第一次出拍后 beat_index 不前进，start/end_offset 换成后半段。
//   两个都为 0 时与改动之前逐拍相同（test/sim/wr_align_equiv 对冻结的改前实现逐拍比较）。
`default_nettype none
`timescale 1ns/1ps
module roce_dma_wr_align #(
    parameter int DW = 1024                      // 输入/输出拍位宽：1024 或 2048
)(
    input  wire               clk,
    input  wire               rst,
    // 请求
    input  wire               request_valid,
    output wire               request_ready,
    input  wire  [6:0]        request_address_low,
    input  wire  [12:0]       request_length,        // 1..4096
    input  wire  [5:0]        request_first_burst_beats,
    input  wire               request_head_split,    // 首拍单独成 burst（见 roce_dma 的头拍拆分），该拍也打 write_last
    input  wire               request_tail_split, // B1：倒数第二个 128 B 半拍也打 write_last（末拍单独成 burst）
    input  wire               request_dw_split, // B2：单拍请求同一拍发两次，wstrb 在首个 DW 边界分前后两段
    // 输入数据（每请求 ceil(transfer_length/(DW/8)) 拍）
    input  wire               write_data_in_valid,
    output wire               write_data_in_ready,
    input  wire  [DW-1:0]     write_data_in,
    // 输出写拍（每个 128 B 半拍一位 last / valid；DW=1024 时 write_half_valid 恒 1）
    output reg                write_valid,
    input  wire               write_ready,
    output reg   [DW-1:0]     write_data,
    output reg   [DW/8-1:0]   write_strobe,
    output reg   [DW/1024-1:0] write_last,
    output reg   [DW/1024-1:0] write_half_valid
);
    localparam int H          = DW / 1024;       // 每个输出拍的 128 B 半拍数：1 / 2
    localparam int BB         = DW / 8;          // 每拍字节数：128 / 256
    localparam int LB         = $clog2(BB);      // 7 / 8
    // 右移量 1..128；128 表示"输出就是当前拍"（s==0，走旁路）
    localparam int RSHIFT_W   = 8;

    reg           request_active;
    reg  [6:0]    beat_index, beat_count;        // 输出拍（DW 位）序号 / 本请求输出拍数
    reg  [6:0]    half_count;                    // 128 B 半拍总数（= 本请求各 AW 的拍数之和），只在 H=2 时用
    reg  [RSHIFT_W-1:0] right_shift_bytes;
    reg  [13:0]   start_offset, end_offset;       // 有效字节区间 [start_offset, end_offset)
    reg  [6:0]    beats_needed;         // 还需读入的输入拍数
    reg  [5:0]    first_burst_beats;
    reg           head_split;
    reg           tail_split;
    reg           dw_first;                      // B2：下一次出拍是前半段（出完 beat_index 不前进）
    reg           dw_replay;                     // B2：下一次出拍是后半段（数据保持上一拍，不取输入）
    reg  [7:0]    dw_end;                        // B2：后半段的 end_offset（= s + L ≤ 127）
    reg  [1023:0] previous_beat;        // 上一输入拍的高 128 B（DW=1024 时即整拍）

    wire          can_advance = !write_valid || write_ready;
    wire [13:0]   beat_byte_offset     = 14'(beat_index) << LB;
    wire          beat_is_useful = (beat_byte_offset + 14'(BB) > start_offset) && (beat_byte_offset < end_offset);
    // wants_input = beat_is_useful && (beats_needed != 0)，现改成寄存器（wi_q / wi_rep，见下面「wants_input 寄存」）。
    //   原 core_clk 关键路径：beats_needed → 比较 + beat_is_useful → wants_input（扇出 2046）→ current_beat 二选一
    //   → 桶形移位。寄存后 current_beat 的选择端直接来自寄存器，另复制 WI_REP 份、每份只管 DW/WI_REP 位。
    localparam int WI_REP = 8;
    reg           wi_q;                          // 控制用：input_stall / take_input
    (* dont_merge *) reg [WI_REP-1:0] wi_rep;    // current_beat 二选一用（与 wi_q 逐拍相同）
    wire          wants_input   = wi_q;
    wire          input_stall   = wants_input && !write_data_in_valid;
    wire          produce_beat  = request_active && can_advance && (beat_index < beat_count) && !input_stall;
    wire          take_input    = produce_beat && wants_input;

    reg  [DW-1:0] current_beat;
    integer       wr_k;
    always @* begin
        for (wr_k = 0; wr_k < WI_REP; wr_k = wr_k + 1)
            current_beat[wr_k*(DW/WI_REP) +: DW/WI_REP] = wi_rep[wr_k] ? write_data_in[wr_k*(DW/WI_REP) +: DW/WI_REP]
                                                                       : {(DW/WI_REP){1'b0}};
    end
    // s==0 时右移 128 字节不合法（右移量低 7 位为 0），而 {当前拍, 上一拍高 128 B} 右移 1024 位的结果正好
    // 就是 current_beat，直接旁路掉，避免综合出一个 2^8 项的桶形移位器。
    wire [DW-1:0] shifted_beat = (right_shift_bytes == RSHIFT_W'(128))
                               ? current_beat
                               : DW'({current_beat, previous_beat} >> {right_shift_bytes[6:0], 3'b000});
    wire [DW-1:0] beat_data = beat_is_useful ? shifted_beat : {DW{1'b0}};

    // 低 count 位为 1 的掩码（count ≥ BB 时全 1）。写成温度计码：第 i 位 = (count > i)，每位只是 count 与常数比较，
    // 位与位之间没有依赖。原来的 (1 << count) - 1 在 BB=256 时综合成 256 位借位链，B0122 core_clk 余量 0 的路径
    // （u_bresp_count_fifo → u_wr_align → write_strobe → u_w_fifo）就经过它。两种写法对 count = 0..16383 逐位相同
    // （test/sim/wr_align_equiv 穷举）。
    function automatic [BB-1:0] low_bits_mask(input [13:0] count);
        for (int i = 0; i < BB; i++)
            low_bits_mask[i] = (count > 14'(i));
    endfunction
    wire [13:0]   strobe_low  = (start_offset > beat_byte_offset) ? (start_offset - beat_byte_offset) : 14'd0;
    wire [13:0]   strobe_high = (end_offset > beat_byte_offset) ? (end_offset - beat_byte_offset) : 14'd0;
    wire [BB-1:0] beat_strobe = low_bits_mask(strobe_high) & ~low_bits_mask(strobe_low);

    // 每个半拍的 write_last / 是否要发。半拍全局序号 = beat_index*H + h，与 AW 的 128 B 拍一一对应。
    // 跨页时第一个 burst 的最后一拍也要打 write_last（first_burst_beats 是 128 B 拍数）；
    // 头拍拆分时第 0 拍单独成 burst。H=1 时 total_halves 就是 beat_count，与原来逐位相同。
    wire [6:0]    total_halves = (H == 1) ? beat_count : half_count;
    reg  [H-1:0]  beat_last, beat_half_valid;
    integer       half;
    always @* begin
        for (half = 0; half < H; half = half + 1) begin
            beat_last[half] = (7'(beat_index * H + half) + 7'd1 == total_halves) ||
                              ((first_burst_beats != 6'd0) && (7'(beat_index * H + half) + 7'd1 == {1'b0, first_burst_beats})) ||
                              (head_split && (7'(beat_index * H + half) == 7'd0)) ||
                              (tail_split && (7'(beat_index * H + half) + 7'd2 == total_halves));
            beat_half_valid[half] = 7'(beat_index * H + half) < total_halves;
        end
    end

    assign request_ready = !request_active;
    assign write_data_in_ready = take_input;

    wire [13:0] request_end_offset = {7'd0, request_address_low} + {1'b0, request_length};

    // B0138 core_clk 第二组 rst_dma → beats_needed +0.019（B0135 同组 +0.009）：只有 request_active / write_valid
    // 两位挂复位，其余请求字段与输出数据寄存器放进下面不带复位的 always。原来它们都在 `if (rst) ... else` 的 else 里，
    // 综合把 !rst 并进每一位的装载使能：rst_dma（X233,Y142）→ 使能 LUT（X186,Y226，1.9 ns）→ 175 扇出 → 跨 90 列的寄存器
    // （1.4 ns），rst_dma 的负载里本模块占了几千位。现在 rst_dma 在本模块只到这两位；数据寄存器的使能只看本地的
    // request_active / produce_beat。
    // 端口行为：复位结束后 request_active = 0，第一拍起请求字段按空闲照常装载，与改前逐拍相同；write_data / strobe / last /
    // half_valid 只在复位那几拍里可能被「复位前正在出的拍」改写（改前保持），而那时及之后直到下一次 produce_beat，
    // write_valid 都是 0，下游（u_w_fifo）只在 valid 时采样，看不到差别。
    always @(posedge clk) begin
        if (rst) begin
            request_active <= 1'b0;
            write_valid    <= 1'b0;
        end else begin
            if (write_valid && write_ready)
                write_valid <= 1'b0;
            if (!request_active)
                request_active <= request_valid;
            else if (produce_beat) begin
                write_valid <= 1'b1;
                if (!dw_first && (beat_index + 7'd1 == beat_count))   // B2 前半段出完不结束（同一拍还要出后半段）
                    request_active <= 1'b0;
            end
        end
    end

    always @(posedge clk) begin
        if (!request_active) begin
            // 空闲时请求字段每拍都跟着输入装载，装载使能只看本地的 request_active；request_valid
            // （roce_dma 的 write_request_start）只进 request_active 这一位（B0123 时序）。原来是
            // 「!request_active && request_valid」整体装载：write_request_start 由 roce_dma 的握手组合出来，
            // 要走长线去驱动一千多位寄存器的使能（扇出 45，B0122 core_clk 余量 0 的那簇路径）。
            // 空闲时这些字段没有任何读者（produce_beat 要求 request_active），request_valid 那拍装进来的
            // 正是被受理的请求，所以端口行为逐拍不变；每请求仍是「装载 1 拍 + 出拍」，不多空拍。
            beat_index        <= 7'd0;
            // B6393：零长度时 end_offset 可为 0，ceil 结果为 0 会让 produce_beat
            // （beat_index < beat_count）恒假 → request_active 永不清 → request_ready
            // 恒 0，把这条写客户端与同引擎的读客户端一起堵死。钳到 1 拍：退化成
            // 一拍全 0 strobe 的合法 AXI 写，对长度 ≥1 是等价变换。
            beat_count        <= (((request_end_offset + 14'(BB - 1)) >> LB) == 14'd0) ? 7'd1
                                                                      : 7'((request_end_offset + 14'(BB - 1)) >> LB);
            half_count        <= (((request_end_offset + 14'd127) >> 7) == 14'd0) ? 7'd1
                                                                      : 7'((request_end_offset + 14'd127) >> 7);
            right_shift_bytes <= RSHIFT_W'(128) - {1'b0, request_address_low};
            start_offset      <= {7'd0, request_address_low};
            // B2：前半段的 end 先装 mid（s 不在 DW 边界，mid = {s[6:2] + 1, 2'b00} ≤ 124），后半段的 end 另存
            end_offset        <= request_dw_split ? 14'({request_address_low[6:2] + 6'd1, 2'b00}) : request_end_offset;
            beats_needed      <= 7'((request_length + 13'(BB - 1)) >> LB);
            first_burst_beats <= request_first_burst_beats;
            head_split        <= request_head_split;
            previous_beat     <= 1024'd0;
        end else if (produce_beat) begin
            if (!dw_first)
                beat_index <= beat_index + 7'd1;
            if (take_input) begin
                previous_beat <= write_data_in[DW-1 -: 1024];
                beats_needed  <= beats_needed - 7'd1;
            end
            if (!dw_replay)                  // B2 后半段：数据就是前半段那一拍（此时 beats_needed == 0，不取输入）
                write_data   <= beat_data;
            write_strobe     <= beat_strobe;
            write_last       <= beat_last;
            write_half_valid <= beat_half_valid;
            if (dw_first) begin              // B2 前半段出完：换成后半段 [mid, end)，同一拍再出一次
                start_offset <= end_offset;
                end_offset   <= {6'd0, dw_end};
            end
        end
    end

    // wants_input 寄存：与上面请求字段 / 推进同一个时机更新，值 = 下一拍的 beat_is_useful && (beats_needed != 0)。
    //   空闲：下一拍 beat_index = 0、start = s < 128 ≤ BB，beat_is_useful = (end != 0)；beats_needed = ceil(L / BB)。
    //   出拍：B2 前半段出完 beat_index 不动、区间换成 [end, dw_end)；否则 beat_index + 1、区间不变；
    //         取了输入 beats_needed 减 1（减完非 0 ⇔ 原来 != 1）。
    //   不出拍：状态都不变，保持。复位不碰它（同上面的请求字段）：复位后 request_active = 0，下一拍按空闲重装。
    //   只在 request_active = 1 时被读（produce_beat / take_input 要求 request_active，current_beat 只进 write_data 的装载）。
    //   test/sim/wr_align_equiv 逐拍比全部输出，WI_CHK 另查 request_active 时 wi_q / wi_rep 等于原组合式。
    wire [13:0] wi_end_ld   = request_dw_split ? 14'({request_address_low[6:2] + 6'd1, 2'b00}) : request_end_offset;
    wire        wi_ld       = (wi_end_ld != 14'd0) && (7'((request_length + 13'(BB - 1)) >> LB) != 7'd0);
    wire [6:0]  wi_bi_nx    = dw_first ? beat_index : beat_index + 7'd1;
    wire [13:0] wi_so_nx    = dw_first ? end_offset : start_offset;
    wire [13:0] wi_eo_nx    = dw_first ? {6'd0, dw_end} : end_offset;
    wire [13:0] wi_bbo_nx   = 14'(wi_bi_nx) << LB;
    wire        wi_adv      = (wi_bbo_nx + 14'(BB) > wi_so_nx) && (wi_bbo_nx < wi_eo_nx) &&
                              (take_input ? (beats_needed != 7'd1) : (beats_needed != 7'd0));
    always @(posedge clk) begin
        if (!request_active) begin
            wi_q   <= wi_ld;
            wi_rep <= {WI_REP{wi_ld}};
        end else if (produce_beat) begin
            wi_q   <= wi_adv;
            wi_rep <= {WI_REP{wi_adv}};
        end
    end

    // B1 / B2 的四个寄存器不挂 rst：空闲时每拍装载（与上面的请求字段同一个时机），只在 request_active 时被读。
    // 放在 rst 分支外是为了不加大 rst_dma 的扇出——B0138 core_clk 余量最小的一组就是 rst_dma → beats_needed（+0.019，1 级）。
    // 复位那拍若正好在出 B2 的前半段，这里照样翻到后半段，但复位后 request_active = 0，下一拍就按空闲重装，不留状态。
    always @(posedge clk) begin
        if (!request_active) begin
            tail_split <= request_tail_split;
            dw_first   <= request_dw_split;
            dw_replay  <= 1'b0;
            dw_end     <= request_end_offset[7:0];
        end else if (produce_beat && dw_first) begin
            dw_first   <= 1'b0;
            dw_replay  <= 1'b1;
        end
    end
endmodule
`default_nettype wire
