// (C) 2001-2025 Altera Corporation. All rights reserved.
// Your use of Altera Corporation's design tools, logic functions and other 
// software and tools, and its AMPP partner logic functions, and any output 
// files from any of the foregoing (including device programming or simulation 
// files), and any associated documentation or information are expressly subject 
// to the terms and conditions of the Altera Program License Subscription 
// Agreement, Altera IP License Agreement, or other applicable 
// license agreement, including, without limitation, that your use is for the 
// sole purpose of programming logic devices manufactured by Altera and sold by 
// Altera or its authorized distributors.  Please refer to the applicable 
// agreement for further details.
// synopsys translate_off
`timescale 1 ps / 1 ps
// synopsys translate_on
`default_nettype none
module  axis_fifo #(
    parameter   CLOCKING_MODE                   = "SCFIFO",
    parameter   FIFO_TYPE                       = "M20K",
    parameter   PACKET_FIFO                     = "false",
    parameter   FIFO_DEPTH                      = 512,
    parameter   TDATA_WIDTH                     = 512,
    parameter   TUSER_WIDTH                     = 31,
    parameter   ALMOST_EMPTY                    = 1,
    parameter   ALMOST_AFULL                    = 360,
    parameter   DROP_EN                         = 1,//不等于0 表示：PACKET_FIFO="true"时s_axis_drop会置1，置1时fifo满时会自动丢包 
                                                    //等于0 表示：s_axis_drop不会置1，一直为0，fifo满时向后反压                                                      
    parameter   KEEP_EN                         = "ON", //"ON"时 keep有效，off时emty有效
    // eop FIFO 弹出时机：0 = 与数据同拍组合弹出（原行为）；
    // 1 = 寄存一拍再弹出，用于断开 "RAM 输出(tlast) -> eop FIFO 读指针" 的组合路径。
    parameter   EOP_POP_DELAY                   = 0,
    // 读口结构：0 = 原结构（读地址按 m_axis_tready 组合前瞻，数据直接取 RAM 的未寄存输出）；
    // 1 = 寄存读口：RAM 输出先进一级无复位无使能的寄存器（可吸进 M20K 输出寄存器），读地址直接来自寄存器，
    //     按信用预取到 4 深输出 FIFO，m_axis_* 全部来自输出寄存器，m_axis_tready 只碰输出 FIFO。
    //     只预取「已提交」的数据：DCFIFO 用帧尾提交的写指针（ram_waddr_cdc 本来就只在帧尾更新），
    //     SCFIFO 包模式用 last_waddr（最后一个完整帧的结尾），所以不需要原结构里的 eop 门控。
    //     数据流（逐帧、逐拍、丢帧）与 0 相同，只多 3 拍固定延迟。
    parameter   RD_PIPE                         = 0
)
(   
    input   wire                                s_axis_tvalid,
    output  wire                                s_axis_tready,
    input   wire    [TDATA_WIDTH-1:0]           s_axis_tdata,
    input   wire    [$clog2(TDATA_WIDTH/8)-1:0] s_axis_temty,
    input   wire    [TDATA_WIDTH/8-1:0]         s_axis_tkeep,
    input   wire                                s_axis_tlast,
    input   wire    [TUSER_WIDTH-1:0]           s_axis_tuser,
    output  wire                                s_axis_pfull,
    input   wire                                s_axis_drop,
    output  wire                                m_axis_tvalid,
    input   wire                                m_axis_tready,
    output  wire    [TDATA_WIDTH-1:0]           m_axis_tdata,
    output  wire    [$clog2(TDATA_WIDTH/8)-1:0] m_axis_temty,
    output  wire    [TDATA_WIDTH/8-1:0]         m_axis_tkeep,
    output  wire                                m_axis_tlast,
    output  wire    [TUSER_WIDTH-1:0]           m_axis_tuser,
    output  reg                                 ram_full,
    output  wire                                ram_empty,
    output  wire                                eop_empty,
    output  wire                                eop_pempty,
    input   wire                                s_aresetn,
    input   wire                                s_clk,
    input   wire                                m_clk
);
    localparam      REAL_FIFO_TYPE              = FIFO_TYPE == "M20K" ? "RAM_BLOCK_TYPE=M20K" :
                                                FIFO_TYPE == "MLAB" ? "RAM_BLOCK_TYPE=MLAB" : "";
    localparam      REAL_EMTY                   = $clog2(TDATA_WIDTH/8);
    localparam      REAL_WIDTH                  = TDATA_WIDTH+REAL_EMTY+TUSER_WIDTH+1;
    localparam      ADDR_WTH                    = $clog2(FIFO_DEPTH);
    localparam      REAL_DROP_EN                = (PACKET_FIFO=="TRUE" || PACKET_FIFO=="true") ? DROP_EN : 1'b0 ;

    wire                                        ram_wen; 
    reg             [ADDR_WTH-1:0]              ram_waddr;
    wire            [REAL_WIDTH-1:0]            ram_wdata;
    wire                                        ram_ren;
    wire            [ADDR_WTH-1:0]              ram_raddr;
    reg             [ADDR_WTH-1:0]              ram_raddr_reg;
    wire            [REAL_WIDTH-1:0]            ram_rdata;
    wire                                        ram_drop;
    reg                                         ram_full_reg;
    reg                                         ram_pfull;
    reg             [ADDR_WTH-1:0]              last_waddr;
    reg             [ADDR_WTH-1:0]              ram_raddr_cdc;
    reg             [ADDR_WTH-1:0]              ram_waddr_cdc;
    wire                                        eop_flag;
    wire                                        eop_hold;   // EOP_POP_DELAY=1 时：上一拍的 eop 弹出尚未落到 eop FIFO
    reg                                         ram_ren_d1;
    wire            [$clog2(TDATA_WIDTH/8)-1:0] s_ram_temty;
    reg             [$clog2(TDATA_WIDTH/8)-1:0] m_ram_temty;
   
    //write
    assign s_axis_pfull = ram_pfull;
    assign s_axis_tready= ~ram_full;
    assign ram_wen      = s_axis_tvalid;
    always @(posedge s_clk ) begin
        if(!s_aresetn)
            ram_waddr <= {ADDR_WTH{1'b0}};
        else if(ram_wen & ram_drop)
            ram_waddr <=  last_waddr;
        else if(ram_wen & (~ram_full) & REAL_DROP_EN==0)
            ram_waddr <= ram_waddr + 1'b1;
        else if(ram_wen & (~ram_full) & (~ram_drop) & REAL_DROP_EN!=0)
            ram_waddr <= ram_waddr + 1'b1;
    end

    always @(posedge s_clk) begin
        if(!s_aresetn)
            last_waddr <= {ADDR_WTH{1'b0}};
        else if(ram_wen & (~ram_full) & s_axis_tlast & (!ram_drop))
            last_waddr <= ram_waddr+1'b1;
    end

    always @(posedge s_clk ) begin
        if(ram_waddr > ram_raddr_cdc & ram_waddr > ram_raddr_cdc+FIFO_DEPTH-6)
            ram_full <= 1'b1;
        else if(ram_waddr < ram_raddr_cdc & ram_waddr+6 > ram_raddr_cdc)
            ram_full <= 1'b1;
        else  
            ram_full <= 1'b0;
        ram_full_reg <= ram_full;
    end

    always @(posedge s_clk ) begin
        if(ram_waddr > ram_raddr_cdc & ram_waddr > ram_raddr_cdc+ALMOST_AFULL)
            ram_pfull <= 1'b1;
        else if(ram_waddr < ram_raddr_cdc & ram_waddr+FIFO_DEPTH > ram_raddr_cdc+ALMOST_AFULL)
            ram_pfull <= 1'b1;
        else  
            ram_pfull <= 1'b0;
    end
    //read
    assign ram_ren = 1'b1;

    assign ram_raddr = m_axis_tvalid & m_axis_tready ? ram_raddr_reg + 1'b1 : ram_raddr_reg;


    always @(posedge m_clk ) begin
        if(!s_aresetn)
            ram_raddr_reg <= {ADDR_WTH{1'b0}};
        else
            ram_raddr_reg <= ram_raddr;
    end

    // RD_PIPE=0 的原读口（逐字未改，只把 m_axis_tvalid / ram_empty 换成内部名，输出在下面按 RD_PIPE 选择）
    reg                                         tvalid_orig;
    wire                                        ram_empty_orig;
    always @(posedge m_clk ) begin
        // B6419：补 eop_hold。EOP_POP_DELAY=1 时 eop FIFO 的读请求晚一拍，弹出后那一拍 eop_empty 仍是旧值；
        // 若 FIFO 里只剩正在弹出的这一个包尾，旧写法会在下一拍对一个尚未写完的包拉高 tvalid，
        // 而 DROP_EN 时这个包可能随后因写满被整包回滚 → 读出的是作废数据。
        tvalid_orig <= ram_ren & (!ram_empty_orig) & ((!eop_pempty) || ((!eop_empty) & (!eop_flag) & (!eop_hold)));
    end
    assign ram_empty_orig = ram_waddr_cdc == ram_raddr ? 1'b1 : 1'b0;

    // m_word：送到 m_axis_* 的那一个 RAM 字（RD_PIPE=0 是 RAM 的未寄存输出，1 是输出寄存器）
    // rd_ptr_x：送 RAM 读地址与写侧满判断的读指针（RD_PIPE=0 是前瞻地址 ram_raddr，1 是预取指针）
    wire            [REAL_WIDTH-1:0]            m_word;
    wire            [ADDR_WTH-1:0]              rd_ptr_x;
    wire            [ADDR_WTH-1:0]              rd_addr_x;
    localparam      REAL_PACKET                 = (PACKET_FIFO=="TRUE" || PACKET_FIFO=="true");
    localparam      IS_SCFIFO                   = (CLOCKING_MODE == "SCFIFO" || CLOCKING_MODE == "scfifo");

    generate
        if (RD_PIPE == 0) begin : g_rd_orig
            assign m_axis_tvalid = tvalid_orig;
            assign m_word        = ram_rdata;
            assign rd_ptr_x      = ram_raddr;
            assign rd_addr_x     = ram_raddr;
            assign ram_empty     = ram_empty_orig;
        end else begin : g_rd_pipe
            // ---------------- 寄存读口（RD_PIPE=1）
            // 时序：第 t 拍 f_fire 取 f_ptr(t) 那个字 → RAM 地址寄存器在 t 拍末采到 → t+1 拍 RAM 输出 →
            //       t+1 拍末进 q_reg → t+2 拍 f_v2=1 时写进输出 FIFO。
            // 信用：o_cnt + 在途(f_v1 + f_v2) < OD 才发读。t 拍发出的字在 t+2 拍落地，落地前 FIFO 里最多
            //       o_cnt(t) + f_v1(t) + f_v2(t) ≤ OD-1 个（期间的出队只会更少），所以输出 FIFO 不会溢出；
            //       不看同拍出队是有意的保守写法，让 m_axis_tready 不进 RAM 读地址这条路径。
            //       下游一直 ready 时稳态 o_cnt=1、f_v1=f_v2=1，3 < 4，每拍一读，满吞吐。
            localparam OD = 4;   // 本文件在 QSF 里按 VERILOG_FILE 编译，只能用 Verilog-2001 写法
            reg  [ADDR_WTH-1:0]   last_waddr_m;
            reg  [ADDR_WTH-1:0]   f_ptr;
            reg                   f_avail;
            reg                   f_v1, f_v2;
            reg  [2:0]            o_cnt;
            reg  [1:0]            o_wp, o_rp;
            (* ramstyle = "logic" *) reg [REAL_WIDTH-1:0] o_mem [0:OD-1];
            reg  [REAL_WIDTH-1:0] q_reg;
            reg  [REAL_WIDTH-1:0] o_word;
            reg                   o_valid;

            // 预取上限：只读已提交的数据（见参数说明）。两者都只增不减，用上一拍的值是保守的。
            always @(posedge m_clk) last_waddr_m <= last_waddr;
            wire [ADDR_WTH-1:0] f_limit = (IS_SCFIFO && REAL_PACKET) ? last_waddr_m : ram_waddr_cdc;

            wire f_fire = f_avail && ({1'b0, o_cnt} + {3'd0, f_v1} + {3'd0, f_v2} < OD);
            wire o_pop  = (o_cnt != 3'd0) && (!o_valid || m_axis_tready);

            always @(posedge m_clk) begin
                q_reg <= ram_rdata;                       // 无复位无使能：Quartus 吸进 M20K 输出寄存器
                if (f_v2)  o_mem[o_wp] <= q_reg;
                if (o_pop) o_word      <= o_mem[o_rp];
            end

            always @(posedge m_clk) begin
                if (!s_aresetn) begin
                    f_ptr   <= {ADDR_WTH{1'b0}};
                    f_avail <= 1'b0;
                    f_v1    <= 1'b0;
                    f_v2    <= 1'b0;
                    o_cnt   <= 3'd0;
                    o_wp    <= 2'd0;
                    o_rp    <= 2'd0;
                    o_valid <= 1'b0;
                end else begin
                    f_ptr   <= f_ptr + f_fire;
                    f_avail <= ((f_ptr + f_fire) != f_limit);
                    f_v1    <= f_fire;
                    f_v2    <= f_v1;
                    if (f_v2)  o_wp <= o_wp + 2'd1;
                    if (o_pop) o_rp <= o_rp + 2'd1;
                    o_cnt   <= o_cnt + {2'd0, f_v2} - {2'd0, o_pop};
                    if (o_pop)              o_valid <= 1'b1;
                    else if (m_axis_tready) o_valid <= 1'b0;
                end
            end

`ifdef SIMULATION
            always @(posedge m_clk) begin
                if (s_aresetn && f_v2 && o_cnt == OD && !o_pop)
                    $error("%m: RD_PIPE 输出 FIFO 溢出（o_cnt=%0d）", o_cnt);
            end
`endif

            assign m_axis_tvalid = o_valid;
            assign m_word        = o_word;
            assign rd_ptr_x      = f_ptr;
            assign rd_addr_x     = f_ptr;
            assign ram_empty     = !f_avail && !f_v1 && !f_v2 && (o_cnt == 3'd0);
        end
    endgenerate

    assign m_axis_tdata = m_word[0+:TDATA_WIDTH];
    assign m_axis_temty = m_word[TDATA_WIDTH+:REAL_EMTY];
    assign m_axis_tlast = m_word[(TDATA_WIDTH+REAL_EMTY)+:1];

    generate
        if(TUSER_WIDTH == 0)begin 
            assign ram_wdata    = {s_axis_tlast,s_ram_temty,s_axis_tdata};
        end else begin 
            assign ram_wdata    = {s_axis_tuser,s_axis_tlast,s_ram_temty,s_axis_tdata};
            assign m_axis_tuser = m_word[(TDATA_WIDTH+REAL_EMTY+1)+:TUSER_WIDTH];
        end 

        if(KEEP_EN == "ON")begin 
            assign s_ram_temty   = keep2emty(s_axis_tkeep);
            assign m_axis_tkeep  = emty2keep(m_axis_temty);
        end else begin 
            assign s_ram_temty   = s_axis_temty;
        end  

        if(CLOCKING_MODE == "SCFIFO" || CLOCKING_MODE == "scfifo")begin 
            always @(posedge m_clk ) begin
                ram_raddr_cdc <= rd_ptr_x;
                ram_waddr_cdc <= ram_waddr;
            end
        end else begin 
            reg                     r_wen;
            wire                    r_full;
            wire                    r_ren;
            reg                     r_ren_1d;
            wire                    r_empty;
            wire  [ADDR_WTH-1:0]    r_cdc;
            always @(posedge m_clk ) begin
                if(~s_aresetn)
                    r_wen <= 1'b0;
                else 
                    r_wen <= ~r_full;
            end
            assign r_ren = ~r_empty;
            always @(posedge s_clk ) begin
                r_ren_1d <= r_ren;
                if(!s_aresetn)
                    ram_raddr_cdc <= 0 ;
                else if(r_ren_1d)
                    ram_raddr_cdc <= r_cdc;
            end
            dfifo #(.FIFO_TYPE("MLAB"),.SHOWAHEAD("OFF"),.PACKET_FIFO("NO"),.FULLTHRESHOLD (24),.EMPTYHRESHOLD (4),.DEPTH(32),.WIDTH(ADDR_WTH))
                    raddr_cdc_u(.aclr(~s_aresetn),.wrclk(m_clk),.wrreq(r_wen),.data(rd_ptr_x),.rdclk(s_clk),.rdreq(r_ren),.q(r_cdc),.rdempty(r_empty),.wrpfull(r_full));
            reg                     w_wen;
            wire                    w_full;
            wire                    w_ren;
            reg                     w_ren_1d;
            wire                    w_empty;
            wire  [ADDR_WTH-1:0]    w_cdc;
            always @(posedge s_clk ) begin
                if(~s_aresetn)
                    w_wen <= 1'b0;
                else
                    w_wen <= (~w_full) & ram_wen & (~ram_full) & s_axis_tlast & (!ram_drop);
            end
            assign w_ren = ~w_empty;
            always @(posedge m_clk ) begin
                w_ren_1d <= w_ren;
                if(!s_aresetn)
                    ram_waddr_cdc <= 0 ;
                else if(w_ren_1d)
                    ram_waddr_cdc <= w_cdc;
            end
            dfifo #(.FIFO_TYPE("MLAB"),.SHOWAHEAD("OFF"),.PACKET_FIFO("NO"),.FULLTHRESHOLD (24),.EMPTYHRESHOLD (4),.DEPTH(32),.WIDTH(ADDR_WTH))
                    waddr_cdc_u(.aclr(~s_aresetn),.wrclk(s_clk),.wrreq(w_wen),.data(ram_waddr),.rdclk(m_clk),.rdreq(w_ren),.q(w_cdc),.rdempty(w_empty),.wrpfull(w_full));
        end 
        
        if(PACKET_FIFO == "FALSE" || PACKET_FIFO == "false")begin 
            reg        eop_pempty_reg;

            assign eop_empty  = 1'b0;
            assign ram_drop   = 1'b0;

            always @(posedge m_clk) begin
                if(ram_waddr_cdc > rd_ptr_x & ram_waddr_cdc > rd_ptr_x + 5)
                    eop_pempty_reg <= 1'b0;
                else if(ram_waddr_cdc < rd_ptr_x & ram_waddr_cdc+2**ADDR_WTH > rd_ptr_x + 5)
                    eop_pempty_reg <= 1'b0;
                else 
                    eop_pempty_reg <= 1'b1;
            end

            assign eop_pempty = eop_pempty_reg;
            assign eop_flag   = 1'b0;
            assign eop_hold   = 1'b0;
        end else begin 
            wire            eop_wen;
            wire            eop_ren;
            wire            data_eop;
            assign eop_wen  = ram_wen & (~ram_full) & s_axis_tlast & (!ram_drop);
            assign data_eop = m_word[(TDATA_WIDTH+REAL_EMTY)+:1];
            wire            eop_pop;
            assign eop_pop  = m_axis_tvalid & m_axis_tready & data_eop;

            // eop 弹出：默认与数据同拍。EOP_POP_DELAY=1 时寄存一拍，断开
            // "RAM 输出 -> FIFO 读指针" 的组合路径（tx_clkout 下的临界路径）。
            if(EOP_POP_DELAY == 0)begin : eop_pop_direct
                assign eop_ren  = eop_pop;
                assign eop_hold = 1'b0;
            end else begin : eop_pop_registered
                reg eop_ren_reg;
                always @(posedge m_clk ) begin
                    if(!s_aresetn)
                        eop_ren_reg <= 1'b0;
                    else
                        eop_ren_reg <= eop_pop;
                end
                assign eop_ren  = eop_ren_reg;
                assign eop_hold = eop_ren_reg;
            end
            assign eop_flag = m_axis_tvalid & m_axis_tready & data_eop;
            assign ram_drop = s_axis_drop;
            
            if(CLOCKING_MODE == "SCFIFO" || CLOCKING_MODE == "scfifo")begin 
                scfifo #(
                    .add_ram_output_register    ("OFF"          ),
                    .almost_empty_value         (4              ),
                    .almost_full_value          (ALMOST_AFULL   ),
                    .enable_ecc                 ("FALSE"        ),
                    .intended_device_family     ("Agilex 7"     ),
                    .lpm_hint                   ("RAM_BLOCK_TYPE=MLAB" ),
                    .lpm_numwords               (FIFO_DEPTH     ),
                    .lpm_showahead              ("ON"           ),
                    .lpm_type                   ("scfifo"       ),
                    .lpm_width                  (1              ),
                    .lpm_widthu                 ($clog2(FIFO_DEPTH) ),
                    .overflow_checking          ("ON"           ),
                    .underflow_checking         ("ON"           ),
                    .use_eab                    ("ON"           ) 
                )u1_eop_fifo (
                    .aclr                       (~s_aresetn     ),
                    .clock                      (s_clk          ),
                    .data                       (eop_wen        ),
                    .rdreq                      (eop_ren        ),
                    .wrreq                      (eop_wen        ),
                    .almost_empty               (eop_pempty     ),
                    .almost_full                (               ),
                    .empty                      (eop_empty      ),
                    .full                       (               ),
                    .q                          (               ),
                    .usedw                      (               ),
                    .eccstatus                  (               ),
                    .sclr                       (1'b0           )
                );
            end else begin 
                wire      [ADDR_WTH-1:0] eop_num;
                assign eop_pempty = eop_num > 4 ? 1'b0 : 1'b1;
                dcfifo #(
                    .enable_ecc                 ("FALSE"        ),
                    .intended_device_family     ("Agilex 7"     ),
                    .lpm_hint                   ("RAM_BLOCK_TYPE=MLAB"),
                    .lpm_numwords               (FIFO_DEPTH     ),
                    .lpm_showahead              ("ON"           ),
                    .lpm_type                   ("dcfifo"       ),
                    .lpm_width                  (1              ),
                    .lpm_widthu                 ($clog2(FIFO_DEPTH)),
                    .overflow_checking          ("ON"           ),
                    .rdsync_delaypipe           (5              ),
                    .read_aclr_synch            ("ON"           ),
                    .underflow_checking         ("ON"           ),
                    .use_eab                    ("ON"           ),
                    .write_aclr_synch           ("ON"           ),
                    .wrsync_delaypipe           (5              )
                )u1_eop_fifo(   
                    .aclr                       (~s_aresetn         ),
                    .data                       (1'b0               ),
                    .rdclk                      (m_clk              ),
                    .rdreq                      (eop_ren            ),
                    .wrclk                      (s_clk              ),
                    .wrreq                      (eop_wen            ),
                    .q                          (                   ),
                    .rdempty                    (eop_empty          ),
                    .rdusedw                    (eop_num            ),
                    .wrfull                     (                   ),
                    .wrusedw                    (                   ),
                    .eccstatus                  (                   ),
                    .rdfull                     (                   ),
                    .wrempty                    (                   )
                );
            end  


        end 
    endgenerate

    ram#(
        .ram_block_type                 (FIFO_TYPE          ),
        .outdata_b_reg                  ("UNUSED"           ),
        .widthad_a                      (ADDR_WTH           ),
        .widthad_b                      (ADDR_WTH           ),
        .width_a                        (REAL_WIDTH         ),
        .width_b                        (REAL_WIDTH         )
    )   
    ram_inst_u  
    (   
        .data                           (ram_wdata          ),
        .rdaddress                      (rd_addr_x          ),
        .rdclock                        (m_clk              ),
        .rden                           (ram_ren            ),
        .wraddress                      (ram_waddr          ),
        .wrclock                        (s_clk              ),
        .wren                           (ram_wen            ),
        .q                              (ram_rdata          )
    );

    function [REAL_EMTY-1:0]      keep2emty;
        input [TDATA_WIDTH/8-1:0]   data_in;
        integer i;
        begin : swap
            keep2emty = 0;
            for (i=0;i<TDATA_WIDTH/8;i=i+1)begin 
                if( (~data_in[i]) && (keep2emty == 0))
                    keep2emty = TDATA_WIDTH/8-i;
            end  
        end
    endfunction

    function [TDATA_WIDTH/8-1:0]    emty2keep;
        input [REAL_EMTY-1:0]       data_in;
        integer i;
        begin : swap
            emty2keep = {TDATA_WIDTH/8{1'b1}}>>data_in;
        end
    endfunction

    
endmodule
