`timescale 1ns/1ps
module rx_mux_nto1 #(
    parameter int                           RCV_NUM     = 2,
    parameter                               DATA_W      = 1024,
    parameter                               KEEP_W      = $clog2(DATA_W/8)
)(    
    input                                   s_clk,
    input                                   m_clk,
    input                                   rst_n,
    input                                   m_rst_n,
    input           [RCV_NUM-1:0]           s_axis_rx_tvalid,
    input   reg     [RCV_NUM*DATA_W-1:0]    s_axis_rx_tdata,
    input           [RCV_NUM*KEEP_W-1:0]    s_axis_rx_tkeep,
    input           [RCV_NUM-1:0]           s_axis_rx_tlast,
    input           [RCV_NUM*4-1:0]         s_axis_rx_tuser,
    output  wire                            m_axis_rx_tvalid,
    output  wire    [DATA_W-1:0]            m_axis_rx_tdata,
    output  wire    [KEEP_W-1:0]            m_axis_rx_tkeep,
    output  wire                            m_axis_rx_tlast,
    input                                   m_axis_rx_tready,
    input   wire                            cnt_clear_en,
    output  wire    [RCV_NUM*32-1:0]        eth_fcs_err_cnt,
    output  wire    [RCV_NUM*32-1:0]        eth_mfmd_err_cnt,
    output  wire    [RCV_NUM*32-1:0]        eth_under_over_err_cnt,
    output  wire    [RCV_NUM*32-1:0]        eth_plen_err_cnt,
    output  wire    [RCV_NUM*32-1:0]        eth_fifo_full_err_cnt,
    // RoCEv2 数据面帧不进 QDMA：使能（s_clk 域，调用方已同步，准静态）与每路被挡帧数（s_clk 域计数器）
    input   wire                            roce_filt_en,
    // 单层 C-tag（0x8100）的 RoCE 数据帧也不进 QDMA：使能 = roce_filt_en & REG_VLAN_CTRL.RX_EN
    // （调用方两级同步、相与后寄存，准静态；不接 = 0 = 只挡不带 tag 的，即原来的行为）。计数并进 roce_filt_cnt。
    input   wire                            roce_vfilt_en,
    output  wire    [RCV_NUM*32-1:0]        roce_filt_cnt,
    // MAC Control 帧（EtherType 0x8808：802.3x PAUSE / PFC 等）不进 QDMA：使能（s_clk 域，已同步）与每路被挡帧数
    input   wire                            mc_filt_en,
    output  wire    [RCV_NUM*32-1:0]        mc_filt_cnt
);
    reg                                     s_axis_fifo_valid[RCV_NUM-1:0];
    reg     [DATA_W-1:0]                    s_axis_fifo_data[RCV_NUM-1:0];
    reg     [KEEP_W-1:0]                    s_axis_fifo_keep[RCV_NUM-1:0];
    reg                                     s_axis_fifo_last[RCV_NUM-1:0];
    reg                                     s_axis_fifo_drop[RCV_NUM-1:0];
    wire        s_axis_fifo_drop_eff[RCV_NUM-1:0]; // 有效丢弃：drop 寄存器 | 本拍 FIFO 满 | 被挡帧（RoCE 数据面、MAC Control）
    // 输入寄存级 A（每路）：线上原样寄存一拍，同时寄存头部字段的分段比较结果（见下方 generate 里的说明）
    localparam int                          RF_NM = 11;                 // 匹配段：62 位头部字段按 6 位切 11 段（末段 2 位 + 使能）
    localparam int                          RF_NQ = 4;                  // dest QP 段：24 位切 4 段
    reg                                     a_valid[RCV_NUM-1:0];
    reg     [DATA_W-1:0]                    a_data[RCV_NUM-1:0];
    reg     [KEEP_W-1:0]                    a_keep[RCV_NUM-1:0];
    reg                                     a_last[RCV_NUM-1:0];
    reg     [3:0]                           a_user[RCV_NUM-1:0];
    reg     [RF_NM-1:0]                     a_pm[RCV_NUM-1:0];          // 全 1 = IPv4/IHL5/非分片/UDP/dport 4791 且过滤使能
    reg     [RF_NQ-1:0]                     a_pq[RCV_NUM-1:0];          // 全 1 = BTH dest QP == 1
    localparam int                          RF_NT = 3;                  // 带 tag 的 RoCE：13 + 4 段比较在 A 级先与成 3 组
    reg     [RF_NT-1:0]                     a_pt[RCV_NUM-1:0];          // 全 1 = 单层 C-tag + IPv4/IHL5/非分片/UDP/dport 4791 + dest QP != 1，且使能
    localparam int                          RF_NP = 3; // EtherType 0x8808：16 位切 3 段（6 / 6 / 4 + 使能）
    reg     [RF_NP-1:0]                     a_pp[RCV_NUM-1:0];          // 全 1 = MAC Control 帧且 MAC Control 过滤使能
    localparam int                          RF_NV = 10; // 带 tag 的 0x8808：字节 12..13 / 16..17 / 20..21 三个字段切 10 段
    reg     [RF_NV-1:0]                     a_pv[RCV_NUM-1:0];          // 分段比较结果，组合方式见 generate 里的说明
    reg                                     rf_in_frame[RCV_NUM-1:0];   // A 级帧内标志（求 SOP）
    reg                                     rf_drop[RCV_NUM-1:0];       // 与 s_axis_fifo_* 同拍：本帧是 RoCEv2 数据面帧（只用于 RoCE 挡帧计数）
    reg                                     rf_mc[RCV_NUM-1:0]; // 与 s_axis_fifo_* 同拍：本帧是 MAC Control 帧（含带 tag 的；只用于 MAC Control 挡帧计数）
    reg                                     rf_blk[RCV_NUM-1:0];        // 与 s_axis_fifo_* 同拍：本帧要挡（= rf_drop | rf_mc，单独寄存，丢弃路径只看它）
    reg                                     roce_filt_vld[RCV_NUM-1:0];
    reg                                     mc_filt_vld[RCV_NUM-1:0];
    wire                                    s_axis_fifo_ready[RCV_NUM-1:0];
    wire                                    m_axis_fifo_valid[RCV_NUM-1:0];
    wire    [DATA_W-1:0]                    m_axis_fifo_data[RCV_NUM-1:0];
    wire    [KEEP_W-1:0]                    m_axis_fifo_keep[RCV_NUM-1:0];
    wire                                    m_axis_fifo_last[RCV_NUM-1:0];
    wire                                    m_axis_fifo_ready[RCV_NUM-1:0];
    // B6420：axis_fifo 出口到选择逻辑之间加一级全寄存 slice（每路一个）。
    // B6418 pld_clkout：RAM（无输出寄存器）读出的 tlast → m_axis_last → select[]，2 级逻辑，−0.237；
    // RAM 读出 → eop FIFO 读指针 −0.350（B6419 已由 EOP_POP_DELAY 处理）。slice 之后 select / 输出寄存器
    // 只看寄存器，RAM 读出只进 slice 的数据寄存器。每路流的帧边界与顺序不变，只多 1 拍延迟。
    wire                                    fifo_q_valid[RCV_NUM-1:0];
    wire    [DATA_W-1:0]                    fifo_q_data[RCV_NUM-1:0];
    wire    [KEEP_W-1:0]                    fifo_q_keep[RCV_NUM-1:0];
    wire                                    fifo_q_last[RCV_NUM-1:0];
    wire                                    fifo_q_ready[RCV_NUM-1:0];
    wire    [RCV_NUM-1:0]                   axis_fifo_ram_full ;
    wire    [RCV_NUM-1:0]                   axis_fifo_ram_empty;
    wire    [RCV_NUM-1:0]                   axis_fifo_eop_empty;
    reg                                     eth_fcs_err_vld[RCV_NUM-1:0];
    reg                                     eth_mfmd_err_vld[RCV_NUM-1:0];
    reg                                     eth_under_over_err_vld[RCV_NUM-1:0];
    reg                                     eth_plen_err_vld[RCV_NUM-1:0];
    reg                                     eth_fifo_full_err_vld[RCV_NUM-1:0];
    reg     [RCV_NUM-1:0]                   select;
    // B0131：原输出寄存器改名 mo_*，后面接一级出口 slice（u_m_out_slice）再出模块。
    // B0130 pld_clkout：qdma 的 u21 slice filled（= 本模块 m_axis_rx_tready）→ select & ready → 两路 u_out_slice
    // 共 2000 多位数据寄存器的装载使能，33 个端点 −0.043（1 级逻辑、跨 30 格）。现在模块内的选择 / 装载
    // 只看出口 slice 的寄存 ready（mo_tready，就在本模块旁），qdma 的 ready 只驱动出口 slice 自己，距离分成两段。
    reg                                     mo_tvalid;
    wire    [DATA_W-1:0]                    mo_tdata;
    reg     [KEEP_W-1:0]                    mo_tkeep;
    reg                                     mo_tlast;
    wire                                    mo_tready;
    // 出口三段（每路 u_out_slice、mo 数据寄存器、u_m_out_slice）按位切成 OSL 片，每片带一份控制寄存器复本，
    // 宽数据的装载使能只扇出到本片 DATA_W/OSL 位。B0133 pld_clkout 这几组都是「一个控制寄存器 → 上千位装载使能」：
    //   select → mo_tdata（72 端点 −0.108，3 级）、[*].u_out_slice filled → 本 slice 数据（48 端点 −0.090，1 级，走线 1.86 ns）；
    //   B0131 同组 −0.126，B0132 能过是布局好签。
    // 第 0 片就是原来的控制（select、mo_tvalid、u_out_slice[i] / u_m_out_slice 的 filled），状态机只看第 0 片；
    // 第 k≥1 片的 select / mo_tvalid 复本与第 0 片同拍装同一个次态（dont_merge 防综合合并），各片 slice 的 filled
    // 输入在数值上逐拍相同，所以各片状态逐拍相同。帧边界、顺序、丢帧、延迟都不变。
    localparam int                          OSL = 4;
    localparam int                          OSW = DATA_W / OSL;
    reg     [RCV_NUM-1:0]                   select_nxt;
    reg                                     mo_tvalid_nxt;
    wire    [RCV_NUM-1:0]                   osl_vld  [OSL];     // 第 k 片各路 slice 的 m_valid（与 m_axis_fifo_valid 逐拍相同）
    wire    [RCV_NUM-1:0]                   osl_rdy  [OSL];     // 第 k 片各路 slice 的 m_ready = 本片 select 复本 & 本片 mo_tready
    wire    [RCV_NUM*OSW-1:0]               osl_dat  [OSL];     // 第 k 片各路 slice 的数据片
    wire    [OSL-1:0]                       osl_mo_tready;      // 第 k 片出口 slice 的 s_ready（第 0 片 = mo_tready）
    wire    [RCV_NUM-1:0]                   osl_sel  [OSL];     // 第 k 片的 select（第 0 片 = select）
    wire    [OSL-1:0]                       osl_mo_tvalid;      // 第 k 片的 mo_tvalid（第 0 片 = mo_tvalid）
    wire    [RCV_NUM-1:0]                   m_axis_last;
    reg     [7:0]                           reg_wait_cnt;
    reg     [RCV_NUM-1:0]                   s_drop_fifo_wen;
    reg     [RCV_NUM-1:0]                   s_drop_fifo_wdata;
    wire    [RCV_NUM-1:0]                   s_drop_fifo_afull;
    reg     [RCV_NUM-1:0]                   s_drop_fifo_ren;
    wire    [RCV_NUM-1:0]                   s_drop_fifo_rdata;
    wire    [RCV_NUM-1:0]                   s_drop_fifo_empty;
    wire    [RCV_NUM-1:0]                   s_drop_fifo_pempty;
    reg                                     s_drop_select;
    reg                                     s_info_fifo_wen;
    reg     [1:0]                           s_info_fifo_wdata;
    wire                                    s_info_fifo_afull;
    reg                                     m_info_fifo_ren;
    wire    [1:0]                           m_info_fifo_rdata;
    wire                                    m_info_fifo_empty;
    reg                                     m_info_fifo_pempty;
    wire    [8:0]                           m_info_fifo_rcnt;
    // u0_data_fifo（1024×2 MLAB showahead DCFIFO）与选择状态机之间加 2 深预取，状态机看到的
    // 队头 / 空标志全部来自寄存器。改前 rdptr_g → 32 个 MLAB 读口 → 32:1 读 mux（3 级）→ 状态机 → select，
    // 再由 select 扇出到约 3000 个装载使能；rdptr_g 带 DCFIFO 的 SDC 例外与 aclr、不能重定时，
    // retimer 只能把 select 往两头挪（B0133 推进 C4 hyper-register，偏斜 −0.47～−0.54 ns），两段都 −0.1～−0.15。
    // 现在 MLAB 读出只进预取寄存器（一段），状态机 → select 另起一段。
    wire    [1:0]                           info_raw_q;          // DCFIFO showahead 队头
    wire                                    info_raw_empty;
    reg     [1:0]                           info_pf_filled;      // 00 空 / 01 一项 / 11 两项（同 axi_stream_register_slice full 模式）
    reg     [1:0]                           info_pf_d0, info_pf_d1;
    reg     [2:0]                           info_pf_rst_sync;    // rst_n（s_clk 域）同步到 m_clk：预取级随 DCFIFO 一起清
    wire                                    info_pf_rst = info_pf_rst_sync[2];
    wire                                    info_raw_rd = !info_pf_rst && !info_pf_filled[1] && !info_raw_empty;
    wire                                    info_pf_pop = m_info_fifo_ren && info_pf_filled[0];
    reg                                     pkt_select_done;
    reg     [1:0]                           fir_info_reg;
    reg                                     fir_info_reg_vld;
    reg                                     sec_info_reg_vld;
    // 头部字段（帧首拍内，字节 b 在 [b*8 +: 8]）与常数：
    //   EtherType 0x0800（字节 12..13）、版本 / IHL 0x45（14）、flags/offset 的 MF + offset[12:8]（20 低 6 位）与 offset[7:0]（21）全 0、
    //   protocol 17（23）、UDP dport 4791（36..37）；BTH dest QP（47..49）== 1 则豁免
    localparam [61:0] RF_MC = {16'hB712, 8'h11, 8'h00, 6'h00, 8'h45, 16'h0008};
    localparam [23:0] RF_QC = 24'h010000;
    // 单层 C-tag 的 RoCE：字节 12..13 = 0x8100（[12*8 +: 16] 里是 16'h0081），其余字段整体后移 4 字节：
    //   EtherType 0x0800（16..17）、版本 / IHL 0x45（18）、MF + offset[12:8]（24 低 6 位）与 offset[7:0]（25）全 0、
    //   protocol 17（27）、UDP dport 4791（40..41）；BTH dest QP（51..53）== 1 豁免（同 RF_QC）
    localparam [77:0] RT_MC = {16'hB712, 8'h11, 8'h00, 6'h00, 8'h45, 16'h0008, 16'h0081};
    // EtherType 0x8808（字节 12 = 0x88、13 = 0x08，在 [12*8 +: 16] 里是 16'h0888）
    localparam [15:0] RF_PC = 16'h0888;
    // 带 tag 的 0x8808。三个 16 位字段（[b*8 +: 16] 里低字节是线上先到的字节 b）：
    //   字节 12..13 ∈ {0x8100 → 16'h0081, 0x88A8 → 16'hA888}（外层 C-tag / S-tag）
    //   字节 16..17 ∈ {0x8808 → 16'h0888（单层 tag 后的 MAC Control）, 0x8100 → 16'h0081（内层 C-tag）}
    //   字节 20..21 = 0x8808（双层 tag 后的 MAC Control）
    // 两值集合的比较按位拆：两值相同的位直接比常数，不同的位（XOR 掩码）整组比「全像 A 或全像 B」。
    // 每段 ≤ 6 个输入（含使能），1 级 LUT。掩码在下面逐段列出，仿真 initial 里核对三组掩码互不重叠且覆盖 16 位。
    localparam [15:0] RV_T_C  = 16'h0081;           // 0x8100
    localparam [15:0] RV_T_S  = 16'hA888;           // 0x88A8
    localparam [15:0] RV_T_MA = 16'h00F6;           // 字节 12..13：两值相同的位 1、2、4..7（6 位）
    localparam [15:0] RV_T_MB = 16'h5700;           // 两值相同的位 8..10、12、14（5 位，+ 使能）
    localparam [15:0] RV_T_MD = 16'hA809;           // 两值不同的位 0、3、11、13、15（5 位）= RV_T_C ^ RV_T_S
    localparam [15:0] RV_E_M  = 16'h0888;           // 0x8808
    localparam [15:0] RV_E_T  = 16'h0081;           // 0x8100
    localparam [15:0] RV_E_MA = 16'h00F6;           // 字节 16..17：两值相同的位 1、2、4..7（6 位）
    localparam [15:0] RV_E_MB = 16'h7700;           // 两值相同的位 8..10、12..14（6 位）
    localparam [15:0] RV_E_MD = 16'h8809;           // 位 0、3、11（两值不同）+ 位 15（相同），4 位，分别比 0x8808 / 0x8100
    generate
        for(genvar i=0 ; i<RCV_NUM ; i=i+1)begin 
            // A 级：线上原样寄存一拍（帧内容、帧边界、错误位都不动），后面原有逻辑把 A 级当输入，只整体晚一拍。
            // 同拍把 86 位头部比较切成 15 段、每段 ≤ 6 个输入（1 级 LUT）寄存进 a_pm / a_pq。
            wire [DATA_W-1:0] in_d  = s_axis_rx_tdata[i*DATA_W+:DATA_W];
            wire [61:0]       rf_mv = {in_d[36*8 +: 16], in_d[23*8 +: 8], in_d[21*8 +: 8], in_d[20*8 +: 6],
                                       in_d[14*8 +: 8], in_d[12*8 +: 16]};
            wire [23:0]       rf_qv = in_d[47*8 +: 24];
            always @(posedge s_clk ) begin
                a_valid[i] <= s_axis_rx_tvalid[i];
                a_data[i]  <= in_d;
                a_keep[i]  <= s_axis_rx_tkeep[i*KEEP_W+:KEEP_W];
                a_last[i]  <= s_axis_rx_tlast[i];
                a_user[i]  <= s_axis_rx_tuser[i*4+:4];
            end
            wire [RF_NM-1:0]  pm_n;
            wire [RF_NQ-1:0]  pq_n;
            for(genvar k=0 ; k<RF_NM-1 ; k=k+1)begin : g_pm
                assign pm_n[k] = (rf_mv[6*k +: 6] == RF_MC[6*k +: 6]);
            end
            assign pm_n[RF_NM-1] = (rf_mv[61:6*(RF_NM-1)] == RF_MC[61:6*(RF_NM-1)]) & roce_filt_en;
            for(genvar k=0 ; k<RF_NQ ; k=k+1)begin : g_pq
                assign pq_n[k] = (rf_qv[6*k +: 6] == RF_QC[6*k +: 6]);
            end
            // 带单层 C-tag 的 RoCE（roce_vlan_rx 剥 tag 后引擎收，这里同样挡）：78 位头部切 13 段、dest QP 24 位切 4 段，
            // 每段 6 位常数比较 1 级 LUT；第 2 级在 A 级内就与成 3 组寄存进 a_pt——[0] = 段 0..5、[1] = 段 6..11、
            // [2] = 段 12 & 使能 & ~(QP 4 段全等)（6 输入）。A 级因此是 2 级 LUT：输入 s_axis_rx_tdata 是 rx_path_avst 里
            // data_concat 的输出寄存器（m_axis_tdata，中间只有连线），不是组合逻辑。B 级的 rf_drop / rf_blk 仍是 2 级（见下方说明）。
            // 0x88A8、0x9100、双层、带 tag 的 IPv6 / 分片 / 带选项不认（引擎也不收），照常进 QDMA。
            wire [77:0]       rt_mv = {in_d[40*8 +: 16], in_d[27*8 +: 8], in_d[25*8 +: 8], in_d[24*8 +: 6],
                                       in_d[18*8 +: 8], in_d[16*8 +: 16], in_d[12*8 +: 16]};
            wire [23:0]       rt_qv = in_d[51*8 +: 24];
            wire [12:0]       pt_s;
            wire [RF_NQ-1:0]  pt_q;
            for(genvar k=0 ; k<13 ; k=k+1)begin : g_pt
                assign pt_s[k] = (rt_mv[6*k +: 6] == RT_MC[6*k +: 6]);
            end
            for(genvar k=0 ; k<RF_NQ ; k=k+1)begin : g_ptq
                assign pt_q[k] = (rt_qv[6*k +: 6] == RF_QC[6*k +: 6]);
            end
            wire [RF_NT-1:0]  pt_n = {pt_s[12] & roce_vfilt_en & ~(&pt_q), &pt_s[11:6], &pt_s[5:0]};
            // MAC Control：EtherType 16 位切 6 / 6 / 4 位三段常数比较，末段并入使能（5 输入），各 1 级 LUT，寄存进 a_pp。
            // 这里只看字节 12..13（不带 tag 的 0x8808）：802.3 Annex 31B 的 MAC Control 帧不带 VLAN，MAC 也只按这个位置认 pause。
            // 带 tag 的 0x8808（MAC 不认、主机也没人收）由下面的 a_pv 另判。
            wire [15:0]       rf_ev = in_d[12*8 +: 16];
            wire [RF_NP-1:0]  pp_n;
            assign pp_n[0] = (rf_ev[5:0]   == RF_PC[5:0]);
            assign pp_n[1] = (rf_ev[11:6]  == RF_PC[11:6]);
            assign pp_n[2] = (rf_ev[15:12] == RF_PC[15:12]) & mc_filt_en;
            // 带 tag 的 MAC Control：单层 0x8100 / 0x88A8 后接 0x8808，或双层（外 0x8100 / 0x88A8、内 0x8100）后接 0x8808。
            // 10 段各 1 级 LUT 寄存进 a_pv（同 a_pm / a_pp 的写法）：
            //   [0] 12..13 相同位 6 位   [1] 12..13 相同位 5 位 + 使能   [2] 12..13 不同位 5 位 ∈ {C, S}
            //   [3] 16..17 相同位 6 位   [4] 16..17 相同位 6 位   [5] 16..17 余下 4 位 = 0x8808   [6] 16..17 余下 4 位 = 0x8100
            //   [7..9] 20..21 = 0x8808（6 / 6 / 4 位）
            // 组合：带 tag 的 MAC Control = &[2:0] & [3] & [4] & ([5] | ([6] & &[9:7]))。
            // 0x9100 等老式 TPID、内层 S-tag、三层及以上不认（照常进 QDMA）；使能与 pp_n 同一个 mc_filt_en（MC_PASS 同样生效）。
            wire [15:0]       rv_t  = in_d[12*8 +: 16];
            wire [15:0]       rv_e  = in_d[16*8 +: 16];
            wire [15:0]       rv_f  = in_d[20*8 +: 16];
            wire [RF_NV-1:0]  pv_n;
            assign pv_n[0] = ((rv_t & RV_T_MA) == (RV_T_C & RV_T_MA));
            assign pv_n[1] = ((rv_t & RV_T_MB) == (RV_T_C & RV_T_MB)) & mc_filt_en;
            assign pv_n[2] = ((rv_t & RV_T_MD) == (RV_T_C & RV_T_MD)) | ((rv_t & RV_T_MD) == (RV_T_S & RV_T_MD));
            assign pv_n[3] = ((rv_e & RV_E_MA) == (RV_E_M & RV_E_MA));
            assign pv_n[4] = ((rv_e & RV_E_MB) == (RV_E_M & RV_E_MB));
            assign pv_n[5] = ((rv_e & RV_E_MD) == (RV_E_M & RV_E_MD));
            assign pv_n[6] = ((rv_e & RV_E_MD) == (RV_E_T & RV_E_MD));
            assign pv_n[7] = (rv_f[5:0]   == RF_PC[5:0]);
            assign pv_n[8] = (rv_f[11:6]  == RF_PC[11:6]);
            assign pv_n[9] = (rv_f[15:12] == RF_PC[15:12]);
            always @(posedge s_clk ) begin
                a_pm[i] <= pm_n;
                a_pq[i] <= pq_n;
                a_pt[i] <= pt_n;
                a_pp[i] <= pp_n;
                a_pv[i] <= pv_n;
            end
            // B 级用的两个 5 输入与 / 或（各 1 级 LUT），见下方 rf_mc / rf_blk
            wire              rv_x1 = (&a_pv[i][2:0]) & a_pv[i][3] & a_pv[i][4];
            wire              rv_x2 = a_pv[i][5] | (a_pv[i][6] & (&a_pv[i][9:7]));
            // 带 tag 的 RoCE（&a_pt，3 输入）与 MAC Control（&a_pp，3 输入）先合成一个 6 输入 LUT rf_x
            wire              rt_hit = &a_pt[i];
            wire              rf_x   = (&a_pp[i]) | rt_hit;

            always @(posedge s_clk ) begin
                s_axis_fifo_valid[i] <= a_valid[i];
                s_axis_fifo_data[i]  <= a_data[i];
                s_axis_fifo_keep[i]  <= a_keep[i];
                s_axis_fifo_last[i]  <= a_last[i];

                if(!rst_n)
                    s_axis_fifo_drop[i] <= 1'b0;
                else if(a_valid[i] & a_last[i] & (|a_user[i][3:2]))
                    s_axis_fifo_drop[i] <= 1'b1;
                else if(a_valid[i] & (!s_axis_fifo_ready[i]))
                    s_axis_fifo_drop[i] <= 1'b1;
                // 2026-11-12：FIFO 在帧中间某拍拒写（本拍 ram_full）时整帧剩余拍一起丢，
                // 防止帧内有气泡、下一拍到来时 ram_full 已落下而把后半帧写进去拼成残帧。
                else if(s_axis_fifo_valid[i] & (!s_axis_fifo_ready[i]) & (!s_axis_fifo_last[i]))
                    s_axis_fifo_drop[i] <= 1'b1;
                else if(s_axis_fifo_valid[i] & s_axis_fifo_last[i])
                    s_axis_fifo_drop[i] <= 1'b0;
            end

            // 2026-11-12 修复「满边沿 phantom」（仿真用例 test/sim/rx_mux）：
            // s_axis_fifo_drop 在第 t 拍按 ready(t) = ~ram_full(t) 算出、随数据打一拍到 t+1 使用；
            // axis_fifo 却在第 t+1 拍按 ram_full(t+1) 决定写不写。ram_full 恰在帧尾那一拍升起时，
            // mux 往 drop FIFO 记「保留」而 FIFO 没提交这帧 → info FIFO 比数据 lane 多一条，
            // 合并级从此错位一帧（板上 ping 奇偶交替 ~1 s、新回包先出旧回包紧随，只有重配能清）。
            // 修法：本拍 FIFO 满并入有效丢弃，同一信号送 axis_fifo（拒写即整帧回滚）、drop FIFO 记录与丢帧计数。
            //
            // RoCEv2 数据面帧挡在 QDMA 之外。rx_path_avst 把线上每一帧同时送给 RoCE 引擎和本模块，
            // 原来 RC / UD 数据、ACK、READ 响应、CNP 全部再复制一份进 QDMA → eth0：B0135 RoCE 测试时 yuanmcdma
            // 收包中断几百万次 / 30 s，占住一个核；QDMA 侧慢时这些帧还会把本模块的数据 FIFO 打满、挤掉 ARP / ICMP / TCP。
            // 判据（与驱动 fgsi_classify 的头部口径一致，只看固定偏移、不看 MAC / IP 地址）：
            //   EtherType 0x0800、IPv4 版本 / IHL = 0x45、protocol 17、非分片（MF = 0 且 offset = 0）、
            //   UDP dport 4791、BTH dest QP != 1。dest QP = 1（GSI：CM MAD，驱动软件 GSI 收）照常进 QDMA；
            //   VLAN / IPv6 / 带选项 / 分片的帧引擎本来就不收，也照常进 QDMA（单层 C-tag 的 RoCE 引擎收，这里也挡，见下）。
            // 时序（mac_clk，最薄 +0.020）按级寄存：
            //   输入 → a_pm / a_pq：每段 6 位常数比较（末段 2 位 + 使能），1 级 LUT；
            //   A 级 → rf_drop：g0 = &a_pm[5:0]、g1 = &a_pm[10:6]、g2 = ~&a_pq（各 1 个 LUT），
            //   再与 a_valid、rf_in_frame、rf_drop（保持）合成 6 输入，第 2 级 LUT；
            //   drop_eff 只多一个寄存器输入（3 → 4 输入，级数不变）。数据通路 A → s_axis_fifo_* 0 级。
            // rf_drop 在帧首拍从 A 级进 s_axis_fifo_* 的同一沿装入、保持到下一帧首拍：单拍帧（ACK 62 B）也赶得上，帧内气泡不影响。
            // 被挡的帧走与 FIFO 满同一条整帧丢弃路径（axis_fifo 回滚、drop FIFO 记「丢」、info FIFO 不写），合并级的配对与顺序不变。
            // 计数口径分开：eth_fifo_full_err_cnt 只计被挡以外的整帧丢弃（FIFO 满 / MAC 错误位），roce_filt_cnt 只计被挡帧。
            // MAC Control 帧（EtherType 0x8808，802.3x PAUSE / PFC / 其它 opcode）同样挡在 QDMA 之外。
            // F-tile 把收到的 pause 帧照常交给用户数据口（不只是解码成 o_rx_pause / o_rx_pfc），原来每个都复制进 QDMA → eth0：
            // B0136 FPGA 作 READ 应答方时对端每秒发几万～十几万个 802.3x，eth0 每个计 2 次 rx_dropped（驱动 + 协议栈各一次）、
            // IRQ 83 30 s 十几～二十几万次。停发与 PFC 控制器（rx_evt / rx_tick）用的是 F-tile 的 o_rx_pause / o_rx_pfc
            // （eth400g_top rx_pfc[8:0] → roce_top / qdma），与本模块的数据帧在 MAC 出口就分开了，这里挡帧不影响它们。
            // 结构与 RoCE 判据相同：A 级每段 1 级 LUT 寄存（a_pp），帧首拍判、保持到下一帧首拍。
            //   rf_mc  ← &a_pp（3 输入）+ a_valid / rf_in_frame / 保持：6 输入，1 级 LUT；
            //   rf_blk ← RoCE 判据 | &a_pp：与 rf_drop 同一组 A 级输入再多一个 3 输入与，2 级（同 rf_drop）；
            // 丢弃路径（drop_eff → axis_fifo 写指针回滚 / drop FIFO / 丢帧计数）只看 rf_blk 一个寄存器：输入个数与原来相同（rf_drop 换成 rf_blk），
            // 不给 axis_fifo 的写指针选择逻辑加输入。rf_drop / rf_mc 只进各自的计数。三者同一个使能、同一个复位，rf_blk ≡ rf_drop | rf_mc（仿真断言）。
            // 带 tag 的 0x8808 并进 rf_mc / rf_blk（同一个 MAC Control 计数、同一条丢弃路径）：
            //   rf_mc  ← &a_pp | (rv_x1 & rv_x2)：第 1 级 &a_pp、rv_x1、rv_x2（各 ≤ 5 输入），第 2 级 3 输入或，2 级；
            //   rf_blk ← g0 & g1 & g2 | &a_pp | (rv_x1 & rv_x2)：第 1 级 6 个 LUT，第 2 级 6 输入，仍是 2 级（不带 tag 时是 4 输入 2 级）。
            //   保持（帧首拍装、保持到下一帧首拍）走寄存器使能；drop_eff 的输入不变。
            // 带单层 C-tag 的 RoCE 并进 rf_drop / rf_blk（同一个 RoCE 计数、同一条丢弃路径）：
            //   rf_drop ← g0 & g1 & g2 | rt_hit：第 1 级 g0 / g1 / g2 / rt_hit（3 输入与），第 2 级 4 输入；
            //   rf_blk  ← g0 & g1 & g2 | rf_x | (rv_x1 & rv_x2)：第 2 级 g0 / g1 / g2 / rf_x / rv_x1 / rv_x2 = 6 输入，仍是 2 级；
            //   rf_mc 不变。rf_blk ≡ rf_drop | rf_mc 仍成立（下面的仿真断言照旧）。
            always @(posedge s_clk ) begin
                if(!rst_n) begin
                    rf_in_frame[i] <= 1'b0;
                    rf_drop[i]     <= 1'b0;
                    rf_mc[i]       <= 1'b0;
                    rf_blk[i]      <= 1'b0;
                end else if(a_valid[i]) begin
                    rf_in_frame[i] <= !a_last[i];
                    if(!rf_in_frame[i]) begin
                        rf_drop[i] <= ((&a_pm[i]) & ~(&a_pq[i])) | rt_hit;
                        rf_mc[i]   <= (&a_pp[i]) | (rv_x1 & rv_x2);
                        rf_blk[i]  <= ((&a_pm[i]) & ~(&a_pq[i])) | rf_x | (rv_x1 & rv_x2);
                    end
                end
            end
            // synthesis translate_off
            always @(posedge s_clk )
                if(rst_n && (rf_blk[i] != (rf_drop[i] | rf_mc[i])))
                    $fatal(1, "rx_mux_nto1: lane%0d rf_blk=%0d 与 rf_drop|rf_mc=%0d 不一致", i, rf_blk[i], rf_drop[i] | rf_mc[i]);
            // synthesis translate_on

            assign s_axis_fifo_drop_eff[i] = s_axis_fifo_drop[i] | (s_axis_fifo_valid[i] & (!s_axis_fifo_ready[i])) | rf_blk[i];

            always @(posedge s_clk ) begin
                roce_filt_vld[i]        <= s_axis_fifo_valid[i] & s_axis_fifo_last[i] & rf_drop[i];
                mc_filt_vld[i]          <= s_axis_fifo_valid[i] & s_axis_fifo_last[i] & rf_mc[i];
                s_drop_fifo_wen[i]      <= s_axis_fifo_valid[i] & s_axis_fifo_last[i];
                s_drop_fifo_wdata[i]    <= s_axis_fifo_valid[i] & s_axis_fifo_last[i] & s_axis_fifo_drop_eff[i];
            end
            // 被挡帧计数（放在本 generate 里，不新增 generate 块，免得后面 genblk 编号整体后移）
            cnt#(.WIDTH(32))cnt_rf(.clear(cnt_clear_en),.clk(s_clk),.vld(roce_filt_vld[i]),.step({15'b0,1'b1}),.cnt(roce_filt_cnt[i*32+:32]));
            cnt#(.WIDTH(32))cnt_mc(.clear(cnt_clear_en),.clk(s_clk),.vld(mc_filt_vld[i]),.step({15'b0,1'b1}),.cnt(mc_filt_cnt[i*32+:32]));
        end  
    endgenerate
    // synthesis translate_off
    // 掩码自检：每个字段的分段掩码互不重叠、合起来覆盖 16 位，两值不同的位只出现在「整组比」的那一段
    initial begin
        if ((RV_T_MA | RV_T_MB | RV_T_MD) != 16'hFFFF || (RV_T_MA & RV_T_MB) != 0 || (RV_T_MA & RV_T_MD) != 0
            || (RV_T_MB & RV_T_MD) != 0 || (RV_T_C ^ RV_T_S) != RV_T_MD)
            $fatal(1, "rx_mux_nto1: 字节 12..13 的 tag 掩码不对");
        if ((RV_E_MA | RV_E_MB | RV_E_MD) != 16'hFFFF || (RV_E_MA & RV_E_MB) != 0 || (RV_E_MA & RV_E_MD) != 0
            || (RV_E_MB & RV_E_MD) != 0 || ((RV_E_M ^ RV_E_T) & ~RV_E_MD) != 0)
            $fatal(1, "rx_mux_nto1: 字节 16..17 的掩码不对");
    end
    // synthesis translate_on
    //同步fifo写处理  
    always @(posedge s_clk ) begin
        if(!rst_n)
            s_drop_select <= 1'b0;
        else if(s_drop_fifo_ren[0] & (!s_drop_fifo_ren[1]))
            s_drop_select <= 1'b1;
        else if(s_drop_fifo_ren[1] & (!s_drop_fifo_ren[0]))
            s_drop_select <= 1'b0;
    end

    assign s_drop_fifo_ren[0] = (!s_drop_fifo_empty[0]) & (!s_drop_select);
    assign s_drop_fifo_ren[1] = (!s_drop_fifo_empty[1]) & (s_drop_select | ((!s_drop_fifo_empty[0]) & (!s_drop_select)));

    always @(posedge s_clk ) begin
        if((s_drop_fifo_ren[0] & (!s_drop_fifo_rdata[0])) || (s_drop_fifo_ren[1] & (!s_drop_fifo_rdata[1])))
            s_info_fifo_wen <= 1'b1;
        else 
            s_info_fifo_wen <= 1'b0;

        s_info_fifo_wdata[0] <= s_drop_fifo_ren[0] & (!s_drop_fifo_rdata[0]);
        s_info_fifo_wdata[1] <= s_drop_fifo_ren[1] & (!s_drop_fifo_rdata[1]);
    end

    /*******************************************m_clk******************************************************/
    // 预取：语义等同「showahead FIFO 多 1 拍空→非空延迟」，状态机逻辑一字未改。
    //   * 预取级只在 rst_n（与 DCFIFO 的 aclr 同源）时清，**不随 m_rst_n 清**：改前 m_rst_n 只复位状态机、
    //     DCFIFO 里的条目保留，与数据 FIFO 对齐；若这里随 m_rst_n 清掉 1～2 条，info 就比数据少，合并级从此错帧。
    //   * 状态机在空时发 ren（改前 DCFIFO underflow_checking 忽略）这里同样忽略（info_pf_pop 带 filled[0]）。
    //   * pempty 口径不变：「已知存量 ≥ 7」= DCFIFO rdusedw + 预取级项数（改前只有前者，预取后这 1～2 项要补上）。
    always @(posedge m_clk ) begin
        info_pf_rst_sync <= {info_pf_rst_sync[1:0], ~rst_n};
    end

    always @(posedge m_clk ) begin
        if (info_pf_rst)
            info_pf_filled <= 2'b00;
        else begin
            case (info_pf_filled)
                2'b00: if (info_raw_rd) info_pf_filled <= 2'b01;
                2'b01: begin
                    if (info_raw_rd && !info_pf_pop)      info_pf_filled <= 2'b11;
                    else if (!info_raw_rd && info_pf_pop) info_pf_filled <= 2'b00;
                end
                2'b11: if (info_pf_pop) info_pf_filled <= 2'b01;
                default: info_pf_filled <= 2'b00;
            endcase
        end
    end

    always @(posedge m_clk ) begin
        if (!info_pf_filled[0] || info_pf_pop)
            info_pf_d0 <= info_pf_filled[1] ? info_pf_d1 : info_raw_q;
        if (!info_pf_filled[1])
            info_pf_d1 <= info_raw_q;
    end

    assign m_info_fifo_rdata = info_pf_d0;
    assign m_info_fifo_empty = !info_pf_filled[0];

    always @(posedge m_clk ) begin
        if(({1'b0, m_info_fifo_rcnt} + {8'd0, info_pf_filled[1], info_pf_filled[0] & ~info_pf_filled[1]}) > 10'd6)
            m_info_fifo_pempty <= 1'b0;
        else  
            m_info_fifo_pempty <= 1'b1;
    end

    always @(posedge m_clk ) begin
        if(select==2'b0 && !m_info_fifo_empty && !m_info_fifo_ren)
            m_info_fifo_ren <= 1'b1;
        else if(select==2'b0 && !m_info_fifo_pempty && m_info_fifo_ren && m_info_fifo_rdata != 2'b11)
            m_info_fifo_ren <= 1'b1;
        else if(!m_info_fifo_pempty && m_info_fifo_ren && m_info_fifo_rdata != 2'b11 && |m_axis_last)
            m_info_fifo_ren <= 1'b1;
        else if(fir_info_reg_vld && fir_info_reg==2'b01 && !m_info_fifo_empty && |m_axis_last)
            m_info_fifo_ren <= 1'b1;
        else if(sec_info_reg_vld && !m_info_fifo_empty && |m_axis_last)
            m_info_fifo_ren <= 1'b1;
        else  
            m_info_fifo_ren <= 1'b0;
    end

    always @(posedge m_clk ) begin
        if(!m_rst_n)
            fir_info_reg_vld <= 1'b0;
        else if(fir_info_reg_vld && |m_axis_last)
            fir_info_reg_vld <= 1'b0;
        else if(m_info_fifo_ren & m_info_fifo_rdata[0] & (|select) & m_axis_last==2'b0)
            fir_info_reg_vld <= 1'b1;
    end

    always @(posedge m_clk ) begin
        if(!m_rst_n)
            sec_info_reg_vld <= 1'b0;
        else if(sec_info_reg_vld && |m_axis_last)
            sec_info_reg_vld <= 1'b0;
        else if(m_info_fifo_ren & m_info_fifo_rdata==2'b10 & (|select) & m_axis_last==2'b0)
            sec_info_reg_vld <= 1'b1;
        else if(fir_info_reg_vld & fir_info_reg==2'b11 & (|m_axis_last))
            sec_info_reg_vld <= 1'b1;
        else if(m_info_fifo_ren & m_info_fifo_rdata==2'b11 & ((|m_axis_last) | (select==2'b0)))
            sec_info_reg_vld <= 1'b1;
    end

    always @(posedge m_clk ) begin
        if(!m_rst_n)
            fir_info_reg <= 2'b0;
        else if(m_info_fifo_ren)
            fir_info_reg <= m_info_fifo_rdata;
    end

    // select 的次态单独算出（判断次序与改前两个 always 逐字相同），select 与各片复本同拍装入。
    always @(*) begin
        select_nxt = select;
        if(m_info_fifo_ren & m_info_fifo_rdata[0] & ((|m_axis_last) | (select==2'b0)))
            select_nxt[0] = 1'b1;
        else if(fir_info_reg_vld & (|m_axis_last) & (!sec_info_reg_vld))
            select_nxt[0] = 1'b1;
        else if(m_axis_last[0])
            select_nxt[0] = 1'b0;
        if(m_info_fifo_ren & m_info_fifo_rdata==2'b10 & ((|m_axis_last) | (select==2'b0)))
            select_nxt[1] = 1'b1;
        else if(sec_info_reg_vld & (|m_axis_last))
            select_nxt[1] = 1'b1;
        else if(m_axis_last[1])
            select_nxt[1] = 1'b0;
    end

    always @(posedge m_clk ) begin
        if(!m_rst_n)
            select <= {RCV_NUM{1'b0}};
        else
            select <= select_nxt;
    end

    assign m_axis_fifo_ready[0] = select[0] & mo_tready;
    assign m_axis_fifo_ready[1] = select[1] & mo_tready;

    assign m_axis_last[0]   = m_axis_fifo_ready[0] & m_axis_fifo_valid[0] & m_axis_fifo_last[0];
    assign m_axis_last[1]   = m_axis_fifo_ready[1] & m_axis_fifo_valid[1] & m_axis_fifo_last[1];

    // mo_tvalid 的次态（判断次序与改前逐字相同），mo_tvalid 与各片复本同拍装入。
    always @(*) begin
        mo_tvalid_nxt = mo_tvalid;
        if((m_axis_fifo_ready[0] & m_axis_fifo_valid[0])||(m_axis_fifo_ready[1] & m_axis_fifo_valid[1]))
            mo_tvalid_nxt = 1'b1;
        else if(mo_tvalid & mo_tready)
            mo_tvalid_nxt = 1'b0;
    end

    always @(posedge m_clk ) begin
        if(!m_rst_n)
            mo_tvalid <= 1'b0;
        else
            mo_tvalid <= mo_tvalid_nxt;
    end

    // 控制字段（keep / last）只在第 0 片，用第 0 片的 ready / valid，与改前相同。
    always @(posedge m_clk ) begin
        if(m_axis_fifo_ready[0] & m_axis_fifo_valid[0])begin 
            mo_tkeep     <= m_axis_fifo_keep[0];
            mo_tlast     <= m_axis_fifo_last[0];
        end else if(m_axis_fifo_ready[1] & m_axis_fifo_valid[1])begin 
            mo_tkeep     <= m_axis_fifo_keep[1];
            mo_tlast     <= m_axis_fifo_last[1];
        end 
    end

    assign osl_sel[0]       = select;
    assign osl_mo_tvalid[0] = mo_tvalid;
    assign mo_tready        = osl_mo_tready[0];

    generate
        for (genvar k = 0; k < OSL; k = k + 1) begin : g_osl
            if (k > 0) begin : g_dup
                // 控制寄存器复本：与第 0 片同拍装同一个次态；dont_merge 防综合把它们并回一个。
                (* dont_merge *) reg [RCV_NUM-1:0] sel_c;
                (* dont_merge *) reg               mo_tvalid_c;
                always @(posedge m_clk ) begin
                    if(!m_rst_n) begin
                        sel_c       <= {RCV_NUM{1'b0}};
                        mo_tvalid_c <= 1'b0;
                    end else begin
                        sel_c       <= select_nxt;
                        mo_tvalid_c <= mo_tvalid_nxt;
                    end
                end
                assign osl_sel[k]       = sel_c;
                assign osl_mo_tvalid[k] = mo_tvalid_c;
            end

            for (genvar i = 0; i < RCV_NUM; i = i + 1) begin : g_rdy
                assign osl_rdy[k][i] = osl_sel[k][i] & osl_mo_tready[k];
            end

            // mo 数据片：装载条件与改前相同，只是 ready / valid 取本片的复本。
            reg [OSW-1:0] mo_d;
            always @(posedge m_clk ) begin
                if(osl_rdy[k][0] & osl_vld[k][0])
                    mo_d <= osl_dat[k][0*OSW +: OSW];
                else if(osl_rdy[k][1] & osl_vld[k][1])
                    mo_d <= osl_dat[k][1*OSW +: OSW];
            end
            assign mo_tdata[k*OSW +: OSW] = mo_d;

            wire osl_m_tvalid, osl_m_tlast;
            wire [KEEP_W-1:0] osl_m_tuser;
            axi_stream_register_slice #(
                .TDATA_W                    (OSW                    ),
                .TKEEP_W                    (1                      ),
                .TID_W                      (1                      ),
                .TDEST_W                    (1                      ),
                .TUSER_W                    (KEEP_W                 ),
                .MODE                       ("full"                 )
            ) u_m_out_slice (
                .s_axis_tvalid              (osl_mo_tvalid[k]       ),
                .s_axis_tdata               (mo_d                   ),
                .s_axis_tkeep               (1'b1                   ),
                .s_axis_tlast               ((k == 0) ? mo_tlast : 1'b0),
                .s_axis_tid                 (1'b0                   ),
                .s_axis_tdest               (1'b0                   ),
                .s_axis_tuser               ((k == 0) ? mo_tkeep : {KEEP_W{1'b0}}),
                .s_axis_tready              (osl_mo_tready[k]       ),
                .m_axis_tvalid              (osl_m_tvalid           ),
                .m_axis_tdata               (m_axis_rx_tdata[k*OSW +: OSW]),
                .m_axis_tkeep               (                       ),
                .m_axis_tlast               (osl_m_tlast            ),
                .m_axis_tid                 (                       ),
                .m_axis_tdest               (                       ),
                .m_axis_tuser               (osl_m_tuser            ),
                .m_axis_tready              (m_axis_rx_tready       ),
                .aclk                       (m_clk                  ),
                .aresetn                    (m_rst_n                )
            );
            if (k == 0) begin : g_ctl
                assign m_axis_rx_tvalid = osl_m_tvalid;
                assign m_axis_rx_tlast  = osl_m_tlast;
                assign m_axis_rx_tkeep  = osl_m_tuser;
            end
        end
    endgenerate
/**********************************************************************************************/

    always @(posedge s_clk ) begin
        eth_fcs_err_vld[0]        <= s_axis_rx_tvalid[0] & s_axis_rx_tlast[0] & s_axis_rx_tuser[0*4+2] ;
        eth_fcs_err_vld[1]        <= s_axis_rx_tvalid[1] & s_axis_rx_tlast[1] & s_axis_rx_tuser[1*4+2] ;
        eth_mfmd_err_vld[0]       <= s_axis_rx_tvalid[0] & s_axis_rx_tlast[0] & s_axis_rx_tuser[0*4+:3] == 3'b101;
        eth_mfmd_err_vld[1]       <= s_axis_rx_tvalid[1] & s_axis_rx_tlast[1] & s_axis_rx_tuser[1*4+:3] == 3'b101;
        eth_under_over_err_vld[0] <= s_axis_rx_tvalid[0] & s_axis_rx_tlast[0] & s_axis_rx_tuser[0*4+:3] == 3'b110;
        eth_under_over_err_vld[1] <= s_axis_rx_tvalid[1] & s_axis_rx_tlast[1] & s_axis_rx_tuser[1*4+:3] == 3'b110;
        eth_plen_err_vld[0]       <= s_axis_rx_tvalid[0] & s_axis_rx_tlast[0] & s_axis_rx_tuser[0*4+:3] == 3'b111;
        eth_plen_err_vld[1]       <= s_axis_rx_tvalid[1] & s_axis_rx_tlast[1] & s_axis_rx_tuser[1*4+:3] == 3'b111;
        // 被挡的 RoCE 帧不计在这里（单独计 roce_filt_cnt），这里仍是「FIFO 满 / MAC 错误位」的整帧丢弃
        eth_fifo_full_err_vld[0]  <= s_axis_fifo_valid[0] & s_axis_fifo_last[0] & s_axis_fifo_drop_eff[0] & (!rf_blk[0]);
        eth_fifo_full_err_vld[1]  <= s_axis_fifo_valid[1] & s_axis_fifo_last[1] & s_axis_fifo_drop_eff[1] & (!rf_blk[1]);
    end

    cnt#(.WIDTH(32))cnt_u00(.clear(cnt_clear_en),.clk(s_clk),.vld(eth_fcs_err_vld[0]),.step({15'b0,1'b1}),.cnt(eth_fcs_err_cnt[0*32+:32]));
    cnt#(.WIDTH(32))cnt_u01(.clear(cnt_clear_en),.clk(s_clk),.vld(eth_fcs_err_vld[1]),.step({15'b0,1'b1}),.cnt(eth_fcs_err_cnt[1*32+:32]));
    cnt#(.WIDTH(32))cnt_u02(.clear(cnt_clear_en),.clk(s_clk),.vld(eth_mfmd_err_vld[0]),.step({15'b0,1'b1}),.cnt(eth_mfmd_err_cnt[0*32+:32]));
    cnt#(.WIDTH(32))cnt_u03(.clear(cnt_clear_en),.clk(s_clk),.vld(eth_mfmd_err_vld[1]),.step({15'b0,1'b1}),.cnt(eth_mfmd_err_cnt[1*32+:32]));
    cnt#(.WIDTH(32))cnt_u04(.clear(cnt_clear_en),.clk(s_clk),.vld(eth_under_over_err_vld[0]),.step({15'b0,1'b1}),.cnt(eth_under_over_err_cnt[0*32+:32]));
    cnt#(.WIDTH(32))cnt_u05(.clear(cnt_clear_en),.clk(s_clk),.vld(eth_under_over_err_vld[1]),.step({15'b0,1'b1}),.cnt(eth_under_over_err_cnt[1*32+:32]));
    cnt#(.WIDTH(32))cnt_u06(.clear(cnt_clear_en),.clk(s_clk),.vld(eth_plen_err_vld[0]),.step({15'b0,1'b1}),.cnt(eth_plen_err_cnt[0*32+:32]));
    cnt#(.WIDTH(32))cnt_u07(.clear(cnt_clear_en),.clk(s_clk),.vld(eth_plen_err_vld[1]),.step({15'b0,1'b1}),.cnt(eth_plen_err_cnt[1*32+:32]));
    cnt#(.WIDTH(32))cnt_u08(.clear(cnt_clear_en),.clk(s_clk),.vld(eth_fifo_full_err_vld[0]),.step({15'b0,1'b1}),.cnt(eth_fifo_full_err_cnt[0*32+:32]));
    cnt#(.WIDTH(32))cnt_u09(.clear(cnt_clear_en),.clk(s_clk),.vld(eth_fifo_full_err_vld[1]),.step({15'b0,1'b1}),.cnt(eth_fifo_full_err_cnt[1*32+:32]));

    generate
        for(genvar i=0 ; i<RCV_NUM ; i=i+1)begin
            axis_fifo #(
                .CLOCKING_MODE              ("DCFIFO"               ),
                .FIFO_TYPE                  ("M20K"                 ),
                .PACKET_FIFO                ("TRUE"                 ),
                .FIFO_DEPTH                 (512                    ),
                .TDATA_WIDTH                (DATA_W                 ),
                .TUSER_WIDTH                (0                      ),
                .ALMOST_EMPTY               (4                      ),
                .ALMOST_AFULL               (360                    ),
                .DROP_EN                    (1                      ),//不等于0 表示：PACKET_FIFO="true"时s_axis_drop会置1，置1时fifo满时会自动丢包 
                                                                      //等于0 表示：s_axis_drop不会置1，一直为0，fifo满时向后反压
                .KEEP_EN                    ("OFF"                  ),//"ON"时 keep有效，off时emty有效
                // B6419：B6418 pld_clkout 全局最差 −0.350 在这里：RAM 输出的 tlast 位 → eop_pop → u1_eop_fifo
                // 读指针（M20K 无输出寄存器，uTco 大）。打一拍弹出（配合 axis_fifo 的 eop_hold 防护）。
                .EOP_POP_DELAY              (1                      ),
                // B0131：寄存读口。B0130 pld_clkout 289 个违例端点在这两个 FIFO 的 M20K 未寄存输出 →
                // u_out_slice 数据寄存器：0 级逻辑、距离只有 9 格，数据延迟 1.78 ns 里 M20K uTco 约 1.33 ns，
                // 再加 M20K 时钟比 LAB 晚到约 0.24 ns 的偏斜，500 MHz 下结构性擦边（B0129 能过只是余量小）。
                // RD_PIPE=1 后 RAM 输出先进寄存器，m_axis_tready 不再进 RAM 读地址。帧顺序与丢帧不变，多 3 拍延迟。
                .RD_PIPE                    (1                      )
            )axis_fifo_u(   
                .s_axis_tvalid              (s_axis_fifo_valid[i]   ),
                .s_axis_tready              (s_axis_fifo_ready[i]   ),
                .s_axis_tdata               (s_axis_fifo_data[i]    ),
                .s_axis_temty               (s_axis_fifo_keep[i]    ),
                .s_axis_tkeep               (                       ),
                .s_axis_tlast               (s_axis_fifo_last[i]    ),
                .s_axis_tuser               (                       ),
                .s_axis_pfull               (                       ),
                .s_axis_drop                (s_axis_fifo_drop_eff[i]),
                .m_axis_tvalid              (fifo_q_valid[i]        ),
                .m_axis_tready              (fifo_q_ready[i]        ),
                .m_axis_tdata               (fifo_q_data[i]         ),
                .m_axis_temty               (fifo_q_keep[i]         ),
                .m_axis_tkeep               (                       ),
                .m_axis_tlast               (fifo_q_last[i]         ),
                .m_axis_tuser               (                       ),
                .ram_full                   (axis_fifo_ram_full[i]  ),
                .ram_empty                  (axis_fifo_ram_empty[i] ),
                .eop_empty                  (axis_fifo_eop_empty[i] ),
                .s_aresetn                  (rst_n                  ),
                .s_clk                      (s_clk                  ),
                .m_clk                      (m_clk                  )
            );

            // 每路出口 slice 按位切 OSL 片；第 0 片的 valid / last / keep / s_ready 作控制（与改前同一个 slice 的口径），
            // 第 k 片的 m_ready 取本片 select 复本 & 本片 mo_tready，数值与第 0 片逐拍相同，filled 状态逐拍相同。
            for (genvar k = 0; k < OSL; k = k + 1) begin : g_lane_osl
                wire                osl_s_ready, osl_m_last;
                wire [KEEP_W-1:0]   osl_m_user;
                axi_stream_register_slice #(
                    .TDATA_W                    (OSW                    ),
                    .TID_W                      (1                      ),
                    .TDEST_W                    (1                      ),
                    .TUSER_W                    (KEEP_W                 ),
                    .MODE                       ("full"                 )
                ) u_out_slice (
                    .s_axis_tvalid              (fifo_q_valid[i]        ),
                    .s_axis_tdata               (fifo_q_data[i][k*OSW +: OSW]),
                    .s_axis_tkeep               (                       ),
                    .s_axis_tlast               ((k == 0) ? fifo_q_last[i] : 1'b0),
                    .s_axis_tid                 (1'b0                   ),
                    .s_axis_tdest               (1'b0                   ),
                    .s_axis_tuser               ((k == 0) ? fifo_q_keep[i] : {KEEP_W{1'b0}}),
                    .s_axis_tready              (osl_s_ready            ),
                    .m_axis_tvalid              (osl_vld[k][i]          ),
                    .m_axis_tdata               (osl_dat[k][i*OSW +: OSW]),
                    .m_axis_tkeep               (                       ),
                    .m_axis_tlast               (osl_m_last             ),
                    .m_axis_tid                 (                       ),
                    .m_axis_tdest               (                       ),
                    .m_axis_tuser               (osl_m_user             ),
                    .m_axis_tready              (osl_rdy[k][i]          ),
                    .aclk                       (m_clk                  ),
                    .aresetn                    (m_rst_n                )
                );
                assign m_axis_fifo_data[i][k*OSW +: OSW] = osl_dat[k][i*OSW +: OSW];
                if (k == 0) begin : g_ctl
                    assign fifo_q_ready[i]      = osl_s_ready;
                    assign m_axis_fifo_valid[i] = osl_vld[0][i];
                    assign m_axis_fifo_last[i]  = osl_m_last;
                    assign m_axis_fifo_keep[i]  = osl_m_user;
                end
            end

            sfifo  #(
                .ALMOST_EMPTY               (6                      ),
                .ALMOST_AFULL               (120                    ),
                .FIFO_TYPE                  ("MLAB"                 ),
                .SHOWAHEAD                  ("ON"                   ),
                .DEPTH                      (128                    ),
                .WIDTH                      (1                      )
            ) u2_drop_fifo(  
                .aclr                       (~rst_n                 ),
                .clock                      (s_clk                  ),
                .wrreq                      (s_drop_fifo_wen[i]     ),
                .data                       (s_drop_fifo_wdata[i]   ),
                .almost_full                (                       ),
                .full                       (s_drop_fifo_afull[i]   ),
                .rdreq                      (s_drop_fifo_ren[i]     ),
                .q                          (s_drop_fifo_rdata[i]   ),
                .empty                      (s_drop_fifo_empty[i]   ),
                .almost_empty               (s_drop_fifo_pempty[i]  ),
                .usedw                      (                       )
            );
        end 
    endgenerate

    dfifo #(
        .FIFO_TYPE                          ("MLAB"             ),
        .SHOWAHEAD                          ("ON"               ),
        .PACKET_FIFO                        ("NO"               ),
        .FULLTHRESHOLD                      (1000               ),
        .DEPTH                              (1024               ),
        .WIDTH                              (2                  )
    )u0_data_fifo(
        .aclr                               (~rst_n             ),
        .wrclk                              (s_clk              ),
        .wrreq                              (s_info_fifo_wen    ),
        .data                               (s_info_fifo_wdata  ),
        .wrpfull                            (s_info_fifo_afull  ),
        .wrusedw                            (),
        .rdclk                              (m_clk              ),
        .rdreq                              (info_raw_rd        ),
        .q                                  (info_raw_q         ),
        .rdempty                            (info_raw_empty     ),
        .rdusedw                            (m_info_fifo_rcnt   )
    );

endmodule
