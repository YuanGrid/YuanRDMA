`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// Company: 
// Engineer: 
// 
// Create Date: 2025/03/31 16:28:41
// Design Name: 
// Module Name: rx_pkt_rcv_top
// Project Name: 
// Target Devices: 
// Tool Versions: 
// Description: 
// 
// Dependencies: 
// 
// Revision:
// Revision 0.01 - File Created
// Additional Comments:
//
// B6462（2026-11-21）：删除全部测试仪功能，只保留真实的收包通路。
//   删除：u1_rx_pkt_pkg_inst / u2_rx_pkt_pkg_inst（rx_pkt_pkg：报文过滤 + 延迟/抖动/
//         字节统计 + 流缓存）、u4_reg_inst（packet_adapter_register：那套寄存器的 case 表）、
//         以及两路统计的 sum/max/min 合并逻辑。
//   保留：u3_rx_mux_nto1（两个 MAC 口 → 单路的真收包通路）与它的以太网错误计数。
//   现状：s_axis_rx0/1 → rx_mux_nto1 → m_axis_rx_*。
//
// AVM 从设备：原来的 packet_adapter_register 是这个 BAR（user_avm[3]）唯一的应答方，
//   avm_config 对 user_avm_wait 没有超时保护，直接删掉会让该 BAR 的总线访问永久挂住。
//   所以这里保留一个 avm_register 作为空寄存器文件：正常握手、读回恒 0、写丢弃。
//   寄存器地址空间仍在（不越界、不报错），只是不再有功能。
//
// （2026-12-01）：RoCEv2 数据面帧不进 QDMA（判据与实现见 rx_mux_nto1.sv）。空寄存器文件改成 4 个寄存器
//   （slot 0x0140_0000 内偏移，axil_aclk 域；未列出的地址仍读 0、写丢）：
//     0x000  bit0 过滤使能，复位 1（FPGA 重配 / 软复位后自动打开）；写 0 放行全部帧（eth0 上抓 RoCE 调试用）
//     0x004  lane0 被挡帧数（mac_clk 计数器直接跨域读，与 system_config 的调试计数同一口径，偶有撕裂读）
//     0x008  lane1 被挡帧数
//     0x00C  标识 0x52464C01（"RFL" + 版本 1）：读到 0 说明镜像没有这个功能
//   使能进 mac_clk 前两级同步。system_config 0x0F0/0x0F4 的 eth_fifo_full_err_cnt 随之改为不含被挡帧（FIFO 满 / MAC 错误位）。
//
// 2026-12-01：MAC Control 帧（EtherType 0x8808：802.3x PAUSE、PFC 及其它 opcode）也不进 QDMA（判据与实现见 rx_mux_nto1.sv）。
//   停发 / PFC 控制器用的是 F-tile 的 o_rx_pause / o_rx_pfc（rx_pfc[8:0]），不经过本模块，挡帧不影响它们。
//     0x000  bit0 RoCE 过滤使能（复位 1）；bit1 MC_PASS（复位 0 = 挡 MAC Control；写 1 放行，eth0 上抓 pause 调试用）。
//            bit1 取「放行」语义，是为了让只会整字写 0 / 1 的老脚本（roce_rx_filter.sh on/off）不会顺手把 MAC Control 过滤关掉。
//     0x00C  标识升为 0x52464C02（版本 2 = 有 MAC Control 过滤）；脚本按高 24 位 0x52464C 判断有无过滤、按低 8 位 ≥ 2 判断有无本节功能。
//     0x010  lane0 被挡的 MAC Control 帧数   0x014  lane1（口径同 0x004 / 0x008，与 RoCE 被挡数分开计）
//
// 2026-12-02：带 tag 的 MAC Control 帧也不进 QDMA——单层 0x8100 / 0x88A8 后接 0x8808，或双层（外 0x8100 / 0x88A8、
//   内 0x8100）后接 0x8808（判据与实现见 rx_mux_nto1.sv）。计数并进 0x010 / 0x014，MC_PASS 同样放行它们。
//     0x00C  标识升为 0x52464C03（版本 3）；脚本按低 8 位 ≥ 3 判断「带 tag 的也挡」。
//
// 2026-12-03 起：单层 C-tag（0x8100）的 RoCE 数据帧也不进 QDMA（RoCE 引擎经 roce_vlan_rx 剥 tag 后收它们；
//   判据与实现见 rx_mux_nto1.sv）。计数并进 0x004 / 0x008。使能 = 0x000 bit0 & REG_VLAN_CTRL.RX_EN（新输入 vlan_rx_en，
//   roce_top 的 core_clk 域准静态寄存器，这里两级同步后与 bit0 相与再寄存一拍）：RX_EN = 0 时引擎不收带 tag 的帧，这里也放行。
//     0x00C  标识升为 0x52464C04（版本 4）；脚本按低 8 位 ≥ 4 判断「带 tag 的 RoCE 也挡」。
//////////////////////////////////////////////////////////////////////////////////  

module rx_pkt_rcv_top#(
    parameter                       DATA_W      = 1024,
    parameter                       FLOW_NUM    = 10240,
    parameter                       STREAM_ID_W = 13
)
(
    input   [27:0]                  s_avm_addr ,
    input                           s_avm_read ,
    input                           s_avm_write,
    input   [31:0]                  s_avm_wdat ,
    output                          s_avm_wait ,
    output  [31:0]                  s_avm_rdat ,
    output                          s_avm_rvld ,
    output  [1:0]                   s_avm_rspo ,
    output                          s_avm_wrsp ,
    input                           s_axis_rx0_tvalid,
    input   [DATA_W-1:0]            s_axis_rx0_tdata,
    input   [$clog2(DATA_W/8)-1:0]  s_axis_rx0_tkeep,
    input                           s_axis_rx0_tlast,
    input   [3-1:0]                 s_axis_rx0_tuser_err,
    input   [64-1:0]                s_axis_rx0_ttime,
    input                           s_axis_rx1_tvalid,
    input   [DATA_W-1:0]            s_axis_rx1_tdata,
    input   [$clog2(DATA_W/8)-1:0]  s_axis_rx1_tkeep,
    input                           s_axis_rx1_tlast,
    input   [3-1:0]                 s_axis_rx1_tuser_err,
    input   [64-1:0]                s_axis_rx1_ttime,
    output                          m_axis_rx_tvalid,
    output  [DATA_W-1:0]            m_axis_rx_tdata,
    output  [$clog2(DATA_W/8)-1:0]  m_axis_rx_tkeep,
    output                          m_axis_rx_tlast,
    input                           m_axis_rx_tready,  
    output                          timestamp_delay_type  ,
    input                           cnt_clear_en          , 
    output  [63:0]                  eth_fcs_err_cnt       , 
    output  [63:0]                  eth_mfmd_err_cnt      , 
    output  [63:0]                  eth_under_over_err_cnt, 
    output  [63:0]                  eth_plen_err_cnt      , 
    output  [63:0]                  eth_fifo_full_err_cnt , 
    input                           link_up0,
    input                           vlan_rx_en,          // REG_VLAN_CTRL.RX_EN（roce_top，core_clk 域准静态）
    input                           mac_rstn,
    input                           axil_rstn,
    input                           pcie_rstn,
    input   [63:0]                  time_stamp, 
    input                           axis_aclk,
    input                           axil_aclk,
    input                           mac_clk
);

    // ---------------------------------------------------------------- 寄存器文件
    localparam [31:0]   RX_FILT_ID     = 32'h52464C04;     // 版本 2（加 MAC Control 过滤）；版本 3（带 tag 的 0x8808 也挡）；版本 4（单层 C-tag 的 RoCE 也挡）
    wire                reg_en         ;
    wire                reg_we         ;
    wire [27:0]         reg_addr       ;
    wire [31:0]         reg_din        ;
    reg  [31:0]         reg_dout       ;
    reg                 roce_filt_en_cfg;        // axil_aclk 域
    reg                 mc_pass_cfg; // axil_aclk 域：1 = MAC Control 帧放行（复位 0 = 挡）
    wire [63:0]         roce_filt_cnt  ;         // mac_clk 域，{lane1, lane0}
    wire [63:0]         mc_filt_cnt    ;         // mac_clk 域，{lane1, lane0}：被挡的 MAC Control 帧数

    avm_register #(
        .ADDR_W                     (28                     ),
        .DATA_W                     (32                     )
    ) u_avm_reg (
        .avm_addr                   (s_avm_addr             ),
        .avm_read                   (s_avm_read             ),
        .avm_write                  (s_avm_write            ),
        .avm_wdat                   (s_avm_wdat             ),
        .avm_wait                   (s_avm_wait             ),
        .avm_rdat                   (s_avm_rdat             ),
        .avm_rvld                   (s_avm_rvld             ),
        .avm_rspo                   (s_avm_rspo             ),
        .avm_wrsp                   (s_avm_wrsp             ),
        .reg_en                     (reg_en                 ),
        .reg_we                     (reg_we                 ),
        .reg_addr                   (reg_addr               ),
        .reg_din                    (reg_din                ),
        .reg_dout                   (reg_dout               ),
        .clk                        (axil_aclk              ),
        .rst_n                      (axil_rstn              )
    );

    always @(posedge axil_aclk) begin
        if (!axil_rstn) begin
            roce_filt_en_cfg <= 1'b1;
            mc_pass_cfg      <= 1'b0;
        end else if (reg_we && reg_addr[11:0] == 12'h000) begin
            roce_filt_en_cfg <= reg_din[0];
            mc_pass_cfg      <= reg_din[1];
        end
    end

    // 读数据寄存一拍（avm_register 在 reg_en 后第 2 拍取 reg_dout），跨域的计数器只进这一个寄存器
    always @(posedge axil_aclk) begin
        case (reg_addr[11:0])
            12'h000: reg_dout <= {30'd0, mc_pass_cfg, roce_filt_en_cfg};
            12'h004: reg_dout <= roce_filt_cnt[31:0];
            12'h008: reg_dout <= roce_filt_cnt[63:32];
            12'h00C: reg_dout <= RX_FILT_ID;
            12'h010: reg_dout <= mc_filt_cnt[31:0];
            12'h014: reg_dout <= mc_filt_cnt[63:32];
            default: reg_dout <= 32'd0;
        endcase
    end

    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    reg     [1:0]       roce_filt_en_sync;
    always @(posedge mac_clk) roce_filt_en_sync <= {roce_filt_en_sync[0], roce_filt_en_cfg};
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    reg     [1:0]       mc_filt_en_sync; // MAC Control 过滤使能 = ~MC_PASS，同样两级同步（准静态）
    always @(posedge mac_clk) mc_filt_en_sync <= {mc_filt_en_sync[0], ~mc_pass_cfg};
    (* altera_attribute = "-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *)
    reg     [1:0]       vlan_rx_en_sync;         // REG_VLAN_CTRL.RX_EN 两级同步（准静态）
    always @(posedge mac_clk) vlan_rx_en_sync <= {vlan_rx_en_sync[0], vlan_rx_en};
    reg                 roce_vfilt_en;           // 带 tag 的 RoCE 过滤使能 = bit0 & RX_EN，寄存后进 rx_mux_nto1 A 级第 2 级 LUT
    always @(posedge mac_clk) roce_vfilt_en <= roce_filt_en_sync[1] & vlan_rx_en_sync[1];

    // ---------------------------------------------------------------- 收包合并
    // 唯一的收包通路：两个 MAC 口的 AXIS 合并成一路。
    rx_mux_nto1#
    (
        .RCV_NUM                    (2                      ),
        .DATA_W                     (1024                   )
    )
    u3_rx_mux_nto1
    (    
        .s_clk                      (mac_clk        ),
        .m_clk                      (axis_aclk      ),
        .rst_n                      (mac_rstn   ),
        .m_rst_n                    (pcie_rstn   ),
        .s_axis_rx_tvalid           ({s_axis_rx1_tvalid,s_axis_rx0_tvalid}),
        .s_axis_rx_tdata            ({s_axis_rx1_tdata,s_axis_rx0_tdata}),
        .s_axis_rx_tkeep            ({s_axis_rx1_tkeep,s_axis_rx0_tkeep}),
        .s_axis_rx_tlast            ({s_axis_rx1_tlast,s_axis_rx0_tlast}),
        // rx_mux_nto1 每路吃 4 位 tuser：[3:2] 非 0 整帧丢、[2] 计 FCS 错、[2:0] 分类计数。原来由 rx_pkt_pkg 给
        // {过滤丢弃, fcs, err[1:0]}；B6462 删掉它之后两路 3 位直接拼成 6 位接 8 位口，位全错开：路 1 的 FCS 位落到
        // 路 0 的 bit3 / 路 1 看到恒 0（路 1 FCS 错帧照送、路 1 计数恒 0），路 0 的丢弃还带上路 1 的 err[0]（误丢好帧）。
        // 现在每路高位补 0，过滤丢弃位已随 rx_pkt_pkg 删除（台子 test/sim/rx_rcv_tuser）。
        // RoCE 数据面过滤在 rx_mux_nto1 内部按帧头判、走 roce_filt_en，不占这里的 tuser 位。
        .s_axis_rx_tuser            ({1'b0,s_axis_rx1_tuser_err,1'b0,s_axis_rx0_tuser_err}),
        .m_axis_rx_tvalid           (m_axis_rx_tvalid       ),
        .m_axis_rx_tdata            (m_axis_rx_tdata        ),
        .m_axis_rx_tkeep            (m_axis_rx_tkeep        ),
        .m_axis_rx_tlast            (m_axis_rx_tlast        ),
        .m_axis_rx_tready           (m_axis_rx_tready       ),
        .cnt_clear_en               (cnt_clear_en           ),
        .eth_fcs_err_cnt            (eth_fcs_err_cnt        ),
        .eth_mfmd_err_cnt           (eth_mfmd_err_cnt       ),
        .eth_under_over_err_cnt     (eth_under_over_err_cnt ),
        .eth_plen_err_cnt           (eth_plen_err_cnt       ),
        .eth_fifo_full_err_cnt      (eth_fifo_full_err_cnt  ),
        .roce_filt_en               (roce_filt_en_sync[1]   ),
        .roce_vfilt_en              (roce_vfilt_en          ),
        .roce_filt_cnt              (roce_filt_cnt          ),
        .mc_filt_en                 (mc_filt_en_sync[1]     ),
        .mc_filt_cnt                (mc_filt_cnt            )
    );

    // timestamp_delay_type 原本由 packet_adapter_register 驱动（测试仪的时间戳延迟补偿）。
    // 功能删除后恒 0 = 不插值/不补偿，时间戳按原值透传。
    assign timestamp_delay_type = 1'b0;

endmodule
