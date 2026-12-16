
// Language: Verilog 2001

`resetall
`timescale 1ns / 1ps
`default_nettype none

/*
 * AXI4-Stream asynchronous FIFO
 */
module axis_async_fifo #
(
    // FIFO depth in words
    // KEEP_WIDTH words per cycle if KEEP_ENABLE set
    // Rounded up to nearest power of 2 cycles
    parameter DEPTH = 4096,
    // Width of AXI stream interfaces in bits
    parameter DATA_WIDTH = 8,
    // Propagate tkeep signal
    // If disabled, tkeep assumed to be 1'b1
    parameter KEEP_ENABLE = (DATA_WIDTH>8),
    // tkeep signal width (words per cycle)
    parameter KEEP_WIDTH = ((DATA_WIDTH+7)/8),
    // Propagate tlast signal
    parameter LAST_ENABLE = 1,
    // Propagate tid signal
    parameter ID_ENABLE = 0,
    // tid signal width
    parameter ID_WIDTH = 8,
    // Propagate tdest signal
    parameter DEST_ENABLE = 0,
    // tdest signal width
    parameter DEST_WIDTH = 8,
    // Propagate tuser signal
    parameter USER_ENABLE = 1,
    // tuser signal width
    parameter USER_WIDTH = 1,
    // number of RAM pipeline registers
    parameter RAM_PIPELINE = 1,
    // use output FIFO
    // When set, the RAM read enable and pipeline clock enables are removed
    parameter OUTPUT_FIFO_ENABLE = 0,
    // B0131：输出 FIFO 两侧的额外流水级数（只在 OUTPUT_FIFO_ENABLE=1 时生效，0 = 原结构逐位不变）。
    // 前向：RAM 流水出口 → OUTPUT_PIPE 级无使能寄存器（valid 同步复位、数据不复位）→ 输出 FIFO 写口；
    // 反馈：输出 FIFO 半满 → OUTPUT_PIPE 级寄存器 → 停读（pipe_ready）。
    // 用途：让输出 FIFO 和消费方（roce_pcie_hub）贴着放、M20K 留在 lane 旁边，中间的距离由寄存器分段承担；
    // B0130 的 u_ar_fifo out_fifo_half_full → rd_ptr 跨 89 格、−0.068 就是缺这几级。
    // 输出 FIFO 按在途量加深（见 OUTPUT_FIFO_ADDR_WIDTH），MLAB 本来就是 32 深，不多占块。
    parameter OUTPUT_PIPE = 0,
    // Frame FIFO mode - operate on frames instead of cycles
    // When set, m_axis_tvalid will not be deasserted within a frame
    // Requires LAST_ENABLE set
    parameter FRAME_FIFO = 0,
    // tuser value for bad frame marker
    parameter USER_BAD_FRAME_VALUE = 1'b1,
    // tuser mask for bad frame marker
    parameter USER_BAD_FRAME_MASK = 1'b1,
    // Drop frames larger than FIFO
    // Requires FRAME_FIFO set
    parameter DROP_OVERSIZE_FRAME = FRAME_FIFO,
    // Drop frames marked bad
    // Requires FRAME_FIFO and DROP_OVERSIZE_FRAME set
    parameter DROP_BAD_FRAME = 0,
    // Drop incoming frames when full
    // When set, s_axis_tready is always asserted
    // Requires FRAME_FIFO and DROP_OVERSIZE_FRAME set
    parameter DROP_WHEN_FULL = 0,
    // Mark incoming frames as bad frames when full
    // When set, s_axis_tready is always asserted
    // Requires FRAME_FIFO to be clear
    parameter MARK_WHEN_FULL = 0,
    // Enable pause request input
    parameter PAUSE_ENABLE = 0,
    // Pause between frames
    parameter FRAME_PAUSE = FRAME_FIFO,
    // s_axis_tready 改成寄存器输出（只支持 FRAME_FIFO=0、MARK_WHEN_FULL=0；0 = 原结构逐位不变）。
    // 原来 s_axis_tready = !full && !s_rst_sync3_reg，full 是写指针格雷码与同步过来的读指针（rd_ptr_gray_sync2_reg）
    // 的 ADDR_WIDTH+1 位比较，2 级 LUT，上游再拿它去驱动宽寄存器的装载使能。B0138 mac_clk 第二差的一组
    // （+0.002，138 端点 / 499 条）就是 roce_rx_demux 各 lane FIFO 的 wr_ptr_gray_reg → full → fifo_ready 4 选 1
    // → in_ready → u_loopback|u_skb2 main_data 使能（扇出 223），4 级。
    // 开启后 s_ready_reg 在上一拍按「本拍写完后的写指针」与「当前的 rd_ptr_gray_sync2_reg」算 full：读指针用的是
    // 晚一拍的值，而读指针只会前进，所以只会比原来更早判满、更晚解满（满→不满晚 1 拍），不会在原来判满时给 ready，
    // FIFO 不会多写（台子 test/sim/async_fifo_sready 每拍检查 s_axis_tready ⇒ 原来的 ready）。
    // 不拿 rd_ptr_gray_sync1_reg 去算——那是同步器第一级，接组合逻辑会破坏同步链。
    parameter S_READY_REG = 0,
    // B0143：读侧的 empty 改成寄存器派生（只支持 FRAME_FIFO=0；0 = 原结构逐位不变）。
    // 原来读指针的装载使能里有 empty = (rd_ptr_gray_reg == wr_ptr_gray_sync2_reg)，ADDR_WIDTH+1 位比较 2 级 LUT，
    // 再与 m_axis_tready / 流水空位 / 复位同步相与，4 级到 rd_ptr_reg 的 ENA。B0142 mac_clk 的 roce_rx_front lane 1
    // u_staging_fifo|rd_ptr_gray_reg → rd_ptr_reg（−0.105，861 条，时钟偏斜 −0.189）、wr_ptr_gray_sync2_reg → rd_ptr /
    // rd_ptr_gray（−0.044）、rd_ptr_gray → rd_ptr_gray（−0.086）都是这一条比较。
    // 开启后每拍并行寄存两个比较：m_empty_hold_q = (本拍 rd_ptr_gray == 本拍 sync2)、m_empty_inc_q = (本拍 rd_ptr + 1 的格雷码 == 本拍 sync2)，
    // 下一拍按「本拍是否读」（m_read_q）二选一：empty_q(t+1) = (rd_ptr(t+1) 的格雷码 == sync2(t))。用的是晚一拍的同步写指针，
    // 写指针只会前进，所以只会更晚判非空（空 → 非空晚 1 拍），不会在真空时判非空（台子 test/sim/async_fifo_mempty 每拍检查）。
    // 复位（m_rst / m_rst_sync3_reg）的下一拍强制判空。rd_ptr + 1 的格雷码另存一份（rd_ptr_gray_inc_reg），比较只吃寄存器。
    parameter M_EMPTY_REG = 0,
    // 写 RAM 晚一拍（只支持 FRAME_FIFO=0、MARK_WHEN_FULL=0；0 = 原结构逐位不变）。
    // 用途：mac_clk 上 roce_rx_demux 写入级 st_data → 本 lane u_fifo 的 M20K 输入寄存器这组路径：
    // 2048 位条目一个 lane 占 58 块 M20K、纵向跨 50 多行，st_data 被重定时拉到源端，
    // 到远端那块 M20K 单段走线就接近一个周期，0 级逻辑也不够。
    // 开启后在写口插一级 {写使能, 地址, 数据}（数据 / 地址不带使能、不复位，Hyper-Retimer 可以沿走线摆放），
    // 下一拍再写 RAM；送往读侧的格雷码写指针 wr_ptr_gray_reg 同样晚一拍发布（名字不变，roce.sdc 的 CDC 偏斜约束按名字找它），
    // 「RAM 写入与写指针发布同一个沿」与原结构相同，读侧不会先看到指针后有数据。
    // 写侧握手不变：s_axis_tready、wr_ptr_reg、满判断用的格雷码（wr_ptr_gray_cur_reg，= 原来的 wr_ptr_gray_reg）逐拍与原结构相同；
    // 只有读侧看到新条目晚 1 个 s_clk（空 → 非空晚 0～1 个 m_clk），读侧释放空间也随之最多晚同样的量，满只会更保守。
    // 台子 test/sim/rx_demux_wpipe_equiv。
    parameter WR_PIPE = 0,
    // SAME_CLK（默认 0 = 原结构逐位不变）：s_clk 与 m_clk 接的是同一个时钟时，读侧的 empty 直接比较写侧的格雷码写指针
    // wr_ptr_gray_reg，不经 wr_ptr_gray_sync1/2 两级同步。空 → 非空提前 2 拍（写入后第 1 个沿就能读），其余不变：
    // 写侧握手、满判断（仍用同步过来的读指针，只会更保守）、复位同步链都照旧。只支持 FRAME_FIFO=0。
    // 同一个时钟下 wr_ptr_gray_reg 与 RAM 在同一个沿更新（WR_PIPE=1 时两者都晚一拍、仍同沿），所以读侧看到指针时数据已经写进 RAM；
    // 读写同址只在满或空时发生，满不写、空不读，没有同沿读写同一地址。两侧时钟不同的实例不能开（会把格雷码直接接进组合逻辑）。
    // s_rst 与 m_rst 也要接同一个复位（两侧指针同一拍清零）：只复位一侧时，另一侧指针还没清，读侧会把残留条目当成非空读出（仿真断言见下）。
    // 用法：roce_rx_parse 的头 FIFO（两侧都是 core_clk），见那里的说明。
    parameter SAME_CLK = 0
)
(
    /*
     * AXI input
     */
    input  wire                   s_clk,
    input  wire                   s_rst,
    input  wire [DATA_WIDTH-1:0]  s_axis_tdata,
    input  wire [KEEP_WIDTH-1:0]  s_axis_tkeep,
    input  wire                   s_axis_tvalid,
    output wire                   s_axis_tready,
    input  wire                   s_axis_tlast,
    input  wire [ID_WIDTH-1:0]    s_axis_tid,
    input  wire [DEST_WIDTH-1:0]  s_axis_tdest,
    input  wire [USER_WIDTH-1:0]  s_axis_tuser,

    /*
     * AXI output
     */
    input  wire                   m_clk,
    input  wire                   m_rst,
    output wire [DATA_WIDTH-1:0]  m_axis_tdata,
    output wire [KEEP_WIDTH-1:0]  m_axis_tkeep,
    output wire                   m_axis_tvalid,
    input  wire                   m_axis_tready,
    output wire                   m_axis_tlast,
    output wire [ID_WIDTH-1:0]    m_axis_tid,
    output wire [DEST_WIDTH-1:0]  m_axis_tdest,
    output wire [USER_WIDTH-1:0]  m_axis_tuser,

    /*
     * Pause
     */
    input  wire                   s_pause_req,
    output wire                   s_pause_ack,
    input  wire                   m_pause_req,
    output wire                   m_pause_ack,

    /*
     * Status
     */
    output wire [$clog2(DEPTH):0] s_status_depth,
    output wire [$clog2(DEPTH):0] s_status_depth_commit,
    output wire                   s_status_overflow,
    output wire                   s_status_bad_frame,
    output wire                   s_status_good_frame,
    output wire [$clog2(DEPTH):0] m_status_depth,
    output wire [$clog2(DEPTH):0] m_status_depth_commit,
    output wire                   m_status_overflow,
    output wire                   m_status_bad_frame,
    output wire                   m_status_good_frame
);

parameter ADDR_WIDTH = (KEEP_ENABLE && KEEP_WIDTH > 1) ? $clog2(DEPTH/KEEP_WIDTH) : $clog2(DEPTH);
parameter CL_KEEP_WDITH = $clog2(KEEP_WIDTH);

// OUTPUT_PIPE=0 时与原版相同。OUTPUT_PIPE>0：半满阈值 H = 2^(AW-1) 要装得下「停读生效前还会写进来的」全部字：
// 流水里在途 RAM_PIPELINE+1+OUTPUT_PIPE 个 + 半满寄存与反馈延迟期间新发的 1+OUTPUT_PIPE 个 + 1 拍对齐余量，
// 即 H ≥ RAM_PIPELINE + 2*OUTPUT_PIPE + 3。RAM_PIPELINE=2、OUTPUT_PIPE=2 → H ≥ 9 → 32 深（H=16）。
parameter OUTPUT_FIFO_ADDR_WIDTH = (OUTPUT_PIPE == 0) ? (RAM_PIPELINE < 2 ? 3 : $clog2(RAM_PIPELINE*2+7))
                                                      : $clog2(2*(RAM_PIPELINE + 2*OUTPUT_PIPE + 3));

// check configuration
initial begin
    if (FRAME_FIFO && !LAST_ENABLE) begin
        $error("Error: FRAME_FIFO set requires LAST_ENABLE set (instance %m)");
        $finish;
    end

    if (DROP_OVERSIZE_FRAME && !FRAME_FIFO) begin
        $error("Error: DROP_OVERSIZE_FRAME set requires FRAME_FIFO set (instance %m)");
        $finish;
    end

    if (DROP_BAD_FRAME && !(FRAME_FIFO && DROP_OVERSIZE_FRAME)) begin
        $error("Error: DROP_BAD_FRAME set requires FRAME_FIFO and DROP_OVERSIZE_FRAME set (instance %m)");
        $finish;
    end

    if (DROP_WHEN_FULL && !(FRAME_FIFO && DROP_OVERSIZE_FRAME)) begin
        $error("Error: DROP_WHEN_FULL set requires FRAME_FIFO and DROP_OVERSIZE_FRAME set (instance %m)");
        $finish;
    end

    if ((DROP_BAD_FRAME || MARK_WHEN_FULL) && (USER_BAD_FRAME_MASK & {USER_WIDTH{1'b1}}) == 0) begin
        $error("Error: Invalid USER_BAD_FRAME_MASK value (instance %m)");
        $finish;
    end

    if (MARK_WHEN_FULL && FRAME_FIFO) begin
        $error("Error: MARK_WHEN_FULL is not compatible with FRAME_FIFO (instance %m)");
        $finish;
    end

    if (MARK_WHEN_FULL && !LAST_ENABLE) begin
        $error("Error: MARK_WHEN_FULL set requires LAST_ENABLE set (instance %m)");
        $finish;
    end

    if (S_READY_REG && (FRAME_FIFO || MARK_WHEN_FULL)) begin
        $error("Error: S_READY_REG requires FRAME_FIFO and MARK_WHEN_FULL clear (instance %m)");
        $finish;
    end

    if (M_EMPTY_REG && FRAME_FIFO) begin
        $error("Error: M_EMPTY_REG requires FRAME_FIFO clear (instance %m)");
        $finish;
    end

    if (WR_PIPE && (FRAME_FIFO || MARK_WHEN_FULL)) begin
        $error("Error: WR_PIPE requires FRAME_FIFO and MARK_WHEN_FULL clear (instance %m)");
        $finish;
    end

    if (SAME_CLK && FRAME_FIFO) begin
        $error("Error: SAME_CLK requires FRAME_FIFO clear (instance %m)");
        $finish;
    end
end

localparam KEEP_OFFSET = DATA_WIDTH;
localparam LAST_OFFSET = KEEP_OFFSET + (KEEP_ENABLE ? KEEP_WIDTH : 0);
localparam ID_OFFSET   = LAST_OFFSET + (LAST_ENABLE ? 1          : 0);
localparam DEST_OFFSET = ID_OFFSET   + (ID_ENABLE   ? ID_WIDTH   : 0);
localparam USER_OFFSET = DEST_OFFSET + (DEST_ENABLE ? DEST_WIDTH : 0);
localparam WIDTH       = USER_OFFSET + (USER_ENABLE ? USER_WIDTH : 0);

function [ADDR_WIDTH:0] bin2gray(input [ADDR_WIDTH:0] b);
    bin2gray = b ^ (b >> 1);
endfunction

function [ADDR_WIDTH:0] gray2bin(input [ADDR_WIDTH:0] g);
    integer i;
    for (i = 0; i <= ADDR_WIDTH; i = i + 1) begin
        gray2bin[i] = ^(g >> i);
    end
endfunction

reg [ADDR_WIDTH:0] wr_ptr_reg = {ADDR_WIDTH+1{1'b0}};
reg [ADDR_WIDTH:0] wr_ptr_commit_reg = {ADDR_WIDTH+1{1'b0}};
reg [ADDR_WIDTH:0] wr_ptr_gray_reg = {ADDR_WIDTH+1{1'b0}};
// WR_PIPE：wr_ptr_gray_cur_reg 是写侧自己用的当前格雷码（= WR_PIPE=0 时的 wr_ptr_gray_reg），wr_ptr_gray_reg 改为它晚一拍的副本、只送读侧。
// WR_PIPE=0 时 wr_ptr_gray_cur_reg 与写口流水寄存器都没有读者，综合时删掉。
reg [ADDR_WIDTH:0] wr_ptr_gray_cur_reg = {ADDR_WIDTH+1{1'b0}};
wire [ADDR_WIDTH:0] wr_ptr_gray_now = WR_PIPE ? wr_ptr_gray_cur_reg : wr_ptr_gray_reg;
reg [ADDR_WIDTH:0] wr_ptr_sync_commit_reg = {ADDR_WIDTH+1{1'b0}};
reg [ADDR_WIDTH:0] rd_ptr_reg = {ADDR_WIDTH+1{1'b0}};
reg [ADDR_WIDTH:0] rd_ptr_gray_reg = {ADDR_WIDTH+1{1'b0}};
reg [ADDR_WIDTH:0] wr_ptr_conv_reg = {ADDR_WIDTH+1{1'b0}};
reg [ADDR_WIDTH:0] rd_ptr_conv_reg = {ADDR_WIDTH+1{1'b0}};

reg [ADDR_WIDTH:0] wr_ptr_temp;
reg [ADDR_WIDTH:0] rd_ptr_temp;

(* SHREG_EXTRACT = "NO" *)
reg [ADDR_WIDTH:0] wr_ptr_gray_sync1_reg = {ADDR_WIDTH+1{1'b0}};
(* SHREG_EXTRACT = "NO" *)
reg [ADDR_WIDTH:0] wr_ptr_gray_sync2_reg = {ADDR_WIDTH+1{1'b0}};
(* SHREG_EXTRACT = "NO" *)
reg [ADDR_WIDTH:0] wr_ptr_commit_sync_reg = {ADDR_WIDTH+1{1'b0}};
(* SHREG_EXTRACT = "NO" *)
reg [ADDR_WIDTH:0] rd_ptr_gray_sync1_reg = {ADDR_WIDTH+1{1'b0}};
(* SHREG_EXTRACT = "NO" *)
reg [ADDR_WIDTH:0] rd_ptr_gray_sync2_reg = {ADDR_WIDTH+1{1'b0}};

reg wr_ptr_update_valid_reg = 1'b0;
reg wr_ptr_update_reg = 1'b0;
(* SHREG_EXTRACT = "NO" *)
reg wr_ptr_update_sync1_reg = 1'b0;
(* SHREG_EXTRACT = "NO" *)
reg wr_ptr_update_sync2_reg = 1'b0;
(* SHREG_EXTRACT = "NO" *)
reg wr_ptr_update_sync3_reg = 1'b0;
(* SHREG_EXTRACT = "NO" *)
reg wr_ptr_update_ack_sync1_reg = 1'b0;
(* SHREG_EXTRACT = "NO" *)
reg wr_ptr_update_ack_sync2_reg = 1'b0;

(* SHREG_EXTRACT = "NO" *)
reg s_rst_sync1_reg = 1'b1;
(* SHREG_EXTRACT = "NO" *)
reg s_rst_sync2_reg = 1'b1;
(* SHREG_EXTRACT = "NO" *)
reg s_rst_sync3_reg = 1'b1;
(* SHREG_EXTRACT = "NO" *)
reg m_rst_sync1_reg = 1'b1;
(* SHREG_EXTRACT = "NO" *)
reg m_rst_sync2_reg = 1'b1;
(* SHREG_EXTRACT = "NO" *)
reg m_rst_sync3_reg = 1'b1;

(* ramstyle = "no_rw_check,m20k" *) reg [WIDTH-1:0] mem[(2**ADDR_WIDTH)-1:0];
reg mem_read_data_valid_reg = 1'b0;

(* shreg_extract = "no" *)
reg [WIDTH-1:0] m_axis_pipe_reg[RAM_PIPELINE+1-1:0];
reg [RAM_PIPELINE+1-1:0] m_axis_tvalid_pipe_reg = 0;

// full when first TWO MSBs do NOT match, but rest matches
// (gray code equivalent of first MSB different but rest same)
wire full = wr_ptr_gray_now == (rd_ptr_gray_sync2_reg ^ {2'b11, {ADDR_WIDTH-1{1'b0}}});
// empty when pointers match exactly
// SAME_CLK：读侧用的写指针格雷码直接取 wr_ptr_gray_reg（同一个时钟，不需要同步），否则取同步器第二级。
wire [ADDR_WIDTH:0] wr_ptr_gray_rd = SAME_CLK ? wr_ptr_gray_reg : wr_ptr_gray_sync2_reg;
wire empty = FRAME_FIFO ? (rd_ptr_reg == wr_ptr_commit_sync_reg) : (rd_ptr_gray_reg == wr_ptr_gray_rd);
// B0143 M_EMPTY_REG（见参数说明）：读使能用的 empty。M_EMPTY_REG=0 时就是上面的 empty。
reg  [ADDR_WIDTH:0] rd_ptr_gray_inc_reg = {{ADDR_WIDTH{1'b0}}, 1'b1};   // bin2gray(rd_ptr_reg + 1)
reg  m_empty_hold_q  = 1'b1;
reg  m_empty_inc_q   = 1'b1;
reg  m_read_q        = 1'b0;
reg  m_empty_force_q = 1'b1;
wire empty_q  = m_empty_force_q || (m_read_q ? m_empty_inc_q : m_empty_hold_q);
wire empty_rd = M_EMPTY_REG ? empty_q : empty;
// overflow within packet
wire full_wr = wr_ptr_reg == (wr_ptr_commit_reg ^ {1'b1, {ADDR_WIDTH{1'b0}}});

// control signals
reg write;
reg read;
reg store_output;

reg s_frame_reg = 1'b0;
reg m_frame_reg = 1'b0;

reg drop_frame_reg = 1'b0;
reg mark_frame_reg = 1'b0;
reg send_frame_reg = 1'b0;
reg overflow_reg = 1'b0;
reg bad_frame_reg = 1'b0;
reg good_frame_reg = 1'b0;

reg m_drop_frame_reg = 1'b0;
reg m_terminate_frame_reg = 1'b0;

reg [ADDR_WIDTH:0] s_depth_reg = 0;
reg [ADDR_WIDTH:0] s_depth_commit_reg = 0;
reg [ADDR_WIDTH:0] m_depth_reg = 0;
reg [ADDR_WIDTH:0] m_depth_commit_reg = 0;

reg overflow_sync1_reg = 1'b0;
reg overflow_sync2_reg = 1'b0;
reg overflow_sync3_reg = 1'b0;
reg overflow_sync4_reg = 1'b0;
reg bad_frame_sync1_reg = 1'b0;
reg bad_frame_sync2_reg = 1'b0;
reg bad_frame_sync3_reg = 1'b0;
reg bad_frame_sync4_reg = 1'b0;
reg good_frame_sync1_reg = 1'b0;
reg good_frame_sync2_reg = 1'b0;
reg good_frame_sync3_reg = 1'b0;
reg good_frame_sync4_reg = 1'b0;

// S_READY_REG：见参数说明。下一拍的写指针 = 本拍复位中（s_rst_sync3_reg）为 0，本拍真写入为 +1，否则不变
// （FRAME_FIFO=0、MARK_WHEN_FULL=0 时 wr_ptr_gray_reg 只有这三种去向；drop_frame_reg 时收下但不写）。
// s_rst 那几拍指针被清零、写入被丢弃，s_ready_reg 不看 s_rst（不加 mac_rst 的扇出）：s_rst 撤销的那一拍
// wr_ptr / rd_ptr_gray_sync2 都是 0，此时给不给 ready 都不会多写，下一拍起按上式算。
reg s_ready_reg = 1'b0;
wire s_ready_push = s_axis_tready && s_axis_tvalid && !(drop_frame_reg && LAST_ENABLE);
wire [ADDR_WIDTH:0] s_ready_full_cmp = rd_ptr_gray_sync2_reg ^ {2'b11, {ADDR_WIDTH-1{1'b0}}};
wire s_ready_full_inc  = bin2gray(wr_ptr_reg + 1) == s_ready_full_cmp;
wire s_ready_full_hold = wr_ptr_gray_now == s_ready_full_cmp;
wire s_ready_full_zero = {ADDR_WIDTH+1{1'b0}} == s_ready_full_cmp;
wire s_ready_full_next = s_rst_sync3_reg ? s_ready_full_zero : (s_ready_push ? s_ready_full_inc : s_ready_full_hold);
always @(posedge s_clk) begin
    s_ready_reg <= !s_ready_full_next && !s_rst_sync2_reg;
end

assign s_axis_tready = S_READY_REG ? s_ready_reg :
                       (FRAME_FIFO ? (!full || (full_wr && DROP_OVERSIZE_FRAME) || DROP_WHEN_FULL) : (!full || MARK_WHEN_FULL)) && !s_rst_sync3_reg;

wire [WIDTH-1:0] s_axis;

generate
    assign s_axis[DATA_WIDTH-1:0] = s_axis_tdata;
    if (KEEP_ENABLE) assign s_axis[KEEP_OFFSET +: KEEP_WIDTH] = s_axis_tkeep;
    if (LAST_ENABLE) assign s_axis[LAST_OFFSET]               = s_axis_tlast | mark_frame_reg;
    if (ID_ENABLE)   assign s_axis[ID_OFFSET   +: ID_WIDTH]   = s_axis_tid;
    if (DEST_ENABLE) assign s_axis[DEST_OFFSET +: DEST_WIDTH] = s_axis_tdest;
    if (USER_ENABLE) assign s_axis[USER_OFFSET +: USER_WIDTH] = mark_frame_reg ? USER_BAD_FRAME_VALUE : s_axis_tuser;
endgenerate

wire [WIDTH-1:0] m_axis = m_axis_pipe_reg[RAM_PIPELINE+1-1];

wire                   m_axis_tready_pipe;
wire                   m_axis_tvalid_pipe = m_axis_tvalid_pipe_reg[RAM_PIPELINE+1-1];

wire [DATA_WIDTH-1:0]  m_axis_tdata_pipe  = m_axis[DATA_WIDTH-1:0];
wire [KEEP_WIDTH-1:0]  m_axis_tkeep_pipe  = KEEP_ENABLE ? m_axis[KEEP_OFFSET +: KEEP_WIDTH] : {KEEP_WIDTH{1'b1}};
wire                   m_axis_tlast_pipe  = LAST_ENABLE ? m_axis[LAST_OFFSET] | m_terminate_frame_reg : 1'b1;
wire [ID_WIDTH-1:0]    m_axis_tid_pipe    = ID_ENABLE   ? m_axis[ID_OFFSET +: ID_WIDTH] : {ID_WIDTH{1'b0}};
wire [DEST_WIDTH-1:0]  m_axis_tdest_pipe  = DEST_ENABLE ? m_axis[DEST_OFFSET +: DEST_WIDTH] : {DEST_WIDTH{1'b0}};
wire [USER_WIDTH-1:0]  m_axis_tuser_pipe  = USER_ENABLE ? (m_terminate_frame_reg ? USER_BAD_FRAME_VALUE : m_axis[USER_OFFSET +: USER_WIDTH]) : {USER_WIDTH{1'b0}};

wire                   m_axis_tready_out;
wire                   m_axis_tvalid_out;

wire [DATA_WIDTH-1:0]  m_axis_tdata_out;
wire [KEEP_WIDTH-1:0]  m_axis_tkeep_out;
wire                   m_axis_tlast_out;
wire [ID_WIDTH-1:0]    m_axis_tid_out;
wire [DEST_WIDTH-1:0]  m_axis_tdest_out;
wire [USER_WIDTH-1:0]  m_axis_tuser_out;

wire pipe_ready;

assign s_status_depth = (KEEP_ENABLE && KEEP_WIDTH > 1) ? {s_depth_reg, {CL_KEEP_WDITH{1'b0}}} : s_depth_reg;
assign s_status_depth_commit = (KEEP_ENABLE && KEEP_WIDTH > 1) ? {s_depth_commit_reg, {CL_KEEP_WDITH{1'b0}}} : s_depth_commit_reg;
assign s_status_overflow = overflow_reg;
assign s_status_bad_frame = bad_frame_reg;
assign s_status_good_frame = good_frame_reg;

assign m_status_depth = (KEEP_ENABLE && KEEP_WIDTH > 1) ? {m_depth_reg, {CL_KEEP_WDITH{1'b0}}} : m_depth_reg;
assign m_status_depth_commit = (KEEP_ENABLE && KEEP_WIDTH > 1) ? {m_depth_commit_reg, {CL_KEEP_WDITH{1'b0}}} : m_depth_commit_reg;
assign m_status_overflow = overflow_sync3_reg ^ overflow_sync4_reg;
assign m_status_bad_frame = bad_frame_sync3_reg ^ bad_frame_sync4_reg;
assign m_status_good_frame = good_frame_sync3_reg ^ good_frame_sync4_reg;

// reset synchronization
always @(posedge m_clk or posedge m_rst) begin
    if (m_rst) begin
        s_rst_sync1_reg <= 1'b1;
    end else begin
        s_rst_sync1_reg <= 1'b0;
    end
end

always @(posedge s_clk) begin
    s_rst_sync2_reg <= s_rst_sync1_reg;
    s_rst_sync3_reg <= s_rst_sync2_reg;
end

always @(posedge s_clk or posedge s_rst) begin
    if (s_rst) begin
        m_rst_sync1_reg <= 1'b1;
    end else begin
        m_rst_sync1_reg <= 1'b0;
    end
end

always @(posedge m_clk) begin
    m_rst_sync2_reg <= m_rst_sync1_reg;
    m_rst_sync3_reg <= m_rst_sync2_reg;
end

// WR_PIPE 写口流水：本拍真写入（与下面普通模式「transfer in」分支写 RAM 的条件相同，即 s_ready_push）时记下地址与数据，
// 下一拍在写逻辑里写 RAM。地址 / 数据每拍都装（不带使能、不复位），只有写使能看握手。
reg                  wr_pipe_en_reg = 1'b0;
reg [ADDR_WIDTH-1:0] wr_pipe_addr_reg = {ADDR_WIDTH{1'b0}};
reg [WIDTH-1:0]      wr_pipe_data_reg;
always @(posedge s_clk) begin
    wr_pipe_en_reg   <= WR_PIPE && s_ready_push;
    wr_pipe_addr_reg <= wr_ptr_reg[ADDR_WIDTH-1:0];
    wr_pipe_data_reg <= s_axis;
end

// Write logic
always @(posedge s_clk) begin
    overflow_reg <= 1'b0;
    bad_frame_reg <= 1'b0;
    good_frame_reg <= 1'b0;

    if (WR_PIPE && wr_pipe_en_reg) begin
        // WR_PIPE：上一拍收下的条目这一拍写 RAM（与下面晚一拍发布的 wr_ptr_gray_reg 同一个沿）
        mem[wr_pipe_addr_reg] <= wr_pipe_data_reg;
    end

    if (FRAME_FIFO && wr_ptr_update_valid_reg) begin
        // have updated pointer to sync
        if (wr_ptr_update_reg == wr_ptr_update_ack_sync2_reg) begin
            // no sync in progress; sync update
            wr_ptr_update_valid_reg <= 1'b0;
            wr_ptr_sync_commit_reg <= wr_ptr_commit_reg;
            wr_ptr_update_reg <= !wr_ptr_update_ack_sync2_reg;
        end
    end

    if (s_axis_tready && s_axis_tvalid && LAST_ENABLE) begin
        // track input frame status
        s_frame_reg <= !s_axis_tlast;
    end

    if (s_rst_sync3_reg && LAST_ENABLE) begin
        // if sink side is reset during transfer, drop partial frame
        if (s_frame_reg && !(s_axis_tready && s_axis_tvalid && s_axis_tlast)) begin
            drop_frame_reg <= 1'b1;
        end
        if (s_axis_tready && s_axis_tvalid && !s_axis_tlast) begin
            drop_frame_reg <= 1'b1;
        end
    end

    if (FRAME_FIFO) begin
        // frame FIFO mode
        if (s_axis_tready && s_axis_tvalid) begin
            // transfer in
            if ((full && DROP_WHEN_FULL) || (full_wr && DROP_OVERSIZE_FRAME) || drop_frame_reg) begin
                // full, packet overflow, or currently dropping frame
                // drop frame
                drop_frame_reg <= 1'b1;
                if (s_axis_tlast) begin
                    // end of frame, reset write pointer
                    wr_ptr_temp = wr_ptr_commit_reg;
                    wr_ptr_reg <= wr_ptr_temp;
                    wr_ptr_gray_reg <= bin2gray(wr_ptr_temp);
                    drop_frame_reg <= 1'b0;
                    overflow_reg <= 1'b1;
                end
            end else begin
                mem[wr_ptr_reg[ADDR_WIDTH-1:0]] <= s_axis;
                wr_ptr_temp = wr_ptr_reg + 1;
                wr_ptr_reg <= wr_ptr_temp;
                wr_ptr_gray_reg <= bin2gray(wr_ptr_temp);
                if (s_axis_tlast || (!DROP_OVERSIZE_FRAME && (full_wr || send_frame_reg))) begin
                    // end of frame or send frame
                    send_frame_reg <= !s_axis_tlast;
                    if (s_axis_tlast && DROP_BAD_FRAME && USER_BAD_FRAME_MASK & ~(s_axis_tuser ^ USER_BAD_FRAME_VALUE)) begin
                        // bad packet, reset write pointer
                        wr_ptr_temp = wr_ptr_commit_reg;
                        wr_ptr_reg <= wr_ptr_temp;
                        wr_ptr_gray_reg <= bin2gray(wr_ptr_temp);
                        bad_frame_reg <= 1'b1;
                    end else begin
                        // good packet or packet overflow, update write pointer
                        wr_ptr_temp = wr_ptr_reg + 1;
                        wr_ptr_reg <= wr_ptr_temp;
                        wr_ptr_commit_reg <= wr_ptr_temp;
                        wr_ptr_gray_reg <= bin2gray(wr_ptr_temp);

                        if (wr_ptr_update_reg == wr_ptr_update_ack_sync2_reg) begin
                            // no sync in progress; sync update
                            wr_ptr_update_valid_reg <= 1'b0;
                            wr_ptr_sync_commit_reg <= wr_ptr_temp;
                            wr_ptr_update_reg <= !wr_ptr_update_ack_sync2_reg;
                        end else begin
                            // sync in progress; flag it for later
                            wr_ptr_update_valid_reg <= 1'b1;
                        end

                        good_frame_reg <= s_axis_tlast;
                    end
                end
            end
        end else if (s_axis_tvalid && full_wr && FRAME_FIFO && !DROP_OVERSIZE_FRAME) begin
            // data valid with packet overflow
            // update write pointer
            send_frame_reg <= 1'b1;
            wr_ptr_temp = wr_ptr_reg;
            wr_ptr_reg <= wr_ptr_temp;
            wr_ptr_commit_reg <= wr_ptr_temp;
            wr_ptr_gray_reg <= bin2gray(wr_ptr_temp);

            if (wr_ptr_update_reg == wr_ptr_update_ack_sync2_reg) begin
                // no sync in progress; sync update
                wr_ptr_update_valid_reg <= 1'b0;
                wr_ptr_sync_commit_reg <= wr_ptr_temp;
                wr_ptr_update_reg <= !wr_ptr_update_ack_sync2_reg;
            end else begin
                // sync in progress; flag it for later
                wr_ptr_update_valid_reg <= 1'b1;
            end
        end
    end else begin
        // normal FIFO mode
        if (s_axis_tready && s_axis_tvalid) begin
            if (drop_frame_reg && LAST_ENABLE) begin
                // currently dropping frame
                if (s_axis_tlast) begin
                    // end of frame
                    if (!full && mark_frame_reg && MARK_WHEN_FULL) begin
                        // terminate marked frame
                        mark_frame_reg <= 1'b0;
                        mem[wr_ptr_reg[ADDR_WIDTH-1:0]] <= s_axis;
                        wr_ptr_temp = wr_ptr_reg + 1;
                        wr_ptr_reg <= wr_ptr_temp;
                        wr_ptr_commit_reg <= wr_ptr_temp;
                        wr_ptr_gray_reg <= bin2gray(wr_ptr_temp);
                    end
                    // end of frame, clear drop flag
                    drop_frame_reg <= 1'b0;
                    overflow_reg <= 1'b1;
                end
            end else if ((full || mark_frame_reg) && MARK_WHEN_FULL) begin
                // full or marking frame
                // drop frame; mark if this isn't the first cycle
                drop_frame_reg <= 1'b1;
                mark_frame_reg <= mark_frame_reg || s_frame_reg;
                if (s_axis_tlast) begin
                    drop_frame_reg <= 1'b0;
                    overflow_reg <= 1'b1;
                end
            end else begin
                // transfer in
                if (!WR_PIPE) mem[wr_ptr_reg[ADDR_WIDTH-1:0]] <= s_axis;
                wr_ptr_temp = wr_ptr_reg + 1;
                wr_ptr_reg <= wr_ptr_temp;
                wr_ptr_commit_reg <= wr_ptr_temp;
                wr_ptr_gray_reg <= bin2gray(wr_ptr_temp);
            end
        end else if ((!full && !drop_frame_reg && mark_frame_reg) && MARK_WHEN_FULL) begin
            // terminate marked frame
            mark_frame_reg <= 1'b0;
            mem[wr_ptr_reg[ADDR_WIDTH-1:0]] <= s_axis;
            wr_ptr_temp = wr_ptr_reg + 1;
            wr_ptr_reg <= wr_ptr_temp;
            wr_ptr_commit_reg <= wr_ptr_temp;
            wr_ptr_gray_reg <= bin2gray(wr_ptr_temp);
        end
    end

    if (s_rst_sync3_reg) begin
        wr_ptr_reg <= {ADDR_WIDTH+1{1'b0}};
        wr_ptr_commit_reg <= {ADDR_WIDTH+1{1'b0}};
        wr_ptr_gray_reg <= {ADDR_WIDTH+1{1'b0}};
        wr_ptr_sync_commit_reg <= {ADDR_WIDTH+1{1'b0}};

        wr_ptr_update_valid_reg <= 1'b0;
        wr_ptr_update_reg <= 1'b0;
    end

    if (s_rst) begin
        wr_ptr_reg <= {ADDR_WIDTH+1{1'b0}};
        wr_ptr_commit_reg <= {ADDR_WIDTH+1{1'b0}};
        wr_ptr_gray_reg <= {ADDR_WIDTH+1{1'b0}};
        wr_ptr_sync_commit_reg <= {ADDR_WIDTH+1{1'b0}};

        wr_ptr_update_valid_reg <= 1'b0;
        wr_ptr_update_reg <= 1'b0;

        s_frame_reg <= 1'b0;

        drop_frame_reg <= 1'b0;
        mark_frame_reg <= 1'b0;
        send_frame_reg <= 1'b0;
        overflow_reg <= 1'b0;
        bad_frame_reg <= 1'b0;
        good_frame_reg <= 1'b0;
    end

    if (WR_PIPE) begin
        // FRAME_FIFO=0、MARK_WHEN_FULL=0 时上面对 wr_ptr_gray_reg 的赋值只有三种：s_rst / s_rst_sync3_reg 清零、真写入 +1、否则不变
        // （S_READY_REG 那段注释同样的推导）。当前值记到 wr_ptr_gray_cur_reg，wr_ptr_gray_reg 改成它晚一拍的副本（覆盖上面的赋值）。
        // 始终有 wr_ptr_gray_cur_reg == bin2gray(wr_ptr_reg)（仿真断言见下）。
        if (s_rst || s_rst_sync3_reg) begin
            wr_ptr_gray_cur_reg <= {ADDR_WIDTH+1{1'b0}};
        end else if (s_ready_push) begin
            wr_ptr_gray_cur_reg <= bin2gray(wr_ptr_reg + 1);
        end
        wr_ptr_gray_reg <= s_rst ? {ADDR_WIDTH+1{1'b0}} : wr_ptr_gray_cur_reg;
    end
end

// synthesis translate_off
always @(posedge m_clk) begin
    if (SAME_CLK && s_rst !== m_rst) begin
        $fatal(1, "axis_async_fifo SAME_CLK：s_rst=%b 与 m_rst=%b 不同步 (instance %m)", s_rst, m_rst);
    end
end

always @(posedge s_clk) begin
    if (WR_PIPE && wr_ptr_gray_cur_reg !== bin2gray(wr_ptr_reg)) begin
        $fatal(1, "axis_async_fifo WR_PIPE：wr_ptr_gray_cur_reg=%h 与 bin2gray(wr_ptr_reg)=%h 不一致 (instance %m)",
               wr_ptr_gray_cur_reg, bin2gray(wr_ptr_reg));
    end
end
// synthesis translate_on

// Write-side status
always @(posedge s_clk) begin
    rd_ptr_conv_reg <= gray2bin(rd_ptr_gray_sync2_reg);
    s_depth_reg <= wr_ptr_reg - rd_ptr_conv_reg;
    s_depth_commit_reg <= wr_ptr_commit_reg - rd_ptr_conv_reg;
end

// pointer synchronization
always @(posedge s_clk) begin
    rd_ptr_gray_sync1_reg <= rd_ptr_gray_reg;
    rd_ptr_gray_sync2_reg <= rd_ptr_gray_sync1_reg;
    wr_ptr_update_ack_sync1_reg <= wr_ptr_update_sync3_reg;
    wr_ptr_update_ack_sync2_reg <= wr_ptr_update_ack_sync1_reg;

    if (s_rst) begin
        rd_ptr_gray_sync1_reg <= {ADDR_WIDTH+1{1'b0}};
        rd_ptr_gray_sync2_reg <= {ADDR_WIDTH+1{1'b0}};
        wr_ptr_update_ack_sync1_reg <= 1'b0;
        wr_ptr_update_ack_sync2_reg <= 1'b0;
    end
end

always @(posedge m_clk) begin
    wr_ptr_gray_sync1_reg <= wr_ptr_gray_reg;
    wr_ptr_gray_sync2_reg <= wr_ptr_gray_sync1_reg;
    if (FRAME_FIFO && wr_ptr_update_sync2_reg ^ wr_ptr_update_sync3_reg) begin
        wr_ptr_commit_sync_reg <= wr_ptr_sync_commit_reg;
    end
    wr_ptr_update_sync1_reg <= wr_ptr_update_reg;
    wr_ptr_update_sync2_reg <= wr_ptr_update_sync1_reg;
    wr_ptr_update_sync3_reg <= wr_ptr_update_sync2_reg;

    if (FRAME_FIFO && m_rst_sync3_reg) begin
        wr_ptr_gray_sync1_reg <= {ADDR_WIDTH+1{1'b0}};
    end

    if (m_rst) begin
        wr_ptr_gray_sync1_reg <= {ADDR_WIDTH+1{1'b0}};
        wr_ptr_gray_sync2_reg <= {ADDR_WIDTH+1{1'b0}};
        wr_ptr_commit_sync_reg <= {ADDR_WIDTH+1{1'b0}};
        wr_ptr_update_sync1_reg <= 1'b0;
        wr_ptr_update_sync2_reg <= 1'b0;
        wr_ptr_update_sync3_reg <= 1'b0;
    end
end

// status synchronization
always @(posedge s_clk) begin
    overflow_sync1_reg <= overflow_sync1_reg ^ overflow_reg;
    bad_frame_sync1_reg <= bad_frame_sync1_reg ^ bad_frame_reg;
    good_frame_sync1_reg <= good_frame_sync1_reg ^ good_frame_reg;

    if (s_rst) begin
        overflow_sync1_reg <= 1'b0;
        bad_frame_sync1_reg <= 1'b0;
        good_frame_sync1_reg <= 1'b0;
    end
end

always @(posedge m_clk) begin
    overflow_sync2_reg <= overflow_sync1_reg;
    overflow_sync3_reg <= overflow_sync2_reg;
    overflow_sync4_reg <= overflow_sync3_reg;
    bad_frame_sync2_reg <= bad_frame_sync1_reg;
    bad_frame_sync3_reg <= bad_frame_sync2_reg;
    bad_frame_sync4_reg <= bad_frame_sync3_reg;
    good_frame_sync2_reg <= good_frame_sync1_reg;
    good_frame_sync3_reg <= good_frame_sync2_reg;
    good_frame_sync4_reg <= good_frame_sync3_reg;

    if (m_rst) begin
        overflow_sync2_reg <= 1'b0;
        overflow_sync3_reg <= 1'b0;
        overflow_sync4_reg <= 1'b0;
        bad_frame_sync2_reg <= 1'b0;
        bad_frame_sync3_reg <= 1'b0;
        bad_frame_sync4_reg <= 1'b0;
        good_frame_sync2_reg <= 1'b0;
        good_frame_sync3_reg <= 1'b0;
        good_frame_sync4_reg <= 1'b0;
    end
end

// Read logic
integer j;

always @(posedge m_clk) begin
    if (m_axis_tready_pipe) begin
        // output ready; invalidate stage
        m_axis_tvalid_pipe_reg[RAM_PIPELINE+1-1] <= 1'b0;
        m_terminate_frame_reg <= 1'b0;
    end

    for (j = RAM_PIPELINE+1-1; j > 0; j = j - 1) begin
        if (m_axis_tready_pipe || ((~m_axis_tvalid_pipe_reg) >> j)) begin
            // output ready or bubble in pipeline; transfer down pipeline
            m_axis_tvalid_pipe_reg[j] <= m_axis_tvalid_pipe_reg[j-1];
            m_axis_pipe_reg[j] <= m_axis_pipe_reg[j-1];
            m_axis_tvalid_pipe_reg[j-1] <= 1'b0;
        end
    end

    if (m_axis_tready_pipe || ~m_axis_tvalid_pipe_reg) begin
        // output ready or bubble in pipeline; read new data from FIFO
        m_axis_tvalid_pipe_reg[0] <= 1'b0;
        m_axis_pipe_reg[0] <= mem[rd_ptr_reg[ADDR_WIDTH-1:0]];
        if (!empty_rd && !m_rst_sync3_reg && !m_drop_frame_reg && pipe_ready) begin
            // not empty, increment pointer
            m_axis_tvalid_pipe_reg[0] <= 1'b1;
            rd_ptr_temp = rd_ptr_reg + 1;
            rd_ptr_reg <= rd_ptr_temp;
            rd_ptr_gray_reg <= rd_ptr_temp ^ (rd_ptr_temp >> 1);
            rd_ptr_gray_inc_reg <= bin2gray(rd_ptr_temp + 1);
        end
    end

    if (m_axis_tvalid_pipe && LAST_ENABLE) begin
        // track output frame status
        if (m_axis_tlast_pipe && m_axis_tready_pipe) begin
            m_frame_reg <= 1'b0;
        end else begin
            m_frame_reg <= 1'b1;
        end
    end

    if (m_drop_frame_reg && (OUTPUT_FIFO_ENABLE ? pipe_ready : m_axis_tready_pipe || !m_axis_tvalid_pipe) && LAST_ENABLE) begin
        // terminate frame
        // (only for frame transfers interrupted by source reset)
        m_axis_tvalid_pipe_reg[RAM_PIPELINE+1-1] <= 1'b1;
        m_terminate_frame_reg <= 1'b1;
        m_drop_frame_reg <= 1'b0;
    end

    if (m_rst_sync3_reg && LAST_ENABLE) begin
        // if source side is reset during transfer, drop partial frame

        // empty output pipeline, except for last stage
        if (RAM_PIPELINE > 0) begin
            m_axis_tvalid_pipe_reg[RAM_PIPELINE+1-2:0] <= 0;
        end

        if (m_frame_reg && (!m_axis_tvalid_pipe || (m_axis_tvalid_pipe && !m_axis_tlast_pipe)) &&
                !(m_drop_frame_reg || m_terminate_frame_reg)) begin
            // terminate frame
            m_drop_frame_reg <= 1'b1;
        end
    end

    if (m_rst_sync3_reg) begin
        rd_ptr_reg <= {ADDR_WIDTH+1{1'b0}};
        rd_ptr_gray_reg <= {ADDR_WIDTH+1{1'b0}};
        rd_ptr_gray_inc_reg <= {{ADDR_WIDTH{1'b0}}, 1'b1};
    end

    if (m_rst) begin
        rd_ptr_reg <= {ADDR_WIDTH+1{1'b0}};
        rd_ptr_gray_reg <= {ADDR_WIDTH+1{1'b0}};
        rd_ptr_gray_inc_reg <= {{ADDR_WIDTH{1'b0}}, 1'b1};
        m_axis_tvalid_pipe_reg <= 0;
        m_frame_reg <= 1'b0;
        m_drop_frame_reg <= 1'b0;
        m_terminate_frame_reg <= 1'b0;
    end
end

// B0143 M_EMPTY_REG：两个比较只吃寄存器（本拍读指针 / 读指针 + 1 的格雷码、本拍同步写指针），下一拍按本拍是否真读了二选一。
// m_read_q 与读指针的装载条件相同；复位那拍读指针被清零，所以复位（m_rst / m_rst_sync3_reg）时 m_read_q 置 0、下一拍强制判空。
always @(posedge m_clk) begin
    m_empty_hold_q  <= (rd_ptr_gray_reg == wr_ptr_gray_rd);
    m_empty_inc_q   <= (rd_ptr_gray_inc_reg == wr_ptr_gray_rd);
    m_read_q        <= (m_axis_tready_pipe || (|(~m_axis_tvalid_pipe_reg))) &&
                       !empty_rd && !m_rst_sync3_reg && !m_drop_frame_reg && pipe_ready && !m_rst;
    m_empty_force_q <= m_rst || m_rst_sync3_reg;
end

// Read-side status
always @(posedge m_clk) begin
    wr_ptr_conv_reg <= gray2bin(wr_ptr_gray_rd);
    m_depth_reg <= wr_ptr_conv_reg - rd_ptr_reg;
    m_depth_commit_reg <= FRAME_FIFO ? wr_ptr_commit_sync_reg - rd_ptr_reg : wr_ptr_conv_reg - rd_ptr_reg;
end

generate

if (!OUTPUT_FIFO_ENABLE) begin

    assign pipe_ready = 1'b1;

    assign m_axis_tready_pipe = m_axis_tready_out;
    assign m_axis_tvalid_out = m_axis_tvalid_pipe;

    assign m_axis_tdata_out = m_axis_tdata_pipe;
    assign m_axis_tkeep_out = m_axis_tkeep_pipe;
    assign m_axis_tlast_out = m_axis_tlast_pipe;
    assign m_axis_tid_out   = m_axis_tid_pipe;
    assign m_axis_tdest_out = m_axis_tdest_pipe;
    assign m_axis_tuser_out = m_axis_tuser_pipe;

end else begin : output_fifo

    // output datapath logic
    reg [DATA_WIDTH-1:0] m_axis_tdata_reg  = {DATA_WIDTH{1'b0}};
    reg [KEEP_WIDTH-1:0] m_axis_tkeep_reg  = {KEEP_WIDTH{1'b0}};
    reg                  m_axis_tvalid_reg = 1'b0;
    reg                  m_axis_tlast_reg  = 1'b0;
    reg [ID_WIDTH-1:0]   m_axis_tid_reg    = {ID_WIDTH{1'b0}};
    reg [DEST_WIDTH-1:0] m_axis_tdest_reg  = {DEST_WIDTH{1'b0}};
    reg [USER_WIDTH-1:0] m_axis_tuser_reg  = {USER_WIDTH{1'b0}};

    reg [OUTPUT_FIFO_ADDR_WIDTH+1-1:0] out_fifo_wr_ptr_reg = 0;
    reg [OUTPUT_FIFO_ADDR_WIDTH+1-1:0] out_fifo_rd_ptr_reg = 0;
    reg out_fifo_half_full_reg = 1'b0;

    wire out_fifo_full = out_fifo_wr_ptr_reg == (out_fifo_rd_ptr_reg ^ {1'b1, {OUTPUT_FIFO_ADDR_WIDTH{1'b0}}});
    wire out_fifo_empty = out_fifo_wr_ptr_reg == out_fifo_rd_ptr_reg;

    (* ram_style = "distributed", ramstyle = "no_rw_check, mlab" *)
    reg [DATA_WIDTH-1:0] out_fifo_tdata[2**OUTPUT_FIFO_ADDR_WIDTH-1:0];
    (* ram_style = "distributed", ramstyle = "no_rw_check, mlab" *)
    reg [KEEP_WIDTH-1:0] out_fifo_tkeep[2**OUTPUT_FIFO_ADDR_WIDTH-1:0];
    (* ram_style = "distributed", ramstyle = "no_rw_check, mlab" *)
    reg                  out_fifo_tlast[2**OUTPUT_FIFO_ADDR_WIDTH-1:0];
    (* ram_style = "distributed", ramstyle = "no_rw_check, mlab" *)
    reg [ID_WIDTH-1:0]   out_fifo_tid[2**OUTPUT_FIFO_ADDR_WIDTH-1:0];
    (* ram_style = "distributed", ramstyle = "no_rw_check, mlab" *)
    reg [DEST_WIDTH-1:0] out_fifo_tdest[2**OUTPUT_FIFO_ADDR_WIDTH-1:0];
    (* ram_style = "distributed", ramstyle = "no_rw_check, mlab" *)
    reg [USER_WIDTH-1:0] out_fifo_tuser[2**OUTPUT_FIFO_ADDR_WIDTH-1:0];

    // ---- B0131：OUTPUT_PIPE（见参数说明）。ofw_* 是输出 FIFO 写口看到的流，hf_fb 是送回停读的半满。
    wire                  ofw_valid;
    wire [DATA_WIDTH-1:0] ofw_tdata;
    wire [KEEP_WIDTH-1:0] ofw_tkeep;
    wire                  ofw_tlast;
    wire [ID_WIDTH-1:0]   ofw_tid;
    wire [DEST_WIDTH-1:0] ofw_tdest;
    wire [USER_WIDTH-1:0] ofw_tuser;
    wire                  hf_fb;

    if (OUTPUT_PIPE == 0) begin : op_bypass
        assign ofw_valid = m_axis_tvalid_pipe;
        assign ofw_tdata = m_axis_tdata_pipe;
        assign ofw_tkeep = m_axis_tkeep_pipe;
        assign ofw_tlast = m_axis_tlast_pipe;
        assign ofw_tid   = m_axis_tid_pipe;
        assign ofw_tdest = m_axis_tdest_pipe;
        assign ofw_tuser = m_axis_tuser_pipe;
        assign hf_fb     = out_fifo_half_full_reg;
    end else begin : op_stages
        // 数据级不复位、不带使能，可被 Hyper-Retiming 挪到走线上；关掉自动移位寄存器识别，
        // 否则与前面无使能的 RAM 流水连成 4~5 级长链，可能被换成 M20K 实现的移位寄存器。
        (* altera_attribute = "-name AUTO_SHIFT_REGISTER_RECOGNITION OFF" *) reg [OUTPUT_PIPE-1:0] op_valid = 0;
        (* altera_attribute = "-name AUTO_SHIFT_REGISTER_RECOGNITION OFF" *) reg [OUTPUT_PIPE-1:0] op_hf    = 0;
        (* altera_attribute = "-name AUTO_SHIFT_REGISTER_RECOGNITION OFF" *) reg [DATA_WIDTH-1:0] op_tdata [0:OUTPUT_PIPE-1];
        (* altera_attribute = "-name AUTO_SHIFT_REGISTER_RECOGNITION OFF" *) reg [KEEP_WIDTH-1:0] op_tkeep [0:OUTPUT_PIPE-1];
        (* altera_attribute = "-name AUTO_SHIFT_REGISTER_RECOGNITION OFF" *) reg                  op_tlast [0:OUTPUT_PIPE-1];
        (* altera_attribute = "-name AUTO_SHIFT_REGISTER_RECOGNITION OFF" *) reg [ID_WIDTH-1:0]   op_tid   [0:OUTPUT_PIPE-1];
        (* altera_attribute = "-name AUTO_SHIFT_REGISTER_RECOGNITION OFF" *) reg [DEST_WIDTH-1:0] op_tdest [0:OUTPUT_PIPE-1];
        (* altera_attribute = "-name AUTO_SHIFT_REGISTER_RECOGNITION OFF" *) reg [USER_WIDTH-1:0] op_tuser [0:OUTPUT_PIPE-1];
        integer k;
        always @(posedge m_clk) begin
            op_valid[0] <= m_axis_tvalid_pipe;
            op_hf[0]    <= out_fifo_half_full_reg;
            op_tdata[0] <= m_axis_tdata_pipe;
            op_tkeep[0] <= m_axis_tkeep_pipe;
            op_tlast[0] <= m_axis_tlast_pipe;
            op_tid[0]   <= m_axis_tid_pipe;
            op_tdest[0] <= m_axis_tdest_pipe;
            op_tuser[0] <= m_axis_tuser_pipe;
            for (k = 1; k < OUTPUT_PIPE; k = k + 1) begin
                op_valid[k] <= op_valid[k-1];
                op_hf[k]    <= op_hf[k-1];
                op_tdata[k] <= op_tdata[k-1];
                op_tkeep[k] <= op_tkeep[k-1];
                op_tlast[k] <= op_tlast[k-1];
                op_tid[k]   <= op_tid[k-1];
                op_tdest[k] <= op_tdest[k-1];
                op_tuser[k] <= op_tuser[k-1];
            end
            if (m_rst) begin
                op_valid <= 0;
                op_hf    <= 0;
            end
        end
        assign ofw_valid = op_valid[OUTPUT_PIPE-1];
        assign ofw_tdata = op_tdata[OUTPUT_PIPE-1];
        assign ofw_tkeep = op_tkeep[OUTPUT_PIPE-1];
        assign ofw_tlast = op_tlast[OUTPUT_PIPE-1];
        assign ofw_tid   = op_tid[OUTPUT_PIPE-1];
        assign ofw_tdest = op_tdest[OUTPUT_PIPE-1];
        assign ofw_tuser = op_tuser[OUTPUT_PIPE-1];
        assign hf_fb     = op_hf[OUTPUT_PIPE-1];
    end

    assign pipe_ready = !hf_fb;

    assign m_axis_tready_pipe = 1'b1;

    assign m_axis_tdata_out  = m_axis_tdata_reg;
    assign m_axis_tkeep_out  = KEEP_ENABLE ? m_axis_tkeep_reg : {KEEP_WIDTH{1'b1}};
    assign m_axis_tvalid_out = m_axis_tvalid_reg;
    assign m_axis_tlast_out  = LAST_ENABLE ? m_axis_tlast_reg : 1'b1;
    assign m_axis_tid_out    = ID_ENABLE   ? m_axis_tid_reg   : {ID_WIDTH{1'b0}};
    assign m_axis_tdest_out  = DEST_ENABLE ? m_axis_tdest_reg : {DEST_WIDTH{1'b0}};
    assign m_axis_tuser_out  = USER_ENABLE ? m_axis_tuser_reg : {USER_WIDTH{1'b0}};

    always @(posedge m_clk) begin
        m_axis_tvalid_reg <= m_axis_tvalid_reg && !m_axis_tready_out;

        out_fifo_half_full_reg <= $unsigned(out_fifo_wr_ptr_reg - out_fifo_rd_ptr_reg) >= 2**(OUTPUT_FIFO_ADDR_WIDTH-1);

        if (!out_fifo_full && ofw_valid) begin
            out_fifo_tdata[out_fifo_wr_ptr_reg[OUTPUT_FIFO_ADDR_WIDTH-1:0]] <= ofw_tdata;
            out_fifo_tkeep[out_fifo_wr_ptr_reg[OUTPUT_FIFO_ADDR_WIDTH-1:0]] <= ofw_tkeep;
            out_fifo_tlast[out_fifo_wr_ptr_reg[OUTPUT_FIFO_ADDR_WIDTH-1:0]] <= ofw_tlast;
            out_fifo_tid[out_fifo_wr_ptr_reg[OUTPUT_FIFO_ADDR_WIDTH-1:0]] <= ofw_tid;
            out_fifo_tdest[out_fifo_wr_ptr_reg[OUTPUT_FIFO_ADDR_WIDTH-1:0]] <= ofw_tdest;
            out_fifo_tuser[out_fifo_wr_ptr_reg[OUTPUT_FIFO_ADDR_WIDTH-1:0]] <= ofw_tuser;
            out_fifo_wr_ptr_reg <= out_fifo_wr_ptr_reg + 1;
        end
`ifdef SIMULATION
        // 输出 FIFO 写口没有反压，满了还来数据就是丢字。按 OUTPUT_FIFO_ADDR_WIDTH 的推算不应发生。
        if (!m_rst && out_fifo_full && ofw_valid)
            $error("%m: axis_async_fifo 输出 FIFO 满时仍有写入（丢字），OUTPUT_PIPE=%0d", OUTPUT_PIPE);
`endif

        if (!out_fifo_empty && (!m_axis_tvalid_reg || m_axis_tready_out)) begin
            m_axis_tdata_reg <= out_fifo_tdata[out_fifo_rd_ptr_reg[OUTPUT_FIFO_ADDR_WIDTH-1:0]];
            m_axis_tkeep_reg <= out_fifo_tkeep[out_fifo_rd_ptr_reg[OUTPUT_FIFO_ADDR_WIDTH-1:0]];
            m_axis_tvalid_reg <= 1'b1;
            m_axis_tlast_reg <= out_fifo_tlast[out_fifo_rd_ptr_reg[OUTPUT_FIFO_ADDR_WIDTH-1:0]];
            m_axis_tid_reg <= out_fifo_tid[out_fifo_rd_ptr_reg[OUTPUT_FIFO_ADDR_WIDTH-1:0]];
            m_axis_tdest_reg <= out_fifo_tdest[out_fifo_rd_ptr_reg[OUTPUT_FIFO_ADDR_WIDTH-1:0]];
            m_axis_tuser_reg <= out_fifo_tuser[out_fifo_rd_ptr_reg[OUTPUT_FIFO_ADDR_WIDTH-1:0]];
            out_fifo_rd_ptr_reg <= out_fifo_rd_ptr_reg + 1;
        end

        if (m_rst) begin
            out_fifo_wr_ptr_reg <= 0;
            out_fifo_rd_ptr_reg <= 0;
            m_axis_tvalid_reg <= 1'b0;
        end
    end

end

if (PAUSE_ENABLE) begin : pause

    // Pause logic
    reg pause_reg = 1'b0;
    reg pause_frame_reg = 1'b0;

    reg s_pause_req_sync1_reg;
    reg s_pause_req_sync2_reg;
    reg s_pause_req_sync3_reg;
    reg s_pause_ack_sync1_reg;
    reg s_pause_ack_sync2_reg;
    reg s_pause_ack_sync3_reg;

    always @(posedge s_clk) begin
        s_pause_req_sync1_reg <= s_pause_req;
        s_pause_ack_sync2_reg <= s_pause_ack_sync1_reg;
        s_pause_ack_sync3_reg <= s_pause_ack_sync2_reg;
    end

    always @(posedge m_clk) begin
        s_pause_req_sync2_reg <= s_pause_req_sync1_reg;
        s_pause_req_sync3_reg <= s_pause_req_sync2_reg;
        s_pause_ack_sync1_reg <= pause_reg;
    end

    assign m_axis_tready_out = m_axis_tready && !pause_reg;
    assign m_axis_tvalid = m_axis_tvalid_out && !pause_reg;

    assign m_axis_tdata = m_axis_tdata_out;
    assign m_axis_tkeep = m_axis_tkeep_out;
    assign m_axis_tlast = m_axis_tlast_out;
    assign m_axis_tid   = m_axis_tid_out;
    assign m_axis_tdest = m_axis_tdest_out;
    assign m_axis_tuser = m_axis_tuser_out;

    assign s_pause_ack = s_pause_ack_sync3_reg;
    assign m_pause_ack = pause_reg;

    always @(posedge m_clk) begin
        if (FRAME_PAUSE) begin
            if (pause_reg) begin
                // paused; update pause status
                pause_reg <= m_pause_req || s_pause_req_sync3_reg;
            end else if (m_axis_tvalid_out) begin
                // frame transfer; set frame bit
                pause_frame_reg <= 1'b1;
                if (m_axis_tready && m_axis_tlast) begin
                    // end of frame; clear frame bit and update pause status
                    pause_frame_reg <= 1'b0;
                    pause_reg <= m_pause_req || s_pause_req_sync3_reg;
                end
            end else if (!pause_frame_reg) begin
                // idle; update pause status
                pause_reg <= m_pause_req || s_pause_req_sync3_reg;
            end
        end else begin
            pause_reg <= m_pause_req || s_pause_req_sync3_reg;
        end

        if (m_rst) begin
            pause_frame_reg <= 1'b0;
            pause_reg <= 1'b0;
        end
    end

end else begin

    assign m_axis_tready_out = m_axis_tready;
    assign m_axis_tvalid = m_axis_tvalid_out;

    assign m_axis_tdata = m_axis_tdata_out;
    assign m_axis_tkeep = m_axis_tkeep_out;
    assign m_axis_tlast = m_axis_tlast_out;
    assign m_axis_tid   = m_axis_tid_out;
    assign m_axis_tdest = m_axis_tdest_out;
    assign m_axis_tuser = m_axis_tuser_out;

    assign s_pause_ack = 1'b0;
    assign m_pause_ack = 1'b0;

end

endgenerate

endmodule

`resetall
