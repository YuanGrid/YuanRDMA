`resetall
`default_nettype none
`timescale 1ns / 1ps
module stream_mark_rocev2 #(parameter DATA_WIDTH = 1024,
                     parameter KEEP_WIDTH = 128,
                     parameter EMPTY_WIDTH = 7)
    (
    input  wire                   axis_aclk,
    input  wire                   rst_n,

    input  wire                   s_axis_tvalid,
    input  wire [DATA_WIDTH-1:0]  s_axis_tdata,
    input  wire                   s_axis_tlast,
    input  wire [KEEP_WIDTH-1:0]  s_axis_tkeep,
    input  wire [11-1:0]          s_axis_tchannel,
    input  wire                   s_axis_tuser_sop,
    input  wire                   s_axis_tuser_ipv6,
    input  wire                   s_axis_tuser_insert,
    input  wire [13:0]            s_axis_tuser_len,
    input  wire                   s_axis_tuser_stamp_en,
    output wire                   s_axis_tready,

    output wire                   m_axis_tvalid,
    output wire [DATA_WIDTH-1:0]  m_axis_tdata,
    output wire                   m_axis_tlast,
    output wire [EMPTY_WIDTH-1:0]  m_axis_tkeep,
    output wire [11-1:0]          m_axis_tchannel,
    input  wire                   m_axis_tready,

    input  wire   [63:0]          time_stamp

);
    reg [DATA_WIDTH-1:0] d0_tdata = 0;
    reg [DATA_WIDTH-1:0] d1_tdata = 0;
    reg [DATA_WIDTH-1:0] d2_tdata = 0;
    reg [DATA_WIDTH-1:0] d3_tdata = 0;
    reg [DATA_WIDTH-1:0] d4_tdata = 0;

    reg [KEEP_WIDTH-1:0] d0_tkeep = 0;
    reg [EMPTY_WIDTH-1:0] d1_tkeep = 0;
    reg [EMPTY_WIDTH-1:0] d2_tkeep = 0;
    reg [EMPTY_WIDTH-1:0] d3_tkeep = 0;
    reg [EMPTY_WIDTH-1:0] d4_tkeep = 0;

    reg [11-1:0]         d0_tchan = 0;
    reg [11-1:0]         d1_tchan = 0;
    reg [11-1:0]         d2_tchan = 0;
    reg [11-1:0]         d3_tchan = 0;
    reg [11-1:0]         d4_tchan = 0;

    reg                  d0_tuser_sop = 0;
    reg                  d1_tuser_sop = 0;
    reg                  d2_tuser_sop = 0;
    reg                  d3_tuser_sop = 0;
    reg                  d4_tuser_sop = 0;

    reg [13:0]           d0_tuser_len = 0;
    reg [13:0]           d1_tuser_len = 0;
    reg [13:0]           d2_tuser_len = 0;
    reg [13:0]           d3_tuser_len = 0;
    reg [13:0]           d4_tuser_len = 0;

    reg                  d0_tuser_stamp_en = 0;
    reg                  d1_tuser_stamp_en = 0;
    reg                  d2_tuser_stamp_en = 0;
    reg                  d3_tuser_stamp_en = 0;
    reg                  d4_tuser_stamp_en = 0;

    reg                  d0_tvalid = 0;
    reg                  d1_tvalid = 0;
    reg                  d2_tvalid = 0;
    reg                  d3_tvalid = 0;
    reg                  d4_tvalid = 0;

    reg                  d0_tlast = 0;
    reg                  d1_tlast = 0;
    reg                  d2_tlast = 0;
    reg                  d3_tlast = 0;
    reg                  d4_tlast = 0;

    reg  [13:0]          d0_mark_pos = 0;
    reg  [13:0]          d1_mark_pos = 0;
    reg  [13:0]          d2_mark_pos = 0;
    reg  [13:0]          d3_mark_pos = 0;
    reg  [13:0]          d4_mark_pos = 0;


    reg                 d0_tuser_insert = 0 ;
    reg                 d1_tuser_insert = 0 ;
    reg                 d2_tuser_insert = 0 ;
    reg                 d3_tuser_insert = 0 ;
    reg                 d4_tuser_insert = 0 ;

    reg [5:0]           sub_empty [3:0];
    reg [3:0]           sub_has_zero;

    always @(posedge axis_aclk) 
    begin
        if(m_axis_tready) 
        begin
            if( s_axis_tuser_sop & s_axis_tlast) begin
                if(s_axis_tkeep[7])
                    d0_tkeep <= 7'd0;
                else
                    d0_tkeep <= 128-s_axis_tkeep[6:0];
            end else if(s_axis_tuser_sop & !s_axis_tlast) begin
                d0_tkeep <= 7'd0;
            end else if(!s_axis_tuser_sop & s_axis_tlast) begin
                if(s_axis_tkeep[7:0] == 8'h80)
                    d0_tkeep <= 7'd0;
                else
                    d0_tkeep <= 128-s_axis_tkeep[6:0];                
            end else begin
                d0_tkeep <= 7'd0;
            
            end
        end

    end

    always @(posedge axis_aclk) begin
        if(m_axis_tready) begin     
                d1_tkeep <= d0_tkeep;
            end
    end

    always@(posedge axis_aclk)
    begin
        if(m_axis_tready) begin
            {d0_tchan,d0_tvalid,d0_tlast}<= {s_axis_tchannel,s_axis_tvalid,s_axis_tlast};
            {d1_tchan,d1_tvalid,d1_tlast}<= {d0_tchan,d0_tvalid,d0_tlast};
            {d2_tchan,d2_tvalid,d2_tlast}<= {d1_tchan,d1_tvalid,d1_tlast};
            {d3_tchan,d3_tvalid,d3_tlast}<= {d2_tchan,d2_tvalid,d2_tlast};
            {d4_tchan,d4_tvalid,d4_tlast}<= {d3_tchan,d3_tvalid,d3_tlast};
        end
    end

    always@(posedge axis_aclk)
        if(m_axis_tready) 
            {d4_tkeep,d3_tkeep,d2_tkeep}<= {d3_tkeep,d2_tkeep,d1_tkeep};  



    always@(posedge axis_aclk)
    begin
        if(m_axis_tready) begin
            d0_tuser_len <= s_axis_tuser_len;
            d1_tuser_len <= d0_tuser_len;
            d2_tuser_len <= d1_tuser_len;
            d3_tuser_len <= d2_tuser_len;
            d4_tuser_len <= d3_tuser_len;
        end
    end


    always@(posedge axis_aclk)
    begin
        if(m_axis_tready) begin
            d0_tuser_stamp_en <= s_axis_tuser_stamp_en;
            d1_tuser_stamp_en <= d0_tuser_stamp_en;
            d2_tuser_stamp_en <= d1_tuser_stamp_en;
            d3_tuser_stamp_en <= d2_tuser_stamp_en;
            d4_tuser_stamp_en <= d3_tuser_stamp_en;
        end
    end

    always@(posedge axis_aclk)
    begin
        if(m_axis_tready) begin
            d0_tuser_insert <= s_axis_tuser_insert;
            d1_tuser_insert <= d0_tuser_insert;
            d2_tuser_insert <= d1_tuser_insert;
            d3_tuser_insert <= d2_tuser_insert;
            d4_tuser_insert <= d3_tuser_insert;
        end
    end

    always@(posedge axis_aclk)
    begin
        if(m_axis_tready) begin
            d0_mark_pos <= s_axis_tuser_len - 5'd12; // 8(timestamp)+4(icrc)
            d1_mark_pos <= d0_mark_pos;
            d2_mark_pos <= d1_mark_pos;
            d3_mark_pos <= d2_mark_pos;
            d4_mark_pos <= d3_mark_pos;
        end
    end

    (*mark_debug="true"*)reg [7:0] packet_cnt;
    always@(posedge axis_aclk)
    begin
        if(m_axis_tready & s_axis_tuser_sop)
            packet_cnt <= 8'd0;
        else if(m_axis_tready & s_axis_tvalid)
            packet_cnt <= packet_cnt + 8'd1;
    end
    //reg [5:0] d0_packet_cnt;
    reg [7:0] d1_packet_cnt;
    reg [7:0] d2_packet_cnt;
    reg [7:0] d3_packet_cnt;
    reg [7:0] d4_packet_cnt;

    always@(posedge axis_aclk)
    begin
        if(m_axis_tready) begin
            d1_packet_cnt <= packet_cnt;
            d2_packet_cnt <= d1_packet_cnt;
            d3_packet_cnt <= d2_packet_cnt;
            d4_packet_cnt <= d3_packet_cnt;
        end
    end

    always@(posedge axis_aclk)
    begin
        if(m_axis_tready) begin
            d0_tdata <= s_axis_tdata;
            d1_tdata <= d0_tdata;
            d2_tdata <= d1_tdata;
        end
    end

    reg [95:0] d2_mark_data;
    reg [95:0] d3_mark_data;
    reg [95:0] d4_mark_data;

    function [95:0] swap_endian_w96;
        input [95:0] data_in;
        reg [95:0] temp;
        begin
            temp[7:0]   = data_in[95:88];
            temp[15:8]  = data_in[87:80];
            temp[23:16] = data_in[79:72];
            temp[31:24] = data_in[71:64];
            temp[39:32] = data_in[63:56];
            temp[47:40] = data_in[55:48];
            temp[55:48] = data_in[47:40];
            temp[63:56] = data_in[39:32];
            temp[71:64] = data_in[31:24];
            temp[79:72] = data_in[23:16];
            temp[87:80] = data_in[15:8];
            temp[95:88] = data_in[7:0];
            swap_endian_w96 = temp;
        end
    endfunction

    function [63:0] swap_endian_w64;
        input [63:0] data_in;
        reg [63:0] temp;
        begin
            temp[7:0]   = data_in[63:56];
            temp[15:8]  = data_in[55:48];
            temp[23:16] = data_in[47:40];
            temp[31:24] = data_in[39:32];
            temp[39:32] = data_in[31:24];
            temp[47:40]  = data_in[23:16];
            temp[55:48]  = data_in[15:8];
            temp[63:56]  = data_in[7:0];
            swap_endian_w64 = temp;
        end
    endfunction

    function [15:0] swap_endian_w16;
        input [15:0] data_in;
        reg [15:0] temp;
        begin
            temp[7:0] = data_in[15:8];
            temp[15:8] = data_in[7:0];
            swap_endian_w16 = temp;
        end
    endfunction

    wire [8*12-1:0] stream_mark_unfixed;

    // B6420：插入位置命中条件提前一级算好并寄存（d2_hit_q / d3_hit_q）。
    // B6418 pld_clkout：u82 的 filled[1]（= 本模块 m_axis_tready）→ 包计数比较 → 128 路位置选择 → d4_tdata，
    // 3 级逻辑，52 个端点 −0.134；本模块内部 18 个端点。各级寄存器都只在 m_axis_tready 时整体前移（锁步），
    // 所以「上一级的比较结果随数据一起前移一级」与「本级当场比较」逐拍等价。
    reg d2_hit_q = 1'b0;    // == (d2_packet_cnt == d2_mark_pos[13:7]+1) && d2_tuser_insert && d2_tuser_stamp_en
    reg d3_hit_q = 1'b0;    // == (d3_packet_cnt == d3_mark_pos[13:7])   && d3_tuser_insert && d3_tuser_stamp_en
    always@(posedge axis_aclk)
    begin
        if(m_axis_tready == 1'b1) begin
            d2_hit_q <= (d1_packet_cnt == d1_mark_pos[13:7]+1'b1) && d1_tuser_insert == 1'b1 && d1_tuser_stamp_en == 1'b1;
            d3_hit_q <= (d2_packet_cnt == d2_mark_pos[13:7])      && d2_tuser_insert == 1'b1 && d2_tuser_stamp_en == 1'b1;
        end
    end

    // B0131：d2_mark_data 的装载条件同样提前一级寄存（d1_mark_hit_q）。原写法 m_axis_tready（= u82 的 filled）之后
    // 还要过一级包计数比较（B0127 pld_clkout 2 级逻辑、21 个端点 −0.012）。d1_packet_cnt / d1_mark_pos /
    // d1_tuser_stamp_en 都是 m_axis_tready 时由 packet_cnt / d0_mark_pos / d0_tuser_stamp_en 装入，与本寄存器锁步，逐拍等价。
    reg d1_mark_hit_q = 1'b0;   // == (d1_packet_cnt == d1_mark_pos[13:7]) && d1_tuser_stamp_en
    always@(posedge axis_aclk)
    begin
        if(m_axis_tready == 1'b1)
            d1_mark_hit_q <= (packet_cnt == d0_mark_pos[13:7]) && d0_tuser_stamp_en == 1'b1;
    end

    always@(posedge axis_aclk)
    begin
        if(m_axis_tready == 1'b1 && d1_mark_hit_q) begin //128B per beat
           d2_mark_data <= swap_endian_w96({time_stamp,32'd0});
        end
        if(m_axis_tready == 1'b1)begin
            d3_mark_data <= d2_mark_data;
            d4_mark_data <= d3_mark_data;
        end
    end

    always@(posedge axis_aclk)
    begin
        if(m_axis_tready == 1'b1 && d2_hit_q) begin
            case(d2_mark_pos[6:0])
                7'd117 : d3_tdata <= {504'd0+512'd0,d2_mark_data[95:88]};
                7'd118 : d3_tdata <= {496'd0+512'd0,d2_mark_data[95:80]};
                7'd119 : d3_tdata <= {488'd0+512'd0,d2_mark_data[95:72]};
                7'd120 : d3_tdata <= {480'd0+512'd0,d2_mark_data[95:64]};
                7'd121 : d3_tdata <= {472'd0+512'd0,d2_mark_data[95:56]};
                7'd122 : d3_tdata <= {464'd0+512'd0,d2_mark_data[95:48]};
                7'd123 : d3_tdata <= {456'd0+512'd0,d2_mark_data[95:40]};
                7'd124 : d3_tdata <= {448'd0+512'd0,d2_mark_data[95:32]};
                7'd125 : d3_tdata <= {440'd0+512'd0,d2_mark_data[95:24]};
                7'd126 : d3_tdata <= {432'd0+512'd0,d2_mark_data[95:16]};
                7'd127 : d3_tdata <= {424'd0+512'd0,d2_mark_data[95:8]};
                default : d3_tdata <= d2_tdata;
            endcase
        end else if(m_axis_tready == 1'b1)
            d3_tdata <= d2_tdata;
    end


    // B0131：d4 级的 128 路位置选择改成两级移位流水。
    // B0130 pld_clkout：d3_hit_q / m_axis_tready → case(d3_mark_pos[6:0]) 128 选 1 → d4_tdata，3 级逻辑、−0.042。
    // 原 case 逐条展开后恰好是 d4 = (mark << 8p) | (tdata 的低 8p 位)，截到 1024 位（p = d3_mark_pos[6:0]，
    // 位置 117~127 的高位截断、溢出到下一拍由 d3 级的 case 处理，不变）。
    // 拆成两级，各级都在 m_axis_tready 时与 d3_mark_data / d3_mark_pos 锁步装载（输入取 d2 级，与它们同拍前移）：
    //   d3_ins_fine = {56'd0, mark} << 8*p[2:0]      （152 位，每位 = p[2:0] + 至多 8 个 mark 位，2 级逻辑）
    //   d3_byte_lt[b] = (b < p)                      （128 位，每位 7 输入比较，2 级逻辑）
    //   d4 = hit ? ({872'd0, d3_ins_fine} << 64*p[6:3]) | (d3_tdata & 字节掩码) : d3_tdata
    //        （每位 = hit、p[6:3]、至多 3 个 ins 位、tdata 位、掩码位，2 级逻辑）
    // 寄存器都无复位、初值 0，与 d3_mark_data / d3_mark_pos 的初值 0 对应（f(0,0) = 0），任何时刻
    // d3_ins_fine == {56'd0, d3_mark_data} << 8*d3_mark_pos[2:0]、d3_byte_lt[b] == (b < d3_mark_pos[6:0])。
    // 改前 / 改后逐拍等价由 test/sim/stream_mark_equiv 验证（冻结的改前实现随机激励并排比较）。
    reg [151:0] d3_ins_fine = 152'd0;
    reg [127:0] d3_byte_lt  = 128'd0;
    integer     bi;
    always@(posedge axis_aclk)
    begin
        if(m_axis_tready == 1'b1) begin
            d3_ins_fine <= {56'd0, d2_mark_data} << {d2_mark_pos[2:0], 3'b000};
            for (bi = 0; bi < 128; bi = bi + 1)
                d3_byte_lt[bi] <= (bi < d2_mark_pos[6:0]);
        end
    end

    wire [1023:0] d3_ins_full = {872'd0, d3_ins_fine} << {d3_mark_pos[6:3], 6'b000000};
    wire [1023:0] d3_low_mask;
    genvar gb;
    generate
        for (gb = 0; gb < 128; gb = gb + 1) begin : g_low_mask
            assign d3_low_mask[8*gb +: 8] = {8{d3_byte_lt[gb]}};
        end
    endgenerate

    always@(posedge axis_aclk)
    begin
        if(m_axis_tready == 1'b1 && d3_hit_q)
            d4_tdata <= d3_ins_full | (d3_tdata & d3_low_mask);
        else if(m_axis_tready == 1'b1)
            d4_tdata <= d3_tdata;
    end


    assign m_axis_tdata = d4_tdata;
    assign m_axis_tkeep = d4_tkeep;
    assign m_axis_tchannel = d4_tchan;
    assign m_axis_tlast = d4_tlast;
    assign m_axis_tvalid = d4_tvalid;

    assign s_axis_tready = m_axis_tready;

endmodule
`resetall
