// roce_csr.sv
// RoCE 引擎 CSR：全局寄存器、表写口、doorbell、计数器、DMA 自测。地址见 yuanrdma_hw.h。
// AVMM 时序复用 util/avm_register.sv（读 2 拍、写 1 拍返回）。
`default_nettype none
`timescale 1ns/1ps
module roce_csr
    import roce_pkg::*;
#(
    parameter int CORE_CLOCK_MHZ = 250
)(
    input  wire                 clk,
    input  wire                 rst_n,
    // AVMM slave（clk 域）
    input  wire  [27:0]         upstream_address,
    input  wire                 upstream_read,
    input  wire                 upstream_write,
    input  wire  [31:0]         upstream_write_data,
    output wire                 upstream_wait,
    output wire  [31:0]         upstream_read_data,
    output wire                 upstream_read_valid,
    output wire  [1:0]          upstream_response,
    output wire                 upstream_write_response,
    // 全局
    output reg                  ctrl_enable,
    // REG_CTRL[2] = PFC_GATE_DIS（写 1 关门控，复位 0）。故意做成「关」位：驱动/yuancli 都只写
    // CTRL=ENABLE，若做成 enable 位，每次写 CTRL 都会把门控清掉。
    output reg                  pfc_gate_enable, // 收到 PFC/PAUSE 时 RoCE 停止派发新 WQE；= ~REG_CTRL[2]
    // REG_CTRL[3] = LB_DIS（写 1 关本机环回，复位 0 = 环回开）。同 PFC_GATE_DIS 做成「关」位，
    // 驱动写 CTRL=ENABLE 时环回保持打开。
    output reg                  loopback_enable, // = ~REG_CTRL[3]，送 roce_loopback（mac 域内再同步）
    // REG_ADP（请求方 ADP 自适应短超时，位定义见 roce_pkg）：存储位再打一拍的副本，送每个 lane 的 roce_req
    output reg                  adp_enable,
    output reg   [4:0]          adp_min_exp,
    output reg   [1:0]          adp_step,
    output reg   [1:0]          adp_dec_mode,   // REG_ADP[21:20]
    output reg   [1:0]          adp_init_span,  // REG_ADP[25:24]
    output reg                  adp_lb_no_adp,  // REG_ADP[1]
    // REG_ACK_TMO_MIN[4:0]（ack timeout 下限指数，0 = 关）：同样再打一拍
    output reg   [4:0]          ack_tmo_min,
    // REG_DBG_RX_DROP（收方向按类型丢 ACK / NAK 的调试开关）：同样再打一拍
    output reg   [2:0]          dbg_rx_drop_type,
    output reg   [15:0]         dbg_rx_drop_rate,
    output reg                  soft_rst,       // 单拍
    output reg   [47:0]         local_mac,      // [7:0] 为线上第 0 字节
    output reg   [31:0]         local_ip,       // [7:0] 为线上第 0 字节
    // REG_VLAN_CTRL / REG_GID_*（准静态，各使用方自行过域）
    output reg                  vlan_rx_en,
    output reg                  vlan_vid_strict,
    output reg                  vlan_trust_pcp,
    output reg   [2:0]          vlan_cnp_pcp,
    output reg   [GID_NUM*32-1:0] gid_ip,
    output reg   [GID_NUM*12-1:0] gid_vid,
    output reg   [GID_NUM-1:0]  gid_vlan_en,
    output reg   [GID_NUM-1:0]  gid_valid,
    input  wire                 link_up,
    // 表写口
    output reg                  table_request,        // 单拍
    output reg                  table_write_enable,
    output reg   [3:0]          table_select,
    output reg   [23:0]         table_index,
    output wire  [511:0]        table_write_data,
    input  wire                 table_ack,        // 单拍
    input  wire                 table_error,        // 与 table_ack 同拍
    input  wire  [511:0]        table_read_data,      // 与 table_ack 同拍
    // doorbell（单拍）
    output reg                  doorbell_sq_valid,
    output reg                  doorbell_rq_valid,
    output reg                  doorbell_cq_valid,
    output reg   [31:0]         doorbell_data,
    // 计数器递增（单拍，clk 域）
    input  wire  [CNT_NUM-1:0]  counter_increment,
    // MAC 域计数器（已跨到 clk 域的绝对值），覆盖对应编号
    input  wire  [31:0]         counter_rx_icrc_error,
    input  wire  [31:0]         counter_rx_drop,
    // BAS 观测（roce_bas_mon，已在 clk 域）
    input  wire  [5*32-1:0]     counter_bas,        // 每 32 位一组，序号 0..4 = CNT_BAS_AW_HS..CNT_BAS_R_LAST
    input  wire  [10:0]         debug_bas_sticky,
    input  wire  [7:0]          debug_bas_live,
    output reg                  debug_bas_sticky_clear, // 单拍
    input  wire  [31:0]         debug_rx_state,
    // 软复位状态回读（roce_top 把展宽后的电平送回来）
    input  wire                 soft_rst_active,
    // 扩展调试寄存器（0x0500..0x05CC，地址表见 roce_debug.sv）。
    // 这些偏移落在本 CSR 窗口内，读数据由 roce_debug 组合给出，这里只做二选一。
    input  wire  [31:0]         debug_read_value,
    input  wire                 debug_read_hit,
    output wire                 debug_write_enable,
    output wire  [19:0]         debug_write_offset,
    output wire  [31:0]         debug_write_value,
    // DMA 自测
    output reg   [63:0]         dma_test_source,
    output reg   [63:0]         dma_test_destination,
    output reg   [12:0]         dma_test_length,
    output reg   [31:0]         dma_test_repeat,
    output reg                  dma_test_start,       // 单拍
    input  wire                 dma_test_busy,
    input  wire                 dma_test_done,
    input  wire                 dma_test_error,
    input  wire  [31:0]         dma_test_cycles
);
    wire         register_enable;
    wire         register_write_enable;
    wire [27:0]  register_address;
    wire [31:0]  register_write_value;
    reg  [31:0]  register_read_value;

    // reset 已发生的粘滞标志（读清零）。soft_rst_active 只有 256 个 core 周期
    // （100 MHz 下 2.56 us），而 MMIO 一次往返就是 1 us 量级、yuancli 的轮询间隔是
    // 2 ms，单看电平必然读不到。粘滞位让"复位确实发生过"这件事在任意时刻都能被读到。
    reg          soft_rst_seen;

    // REG_SOFT_RST 的读地址命中（读寄存器时 +1 拍，用于读清零）
    wire         soft_rst_read  = register_enable & ~register_write_enable &
                                  (register_offset == REG_SOFT_RST);

    avm_register #(
        .CLOCKING_MODE ("common_clock"),
        .ADDR_W        (28),
        .DATA_W        (32)
    ) u_avm_reg (
        .avm_addr  (upstream_address ),
        .avm_read  (upstream_read ),
        .avm_write (upstream_write),
        .avm_wdat  (upstream_write_data ),
        .avm_wait  (upstream_wait ),
        .avm_rdat  (upstream_read_data ),
        .avm_rvld  (upstream_read_valid ),
        .avm_rspo  (upstream_response ),
        .avm_wrsp  (upstream_write_response ),
        .reg_en    (register_enable     ),
        .reg_we    (register_write_enable     ),
        .reg_addr  (register_address   ),
        .reg_din   (register_write_value    ),
        .reg_dout  (register_read_value   ),
        .clk       (clk        ),
        .rst_n     (rst_n      )
    );

    wire [19:0] register_offset  = register_address[19:0];
    wire        register_write = register_enable & register_write_enable;

    // REG_CTRL[2] 的存储位；对外的 pfc_gate_enable 是它再打一拍的副本（2026-11-25）。
    // B0118 core_clk：u_csr|pfc_gate_enable → gen_lane[*].u_engine 派发准入（6 级，−0.009）。门控使能是
    // 准静态配置，多一级普通寄存器让 Fitter 把源放到 4 个引擎附近、也给 Hyper-Retimer 留出可推的寄存器。
    // 写 CTRL 后晚一拍生效，读回仍读存储位，软件不可见。
    reg         pfc_gate_cfg;
    reg         lb_dis_cfg;                  // REG_CTRL[3] 的存储位
    // REG_ADP 的存储位（复位 EN=1、MIN_EXP=10、STEP=1、DEC_MODE=3、INIT_SPAN=3 = CX7 实测默认；取值见 roce_pkg）。
    // 对外副本同 pfc_gate_enable 再打一拍：准静态配置，roce_req 里还会再寄存一拍，写后晚两拍生效，读回读存储位。
    // REG_ACK_TMO_MIN 同样（复位 17 = CX7 min_ack_timeout_limit 默认开）。
    reg         adp_en_cfg;
    reg  [4:0]  adp_min_cfg;
    reg  [1:0]  adp_step_cfg;
    reg  [1:0]  adp_dec_cfg;
    reg  [1:0]  adp_span_cfg;
    reg         adp_lbna_cfg;                    // REG_ADP[1] LB_NO_ADP（复位 1）
    reg  [4:0]  ack_tmo_min_cfg;
    reg  [2:0]  dbg_drop_type_cfg;
    reg  [15:0] dbg_drop_rate_cfg;
    always @(posedge clk) begin
        if (!rst_n) pfc_gate_enable <= 1'b1;
        else        pfc_gate_enable <= pfc_gate_cfg;
        if (!rst_n) loopback_enable <= 1'b1;
        else        loopback_enable <= !lb_dis_cfg;
        adp_enable  <= adp_en_cfg;
        adp_min_exp <= adp_min_cfg;
        adp_step    <= adp_step_cfg;
        adp_dec_mode  <= adp_dec_cfg;
        adp_init_span <= adp_span_cfg;
        adp_lb_no_adp <= adp_lbna_cfg;
        ack_tmo_min   <= ack_tmo_min_cfg;
        dbg_rx_drop_type <= dbg_drop_type_cfg;
        dbg_rx_drop_rate <= dbg_drop_rate_cfg;
    end

    // synopsys translate_off
    // roce.sdc 对 u_avm_cdc|downstream_address → u_csr|register_read_value 设了两周期 setup，前提是：
    // register_enable 有效的那一拍，upstream_address 至少已保持一拍（地址刚变的那一拍 register_enable 必为 0）。
    // roce_avm_cdc 一次只发一笔访问、整笔期间保持地址，avm_register 的 reg_en 比 read/write 晚一拍，所以成立。
    // 仿真逐拍检查：上游协议哪天改了、前提被打破，台子当场报错，而不是在板上静默读错。
    reg  [27:0] sim_upstream_address_q;
    always @(posedge clk) begin
        sim_upstream_address_q <= upstream_address;
        if (rst_n && register_enable && (upstream_address !== sim_upstream_address_q))
            $error("roce_csr: register_enable 拍的 upstream_address 刚变化（0x%07h -> 0x%07h），roce.sdc 两周期读约束的前提不成立",
                   sim_upstream_address_q, upstream_address);
    end
    // synopsys translate_on

    reg  [31:0] command_data [0:15];
    reg  [31:0] command_read_data [0:15];
    reg         command_busy;
    reg         command_error;
    reg  [31:0] counter_value [0:CNT_NUM-1];

    genvar index;
    generate
        for (index = 0; index < 16; index = index + 1) begin : gen_command_word
            assign table_write_data[index*32 +: 32] = command_data[index];
        end
    endgenerate

    // 软复位粘滞标志：电平一旦看到就置位，读本寄存器清掉。
    // 读清零放在这里而不是读数据路径里，是因为读数据在 register_enable 当拍才锁存，
    // 用它去清会让"读-清"晚一拍跑掉；soft_rst_read 已经包含读操作的单拍使能。
    always @(posedge clk) begin
        if (!rst_n)
            soft_rst_seen <= 1'b0;
        else if (soft_rst_active)
            soft_rst_seen <= 1'b1;
        else if (soft_rst_read)
            soft_rst_seen <= 1'b0;
    end

    // 写
    always @(posedge clk) begin
        soft_rst  <= 1'b0;
        table_request   <= 1'b0;
        doorbell_sq_valid <= 1'b0;
        doorbell_rq_valid <= 1'b0;
        doorbell_cq_valid <= 1'b0;
        dma_test_start  <= 1'b0;
        debug_bas_sticky_clear <= 1'b0;
        if (!rst_n) begin
            ctrl_enable <= 1'b0;
            pfc_gate_cfg <= 1'b1;
            lb_dis_cfg  <= 1'b0;
            adp_en_cfg   <= 1'b1;
            adp_min_cfg  <= 5'd10;
            adp_step_cfg <= 2'd1;
            adp_dec_cfg  <= 2'd3;
            adp_span_cfg <= 2'd3;
            adp_lbna_cfg <= 1'b1;
            ack_tmo_min_cfg <= 5'd17;
            dbg_drop_type_cfg <= 3'd0;
            dbg_drop_rate_cfg <= 16'd0;
            local_mac   <= 48'd0;
            local_ip_cfg <= 32'd0;
            dma_test_length      <= 13'd64;
            dma_test_repeat   <= 32'd1;
        end else if (register_write) begin
            case (register_offset)
                REG_CTRL:      begin ctrl_enable <= register_write_value[0]; soft_rst <= register_write_value[1];
                                    pfc_gate_cfg <= !register_write_value[2]; lb_dis_cfg <= register_write_value[3]; end
                REG_ADP:       begin adp_en_cfg <= register_write_value[0]; adp_lbna_cfg <= register_write_value[1];
                                    adp_min_cfg <= register_write_value[12:8];
                                    adp_step_cfg <= register_write_value[17:16];
                                    adp_dec_cfg <= register_write_value[21:20]; adp_span_cfg <= register_write_value[25:24]; end
                REG_ACK_TMO_MIN: ack_tmo_min_cfg <= register_write_value[4:0];
                REG_DBG_RX_DROP: begin dbg_drop_type_cfg <= register_write_value[2:0]; dbg_drop_rate_cfg <= register_write_value[31:16]; end
                REG_MAC_LO:    local_mac[31:0]  <= register_write_value;
                REG_MAC_HI:    local_mac[47:32] <= register_write_value[15:0];
                REG_IPV4:      local_ip_cfg     <= register_write_value;
                REG_CMD:       if (!command_busy) begin
                                   table_request <= 1'b1;
                                   table_write_enable  <= register_write_value[31];
                                   table_select <= register_write_value[27:24];
                                   table_index <= register_write_value[23:0];
                               end
                REG_DT_SRC_LO: dma_test_source[31:0]  <= register_write_value;
                REG_DT_SRC_HI: dma_test_source[63:32] <= register_write_value;
                REG_DT_DST_LO: dma_test_destination[31:0]  <= register_write_value;
                REG_DT_DST_HI: dma_test_destination[63:32] <= register_write_value;
                REG_DT_LEN:    dma_test_length        <= register_write_value[12:0];
                REG_DT_REPEAT: dma_test_repeat     <= register_write_value;
                REG_DT_CTRL:   dma_test_start      <= register_write_value[0];
                REG_DBG_BAS_STICKY: debug_bas_sticky_clear <= 1'b1;   // 任意写清全部 sticky
                /* 软复位：任意写触发，roce_top 把它展宽成 256 个 core 周期，再分别同步到
                 * mac_clk / pcie_clk，复位除本 CSR 之外的全部数据通路。写 CTRL[1] 是等价入口，
                 * 保留给老工具。CSR 自身不复位，所以 MAC/IP/CTRL 保持，无需重新配置。 */
                REG_SOFT_RST:  soft_rst <= 1'b1;
                DB_SQ:         doorbell_sq_valid     <= 1'b1;
                DB_RQ:         doorbell_rq_valid     <= 1'b1;
                DB_CQ:         doorbell_cq_valid     <= 1'b1;
                default: ;
            endcase
        end
    end

    // 门铃数据（core_clk 时序）：原来写在上面 `if (!rst_n) … else if (register_write)` 的 else 支里，装载使能 = rst_n & register_write，
    //   core_reset_sync → u_csr doorbell_data（32 位）余量很小：复位进了数据寄存器的使能。这里单独一个 always、不看复位。
    //   等价：doorbell_data 不复位（原来复位期间只是保持），下游只在 doorbell_*_valid 那拍用它（roce_cq / roce_engine 归属过滤 /
    //   roce_req sqd_db_* / roce_resp qp_rq_producer），valid 只在复位外的写拍置 1，同一个沿 doorbell_data 装入同一笔写数据；
    //   复位期间的写只让 doorbell_data 先变，valid 那拍的值不变（test/sim/csr_db_norst）。
    always @(posedge clk) begin
        if (register_write)
            doorbell_data <= register_write_value;
    end

    always @(posedge clk) begin
        if (register_write && register_offset[19:6] == REG_CMD_DATA[19:6])
            command_data[register_offset[5:2]] <= register_write_value;
    end

    // 表命令状态
    // soft_rst 在这里必须显式清 command_busy：roce_tbl 的复位分支（roce_tbl.sv:91）
    // 会在中途中止 MTT 写入序列且不产生 table_ack，若不清，command_busy 永远卡 1，
    // 之后所有 REG_CMD 写都被下面的 `if (!command_busy)` 丢掉，只有重烧才能恢复。
    integer word_index;
    always @(posedge clk) begin
        if (!rst_n || soft_rst) begin
            command_busy  <= 1'b0;
            command_error <= 1'b0;
        end else if (table_request) begin
            command_busy  <= 1'b1;
            command_error <= 1'b0;
        end else if (table_ack) begin
            command_busy  <= 1'b0;
            command_error <= table_error;
        end
        if (table_ack)
            for (word_index = 0; word_index < 16; word_index = word_index + 1)
                command_read_data[word_index] <= table_read_data[word_index*32 +: 32];
    end

    // 计数器
    generate
        for (index = 0; index < CNT_NUM; index = index + 1) begin : gen_counter
            always @(posedge clk) begin
                if (!rst_n)
                    counter_value[index] <= 32'd0;
                else if (counter_increment[index])
                    counter_value[index] <= counter_value[index] + 32'd1;
            end
        end
    endgenerate

    // 调试寄存器写口（roce_debug 自己在 core 域处理，单拍）
    assign debug_write_enable = register_write;
    assign debug_write_offset = register_offset;
    assign debug_write_value  = register_write_value;

    // 读（B6459：拆两级）
    // 原来「窗口判断 + 32 选 1 变址 + 输出寄存」挤在一级 4 ns 内，B6458 上
    // u_avm_cdc|downstream_address[9] → u_csr|register_read_value[5] 是 clk200m 最差路径
    // （−0.011），因为 bit9 既参与 12 位窗口比较、又参与 6 位下标译码、还进 32 选 1。
    //
    // 拆法：用 upstream_address 提前一拍译码。avm_register 里 reg_addr 与 avm_wait 同拍更新，
    // 而 reg_en = (~avm_wait) & read 在下一拍，所以「本拍的 upstream_address」正好比
    // 「下一拍 register_enable 对应的 register_offset」早一拍。上游 roce_avm_cdc 在 wait
    // 保持期间一直保持 downstream_address 不变，这里读到的就是这个访问的地址，不会串。
    // 计数器值取上一拍快照，对"读计数器"没有语义影响（每次仍是一个自洽的过去值），
    // 换来的是一级 12 位窗口比较 + 一级 32 选 1 变址整个移出关键路径。
    wire [19:0]     pre_offset   = upstream_address[19:0];
    wire [5:0]      pre_index    = pre_offset[7:2];
    wire            pre_bas_hit  = (pre_index >= 6'(CNT_BAS_AW_HS)) && (pre_index <= 6'(CNT_BAS_R_LAST));
    reg  [31:0]     cnt_value_q;
    reg             cnt_bank_hit_q;
    always @(posedge clk) begin
        if (pre_bas_hit)
            cnt_value_q <= counter_bas[(pre_index - 6'(CNT_BAS_AW_HS))*32 +: 32];
        else if (pre_index == 6'(CNT_RX_ICRC_ERR))
            cnt_value_q <= counter_rx_icrc_error;
        else if (pre_index == 6'(CNT_RX_DROP))
            cnt_value_q <= counter_rx_drop;
        // 上界必须是 CNT_BAS_R_LAST 而不是 CNT_NUM：counter_bas 只有 5 组
        // （CNT_BAS_AW_HS..CNT_BAS_R_LAST），CNT_NUM 末尾还有 counter_value 组的计数。
        // 写成 < CNT_NUM 会让末尾编号落进本分支，算成 counter_bas[160 +: 32] 越界
        // （B6389 加 CNT_RESP_CYCLES / CNT_DISP_BUSY_CYCLES 时踩到）。
        else if (pre_index < 6'(CNT_NUM))
            cnt_value_q <= counter_value[pre_index];
        else
            cnt_value_q <= 32'd0;
        cnt_bank_hit_q <= (pre_offset[19:8] == REG_CNT[19:8]);
    end

    // ---------------- VLAN / GID 表
    // 单独一个 always 块（不动 REG_ADP 那几行）。读回同上面的计数器：用 pre_offset 提前一拍译码、选好值，
    // register_enable 那拍只多一个已寄存的命中位，33 选 1 不进关键路径。
    // 存储位与对外副本分开（同 pfc_gate_enable / adp_*）。原 core_clk 关键路径 u_avm_reg|reg_din → u_csr|gid_ip：
    //   gid_ip 直接是输出端口，被 rx_front / loopback 的两级同步拉到远处，写数据从 CSR 一路走过去。
    //   现在写口只写 *_cfg（留在 CSR 旁边），对外端口是每拍无条件寄存的副本（无复位、无使能），写后晚一拍生效；
    //   使用方都按准静态配置用（rx_front / loopback / rx_pkt_rcv 两级同步过 mac 域，CNP_PCP 在 core 域组 CNP 头），多一拍不可见。
    //   读回仍读存储位，写后读与改前逐拍相同
    //   （test/sim/csr_gid_pipe）。
    // local_ip 同样拆成存储位 + 对外无条件寄存副本（同 gid_ip）：写口只写 local_ip_cfg（扇出只有副本那一项），
    //   对外端口每拍无条件寄存；读回读 local_ip_cfg，写后读与改前逐拍相同。
    reg  [31:0]     local_ip_cfg;
    reg             vlan_rx_en_cfg, vlan_vid_strict_cfg, vlan_trust_pcp_cfg;
    reg  [2:0]      vlan_cnp_pcp_cfg;
    reg  [GID_NUM*32-1:0] gid_ip_cfg;
    reg  [GID_NUM*12-1:0] gid_vid_cfg;
    reg  [GID_NUM-1:0]    gid_vlan_en_cfg, gid_valid_cfg;
    wire            gid_wr_hit  = (register_offset >= REG_GID_BASE) && (register_offset <= REG_GID_BASE + 20'(GID_NUM*8 - 4));
    wire [3:0]      gid_wr_idx  = 4'((register_offset - REG_GID_BASE) >> 3);
    always @(posedge clk) begin
        if (!rst_n) begin
            vlan_rx_en_cfg      <= 1'b1;
            vlan_vid_strict_cfg <= 1'b1;
            vlan_trust_pcp_cfg  <= 1'b1;    // 复位 trust PCP，同 ConnectX 出厂（mlnx_qos 默认 trust pcp）
            vlan_cnp_pcp_cfg    <= 3'd6;
            gid_ip_cfg          <= '0;
            gid_vid_cfg         <= '0;
            gid_vlan_en_cfg     <= '0;
            gid_valid_cfg       <= '0;
        end else if (register_write) begin
            if (register_offset == REG_VLAN_CTRL) begin
                vlan_rx_en_cfg      <= register_write_value[0];
                vlan_vid_strict_cfg <= register_write_value[1];
                vlan_trust_pcp_cfg  <= register_write_value[2];
                vlan_cnp_pcp_cfg    <= register_write_value[6:4];
            end
            if (gid_wr_hit && !register_offset[2])
                gid_ip_cfg[gid_wr_idx*32 +: 32] <= register_write_value;
            if (gid_wr_hit && register_offset[2]) begin
                gid_vid_cfg[gid_wr_idx*12 +: 12] <= register_write_value[11:0];
                gid_vlan_en_cfg[gid_wr_idx]      <= register_write_value[12];
                gid_valid_cfg[gid_wr_idx]        <= register_write_value[31];
            end
        end
    end
    always @(posedge clk) begin
        local_ip        <= local_ip_cfg;
        vlan_rx_en      <= vlan_rx_en_cfg;
        vlan_vid_strict <= vlan_vid_strict_cfg;
        vlan_trust_pcp  <= vlan_trust_pcp_cfg;
        vlan_cnp_pcp    <= vlan_cnp_pcp_cfg;
        gid_ip          <= gid_ip_cfg;
        gid_vid         <= gid_vid_cfg;
        gid_vlan_en     <= gid_vlan_en_cfg;
        gid_valid       <= gid_valid_cfg;
    end
    wire            pre_gid_hit = (pre_offset >= REG_GID_BASE) && (pre_offset <= REG_GID_BASE + 20'(GID_NUM*8 - 4));
    wire [3:0]      pre_gid_idx = 4'((pre_offset - REG_GID_BASE) >> 3);
    reg             vlan_read_hit_q;
    reg  [31:0]     vlan_read_value_q;
    always @(posedge clk) begin
        vlan_read_hit_q <= pre_gid_hit || (pre_offset == REG_VLAN_CTRL);
        if (pre_offset == REG_VLAN_CTRL)
            vlan_read_value_q <= {25'd0, vlan_cnp_pcp_cfg, 1'b0, vlan_trust_pcp_cfg, vlan_vid_strict_cfg, vlan_rx_en_cfg};
        else if (!pre_offset[2])
            vlan_read_value_q <= gid_ip_cfg[pre_gid_idx*32 +: 32];
        else
            vlan_read_value_q <= {gid_valid_cfg[pre_gid_idx], 18'd0, gid_vlan_en_cfg[pre_gid_idx], gid_vid_cfg[pre_gid_idx*12 +: 12]};
    end

    always @(posedge clk) begin
        if (register_enable) begin
            if (debug_read_hit)
                register_read_value <= debug_read_value;
            else if (register_offset[19:6] == REG_CMD_DATA[19:6])
                register_read_value <= command_read_data[register_offset[5:2]];
            else if (cnt_bank_hit_q)
                register_read_value <= cnt_value_q;
            else if (vlan_read_hit_q)
                register_read_value <= vlan_read_value_q;
            else case (register_offset)
                REG_ID:         register_read_value <= ID_MAGIC;
                REG_VERSION:    register_read_value <= HW_VERSION;
                REG_CAPS:       register_read_value <= {8'($clog2(MTT_NUM)), 8'($clog2(MR_NUM)),
                                             8'($clog2(CQ_NUM)), 8'($clog2(QP_NUM))};
                REG_CTRL:       register_read_value <= {28'd0, lb_dis_cfg, !pfc_gate_cfg, 1'b0, ctrl_enable};
                REG_STATUS:     register_read_value <= {31'd0, link_up};
                REG_CORE_CLOCK: register_read_value <= 32'(CORE_CLOCK_MHZ);
                REG_CAPS2:      register_read_value <= CAPS2_VALUE;
                REG_ADP:        register_read_value <= {6'd0, adp_span_cfg, 2'd0, adp_dec_cfg, 2'd0, adp_step_cfg, 3'd0, adp_min_cfg,
                                                        6'd0, adp_lbna_cfg, adp_en_cfg};
                REG_ACK_TMO_MIN: register_read_value <= {27'd0, ack_tmo_min_cfg};
                REG_DBG_RX_DROP: register_read_value <= {dbg_drop_rate_cfg, 13'd0, dbg_drop_type_cfg};
                REG_MAC_LO:     register_read_value <= local_mac[31:0];
                REG_MAC_HI:     register_read_value <= {16'd0, local_mac[47:32]};
                REG_IPV4:       register_read_value <= local_ip_cfg;
                REG_CMD_STATUS: register_read_value <= {30'd0, command_error, command_busy};
                REG_DT_SRC_LO:  register_read_value <= dma_test_source[31:0];
                REG_DT_SRC_HI:  register_read_value <= dma_test_source[63:32];
                REG_DT_DST_LO:  register_read_value <= dma_test_destination[31:0];
                REG_DT_DST_HI:  register_read_value <= dma_test_destination[63:32];
                REG_DT_LEN:     register_read_value <= {19'd0, dma_test_length};
                REG_DT_REPEAT:  register_read_value <= dma_test_repeat;
                REG_DT_STATUS:  register_read_value <= {29'd0, dma_test_error, dma_test_done, dma_test_busy};
                REG_DT_CYCLES:  register_read_value <= dma_test_cycles;
                REG_DBG_BAS_STICKY: register_read_value <= {21'd0, debug_bas_sticky};
                REG_DBG_BAS_LIVE:   register_read_value <= {24'd0, debug_bas_live};
                REG_DBG_RX_STATE:   register_read_value <= debug_rx_state;
                REG_SOFT_RST:       register_read_value <= {30'd0, soft_rst_seen, soft_rst_active};
                default:        register_read_value <= 32'hdeadbeef;
            endcase
        end
    end
endmodule
`default_nettype wire
