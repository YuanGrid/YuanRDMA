// roce_dcqcn.sv
// DCQCN 的 RP 侧（发送端）：每 QP 一个速率上下文，收到 CNP 降速、定时/按字节升速。
//
// 算法出处：Zhu et al. SIGCOMM 2015 §4；参数默认值照 NVIDIA DOCA（NVIDIA 名 → 本实现的 CSR）：
//   dce_tcp_g 1019（10 bit 小数，g = 5/1024）       → 0x0B50 G（B6434 起可配，默认 5）
//   dce_tcp_rtt 1 µs（α 更新周期）                   → 0x0B14 ALPHA_US
//   initial_alpha_value 1023                         → 0x0B4C INIT_ALPHA（B6434，复位值同）
//   rpg_gd 11（RC 降幅 = RC·α/2^11）                 → 硬编码右移 11
//   rpg_min_dec_fac 50 %（单次降幅上限）              → 降幅不超过 RC/2
//   rpg_min_rate 1 Mb/s                              → 0x0B24 MIN_RATE
//   rate_reduce_monitor_period 4 µs                  → 0x0B18 RED_US
//   clamp_tgt_rate Disable                           → 0x0B04 CTRL.CLAMP_RT（默认 0）
//   rpg_time_reset 300 µs                            → 0x0B1C INC_US
//   rpg_byte_reset 32767×64 B                        → 0x0B20 INC_BYTES（默认 2 MB）
//   rpg_threshold 1（F）                              → 0x0B10 THRESH
//   rpg_ai_rate 5 / rpg_hai_rate 50 Mb/s             → 0x0B08 AI / 0x0B0C HAI
//   （另有 0x0B28 LINE 线速，NVIDIA 没有对应项，它从链路速率来）
// 全部做成 CSR（0xB00 窗口），默认值就是上表；CTRL.EN 默认 0 = 完全不限速。
//
// 每 QP 速率上下文进 M20K、α 重载惰性化（与改前逐拍等价）
//   每 QP 速率上下文（rc/rt/α/it/ib/三个时间戳 + 4 位 gen，共 160 位）从寄存器阵列
//   搬进 M20K（TDP：A 口 = S2 整字写 / CSR 调试读复用，B 口 = 扫描同步读）。
//   写回改为整字合并：p 阶段寄存整字快照，S2 拍按事件覆盖字段后一次写回
//   （同 QP 在读出与写回之间不会被别的写点碰，读-改-写安全）。
//   reload_alpha 改 generation：写 INIT_ALPHA 时 alpha_gen（4 位）自增，扫描读到
//   旧 gen 的项 α 用 cfg_init_alpha 替代，写回时刷新 gen；等价于改前的一拍全表刷写。
//   rc 的信用用镜像 qp_rc_cache（20 位寄存器）：S2 写回 rc 时同拍更新，
//   A_LINE 写入拍全表并行夹紧（等价改前的每拍全并行夹紧，见写回块）。
//
// 按 lane 拆分（LANE_BITS > 0）
//   QP 本来就按 qp_index 低位绑定 lane（qp_index[LANE_BITS-1:0] == LANE_ID），
//   跨 lane 不共享 QP，所以本模块可以只维护**本 lane 的 LANE_QPS 个** QP：
//   ctx_ram 深 LANE_QPS、寄存器阵列同样，事件输入/输出也只在 lane 内编号。
//   顶层实例化 LANES 份（roce_top 的 gen_dcqcn），每份一个 M20K 组。
//
//   为什么要拆（端口账）：全局一份时 4 个 lane 每拍各读一次上下文、各写回一次，
//   即每拍 8 次 160 位访问，而 M20K 的 TDP 只有 2 个口（A 写/读、B 同步读），
//   差 4 倍；此外扫描 B 口读和 CSR 调试读（A 口）还要挤进来。拆开之后每份每拍
//   最多 1 读（B）+ 1 写（A），正好一个 TDP 口的容量，扫描周期也从
//   QP_NUM 拍降到 LANE_QPS 拍（8192 QP 时 8192 → 2048 拍 = 8.2 µs）。
//
//   CSR 编号仍是全局的：A_QP 写的是 QP_NUM 空间里的全局号，每份按低位判断归属
//   （cfg_qp_sel[LANE_BITS-1:0] == LANE_ID 的那份才回真值，其余回 0，顶层按位或）；
//   A_STATUS 的 32 位窗口在每份里是「步长 2^LANE_BITS 的位」，顶层或起来正好拼满。
//   A_CNT 的 8 个全局计数器每份各自统计本 lane 的事件，顶层相加（cnt_o）。
//   配置寄存器（CTRL/AI/…/LINE）每份各存一份，读值相同，顶层或起来不变。
//
//   参数默认 LANE_BITS = 0 = 单份管全部 QP，行为与拆分前完全一致（定向台子即用此形态）。
//
// 时序：读出侧不再夹线速
//   拆分前 u_dcqcn 的最差时序路径是
//     M20K 寄存输出 → rc 线速比较/选择（LessThan_2，MLAB 实现）
//     → DSP 的 ax[] 输入（red_mul = r_rc × r_alpha）。
//   该比较器是冗余的：存储值恒 ≤ cfg_line，可由三条写路径共同保证——
//     1) init 扫描写入的初值 min(400000, cfg_line)；
//     2) 每次写回都夹紧（降速值 ≤ 读出的 p_rc ≤ 线速；升速/快速恢复值 ≤ (rt+rc)/2 ≤ 线速）；
//     3) A_LINE 被改小的那个时刻表内可能残留旧值：扫描到该项时 p_rc > cfg_line
//        触发一次夹紧写回（line_low），一轮 LANE_QPS 拍内自愈。
//   读出的 r_rc/r_rt 直接进乘法器，CSR 调试读（qsel_rc/qsel_rt）仍夹一次，
//   软件读到的 A_QP_RC/A_QP_RT 与改前逐位相同。A_LINE 改小的那一轮里若有降速/升速
//   判定落在残留项上，结果会与改前不同（改前用夹紧后的 rc 判定）；窗口 ≤ 一轮扫描，
//   且 A_LINE 只在配置期写（EN=0），台子里对该场景另有对照用例。
//
// 复位后 init 扫描：LANE_QPS 拍把初值整字写入 RAM（A 口），期间扫描停住、写回关断。
//   M20K 无复位，只能这样初始化；复位到 init 走完、快照就位之前，CSR 读 QP 上下文（RC/RT/α/iT/iB）读 0。
//
// CSR 调试读 A_QP_RC / RT / ALPHA / STATE：读的是 qsel 那一项的快照，它跟着写回与 A 口空闲读刷新，
//   写 A_QP 后最多 LANE_QPS + 4 拍就位，之前读 0；读到的数一定属于选中的 QP（见端口 A 块）。
//   A_QP_STATE[31] = 快照已就位。0 既可能是「没就位」也可能是真值（α、iT、iB 都会真是 0），
//   所以软件的读法是：写 A_QP → 读 A_QP_STATE 直到 [31] = 1（这次读到的 iT / iB / cnp_seen 已有效）
//   → 再读 RC / RT / ALPHA。就位后到下一次写 A_QP 之前一直是 1。
//
// 时序（四级流水：ram_out 解包结果寄一级再进 DSP）
//   cycle0：scan 发地址；B 口同步读；cnp/bc/索引快照寄存（对应改前 S0 组合读）
//   cycle1：ram_out 有效；解包 r_* 组合；r_*_q / sq_s_q / cnp/bc snap_q 寄存
//   cycle2：从 cycle1 末寄存值计算 alpha_mul/dec、red_mul（DSP）；p_* 寄存（r_alpha 的 stale 选择在 cycle1 末寄存）
//   cycle3：S2 组合（do_red_hit 等），合并整字，寄存到 wq_*
//   cycle4：wq_* 经 A 口写回（或 CSR 读）
//   修复前 M20K uTco → reduce_or（r_gen_stale）→ r_alpha mux → DSP ay
//   路径合计超过 4 ns 周期；插入一级流水后各段均 ≤ 4 ns。
//
// 速率与信用的定点
//   rc / rt 单位 Mb/s（20 bit，够到 1,048,575，线速 400G = 400,000）。
//   credit 单位 = 1/2048 字节，每 µs 补充 RC×256 个单位（us_tick 并行补，同改前）。
//   CREDIT_CAP = 128 KB（268 M 单位）。
`default_nettype none
`timescale 1ns/1ps
module roce_dcqcn #(
    parameter int CORE_CLOCK_MHZ = 250,
    /* 默认值直接从 roce_pkg 取：本模块的上下文阵列按它展开，不传参的例化（新台子等）
     * 若静默得到旧值，会与 RTL / yuanrdma_hw.h 宣称的 QP 数不符。 */
    parameter int QP_NUM         = roce_pkg::QP_NUM,
    // 按 lane 拆分：本份只管 QP 低位 == LANE_ID 的 LANE_QPS 个 QP；LANE_BITS = 0 = 不拆。
    parameter int LANE_BITS      = 0,
    parameter int LANE_ID        = 0,
    parameter int QP_W           = (QP_NUM > 1) ? $clog2(QP_NUM) : 1,
    parameter int LANE_QPS       = QP_NUM >> LANE_BITS,
    parameter int QP_LW          = (LANE_QPS > 1) ? $clog2(LANE_QPS) : 1
)(
    input  wire                     clk,
    input  wire                     rst,
    // ---------------------------------------------------------------- CSR（0x0B00 窗口）
    input  wire  [19:0]             reg_offset,
    input  wire  [19:0]             reg_write_offset,
    input  wire                     reg_write,
    input  wire  [31:0]             reg_write_data,
    output reg   [31:0]             reg_read_data,
    // ---------------------------------------------------------------- 每 QP 事件（lane 局部编号）
    input  wire  [LANE_QPS-1:0]     event_cnp,        // 收到并接受的 CNP（one-hot，单拍）
    input  wire  [QP_LW-1:0]        cnp_qp_index,     // 同一拍该 CNP 的局部索引（本模块内部不用）
    input  wire                     event_tx_valid,   // 发包事件（单拍）
    input  wire  [QP_LW-1:0]        event_tx_qp,
    input  wire  [12:0]             event_tx_length,  // payload 字节
    // ---------------------------------------------------------------- 派发准入（lane 局部编号）
    output reg   [LANE_QPS-1:0]     tx_rate_ready,    // credit > 0；CTRL.EN=0 时全 1
    // ---------------------------------------------------------------- 全局计数器（顶层按 lane 相加）
    output wire  [8*32-1:0]         cnt_o
);
    // ================================================================ 地址表
    localparam logic [19:0] A_ID       = 20'h00B00;   // RO 0x4443_5101（"DCQ" v1）
    localparam logic [19:0] A_CTRL     = 20'h00B04;   // RW [0]EN [1]HAI_EN [2]CLAMP_RT
    localparam logic [19:0] A_AI       = 20'h00B08;   // RW rpg_ai_rate  Mb/s（默认 5）
    localparam logic [19:0] A_HAI      = 20'h00B0C;   // RW rpg_hai_rate Mb/s（默认 50）
    localparam logic [19:0] A_THRESH   = 20'h00B10;   // RW rpg_threshold F（默认 1）
    localparam logic [19:0] A_ALPHA_US = 20'h00B14;   // RW dce_tcp_rtt µs（默认 1）
    localparam logic [19:0] A_RED_US   = 20'h00B18;   // RW rate_reduce_monitor_period µs（默认 4）
    localparam logic [19:0] A_INC_US   = 20'h00B1C;   // RW rpg_time_reset µs（默认 300）
    localparam logic [19:0] A_INC_BYTES= 20'h00B20;   // RW rpg_byte_reset × 64 B（默认 32767 → 2 MB）
    localparam logic [19:0] A_MIN_RATE = 20'h00B24;   // RW rpg_min_rate Mb/s（默认 1）
    localparam logic [19:0] A_LINE     = 20'h00B28;   // RW 线速 Mb/s（默认 400000）
    localparam logic [19:0] A_STATUS   = 20'h00B2C;   // RO 被限速（credit=0）的 QP，A_STATUS_GRP 选中的 32 个一组
    localparam logic [19:0] A_QP       = 20'h00B30;   // RW 选择要读的 QP（全局 0..QP_NUM-1）
    localparam logic [19:0] A_QP_RC    = 20'h00B34;   // RO 选中 QP 的 RC（Mb/s）
    localparam logic [19:0] A_QP_RT    = 20'h00B38;   // RO 选中 QP 的 RT
    localparam logic [19:0] A_QP_ALPHA = 20'h00B3C;   // RO 选中 QP 的 α（10 bit 小数）
    localparam logic [19:0] A_QP_CRED  = 20'h00B40;   // RO 选中 QP 的信用（1/2048 字节）
    localparam logic [19:0] A_QP_STATE = 20'h00B44;   // RO [4:0]iT [5]cnp_seen [12:8]iB [31]快照就位
    localparam logic [19:0] A_QP_CNT   = 20'h00B48;   // RO 选中 QP 收到 CNP 的次数
    localparam logic [19:0] A_INIT_ALPHA  = 20'h00B4C; // RW α 初值（默认 1023）；写入即重载全部 QP
    localparam logic [19:0] A_G           = 20'h00B50; // RW g ×1024（默认 5，即 g=5/1024）
    localparam logic [19:0] A_MAX_HAI_F   = 20'h00B54; // RW HAI 步长上限倍数（默认 1）
    localparam logic [19:0] A_STATUS_GRP  = 20'h00B58; // RW A_STATUS 的组号
    localparam logic [19:0] A_CNT      = 20'h00B80;   // 8 个全局计数器
    localparam logic [19:0] A_CLEAR    = 20'h00BFC;

    localparam int C_EN       = 0;
    localparam int C_HAI_EN   = 1;
    localparam int C_CLAMP_RT = 2;
    localparam int C_CRED_CLR = 3;   // 调试：写 1 期间把每 QP 的信用强制清零（只读回 0）

    // 全局计数器编号
    localparam int CNT_RP_CNP     = 0;   // 收到的 CNP 总数
    localparam int CNT_RATE_DEC   = 1;   // 执行降速的次数
    localparam int CNT_RATE_INC   = 2;   // 执行升速的次数
    localparam int CNT_HAI        = 3;   // HAI 升速次数
    localparam int CNT_FR         = 4;   // 快速恢复次数
    localparam int CNT_STALL_TICK = 5;   // 有 QP 因 credit<0 不能发的拍数
    localparam int CNT_COUNT      = 8;

    // ================================================================ 本 lane 的归属与局部索引
    // LANE_BITS = 0 时掩码为 0，全部 QP 都归本份，索引即全局号。
    localparam logic [QP_W-1:0] LANE_MASK_G = QP_W'((32'd1 << LANE_BITS) - 32'd1);
    localparam logic [QP_W-1:0] LANE_ID_G   = QP_W'(LANE_ID);

    // ================================================================ 配置
    reg  [3:0]  cfg_ctrl;
    reg  [19:0] cfg_ai, cfg_hai, cfg_line, cfg_min_rate;
    reg  [4:0]  cfg_thresh;
    reg  [15:0] cfg_alpha_us, cfg_red_us, cfg_inc_us;
    reg  [23:0] cfg_inc_bytes;        // 字节
    reg  [QP_W-1:0] cfg_qp_sel;       // 全局 QP 号
    reg  [9:0]  cfg_init_alpha;       // α 初值（1023 = 1.0）
    reg  [9:0]  cfg_g;                // g ×1024，默认 5
    reg  [7:0]  cfg_max_hai_f;        // HAI 步长倍数上限，默认 1
    reg  [19:0] cfg_hai_eff;          // = cfg_hai × cfg_max_hai_f（写后一拍算好）
    reg         hai_eff_pending;
    // α generation 计数器（4 位，16 次回绕）。
    // 写 INIT_ALPHA 时自增；RAM 每项存 gen_stored，扫描读到 gen_stored != alpha_gen
    // 就用 cfg_init_alpha 代替 α（= 改前 reload_alpha 的一拍全表刷写，惰性化）。
    reg  [3:0]  alpha_gen;
    // A_STATUS 窗口（32 个全局 QP 一组）
    localparam int STATUS_GRPS = (QP_NUM + 31) / 32;
    localparam int STATUS_GW   = (STATUS_GRPS > 1) ? $clog2(STATUS_GRPS) : 1;
    // 每个 32 位窗口里属本 lane 的 QP 数（拆分后是 32 >> LANE_BITS）
    localparam int WIN_QPS     = 32 >> LANE_BITS;
    reg  [STATUS_GW-1:0] cfg_status_grp;

    // CSR 写口先在本模块打一拍：reg_din 扇出到全部 CSR 子窗口，落一级本地寄存器后长线变成寄存器到寄存器。
    reg         wr_v;
    reg  [19:0] wr_off;
    reg  [31:0] wr_dat;
    always @(posedge clk) begin
        wr_v   <= !rst && reg_write;
        wr_off <= reg_write_offset;
        wr_dat <= reg_write_data;
    end

    // HAI 有效步长的乘积。拆两拍（选择器 + DSP + 夹位不串在同一拍里）。
    // core_clk 时序：重算拍 cfg_hai → DSP（输入输出都不寄存）→ 夹位 → cfg_hai_eff 是关键路径，没有余量。
    //   改成写入拍就开乘：wr_v 那一拍 wr_dat 就是要写进 cfg_hai / cfg_max_hai_f 的新值，另一个乘数那一拍已是写后的值
    //   （同一拍只写一个寄存器），所以
    //     hai_prod_a_q = wr_dat[19:0] × cfg_max_hai_f   （本拍写 A_HAI 时，下一拍 = 写后的 cfg_hai × cfg_max_hai_f）
    //     hai_prod_b_q = cfg_hai × wr_dat[7:0]          （本拍写 A_MAX_HAI_F 时，同上）
    //   两个乘积每拍无条件寄存（无使能无复位，进 DSP 输出寄存器），重算拍按 hai_sel_a 二选一 → 夹位 → cfg_hai_eff。
    //   只在 hai_eff_pending 那拍用：它为 1 ⇔ 上一拍 !rst && wr_v 且写的是这两个地址之一，此时选中的乘积正是原式的值，
    //   cfg_hai_eff 在同一拍装入同一个数（逐拍等价，test/sim/dcqcn_hai_equiv）。代价：每 lane 多一个 20×8 DSP。
    reg  [27:0] hai_prod_a_q, hai_prod_b_q;
    reg         hai_sel_a;                          // 上一拍写的地址是 A_HAI（否则按 A_MAX_HAI_F 取）
    always @(posedge clk) begin
        hai_prod_a_q <= {8'd0, wr_dat[19:0]} * {20'd0, cfg_max_hai_f};
        hai_prod_b_q <= {8'd0, cfg_hai} * {20'd0, wr_dat[7:0]};
        hai_sel_a    <= (wr_off == A_HAI);
    end
    wire [27:0] hai_eff_prod = hai_sel_a ? hai_prod_a_q : hai_prod_b_q;
    wire [19:0] hai_eff_next = (hai_eff_prod > 28'hFFFFF) ? 20'hFFFFF : hai_eff_prod[19:0];
    wire        hai_eff_req  = wr_v && (wr_off == A_HAI || wr_off == A_MAX_HAI_F);

    // 线速写入拍（用于 qp_rc_cache 全表并行夹紧）
    wire line_wr_pulse = wr_v && (wr_off == A_LINE);

    always @(posedge clk) begin
        if (rst) begin
            cfg_ctrl      <= 4'b0000;          // 默认**关**：不开就不改变任何既有行为
            cfg_ai        <= 20'd5;
            cfg_hai       <= 20'd50;
            cfg_line      <= 20'd400_000;
            cfg_min_rate  <= 20'd1;
            cfg_thresh    <= 5'd1;
            cfg_alpha_us  <= 16'd1;
            cfg_red_us    <= 16'd4;
            cfg_inc_us    <= 16'd300;
            cfg_inc_bytes <= 24'd2_097_088;   // 32767 × 64 B
            cfg_qp_sel    <= {QP_W{1'b0}};
            cfg_status_grp <= '0;             // 复位报 QP 0..31
            cfg_init_alpha <= 10'd1023;       // initial_alpha_value = 1.0
            cfg_g          <= 10'd5;
            cfg_max_hai_f  <= 8'd1;
            cfg_hai_eff    <= 20'd50;
            hai_eff_pending <= 1'b0;
            alpha_gen      <= 4'd0;
        end else if (wr_v) begin
            case (wr_off)
                A_CTRL:      cfg_ctrl     <= wr_dat[3:0];
                A_AI:        cfg_ai       <= wr_dat[19:0];
                A_HAI:       cfg_hai      <= wr_dat[19:0];
                A_THRESH:    cfg_thresh   <= wr_dat[4:0];
                A_ALPHA_US:  cfg_alpha_us <= wr_dat[15:0];
                A_RED_US:    cfg_red_us   <= wr_dat[15:0];
                A_INC_US:    cfg_inc_us   <= wr_dat[15:0];
                A_INC_BYTES: cfg_inc_bytes<= wr_dat[23:0];
                A_MIN_RATE:  cfg_min_rate <= wr_dat[19:0];
                A_LINE:      cfg_line     <= wr_dat[19:0];
                A_QP:        cfg_qp_sel   <= (32'(wr_dat[QP_W-1:0]) < 32'(QP_NUM)) ?
                                              wr_dat[QP_W-1:0] : {QP_W{1'b0}};
                A_STATUS_GRP: cfg_status_grp <= (wr_dat < 32'(STATUS_GRPS)) ? STATUS_GW'(wr_dat) : '0;
                A_INIT_ALPHA: begin
                    cfg_init_alpha <= wr_dat[9:0];
                    alpha_gen      <= alpha_gen + 4'd1;  // generation 自增，扫描惰性重载
                end
                A_G:         cfg_g        <= wr_dat[9:0];
                A_MAX_HAI_F: cfg_max_hai_f<= wr_dat[7:0];
                default: ;
            endcase
            // HAI 有效步长：本拍只登记请求，下一拍用已更新的寄存器重算
            hai_eff_pending <= hai_eff_req;
        end else begin
            hai_eff_pending <= 1'b0;
        end
        // 重算拍：D 口 = 寄存好的乘积二选一 → 一级夹位 → 寄存器
        if (!rst && hai_eff_pending) cfg_hai_eff <= hai_eff_next;
    end
    wire clear_pulse = wr_v && (wr_off == A_CLEAR);
    wire dcqcn_en = cfg_ctrl[C_EN];

    // ================================================================ 时间基准（µs）
    reg  [15:0] us_div;
    wire        us_tick = (us_div == 16'(CORE_CLOCK_MHZ - 1));
    reg  [31:0] now_us;
    always @(posedge clk) begin
        if (rst) begin
            us_div <= 16'd0;
            now_us <= 32'd0;
        end else if (us_tick) begin
            us_div <= 16'd0;
            now_us <= now_us + 32'd1;
        end else begin
            us_div <= us_div + 16'd1;
        end
    end

    // ================================================================ 每 QP 上下文
    localparam logic [31:0] CREDIT_CAP = 32'd268_435_456;  // 128 KB（1/2048 字节单位）

    // ---------------------------------------------------------------- M20K（TDP）
    // 字布局（160 位，MSB 在前）：
    //   [159:156] gen_stored  4 位（α generation，全 4 位，16 次回绕前不重合）
    //   [155:136] rc         20 位
    //   [135:116] rt         20 位
    //   [115:106] alpha      10 位
    //   [105:101] it          5 位
    //   [100:96]  ib          5 位
    //   [95:64]   alpha_ts   32 位
    //   [63:32]   red_ts     32 位
    //   [31:0]    inc_ts     32 位
    // 每份深度 LANE_QPS：8192 QP 拆 4 份时每份 2048×160 ≈ 16 块 M20K。
    localparam int RAM_W     = 160;
    localparam int RF_INC_TS = 0;
    localparam int RF_RED_TS = 32;
    localparam int RF_ALPHA_TS = 64;
    localparam int RF_IB     = 96;
    localparam int RF_IT     = 101;
    localparam int RF_ALPHA  = 106;
    localparam int RF_RT     = 116;
    localparam int RF_RC     = 136;
    localparam int RF_GEN    = 156;

    (* ramstyle = "no_rw_check, M20K" *)
    reg [RAM_W-1:0] ctx_ram [0:LANE_QPS-1];

    // init 扫描：复位后 LANE_QPS 拍写初值（A 口），期间扫描停住、写回关断
    reg               init_done;
    reg  [QP_LW-1:0]  init_idx;
    // 初值也按线速夹一次（A_LINE 在复位前被改小的情形；读出侧已不夹）
    wire [19:0] init_rc = (20'd400_000 > cfg_line) ? cfg_line : 20'd400_000;
    wire [RAM_W-1:0] init_word = {alpha_gen, init_rc, init_rc, cfg_init_alpha,
                                   5'd0, 5'd0, now_us, now_us, now_us};

    // ================================================================ 保留寄存器（每拍被本 lane 的 QP 并行更新）
    reg  [31:0] qp_credit   [0:LANE_QPS-1];
    reg         qp_cnp_seen [0:LANE_QPS-1];
    reg  [19:0] qp_rc_cache [0:LANE_QPS-1];        // rc 镜像：信用补充并行读；S2 写回同拍更新
    // bc / cnp_cnt 两张慢表进 M20K，见下方「慢表」块；
    //   credit 与 rc 镜像留在寄存器——前者每拍对全部 QP 并行补充/扣费，后者就在那个
    //   并行加法的操作数里，搬进 M20K 会把 RAM 输出寄存器插进扣费路径，单周期时序超标。
    localparam int BC_RD = 2;                      // bc 读者：0 事件累加 / 1 扫描快照
    localparam int CN_RD = 2;                      // cnp_cnt 读者：0 CNP 自增 / 1 CSR
    reg  [LANE_QPS-1:0] qp_bc_clr;                 // bc 逻辑值为 0（S2 升/降速后惰性清零；复位全 1）
    reg  [LANE_QPS-1:0] qp_cnt_v;                  // cnp_cnt 表项已写过（复位全 0 = 计数 0）
    // 读者读出值（已按位图置 0、已转发上一拍写）
    wire [23:0] bc_v [0:BC_RD-1];
    wire [31:0] cn_v [0:CN_RD-1];

    // ================================================================ 输入事件打一拍
    reg  [LANE_QPS-1:0] ev_cnp_vec;
    reg               ev_tx_v;
    reg  [QP_LW-1:0]  ev_tx_qp;
    reg  [31:0]       ev_tx_cost;                // (len + 100) × 2048
    reg  [12:0]       ev_tx_len;
    always @(posedge clk) begin
        if (rst) begin
            ev_cnp_vec <= '0;
            ev_tx_v    <= 1'b0;
            ev_tx_qp   <= {QP_LW{1'b0}};
            ev_tx_cost <= 32'd0;
            ev_tx_len  <= 13'd0;
        end else begin
            ev_cnp_vec <= event_cnp;
            ev_tx_v    <= event_tx_valid;
            ev_tx_qp   <= event_tx_qp;
            ev_tx_len  <= event_tx_length;
            ev_tx_cost <= {8'd0, event_tx_length, 11'd0} + 32'd204_800;   // 乘 2048 = 左移 11
        end
    end
    wire ev_cnp_any = |ev_cnp_vec;
    // one-hot → 索引（event_cnp 每拍至多一位置 1，顶层 gen_cnp_dec 保证）。
    // 用「位或」折叠而不是优先编码器：LANE_QPS = 32 时 5 位，各级或门，深度浅。
    reg  [QP_LW-1:0] cnp_hit;
    integer cb;
    always @* begin
        cnp_hit = {QP_LW{1'b0}};
        for (cb = 0; cb < LANE_QPS; cb = cb + 1)
            if (ev_cnp_vec[cb]) cnp_hit = QP_LW'(cb);
    end

    // ================================================================ 全局计数
    reg  [31:0] cnt_g [0:CNT_COUNT-1];
    integer gi;
    genvar gc;
    generate
        for (gc = 0; gc < CNT_COUNT; gc = gc + 1) begin : gen_cnt_o
            assign cnt_o[gc*32 +: 32] = cnt_g[gc];
        end
    endgenerate

    // ================================================================ 扫描流水（三级，与改前同相）
    reg  [QP_LW-1:0] scan;                 // cycle0 正在读的 QP（本 lane 局部号）
    wire [QP_LW-1:0] sq = scan;

    // B 口：同步读（ram_out 在 cycle1 有效）
    reg  [RAM_W-1:0] ram_out;
    always @(posedge clk) begin
        ram_out <= ctx_ram[sq];
    end

    // cycle0 末的快照（对应改前 S0 组合读 + s_* 寄存）
    // bc 在 M20K 里：cycle0 发地址 sq，cycle1 才拿到数据（见「慢表」块的读者 1），
    // 所以 bc 的快照在 cycle1 末装进 bc_snap_q，与改前同一拍可用（改前是
    //   cycle0 末 bc_snap <= qp_bc[sq]，cycle1 末 bc_snap_q <= bc_snap）。
    reg  [QP_LW-1:0] sq_s;
    reg             cnp_snap;               // qp_cnp_seen[scan]（cycle0 值）
    always @(posedge clk) begin
        sq_s     <= sq;
        cnp_snap <= qp_cnp_seen[sq];
    end

    // cycle1：解包 ram_out（组合）。
    // rc/rt 读出**不夹线速**：存储值由 init 夹紧、写回夹紧、A_LINE 改小后的
    // 扫描重写（见 S2 的 line_low）三处共同保证 ≤ cfg_line，这个比较器原在 D 口
    // M20K 输出 → DSP 输入的最差路径上，是冗余的。
    // r_alpha_raw / r_gen_stale 是 cycle1 组合，cycle1 末寄存后 cycle2 才进 DSP。
    wire [19:0] r_rc       = ram_out[RF_RC+:20];
    wire [19:0] r_rt       = ram_out[RF_RT+:20];
    wire [3:0]  r_gen_st   = ram_out[RF_GEN+:4];
    wire        r_gen_stale = (r_gen_st != alpha_gen);
    wire [9:0]  r_alpha_raw = ram_out[RF_ALPHA+:10];   // cycle1 原始值，未经 stale mux
    // cfg_init_alpha 下一拍的值（复位那拍 r_alpha_q 自己清零，这里不用管复位）
    wire [9:0]  cfg_init_alpha_nx = (wr_v && wr_off == A_INIT_ALPHA) ? wr_dat[9:0] : cfg_init_alpha;
    wire [4:0]  r_it        = ram_out[RF_IT+:5];
    wire [4:0]  r_ib        = ram_out[RF_IB+:5];
    wire [31:0] r_alpha_ts  = ram_out[RF_ALPHA_TS+:32];
    wire [31:0] r_red_ts    = ram_out[RF_RED_TS+:32];
    wire [31:0] r_inc_ts    = ram_out[RF_INC_TS+:32];

    // cycle1 末：寄存 ram_out 解包结果（消除 M20K uTco → reduce_or → r_alpha mux → DSP 长链）
    // 此级为新增，使流水从 3 级变 4 级。
    reg  [QP_LW-1:0] sq_s_q;
    reg              r_gen_stale_q;
    reg  [19:0]      r_rc_q, r_rt_q;
    // r_alpha 的 stale 二选一在 cycle1 末做完、直接寄存（原 core_clk 关键路径：r_gen_stale_q / cfg_init_alpha → 二选一 → DSP mult_0 输入）。
    //   改前 cycle2 用的是 cycle2 当拍的 cfg_init_alpha，这里在 cycle1 用它的「下一拍值」cfg_init_alpha_nx
    //   （本拍 CSR 写 A_INIT_ALPHA 就取写入值），所以 r_alpha 与改前逐拍逐位相同；DSP 输入只剩寄存器。
    reg  [9:0]       r_alpha_q;
    reg  [4:0]       r_it_q, r_ib_q;
    reg  [31:0]      r_alpha_ts_q, r_red_ts_q, r_inc_ts_q;
    reg              cnp_snap_q;
    reg  [23:0]      bc_snap_q;
    always @(posedge clk) begin
        if (rst) begin
            sq_s_q        <= {QP_LW{1'b0}};
            r_gen_stale_q <= 1'b0;
            r_rc_q        <= 20'd0;
            r_rt_q        <= 20'd0;
            r_alpha_q     <= 10'd0;
            r_it_q        <= 5'd0;
            r_ib_q        <= 5'd0;
            r_alpha_ts_q  <= 32'd0;
            r_red_ts_q    <= 32'd0;
            r_inc_ts_q    <= 32'd0;
            cnp_snap_q    <= 1'b0;
            bc_snap_q     <= 24'd0;
        end else begin
            sq_s_q        <= sq_s;
            r_gen_stale_q <= r_gen_stale;
            r_rc_q        <= r_rc;
            r_rt_q        <= r_rt;
            r_alpha_q     <= r_gen_stale ? cfg_init_alpha_nx : r_alpha_raw;
            r_it_q        <= r_it;
            r_ib_q        <= r_ib;
            r_alpha_ts_q  <= r_alpha_ts;
            r_red_ts_q    <= r_red_ts;
            r_inc_ts_q    <= r_inc_ts;
            cnp_snap_q    <= cnp_snap;
            bc_snap_q     <= bc_v[1];
        end
    end

    // cycle2：乘法（DSP）；r_alpha 在 cycle1 末已按 stale 选好（见上）
    wire [9:0]  r_alpha   = r_alpha_q;
    wire [19:0] alpha_mul = r_alpha * cfg_g;
    wire [9:0]  alpha_dec = r_alpha - alpha_mul[19:10];
    wire [29:0] red_mul   = r_rc_q * r_alpha;

    // cycle2 末：p 阶段寄存（操作数全部来自 cycle1 末的 r_*_q / sq_s_q 寄存器）
    reg  [QP_LW-1:0] sq_q;
    reg         p_valid;
    reg  [19:0] p_rc, p_rt;
    reg  [9:0]  p_alpha_dec;
    reg  [4:0]  p_it, p_ib;
    // 这里存的是 min(RC*alpha>>11, RC>>1)——即 S2 里 red_delta 的夹紧值提前一拍算完。
    //   red_delta = min(red_full, p_rc>>1)，而 p_rc 就是同拍的 r_rc，
    //   所以在本拍夹紧与在 S2 夹紧逐位等价，只是把 20 位比较器从组合链上挪走。
    // 夹紧去掉，直接存 RC*alpha>>11。r_alpha 是 10 位（≤ 1023 < 1024），
    //   floor(rc*α/2048) ≤ floor(rc*1023/2048) ≤ floor(rc/2)，夹紧条件 red_mul[29:11] > rc[19:1] 永远不成立
    //   （rc 20 位 × α 10 位穷举 2^30 组，0 次成立），p_red_delta 逐位不变。
    //   原 core_clk 最差一组（cfg_init_alpha / r_gen_stale_q / r_rc_q → add_8）：red_mul DSP（组合乘）→ 这个比较 → 2 选 1 → p_red_delta，
    //   重定时又把 p_red_delta 推到 S2 的 red_gap 减法后面；去掉比较与选择后 DSP 输出直接进寄存器。
    reg  [19:0] p_red_delta;
    reg         p_do_alpha, p_do_red, p_do_inc, p_do_fr, p_do_hai;
    reg         p_cnp_seen;
    reg         p_gen_stale;
    reg  [31:0] p_alpha_ts, p_red_ts, p_inc_ts;
    always @(posedge clk) begin
        if (rst) begin
            sq_q        <= {QP_LW{1'b0}};
            p_valid     <= 1'b0;
            p_rc        <= 20'd0;
            p_rt        <= 20'd0;
            p_alpha_dec <= 10'd0;
            p_it        <= 5'd0;
            p_ib        <= 5'd0;
            p_red_delta <= 20'd0;
            p_do_alpha  <= 1'b0;
            p_do_red    <= 1'b0;
            p_do_inc    <= 1'b0;
            p_do_fr     <= 1'b0;
            p_do_hai    <= 1'b0;
            p_cnp_seen  <= 1'b0;
            p_gen_stale <= 1'b0;
            p_alpha_ts  <= 32'd0;
            p_red_ts    <= 32'd0;
            p_inc_ts    <= 32'd0;
        end else begin
            sq_q        <= sq_s_q;
            p_valid     <= 1'b1;
            p_rc        <= r_rc_q;
            p_rt        <= r_rt_q;
            p_alpha_dec <= alpha_dec;
            p_it        <= r_it_q;
            p_ib        <= r_ib_q;
            p_red_delta <= {1'b0, red_mul[29:11]};
            // α 衰减受 EN 门控（EN=0 期间不衰减）
            p_do_alpha  <= dcqcn_en && (cfg_alpha_us != 16'd0) && (now_us - r_alpha_ts_q >= {16'd0, cfg_alpha_us});
            // 窗口到期即一次降速判定：有 CNP 就降，没有就只推进窗口
            p_do_red    <= dcqcn_en && (cfg_red_us != 16'd0) && (now_us - r_red_ts_q >= {16'd0, cfg_red_us});
            // 字节触发与时间触发
            p_do_inc    <= dcqcn_en && (((cfg_inc_us != 16'd0) && (now_us - r_inc_ts_q >= {16'd0, cfg_inc_us})) ||
                                        (bc_snap_q >= cfg_inc_bytes));
            // 论文：max(iT,iB) < F → FR；min(iT,iB) >= F → HAI；否则 AI
            p_do_fr     <= (r_it_q < cfg_thresh) && (r_ib_q < cfg_thresh);
            p_do_hai    <= cfg_ctrl[C_HAI_EN] && !((r_it_q < cfg_thresh) && (r_ib_q < cfg_thresh)) &&
                           (r_ib_q >= cfg_thresh) && (r_it_q >= cfg_thresh);
            // 三拍 CNP 覆盖：cycle0 快照 | cycle1 实时；S2 再用实时的
            p_cnp_seen  <= cnp_snap_q | qp_cnp_seen[sq_s_q];
            p_gen_stale <= r_gen_stale_q;
            p_alpha_ts  <= r_alpha_ts_q;
            p_red_ts    <= r_red_ts_q;
            p_inc_ts    <= r_inc_ts_q;
        end
    end

    // ---------------------------------------------------------------- S2（cycle2）：选择与合并
    wire        cnp_eff    = p_cnp_seen | qp_cnp_seen[sq_q];
    wire        do_red_hit = p_valid && p_do_red && cnp_eff;           // 本次执行降速
    wire        do_inc_eff = p_valid && p_do_inc && !do_red_hit;       // 降速优先

    // red_delta 已在 cycle1 末算好（p_red_delta，≤ p_rc>>1，见上）；这里一次减法 + 饱和判定。
    wire [19:0] red_delta  = p_red_delta;
    wire [20:0] red_gap    = {1'b0, p_rc} - {1'b0, red_delta};
    wire [19:0] red_next   = (red_gap > {5'd0, cfg_min_rate}) ? red_gap[19:0] : cfg_min_rate;
    // α = (1-g)·α + g·[收到 CNP]
    wire [10:0] alpha_sum  = {1'b0, p_alpha_dec} + (cnp_eff ? {1'b0, cfg_g} : 11'd0);
    wire [9:0]  alpha_next = (alpha_sum > 11'd1023) ? 10'd1023 : alpha_sum[9:0];
    wire [20:0] rt_ai_sum  = {1'b0, p_rt} + {1'b0, cfg_ai};
    wire [20:0] rt_hai_sum = {1'b0, p_rt} + {1'b0, cfg_hai_eff};
    wire [19:0] inc_rt     = (rt_ai_sum  > {1'b0, cfg_line}) ? cfg_line : rt_ai_sum[19:0];
    wire [19:0] inc_rt_hai = (rt_hai_sum > {1'b0, cfg_line}) ? cfg_line : rt_hai_sum[19:0];
    wire [19:0] inc_rt_used= p_do_hai ? inc_rt_hai : inc_rt;
    wire [20:0] inc_sum    = {1'b0, inc_rt_used} + {1'b0, p_rc};
    wire [19:0] inc_rc     = inc_sum[20:1];
    wire [20:0] fr_sum     = {1'b0, p_rt} + {1'b0, p_rc};
    wire [19:0] fr_rc      = fr_sum[20:1];

    // ---- 整字合并（读-改-写：p_* 即读出值，覆盖后一次写回）
    wire [19:0] wb_rc_v = do_red_hit ? red_next
                       : (do_inc_eff ? (p_do_fr ? fr_rc : inc_rc) : p_rc);
    wire [19:0] wb_rt_v = do_red_hit ? (cfg_ctrl[C_CLAMP_RT] ? red_next : p_rt)
                       : ((do_inc_eff && !p_do_fr) ? inc_rt_used : p_rt);
    // 写回总是夹到线速（正常路径下恒等：p_rc/p_rt 与各分支结果本就 ≤ cfg_line）。
    // A_LINE 被改小后表内残留的旧值在本次扫描到时一起改小（line_low 触发写回），
    // 一轮 LANE_QPS 拍自愈；读出侧因此不需要再夹。
    // line_low 只在 init 走完后起作用（init 期间写口给 init 扫描，ram_wr 本身也要求 init_done）。
    // A_LINE 不变时表内 RC / RT 恒 ≤ cfg_line，line_low 恒 0，写回与镜像和没有这一项时逐拍相同；
    // 只有 A_LINE 改小之后、扫描到残留项且本拍没有别的写回原因时，多写一次夹紧值。
    // 比较的两边 p_rc / p_rt / cfg_line 都是寄存器，与 ram_wr 里其余各项并列进写使能寄存器 wq_we。
    wire [19:0] wb_rc  = (wb_rc_v > cfg_line) ? cfg_line : wb_rc_v;
    wire [19:0] wb_rt  = (wb_rt_v > cfg_line) ? cfg_line : wb_rt_v;
    wire        line_low = p_valid && init_done && ((p_rc > cfg_line) || (p_rt > cfg_line));
    wire [4:0]  wb_it  = do_red_hit ? 5'd0
                       : (do_inc_eff ? (p_do_fr ? ((p_it < 5'd31) ? (p_it + 5'd1) : p_it) : 5'd0) : p_it);
    wire [4:0]  wb_ib  = do_red_hit ? 5'd0
                       : (do_inc_eff ? (p_do_fr ? ((p_ib < 5'd31) ? (p_ib + 5'd1) : p_ib) : 5'd0) : p_ib);
    // α：窗口到期 → 衰减值（gen 过期时 p_alpha_dec 来自 cfg_init_alpha，等价改前 reload 后首轮衰减）；
    //     窗口未到但 gen 过期 → 重载初值（α 时间戳保持，与改前 reload 只改 α 值一致）
    wire [31:0] wb_alpha_ts = p_do_alpha ? now_us : p_alpha_ts;
    wire [31:0] wb_red_ts   = (do_red_hit || p_do_red) ? now_us : p_red_ts;
    wire [31:0] wb_inc_ts   = (do_red_hit || do_inc_eff) ? now_us : p_inc_ts;
    wire [3:0]  wb_gen      = alpha_gen;  // 始终写当前 gen（非 stale 项写入值与存储值相同，幂等）
    // p 阶段没有存 α 原值（cycle1 的 r_alpha 未寄存）——用 p_alpha_dec 反推：
    //   r_alpha = p_alpha_dec + r_alpha*cfg_g/1024，不可逆。所以直接再寄存一份。
    // （见下面 p_alpha_val）

    // 写回使能
    wire ram_wr = init_done && p_valid &&
                  (p_do_alpha || p_gen_stale || do_red_hit || p_do_red || do_inc_eff || line_low);

    // ================================================================ 端口 A：init 写 / S2 写回 / CSR 读 复用
    // CSR 调试读用的是全局 QP 号 → 取本 lane 的局部号；不归本 lane 的项读 0（顶层或起来）。
    // S2 写回字 / 地址 / 写使能先寄存一拍（wq_*），下一拍再写 M20K。
    //   原路径 cfg_hai_eff / p_rt → S2 的加法 / 夹线速 / 合并 → M20K 写数据，M20K 的 tSU 大、余量不足；
    //   打拍后 M20K 写口只剩「寄存器 → init 二选一」。
    //   同一 QP 的下一次 B 口读在 LANE_QPS 拍后（扫描逐拍推进、不停），写晚一拍落地要求 LANE_QPS ≥ 5
    //   （原来 ≥ 4），下面的 generate 检查；寄存器镜像（qp_rc_cache / qp_bc_clr / qp_cnp_seen）仍在 S2 那拍更新，不变。
    //   A 口空闲（不写）的拍读 qsel，供 CSR 调试读的快照用（见下面「CSR 调试读的上下文快照」）。
    //   init 写不经 wq_*（init 期间 ram_wr 恒 0，wq_we 跟着为 0）。
    wire [QP_LW-1:0] qsel = QP_LW'(cfg_qp_sel >> LANE_BITS);
    reg              wq_we;
    reg  [QP_LW-1:0] wq_addr;
    reg  [RAM_W-1:0] wq_din;
    always @(posedge clk) begin
        if (rst) wq_we <= 1'b0;
        else     wq_we <= ram_wr;
        wq_addr <= sq_q;
        wq_din  <= {wb_gen, wb_rc, wb_rt, wb_alpha_f, wb_it, wb_ib,
                    wb_alpha_ts, wb_red_ts, wb_inc_ts};
    end
    generate
        if (LANE_QPS < 5) begin : g_wq_too_shallow
            $error("roce_dcqcn: LANE_QPS=%0d < 5，S2 写回打拍后同一 QP 的下一次扫描读会读到旧值", LANE_QPS);
        end
    endgenerate
    wire [QP_LW-1:0] pa_addr = !init_done ? init_idx : (wq_we ? wq_addr : qsel);
    wire            pa_we   = !init_done || wq_we;
    wire [RAM_W-1:0] pa_din = !init_done ? init_word : wq_din;
    reg  [RAM_W-1:0] qsel_a_q;              // A 口寄存读出（上一拍 A 口空闲时是 qsel 那一项）
    always @(posedge clk) begin
        if (pa_we) ctx_ram[pa_addr] <= pa_din;
        qsel_a_q   <= ctx_ram[pa_addr];
    end

    // ---------------------------------------------------------------- CSR 调试读的上下文快照
    // A_QP_RC / RT / ALPHA / STATE（iT、iB）读的是快照 snap_*，不直接读 A 口输出：A 口在写回拍读出的是
    // 被写回那一项，EN=1 时只要 α 窗口比一轮扫描短，几乎每次扫到都写回，A 口几乎每拍在写。
    // 快照始终等于表里 qsel 那一项（读口要用的 64 位），有两个来源：
    //   1) 写回落地：wq_we 且 wq_addr == qsel，装 wq_din（与 M20K 在同一沿写入同一个字）；
    //   2) A 口空闲：上一拍 A 口没写、读的就是 qsel，装 qsel_a_q。
    //   同一沿两者都成立时取写回（更新）。扫描每 LANE_QPS 拍经过 qsel 一次，它到写回级的那一拍
    //   要么写 qsel、要么 A 口空闲去读 qsel，所以写回再密，写 A_QP 后也最多 LANE_QPS + 4 拍就位。
    // 写 A_QP（qp_wr，cfg_qp_sel 在下一沿变）与复位使快照作废；就位前四个寄存器读 0（STATE 的 cnp_seen
    // 位照常取当前值），软件读到的数一定属于当前选中的 QP。init 期间 A 口在写初值，init 走完后才开始装。
    // snap_ok 本身从 A_QP_STATE[31] 读出，软件据此区分「没就位」与「真值是 0」。
    // 两个抓取标志在前一拍寄存，只依赖 sq_q、cfg_qp_sel、wq_we、init_done 与 CSR 写口寄存器；
    // 快照的 D 口是 wq_din / qsel_a_q / 自身三选一，选择信号全是寄存器，不接扫描读出与该级组合逻辑。
    // 标志里的「!qp_wr」：本拍写 A_QP 时 cfg_qp_sel 下一沿才变，按旧 qsel 算出的标志不能用于新 qsel。
    wire             qp_wr = wr_v && (wr_off == A_QP);
    reg              snap_wq_hit;           // 本拍 wq_addr == qsel（上一拍按 sq_q 比好）
    reg              snap_a_rd;             // 本拍 qsel_a_q 是 qsel 那一项（上一拍 A 口空闲）
    reg              snap_ok;
    reg  [3:0]       snap_gen;
    reg  [19:0]      snap_rc, snap_rt;
    reg  [9:0]       snap_alpha;
    reg  [4:0]       snap_it, snap_ib;
    wire             snap_from_wq = wq_we && snap_wq_hit;
    always @(posedge clk) begin
        snap_wq_hit <= !rst && (sq_q == qsel) && !qp_wr;
        snap_a_rd   <= !rst && init_done && !wq_we && !qp_wr;
        if (rst || qp_wr)                   snap_ok <= 1'b0;
        else if (snap_from_wq || snap_a_rd) snap_ok <= 1'b1;
        if (snap_from_wq) begin
            snap_gen   <= wq_din[RF_GEN+:4];
            snap_rc    <= wq_din[RF_RC+:20];
            snap_rt    <= wq_din[RF_RT+:20];
            snap_alpha <= wq_din[RF_ALPHA+:10];
            snap_it    <= wq_din[RF_IT+:5];
            snap_ib    <= wq_din[RF_IB+:5];
        end else if (snap_a_rd) begin
            snap_gen   <= qsel_a_q[RF_GEN+:4];
            snap_rc    <= qsel_a_q[RF_RC+:20];
            snap_rt    <= qsel_a_q[RF_RT+:20];
            snap_alpha <= qsel_a_q[RF_ALPHA+:10];
            snap_it    <= qsel_a_q[RF_IT+:5];
            snap_ib    <= qsel_a_q[RF_IB+:5];
        end
    end

    // p_alpha_val：cycle2 的 r_alpha 值需要寄存到 p 阶段（wb_alpha 的「保持」路径）
    // r_alpha 现在是 cycle2 wire，直接寄存到 p 阶段（cycle2 末 → cycle3）
    reg  [9:0] p_alpha_val;
    always @(posedge clk) begin
        if (rst) p_alpha_val <= 10'd0;
        else     p_alpha_val <= r_alpha;
    end
    // wb_alpha_f：S2（cycle3）写回 alpha 值（保持路径用 p_alpha_val 寄存值，避免引用组合）
    wire [9:0]  wb_alpha_f = p_do_alpha ? alpha_next : (p_gen_stale ? cfg_init_alpha : p_alpha_val);

    // ================================================================ 写回块（唯一写驱动）
    integer qi;
    reg  [31:0] leaked;   // 信用补充中间变量
    reg  [28:0] credit_sum;  // credit + rc<<8 的和（含第 28 位，用于饱和判定）
    reg  [32:0] credit_dif;  // leaked - cost（含借位位）

    // ================================================================ 慢表进 M20K
    // 两张表都只有稀疏事件写，地址与写数据都能在写的那一拍之前算好：
    //   bc      ：写者 = 发包事件（ev_tx_*，t+1 拍提交），读者 = 事件累加 / 扫描快照 / 无 CSR；
    //             S2 升/降速的清零改成 qp_bc_clr 位图（复位全 1 = 逻辑值 0），读出侧置 0。
    //   cnp_cnt ：写者 = CNP 事件自增，读者 = CNP 自增本身（读地址用原始 one-hot 折叠，
    //             下一拍成为 cnp_hit）/ CSR（qsel_nx）。qp_cnt_v 位图标记「表项已写过」。
    // 读出值 = 位图置 0 → 转发上一拍写 → RAM 输出。扫描快照因此晚一拍拿到，
    // 在 cycle1 末直接装进 bc_snap_q（与改前同拍可用，见上）。
    wire        bc_s2_clr = (do_inc_eff || do_red_hit) && (sq_q == ev_tx_qp);
    wire        wB_v      = ev_tx_v && !bc_s2_clr;
    wire [24:0] bc_sum_w  = {1'b0, bc_v[0]} + {12'd0, ev_tx_len};
    wire [23:0] bc_next   = (bc_sum_w > {1'b0, cfg_inc_bytes}) ? cfg_inc_bytes : bc_sum_w[23:0];
    wire [QP_LW-1:0] bc_ra [0:BC_RD-1];
    assign bc_ra[0] = event_tx_qp;             // 下一拍成为 ev_tx_qp
    assign bc_ra[1] = sq;
    reg               fB_v;
    reg  [QP_LW-1:0]  fB_a;
    reg  [23:0]       fB_d;
    always @(posedge clk) begin
        fB_v <= !rst && wB_v;
        fB_a <= ev_tx_qp;
        fB_d <= bc_next;
    end
    // 读者 1（扫描快照）要的是 cycle0 的表值（改前 cycle0 末 bc_snap <= qp_bc[sq]），
    // **不含** cycle0 末同拍提交的那笔写；读者 0 是读改写，要含上一拍的写（转发 fB）。
    // 所以读者 1 不走 fB：cycle0 末若写地址 == sq，no_rw_check 下 RAM 输出不确定，
    // 改取写之前的逻辑值 —— 正是同拍读者 0 给出的 bc_v[0]（地址 ev_tx_qp）；
    // 清零位图也取 cycle0 的值（cycle0 末寄存），不取 cycle1 被 S2 / 写口改过的值。
    reg               s1_hit;                  // cycle0 末：wB_v 且写地址 == sq
    reg  [23:0]       s1_old;                  // 撞上时的写前逻辑值
    reg               s1_clr;                  // qp_bc_clr[sq]（cycle0 值）
    always @(posedge clk) begin
        s1_hit <= !rst && wB_v && (ev_tx_qp == sq);
        s1_old <= bc_v[0];
        s1_clr <= qp_bc_clr[sq];
    end
    genvar gb;
    generate
        for (gb = 0; gb < BC_RD; gb = gb + 1) begin : g_bc
            (* ramstyle = "no_rw_check,m20k" *) reg [23:0] m [0:LANE_QPS-1];
            reg  [23:0]      q;
            reg  [QP_LW-1:0] a_d;
            always @(posedge clk) begin
                if (wB_v) m[ev_tx_qp] <= bc_next;
                q   <= m[bc_ra[gb]];
                a_d <= bc_ra[gb];
            end
            if (gb == 0) begin : g_rmw
                assign bc_v[gb] = qp_bc_clr[a_d] ? 24'd0 : ((fB_v && (fB_a == a_d)) ? fB_d : q);
            end else begin : g_snap
                assign bc_v[gb] = s1_hit ? s1_old : (s1_clr ? 24'd0 : q);
            end
        end
    endgenerate

    // ---- cnp_cnt 表（1 写 × 2 读者）
    // 改前：每个 CNP 都自增（不受 EN / init 门控）；只有 CSR 读。
    wire             wC_v     = ev_cnp_any;
    wire [31:0]      cnt_next = cn_v[0] + 32'd1;
    // one-hot → 索引（用原始输入：下一拍成为 cnp_hit，写地址仍是 cnp_hit）
    reg  [QP_LW-1:0] cnp_hit_raw;
    integer cr;
    always @* begin
        cnp_hit_raw = {QP_LW{1'b0}};
        for (cr = 0; cr < LANE_QPS; cr = cr + 1)
            if (event_cnp[cr]) cnp_hit_raw = QP_LW'(cr);
    end
    // CSR 读的地址要提前一拍发：用 cfg_qp_sel 的下一拍值（写 A_QP 生效那一拍就对得上）
    wire [QP_W-1:0] qsel_g_nx = rst ? {QP_W{1'b0}} :
                                ((wr_v && (wr_off == A_QP)) ?
                                 ((32'(wr_dat[QP_W-1:0]) < 32'(QP_NUM)) ? wr_dat[QP_W-1:0] : {QP_W{1'b0}})
                                 : cfg_qp_sel);
    wire [QP_LW-1:0] qsel_nx = QP_LW'(qsel_g_nx >> LANE_BITS);
    wire [QP_LW-1:0] cn_ra [0:CN_RD-1];
    assign cn_ra[0] = cnp_hit_raw;
    assign cn_ra[1] = qsel_nx;
    reg               fC_v;
    reg  [QP_LW-1:0]  fC_a;
    reg  [31:0]       fC_d;
    always @(posedge clk) begin
        fC_v <= !rst && wC_v;
        fC_a <= cnp_hit;
        fC_d <= cnt_next;
    end
    genvar gc2;
    generate
        for (gc2 = 0; gc2 < CN_RD; gc2 = gc2 + 1) begin : g_cn
            (* ramstyle = "no_rw_check,m20k" *) reg [31:0] m [0:LANE_QPS-1];
            reg  [31:0]      q;
            reg  [QP_LW-1:0] a_d;
            always @(posedge clk) begin
                if (wC_v) m[cnp_hit] <= cnt_next;
                q   <= m[cn_ra[gc2]];
                a_d <= cn_ra[gc2];
            end
            assign cn_v[gc2] = !qp_cnt_v[a_d] ? 32'd0 : ((fC_v && (fC_a == a_d)) ? fC_d : q);
        end
    endgenerate

    always @(posedge clk) begin
        if (rst || clear_pulse) begin
            for (gi = 0; gi < CNT_COUNT; gi = gi + 1) cnt_g[gi] <= 32'd0;
        end
        if (rst) begin
            // 复位值：credit = CAP，bc = 0（位图全 1），cnp 清，计数清（位图全 0），rc 镜像 = 线速
            for (qi = 0; qi < LANE_QPS; qi = qi + 1) begin
                qp_credit[qi]   <= CREDIT_CAP;
                qp_cnp_seen[qi] <= 1'b0;
                qp_rc_cache[qi] <= 20'd400_000;
            end
            qp_bc_clr <= '1;
            qp_cnt_v  <= '0;
            scan     <= {QP_LW{1'b0}};
            init_done <= 1'b0;
            init_idx  <= {QP_LW{1'b0}};
        end else begin
            // ---- init 扫描推进（A 口写初值在上面端口 A 块）
            if (!init_done) begin
                init_idx <= init_idx + QP_LW'(1);
                if (init_idx == QP_LW'(LANE_QPS - 1)) init_done <= 1'b1;
                // 扫描停住，写回关断（ram_wr 已含 init_done 门控）
            end else begin
                // ---- 扫描指针推进（0..LANE_QPS-1 回绕，不自然溢出）
                scan <= (scan == QP_LW'(LANE_QPS - 1)) ? {QP_LW{1'b0}} : (scan + QP_LW'(1));
            end

            // ---- credit：每拍每 QP 并行更新（同改前；rc 用镜像 qp_rc_cache）
            for (qi = 0; qi < LANE_QPS; qi = qi + 1) begin
                if (cfg_ctrl[C_CRED_CLR]) begin
                    qp_credit[qi] <= 32'd0;      // 调试：强制空桶
                end else if (!dcqcn_en) begin
                    qp_credit[qi] <= CREDIT_CAP;
                end else begin
                    // 先算和（21 位够：credit ≤ 2^28、rc<<8 ≤ 2^28 - 2^8），
                    //   饱和用最高位判（CAP = 2^28 时和 ≥ 2^28 ⇔ 第 28 位为 1），
                    //   不再让 32 位加法与比较器串联。
                    credit_sum = us_tick ? (qp_credit[qi][28:0] + ({12'd0, qp_rc_cache[qi]} << 8))
                                         : {3'd0, qp_credit[qi][28:0]};
                    leaked = credit_sum[28] ? CREDIT_CAP : {3'd0, credit_sum[27:0]};
                    if (ev_tx_v && (ev_tx_qp == qi[QP_LW-1:0])) begin
                        // leaked > cost ? leaked - cost : 0 等价于「相减看借位」。
                        credit_dif = {1'b0, leaked} - {1'b0, ev_tx_cost};
                        qp_credit[qi] <= credit_dif[32] ? 32'd0 : credit_dif[31:0];
                    end else
                        qp_credit[qi] <= leaked;
                end
            end

            // ---- bc：表体在 M20K（写口在 g_bc 块里，wB_v 命中时提交 wB 那一拍的算好值）
            //      事件本就只命中一个 QP，累加只算一份。
            //      位图：提交时清 clr；S2 升/降速置 clr（同 QP 时事件写已被 bc_s2_clr 跳过）。
            if (wB_v) qp_bc_clr[ev_tx_qp] <= 1'b0;
            if (do_red_hit || do_inc_eff) qp_bc_clr[sq_q] <= 1'b1;

            // ---- 全局计数
            if (ev_cnp_any && dcqcn_en) cnt_g[CNT_RP_CNP] <= cnt_g[CNT_RP_CNP] + 32'd1;
            if (do_red_hit)             cnt_g[CNT_RATE_DEC] <= cnt_g[CNT_RATE_DEC] + 32'd1;
            if (do_inc_eff) begin
                cnt_g[CNT_RATE_INC] <= cnt_g[CNT_RATE_INC] + 32'd1;
                if (p_do_fr)       cnt_g[CNT_FR]  <= cnt_g[CNT_FR]  + 32'd1;
                else if (p_do_hai) cnt_g[CNT_HAI] <= cnt_g[CNT_HAI] + 32'd1;
            end
            if (dcqcn_en && (|(~tx_rate_ready))) cnt_g[CNT_STALL_TICK] <= cnt_g[CNT_STALL_TICK] + 32'd1;

            // ---- CNP 事件：置 cnp_seen + 计数（EN=0 只计数并清 seen）
            // event_cnp 是 one-hot（顶层保证每拍至多一个），改前对 LANE_QPS 个表项
            //   并行判 ev_cnp_vec[qi]；这里用 one-hot→索引取命中项，计数与 seen 都只写这一个表项。
            //   EN=0 的清 seen 仍是全表（那是配置态，不在关键路径上）。
            if (!dcqcn_en)
                for (qi = 0; qi < LANE_QPS; qi = qi + 1) qp_cnp_seen[qi] <= 1'b0;
            if (ev_cnp_any) begin
                if (dcqcn_en) qp_cnp_seen[cnp_hit] <= 1'b1;
                if (wC_v) qp_cnt_v[cnp_hit] <= 1'b1;
            end

            // ---- S2 对寄存器的副作用（RAM 整字写在端口 A 块）
            if (p_valid) begin
                // 降速/升速清 bc 由上面的 qp_bc_clr 位图完成（表体在 M20K，无复位）
                // 降速后清 cnp_seen（本拍没收到该 QP 的新 CNP 才清）
                if (do_red_hit) begin
                    if (!ev_cnp_vec[sq_q]) qp_cnp_seen[sq_q] <= 1'b0;
                end else if (p_do_red) begin
                    if (!ev_cnp_vec[sq_q]) qp_cnp_seen[sq_q] <= 1'b0;
                end
                // rc 镜像更新（降速/升速写 RAM 的同一拍）
                if (do_red_hit)
                    qp_rc_cache[sq_q] <= (red_next > cfg_line) ? cfg_line : red_next;
                else if (do_inc_eff)
                    qp_rc_cache[sq_q] <= (p_do_fr ? fr_rc : inc_rc) > cfg_line ? cfg_line :
                                         (p_do_fr ? fr_rc : inc_rc);
                else if (line_low)            // A_LINE 改小后的自愈：镜像取与写回字相同的夹紧值
                    qp_rc_cache[sq_q] <= (p_rc > cfg_line) ? cfg_line : p_rc;
            end

            // ---- A_LINE 写入拍：qp_rc_cache 全表并行夹紧
            if (line_wr_pulse)
                for (qi = 0; qi < LANE_QPS; qi = qi + 1)
                    if (qp_rc_cache[qi] > wr_dat[19:0]) qp_rc_cache[qi] <= wr_dat[19:0];
        end
    end

    // ================================================================ 派发准入（寄存输出）
    integer tq;
    always @(posedge clk) begin
        if (rst) tx_rate_ready <= '1;
        else
            for (tq = 0; tq < LANE_QPS; tq = tq + 1)
                tx_rate_ready[tq] <= !dcqcn_en || (qp_credit[tq] != 32'd0);
    end

    // ================================================================ 读口
    wire [19:0] cnt_rel = reg_offset - A_CNT;
    // A_STATUS：全局 32 个 QP 一个窗口；本份只给出属本 lane 的那些位（步长 2^LANE_BITS），
    // 其余位 0，顶层把四份或起来正好拼满一个窗口。
    wire [LANE_QPS-1:0] status_all = ~tx_rate_ready;
    wire [WIN_QPS-1:0]  status_win = status_all[(cfg_status_grp * WIN_QPS) +: WIN_QPS];
    reg  [31:0] status_own;
    integer si;
    always @* begin
        status_own = 32'd0;
        for (si = 0; si < WIN_QPS; si = si + 1)
            status_own[(si << LANE_BITS) | LANE_ID] = status_win[si];
    end
    // 本份是否持有 A_QP 选中的 QP：不持有则每 QP 寄存器读 0（顶层或）
    wire qp_owned = ((cfg_qp_sel & LANE_MASK_G) == LANE_ID_G);
    // CSR 调试读：取 qsel 的上下文快照（见「CSR 调试读的上下文快照」）。从 reg_write 写 A_QP 那拍算起，
    // A 口有空闲时 4 拍就位，写回再密也不超过 LANE_QPS + 4 拍；就位前读 0。
    // 这里仍夹一次线速：A_LINE 刚改小、扫描还没走完一轮时，表里可能还有旧值。
    wire        snap_rd_ok = qp_owned && snap_ok;
    wire [19:0] qsel_rc  = (snap_rc > cfg_line) ? cfg_line : snap_rc;
    wire [19:0] qsel_rt  = (snap_rt > cfg_line) ? cfg_line : snap_rt;
    wire [9:0]  qsel_alpha = (snap_gen != alpha_gen) ? cfg_init_alpha : snap_alpha;
    wire [4:0]  qsel_it  = snap_rd_ok ? snap_it : 5'd0;
    wire [4:0]  qsel_ib  = snap_rd_ok ? snap_ib : 5'd0;

    always @* begin
        reg_read_data = 32'hdeadbeef;
        if (reg_offset >= A_CNT && reg_offset < A_CNT + 20'(4*CNT_COUNT))
            reg_read_data = cnt_g[cnt_rel[4:2]];
        else case (reg_offset)
            A_ID:       reg_read_data = 32'h4443_5101;                 // "DCQ" v1
            A_CTRL:     reg_read_data = {28'd0, cfg_ctrl};
            A_AI:       reg_read_data = {12'd0, cfg_ai};
            A_HAI:      reg_read_data = {12'd0, cfg_hai};
            A_THRESH:   reg_read_data = {27'd0, cfg_thresh};
            A_ALPHA_US: reg_read_data = {16'd0, cfg_alpha_us};
            A_RED_US:   reg_read_data = {16'd0, cfg_red_us};
            A_INC_US:   reg_read_data = {16'd0, cfg_inc_us};
            A_INC_BYTES:reg_read_data = {8'd0, cfg_inc_bytes};
            A_MIN_RATE: reg_read_data = {12'd0, cfg_min_rate};
            A_LINE:     reg_read_data = {12'd0, cfg_line};
            A_STATUS:   reg_read_data = status_own;
            A_STATUS_GRP: reg_read_data = 32'(cfg_status_grp);
            A_QP:       reg_read_data = {{(32-QP_W){1'b0}}, cfg_qp_sel};
            A_QP_RC:    reg_read_data = snap_rd_ok ? {12'd0, qsel_rc} : 32'd0;
            A_QP_RT:    reg_read_data = snap_rd_ok ? {12'd0, qsel_rt} : 32'd0;
            A_QP_ALPHA: reg_read_data = snap_rd_ok ? {22'd0, qsel_alpha} : 32'd0;
            A_QP_CRED:  reg_read_data = qp_owned ? qp_credit[qsel] : 32'd0;
            // [31] 快照就位：snap_ok 寄存器直接进读 mux（与 [4:0] / [12:8] 的 snap_rd_ok 门控同级）
            A_QP_STATE: reg_read_data = qp_owned ? {snap_ok, 18'd0, qsel_ib, 2'd0, qp_cnp_seen[qsel], qsel_it}
                                                 : 32'd0;
            A_QP_CNT:   reg_read_data = qp_owned ? cn_v[1] : 32'd0;
            A_INIT_ALPHA:  reg_read_data = {22'd0, cfg_init_alpha};
            A_G:           reg_read_data = {22'd0, cfg_g};
            A_MAX_HAI_F:   reg_read_data = {24'd0, cfg_max_hai_f};
            default: ;
        endcase
    end

endmodule
`default_nettype wire
