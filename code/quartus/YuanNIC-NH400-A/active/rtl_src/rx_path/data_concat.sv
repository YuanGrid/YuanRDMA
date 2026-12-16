`resetall
`default_nettype none
`timescale 1ns / 1ps

module data_concat #(
    parameter S_DATA_WIDTH              = 1024,
    parameter S_INFRAME_WIDTH           = S_DATA_WIDTH/64,
    parameter S_SE_POS_EIDTH            = $clog2(S_INFRAME_WIDTH), 
    parameter M_DATA_WIDTH              = S_DATA_WIDTH/S_INFRAME_WIDTH,
    parameter M_EMPTY_WIDTH             = $clog2(S_DATA_WIDTH/8)
)(
    input  wire                         clk,
    input  wire                         rst_n,
    input  wire                         timestamp_delay_type,
    input  wire [63:0]                  time_stamp,

    input  wire [S_DATA_WIDTH-1:0]      s_orig_data      ,
    input  wire [S_INFRAME_WIDTH*3-1:0] s_orig_emty      ,
    input  wire [S_INFRAME_WIDTH-1:0]   s_orig_inframe   ,
    input  wire [S_INFRAME_WIDTH*2-1:0] s_orig_error     ,
    input  wire [S_INFRAME_WIDTH-1:0]   s_orig_fcs_error ,
    input  wire                         s_orig_valid     ,
    input  wire [1:0]                   s_sop_num       ,
    input  wire [S_SE_POS_EIDTH-1:0]    s_sop1_pos      ,
    input  wire [S_SE_POS_EIDTH-1:0]    s_sop2_pos      ,
    input  wire [1:0]                   s_eop_num       ,
    input  wire [S_SE_POS_EIDTH-1:0]    s_eop1_pos      ,
    input  wire [2:0]                   s_eop1_empty    ,
    input  wire [S_SE_POS_EIDTH-1:0]    s_eop2_pos      ,
    input  wire [2:0]                   s_eop2_empty    ,
    input  wire                         s_write_flag    ,

    output reg  [S_DATA_WIDTH-1:0]      m_axis_tdata    ,
    output reg  [$clog2(S_DATA_WIDTH/8)-1:0]m_axis_tempty,
    output reg  [2:0]                   m_axis_tuerr    ,
    output reg  [63:0]                  m_axis_timestp  ,
    output reg                          m_axis_tvalid   ,
    input  wire                         m_axis_tready   ,
    output reg                          m_axis_teop    

);

    localparam  INFO_W                  = 20+64;
    localparam  INFO_X                  = 16;       // 信息 FIFO 每项附带的预算字段，见 info_fifo_wext

    reg         [S_DATA_WIDTH-1:0]      s_orig_data_d[2:1];
    reg         [S_INFRAME_WIDTH*3-1:0] s_orig_emty_d[2:1];
    reg         [S_INFRAME_WIDTH*1-1:0] s_orig_inframe_d[2:1];
    reg                                 s_orig_valid_d[2:1];
    reg         [S_INFRAME_WIDTH*1-1:0] s_orig_fcs_error_d[2:1];
    reg         [S_INFRAME_WIDTH*2-1:0] s_orig_error_d[2:1];
    reg         [1:0]                   sop_num_d[2:1];
    reg         [S_SE_POS_EIDTH-1:0]    sop1_pos_d[2:1];
    reg         [S_SE_POS_EIDTH-1:0]    sop2_pos_d[2:1];
    reg         [1:0]                   eop_num_d[2:1];
    reg         [S_SE_POS_EIDTH:0]      eop1_pos_d[2:1];
    reg         [S_SE_POS_EIDTH:0]      eop2_pos_d[2:1];
    reg         [S_SE_POS_EIDTH:0]      write_num_d[1:1];
    reg         [S_SE_POS_EIDTH-1:0]    start_num_d1[15:0];
    reg         [S_SE_POS_EIDTH-1:0]    start_num_d2[15:0];
    reg                                 write_flag_d[2:1];
    reg         [S_SE_POS_EIDTH-1:0]    cur_sop_pos_d[2:1];
    reg         [63:0]                  time_stamp_reg;
    reg                                 fcs_err_d1;
    reg         [7:0]                   pkt0_len[2:1];
    reg         [7:0]                   pkt1_len[2:1];
    reg         [S_SE_POS_EIDTH-1:0]    data_pos_d1[S_INFRAME_WIDTH*1-1:0];
    reg         [S_INFRAME_WIDTH*1-1:0] data_fifo_wen[3:2];
    reg         [M_DATA_WIDTH-1:0]      data_fifo_wdata[S_INFRAME_WIDTH*1-1:0];
    wire        [S_INFRAME_WIDTH*1-1:0] data_fifo_afull;
    reg                                 info_fifo_wen[8:2];
    reg         [INFO_W-1:0]            info_fifo_wdata[8:2];
    wire                                info_fifo_afull;
    reg                                 info_fifo_ren;
    wire        [INFO_W+INFO_X-1:0]     info_fifo_rdata;
    wire                                info_fifo_pempty;
    wire                                info_fifo_empty;
    reg         [S_INFRAME_WIDTH*1-1:0] data_fifo_ren;
    wire        [M_DATA_WIDTH-1:0]      data_fifo_rdata[S_INFRAME_WIDTH*1-1:0];
    reg         [M_DATA_WIDTH-1:0]      data_fifo_rdata_q[S_INFRAME_WIDTH*1-1:0];
    wire        [S_INFRAME_WIDTH*1-1:0] data_fifo_empty;
    reg                                 thr_pkt_flag_d[2:2];
    reg                                 info_read_flag; 
    reg         [15:0]                  pkt_len_d1;
    reg         [2:0]                   pkt_user_err_d1;
    reg         [63:0]                  pkt_time_d1;
    reg         [7:0]                   pkt_clk_num_d1;
    reg         [3:0]                   read_start_num_d[4:1];
    wire        [4:0]                   last_num_d1;
    reg         [7:0]                   pkt_ren_cnt;     
    reg                                 data_fifo_ren_d3;
    reg         [7:0]                   data_empty_d[3:2];
    reg         [2:0]                   data_uerr_d[3:2];
    reg         [63:0]                  data_time_d[3:2];

    always @(posedge clk) begin
        if(s_orig_valid)
            s_orig_inframe_d[1]     <= s_orig_inframe;  
        else 
            s_orig_inframe_d[1]     <= 16'd0;  
        s_orig_inframe_d[2]         <= s_orig_inframe_d[1];  

        if(s_orig_valid)begin 
            s_orig_data_d[1]        <= s_orig_data;    
            s_orig_emty_d[1]        <= s_orig_emty;    
        end  

        s_orig_fcs_error_d[2:1]     <= {s_orig_fcs_error_d[1],s_orig_fcs_error};
        s_orig_error_d[2:1]         <= {s_orig_error_d[1],s_orig_error};

        s_orig_valid_d[1]           <= s_orig_valid;
    end

    always @(posedge clk ) begin
        if(s_orig_valid)begin 
            sop1_pos_d[2:1] <= {sop1_pos_d[1],s_sop1_pos};
            sop2_pos_d[2:1] <= {sop2_pos_d[1],s_sop2_pos};
            eop1_pos_d[2:1] <= {eop1_pos_d[1],s_eop1_pos};
            eop2_pos_d[2:1] <= {eop2_pos_d[1],s_eop2_pos};
        end 
        sop_num_d[2:1]   <= {sop_num_d[1],s_sop_num};
        eop_num_d[2:1]   <= {eop_num_d[1],s_eop_num};
        write_flag_d[2:1]<= {write_flag_d[1],s_write_flag};
    end

    always @(posedge clk ) begin
        casex ({s_write_flag,s_sop_num,s_eop_num,s_sop1_pos<s_eop1_pos})
            6'b0_00_00_x: begin write_num_d[1] <= 5'd16;                          pkt0_len[1] <= 8'd128 ;                                       end
            6'b0_01_00_x: begin write_num_d[1] <= 5'(16-s_sop1_pos);              pkt0_len[1] <= (5'd16-s_sop1_pos)<<3;                         end
            6'b0_01_01_1: begin write_num_d[1] <= 5'(s_eop1_pos-s_sop1_pos+1);    pkt0_len[1] <= ((s_eop1_pos-s_sop1_pos)<<3)+4'd8-s_eop1_empty;end
            6'b0_10_01_1: begin write_num_d[1] <= 5'(s_eop1_pos-s_sop1_pos+1);    pkt0_len[1] <= ((s_eop1_pos-s_sop1_pos)<<3)+4'd8-s_eop1_empty;end
            6'b0_10_10_1: begin write_num_d[1] <= 5'(s_eop1_pos-s_sop1_pos+1);    pkt0_len[1] <= ((s_eop1_pos-s_sop1_pos)<<3)+4'd8-s_eop1_empty;end
            6'b0_00_01_x: begin write_num_d[1] <= 5'(s_eop1_pos+1);               pkt0_len[1] <= (s_eop1_pos<<3)+4'd8-s_eop1_empty;             end
            6'b0_01_01_0: begin write_num_d[1] <= 5'(s_eop1_pos+1);               pkt0_len[1] <= (s_eop1_pos<<3)+4'd8-s_eop1_empty;             end
            6'b0_01_10_0: begin write_num_d[1] <= 5'(s_eop1_pos+1);               pkt0_len[1] <= (s_eop1_pos<<3)+4'd8-s_eop1_empty;             end
            6'b0_10_10_0: begin write_num_d[1] <= 5'(s_eop1_pos+1+16-s_sop2_pos); pkt0_len[1] <= (s_eop1_pos<<3)+4'd8-s_eop1_empty;             end
            6'b1_10_01_1: begin write_num_d[1] <= 5'(16-s_sop2_pos);              pkt0_len[1] <= (5'd16-s_sop2_pos)<<3;                         end
            6'b1_10_10_1: begin write_num_d[1] <= 5'(s_eop2_pos-s_sop2_pos+1);    pkt0_len[1] <= ((s_eop2_pos-s_sop2_pos)<<3)+4'd8-s_eop2_empty;end
            6'b1_01_01_0: begin write_num_d[1] <= 5'(16-s_sop1_pos);              pkt0_len[1] <= (5'd16-s_sop1_pos)<<3;                         end
            6'b1_01_10_0: begin write_num_d[1] <= 5'(s_eop2_pos-s_sop1_pos+1);    pkt0_len[1] <= ((s_eop2_pos-s_sop1_pos)<<3)+4'd8-s_eop2_empty;end
            6'b1_10_10_0: begin write_num_d[1] <= 5'(s_eop2_pos-s_sop1_pos+1);    pkt0_len[1] <= ((s_eop2_pos-s_sop1_pos)<<3)+4'd8-s_eop2_empty;end
            default:      begin write_num_d[1] <= 5'd0;                           pkt0_len[1] <= 8'd0 ;                                         end
        endcase

        pkt0_len[2] <= pkt0_len[1];
    end

    always @(posedge clk ) begin
        casex ({s_write_flag,s_sop_num,s_eop_num,s_sop1_pos<s_eop1_pos})
            6'b0_00_00_x: begin fcs_err_d1 <= 1'd0;                          end
            6'b0_01_00_x: begin fcs_err_d1 <= 1'd0;                          end
            6'b0_01_01_1: begin fcs_err_d1 <= 5'(s_eop1_pos-s_sop1_pos+1);   end
            6'b0_10_01_1: begin fcs_err_d1 <= 5'(s_eop1_pos-s_sop1_pos+1);   end
            6'b0_10_10_1: begin fcs_err_d1 <= 5'(s_eop1_pos-s_sop1_pos+1);   end
            6'b0_00_01_x: begin fcs_err_d1 <= 5'(s_eop1_pos+1);              end
            6'b0_01_01_0: begin fcs_err_d1 <= 5'(s_eop1_pos+1);              end
            6'b0_01_10_0: begin fcs_err_d1 <= 5'(s_eop1_pos+1);              end
            6'b0_10_10_0: begin fcs_err_d1 <= 5'(s_eop1_pos+1+16-s_sop2_pos);end
            6'b1_10_01_1: begin fcs_err_d1 <= 5'(16-s_sop2_pos);             end
            6'b1_10_10_1: begin fcs_err_d1 <= 5'(s_eop2_pos-s_sop2_pos+1);   end
            6'b1_01_01_0: begin fcs_err_d1 <= 5'(16-s_sop1_pos);             end
            6'b1_01_10_0: begin fcs_err_d1 <= 5'(s_eop2_pos-s_sop1_pos+1);   end
            6'b1_10_10_0: begin fcs_err_d1 <= 5'(s_eop2_pos-s_sop1_pos+1);   end
            default:      begin fcs_err_d1 <= 5'd0;                          end
        endcase
    end
    

    always @(posedge clk ) begin
        if(s_orig_valid && ~s_write_flag && s_eop_num==2'd2 && s_sop_num==2'd2 && s_sop1_pos > s_eop1_pos)
            pkt1_len[1] <= (5'd16-s_sop2_pos)<<3;
        else 
            pkt1_len[1] <= 8'd0;

        pkt1_len[2] <= pkt1_len[1];
    end

    always @(posedge clk) begin
        if(s_orig_valid && ~s_write_flag && s_sop_num == 2'd2 && s_eop_num == 2'd2 &&  s_sop1_pos > s_eop1_pos)
            cur_sop_pos_d[1] <= s_sop2_pos;
        else if(s_orig_valid && ~s_write_flag && s_sop_num >= 2'd1 && (s_eop_num == 2'd0 || s_sop1_pos < s_eop1_pos))
            cur_sop_pos_d[1] <= s_sop1_pos;
        else if(s_orig_valid && s_write_flag && s_sop_num == 2'd2 && s_sop1_pos < s_eop1_pos)
            cur_sop_pos_d[1] <= s_sop2_pos;
        else if(s_orig_valid && s_write_flag && s_sop_num >= 2'd1 &&  s_sop1_pos > s_eop1_pos)
            cur_sop_pos_d[1] <= s_sop1_pos;

        cur_sop_pos_d[2] <= cur_sop_pos_d[1];
    end

    generate
        for (genvar i=0 ; i<16 ; i=i+1 ) begin
            always @(posedge clk ) begin
                if(!rst_n) 
                    start_num_d1[i] <= 4'd0;
                else if(s_orig_valid_d[1]) 
                    start_num_d1[i] <= start_num_d1[i] + write_num_d[1];

                start_num_d2[i] <= start_num_d1[i];
            end

            always @(posedge clk) begin
                if(s_orig_valid_d[1] && write_num_d[1] == 5'd16 )
                    data_fifo_wen[2][i] <= 1'b1;
                else if(s_orig_valid_d[1] && (start_num_d1[i]+write_num_d[1] > 5'd16) &&  ((start_num_d1[i]+write_num_d[1] > i + 16) || (i >= start_num_d1[i])))
                    data_fifo_wen[2][i] <= 1'b1;
                else if(s_orig_valid_d[1] && (start_num_d1[i]+write_num_d[1] <= 5'd16) && i >= start_num_d1[i] && i < start_num_d1[i]+write_num_d[1])
                    data_fifo_wen[2][i] <= 1'b1;
                else 
                    data_fifo_wen[2][i] <= 1'b0;

                data_fifo_wen[3][i] <= data_fifo_wen[2][i];
            end
            
            always @(posedge clk ) begin
                if(s_orig_valid && ~s_write_flag && s_sop_num == 2'd2 && s_eop_num == 2'd2 &&  s_sop1_pos > s_eop1_pos && i > s_eop1_pos)
                    data_pos_d1[i] <= 4'(s_sop2_pos + i - s_eop1_pos -1);
                else if(s_orig_valid && ~s_write_flag && s_sop_num >= 2'd1 && (s_eop_num == 2'd0  || s_sop1_pos < s_eop1_pos))
                    data_pos_d1[i] <= s_sop1_pos + i;
                else if(s_orig_valid && ~s_write_flag && s_eop_num >= 2'd1 && (s_sop_num == 2'd0 || s_sop1_pos > s_eop1_pos))
                    data_pos_d1[i] <= i;
                else if(s_orig_valid && s_write_flag && s_sop_num == 2'd2 && s_sop1_pos < s_eop1_pos)
                    data_pos_d1[i] <= s_sop2_pos + i;
                else if(s_orig_valid && s_write_flag && s_sop_num >= 2'd1 && s_sop1_pos > s_eop1_pos)
                    data_pos_d1[i] <= s_sop1_pos + i;
                else if(s_orig_valid)
                    data_pos_d1[i] <= i;
            end

            always @(posedge clk ) begin
                s_orig_data_d[2][i*64+:64] <= s_orig_data_d[1][data_pos_d1[i]*64 +: 64];
            end

            always @(posedge clk) begin
                data_fifo_wdata[i] <= s_orig_data_d[2][4'(16+i-start_num_d2[i])*64+:64]; 
            end
        end
    endgenerate

    always @(posedge clk) begin
        if(s_orig_valid_d[1] && ~write_flag_d[1] && sop_num_d[1]==2'd2 && eop_num_d[1]==2'd2 && sop1_pos_d[1] > eop1_pos_d[1])
            thr_pkt_flag_d[2] <= 1'b1;
        else 
            thr_pkt_flag_d[2] <= 1'b0;
    end

    always @(posedge clk) begin
        if(s_orig_valid_d[1] && ~write_flag_d[1] && eop_num_d[1]>=2'd1)
            info_fifo_wen[2] <= 1'b1;
        else if(s_orig_valid_d[1]  && write_flag_d[1] && sop_num_d[1]==2'd2 && eop_num_d[1]==2'd2 && sop1_pos_d[1] < eop1_pos_d[1])
            info_fifo_wen[2] <= 1'b1;        
        else if(s_orig_valid_d[1]  && write_flag_d[1] && sop_num_d[1]>=2'd1 && eop_num_d[1]==2'd2 && sop1_pos_d[1] > eop1_pos_d[1])
            info_fifo_wen[2] <= 1'b1;
        else if(thr_pkt_flag_d[2] && ~write_flag_d[2] && s_orig_valid_d[1] && eop_num_d[1]>=2'd1)
            info_fifo_wen[2] <= 1'b1;
        else  
            info_fifo_wen[2] <= 1'b0;

        info_fifo_wen[8:3] <= info_fifo_wen[7:2];
    end

    always @(posedge clk) begin
        if(s_orig_valid_d[1] && ~write_flag_d[1] && sop_num_d[1]>=2'd1 && (eop_num_d[1]==2'd0 || sop1_pos_d[1] < eop1_pos_d[1]))
            info_fifo_wdata[2][15:0] <= pkt0_len[1];
        else if(s_orig_valid_d[1] && write_flag_d[1] && sop_num_d[1]>=2'd2 && sop1_pos_d[1] < eop1_pos_d[1])
            info_fifo_wdata[2][15:0] <= pkt0_len[1];
        else if(s_orig_valid_d[1] && write_flag_d[1] && sop_num_d[1]>=2'd1 && sop1_pos_d[1] > eop1_pos_d[1])
            info_fifo_wdata[2][15:0] <= pkt0_len[1];
        else if(thr_pkt_flag_d[2] && s_orig_valid_d[1])
            info_fifo_wdata[2][15:0] <= pkt1_len[2]+pkt0_len[1];
        else if(thr_pkt_flag_d[2] && (!s_orig_valid_d[1]))
            info_fifo_wdata[2][15:0] <= pkt1_len[2];
        else if(s_orig_valid_d[1] && ~write_flag_d[1])
            info_fifo_wdata[2][15:0] <= info_fifo_wdata[2][15:0] + pkt0_len[1];

        if(thr_pkt_flag_d[2])
            info_fifo_wdata[2][19:16] <= {1'b0,s_orig_fcs_error_d[2][eop1_pos_d[2]],s_orig_error_d[2][eop1_pos_d[2]*2+:2]};
        else 
            info_fifo_wdata[2][19:16] <= {1'b0,s_orig_fcs_error_d[1][eop1_pos_d[1]],s_orig_error_d[1][eop1_pos_d[1]*2+:2]};

        if(sop_num_d[1]>=2'd1 )
            time_stamp_reg <= time_stamp;

        if((!timestamp_delay_type) & sop_num_d[1]==2'd0 & eop_num_d[1]==2'd1)
            info_fifo_wdata[2][83:20] <= time_stamp_reg;
        else if((!timestamp_delay_type) & (!write_flag_d[1]) & sop_num_d[1]>=2'd1 & eop_num_d[1]>=2'd1 & sop1_pos_d[1]>eop1_pos_d[1])
            info_fifo_wdata[2][83:20] <= time_stamp_reg;
        else if(s_orig_valid_d[1] & eop_num_d[1]!=0)
            info_fifo_wdata[2][83:20] <= time_stamp;

        info_fifo_wdata[8:3] <= info_fifo_wdata[7:2];
    end
    // 信息 FIFO 每项附带的字段（由第 7 级的包长寄存，与第 8 级的 info_fifo_wdata 同拍写入）：
    //   [7:0] 拍数 = len[14:7] + (len[6:0] != 0)（8 位回绕，同原来读侧的算法）  [12:8] 末拍块数（len[6:0] == 0 时 16）
    //   [13] 拍数 == 1  [14] 拍数 > 1  [15] len <= 128
    // 读侧（info_q_*）直接用，FIFO 读出后不再做加法 / 比较。
    reg         [INFO_X-1:0]            info_fifo_wext;
    wire        [15:0]                  wext_len = info_fifo_wdata[7][15:0];
    wire        [7:0]                   wext_clk = 8'(wext_len[14:7] + (|wext_len[6:0]));
    always @(posedge clk) begin
        info_fifo_wext <= {(wext_len <= 16'd128), (wext_clk > 8'd1), (wext_clk == 8'd1),
                           (wext_len[6:0] == 7'd0 ? 5'd16 : {1'b0,wext_len[6:3]} + 5'(|wext_len[2:0])), wext_clk};
    end
    wire        [7:0]                   info_q_clk_num  = info_fifo_rdata[INFO_W +: 8];
    wire        [4:0]                   info_q_last_num = info_fifo_rdata[INFO_W+8 +: 5];
    wire                                info_q_is1      = info_fifo_rdata[INFO_W+13];
    wire                                info_q_gt1      = info_fifo_rdata[INFO_W+14];
    wire                                info_q_le128    = info_fifo_rdata[INFO_W+15];

/***********************************FIFO例化，function定义*******************************************/
//从两个fifo中调取报文 写进异步fifo中，转换时钟域，转换位宽，带宽不够时丢包
    always @(posedge clk ) begin
        if(m_axis_tready & (!info_fifo_pempty) & info_fifo_ren & info_q_le128)
            info_fifo_ren <= 1'b1;
        else if(m_axis_tready & (!info_fifo_empty) & (!info_fifo_ren) & (!info_read_flag))
            info_fifo_ren <= 1'b1;
        else if(m_axis_tready & (!info_fifo_empty) & info_read_flag & (pkt_ren_cnt + 2'd2) == pkt_clk_num_d1 & pkt_clk_num_d1>=8'd2)
            info_fifo_ren <= 1'b1;
        else  
            info_fifo_ren <= 1'b0;
    end

    //assign info_fifo_ren = m_axis_tready & (!info_fifo_pempty) & ((!info_read_flag) | (info_read_flag & (pkt_ren_cnt + 2'd1) == pkt_clk_num_d1));

    always @(posedge clk) begin
        if(info_fifo_ren)begin 
            pkt_len_d1          <= info_fifo_rdata[15:0];
            pkt_user_err_d1     <= info_fifo_rdata[18:16];
            pkt_clk_num_d1      <= info_q_clk_num;
            pkt_time_d1         <= info_fifo_rdata[83:20];
        end  
    end
    
    // 读侧两个比较提前一拍算好寄存：
    //   ren_last_q == ((pkt_ren_cnt + 1) == pkt_clk_num_d1)   本拍读的是这一包的末拍
    //   ren_more_q == ((pkt_ren_cnt + 1) <  pkt_clk_num_d1)   本拍之后这一包还有拍
    //   ren_last_num_q                                         末拍要读的 64 位块数（1..16），读信息那拍寄存
    // 原来这两个比较直接接在 pkt_clk_num_d1 上，而 pkt_clk_num_d1 的输入是信息 FIFO 读出 → 求拍数的加法。信息 FIFO 是
    // showahead，读出数据直接来自 M20K（输出不寄存），重定时把这个寄存器挪到加法前面以后，「FIFO 读出 → 加法 → 8 位比较
    // → 末拍块数选择 → 起点加法 → 读使能判断」串在一拍里。
    // 现在：拍数、末拍块数、「拍数 == 1」「拍数 > 1」「包长 <= 128」在写入信息 FIFO 前一拍由包长算好、随项存进去
    // （info_fifo_wext），读侧从 FIFO 读出到寄存器至多一级选择；两个比较按 pkt_ren_cnt / pkt_clk_num_d1 的次态算
    // （两者的更新规则照抄下面两个 always），data_fifo_ren 的输入只剩「标志 → 起点加法 → 判断」。
    // 逐拍等价：附带字段是同一项包长的函数，读出时与包长一一对应；两个标志每拍都按次态重算，第一个时钟沿之后就与
    // pkt_ren_cnt / pkt_clk_num_d1 一致，与它们的上电值无关（三者都不挂复位；info_read_flag 复位后要先读一次信息才会
    // 用到 ren_last_num_q）。
    reg                                 ren_last_q;
    reg                                 ren_more_q;
    reg         [4:0]                   ren_last_num_q;
    always @(posedge clk) begin
        if(info_fifo_ren)begin
            ren_last_q <= info_q_is1;
            ren_more_q <= info_q_gt1;
        end else if(info_read_flag)begin
            ren_last_q <= 8'(pkt_ren_cnt + 8'd2) == pkt_clk_num_d1;
            ren_more_q <= 8'(pkt_ren_cnt + 8'd2) <  pkt_clk_num_d1;
        end else begin
            ren_last_q <= pkt_clk_num_d1 == 8'd1;
            ren_more_q <= pkt_clk_num_d1 >  8'd1;
        end
        if(info_fifo_ren)
            ren_last_num_q <= info_q_last_num;
    end
    wire                                ren_last = info_read_flag && ren_last_q;
    wire                                ren_more = info_read_flag && ren_more_q;
    // synthesis translate_off
    reg ren_chk_en = 1'b0;
    always @(posedge clk) begin
        ren_chk_en <= 1'b1;
        if(ren_chk_en && ((ren_last_q !== ((pkt_ren_cnt + 1'b1) == pkt_clk_num_d1)) || (ren_more_q !== ((pkt_ren_cnt + 1'b1) < pkt_clk_num_d1))))
            $fatal(1, "data_concat: ren_last_q=%b ren_more_q=%b 与 pkt_ren_cnt=%0d pkt_clk_num_d1=%0d 不符", ren_last_q, ren_more_q, pkt_ren_cnt, pkt_clk_num_d1);
        if(ren_chk_en && info_read_flag && ren_last_q && ren_last_num_q !== (pkt_len_d1[6:0] == 7'd0 ? 5'd16 : {1'b0,pkt_len_d1[6:3]} + 5'(|pkt_len_d1[2:0])))
            $fatal(1, "data_concat: ren_last_num_q=%0d 与 pkt_len_d1=%0d 不符", ren_last_num_q, pkt_len_d1);
    end
    // synthesis translate_on

    always @(posedge clk ) begin
        if(!rst_n)
            info_read_flag <= 1'b0;
        else if(info_fifo_ren)
            info_read_flag <= 1'b1;
        else if(ren_last)
            info_read_flag <= 1'b0;
    end

    always @(posedge clk ) begin
        if(info_fifo_ren)
            pkt_ren_cnt <= 8'd0;
        else if(info_read_flag)
            pkt_ren_cnt <= pkt_ren_cnt + 1'b1;
        else  
            pkt_ren_cnt <= 8'd0;
    end

    always @(posedge clk) begin
        if(!rst_n)
            read_start_num_d[1] <= 4'd0;
        else if(ren_last)
            read_start_num_d[1] <= read_start_num_d[1] + ren_last_num_q[3:0];

        read_start_num_d[4:2] <= read_start_num_d[3:1];
    end

    assign last_num_d1 = ren_last ? ren_last_num_q : 5'd16;

    generate
        for (genvar i=0 ; i<16 ; i=i+1) begin
            always @(posedge clk ) begin
                if(ren_last && 16 < last_num_d1+read_start_num_d[1] && (i>=read_start_num_d[1] || (16+i < last_num_d1+read_start_num_d[1])))
                    data_fifo_ren[i] <= 1'b1;
                else if(ren_last && 16 >= last_num_d1+read_start_num_d[1] && i>=read_start_num_d[1] && i < last_num_d1+read_start_num_d[1])
                    data_fifo_ren[i] <= 1'b1;
                else if(ren_more)
                    data_fifo_ren[i] <= 1'b1;
                else  
                    data_fifo_ren[i] <= 1'b0;
            end            

            // 数据 FIFO 读出（M20K 输出不寄存）先原样寄存一拍，起点 16 选 1 放到下一拍（见下面输出寄存的说明）
            always @(posedge clk ) begin
                data_fifo_rdata_q[i] <= data_fifo_rdata[i];
                m_axis_tdata[i*64+:64] <= data_fifo_rdata_q[4'(read_start_num_d[4]+i)];
            end
        end
    endgenerate

    always @(posedge clk ) begin
        data_empty_d[2]  <= ren_last_q ? {1'b1,pkt_len_d1[6:0]} : {1'b0,7'd0};
        data_empty_d[3]  <= data_empty_d[2];
        data_uerr_d[3:2] <= {data_uerr_d[2],pkt_user_err_d1};
        data_time_d[3:2] <= {data_time_d[2],pkt_time_d1};
        data_fifo_ren_d3 <= |data_fifo_ren;
    end

    // 输出寄存多一级：数据 FIFO 是 M20K、输出不寄存，读出本身就占去大半拍，原来读出后直接接起点 16 选 1（两级 LUT）
    // 进 m_axis_tdata。现在读出先进 data_fifo_rdata_q（不复位、不带使能），选择挪到下一拍用 read_start_num_d[4]；
    // 其余输出跟着在 *_pre 多寄存一拍（teop 的复位留在 *_pre 上，与原来位置相同），全部输出 = 原来的输出晚 1 拍。
    // 本模块的 m_axis_tready 在顶层接 1、没有反压，读侧（info_fifo_ren / data_fifo_ren）的时序不变，只是延迟多 1 个 mac 拍；
    // 两路 data_concat 同样晚 1 拍，两路之间的先后关系不变。
    reg                                 tvalid_pre;
    reg         [6:0]                   tempty_pre;
    reg         [2:0]                   tuerr_pre;
    reg         [63:0]                  timestp_pre;
    reg                                 teop_pre;
    always @(posedge clk ) begin
        tvalid_pre        <= data_fifo_ren_d3;
        tempty_pre        <= data_empty_d[3][6:0];
        tuerr_pre         <= data_uerr_d[3];
        timestp_pre       <= data_time_d[3];

        if(!rst_n)
            teop_pre      <= 1'b0;
        else 
            teop_pre      <= data_empty_d[3][7];

        m_axis_tvalid     <= tvalid_pre;
        m_axis_tempty     <= tempty_pre;
        m_axis_tuerr      <= tuerr_pre;
        m_axis_timestp    <= timestp_pre;
        m_axis_teop       <= teop_pre;
    end

    generate
        for (genvar i=0 ; i<16 ; i=i+1) begin
            sfifo  #(
                .ALMOST_EMPTY       (10     ),
                .ALMOST_AFULL       (500    ),
                .FIFO_TYPE          ("M20K" ),
                .SHOWAHEAD          ("OFF"  ),
                .DEPTH              (512    ),
                .WIDTH              (64     )
            )
            data_fifo0
            (
                .aclr               (!rst_n),
                .clock              (clk),
                .wrreq              (data_fifo_wen[3][i]),
                .data               (data_fifo_wdata[i]),
                .almost_full        (data_fifo_afull[i]),
                .full               (),
                .rdreq              (data_fifo_ren[i]),
                .q                  (data_fifo_rdata[i]),
                .almost_empty       (),
                .empty              (data_fifo_empty[i]),
                .usedw              ()
            );
        end  
    endgenerate
    
    sfifo  #(
        .ALMOST_EMPTY       (8      ),
        .ALMOST_AFULL       (100    ),
        .FIFO_TYPE          ("M20K" ),
        .SHOWAHEAD          ("ON"   ),
        .DEPTH              (512    ),
        .WIDTH              (INFO_W+INFO_X)
    )
    info_fifo0
    (
        .aclr               (!rst_n),
        .clock              (clk),
        .wrreq              (info_fifo_wen[8]),
        .data               ({info_fifo_wext,info_fifo_wdata[8]}),
        .almost_full        (info_fifo_afull),
        .full               (),
        .rdreq              (info_fifo_ren  ),
        .q                  (info_fifo_rdata),
        .almost_empty       (info_fifo_pempty),
        .empty              (info_fifo_empty),
        .usedw              ()
    );
endmodule
`resetall
