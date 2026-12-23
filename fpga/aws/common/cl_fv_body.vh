// Body of every CL in this repository: one design with the standard port list (docs/interface.md)
// behind the OCL AXI-Lite port. Included by the top module that scripts/build_cl.py generates;
// FV_DUT names the design, FV_BUILD_ID holds the first 32 bits of the commit.
//   OCL (AppPF BAR0)  -> design registers        SDA (MgmtPF BAR4) -> AWS_CLK_GEN
//   clk_main_a0 (250 MHz) -> clk_main            clk_extra_b0      -> clk_dut
`include "cl_id_defines.vh"
`include "unused_flr_template.inc"
`include "unused_apppf_irq_template.inc"
`include "unused_dma_pcis_template.inc"
`include "unused_pcim_template.inc"

    logic rst_main_n_sync;
    always_ff @(posedge clk_main_a0) rst_main_n_sync <= rst_main_n;
`include "unused_ddr_template.inc"

    assign cl_sh_id0         = `CL_SH_ID0;
    assign cl_sh_id1         = `CL_SH_ID1;
    assign cl_sh_status0     = 32'd0;
    assign cl_sh_status1     = 32'd0;
    assign cl_sh_status2     = 32'd0;
    assign cl_sh_status_vled = 16'd0;

    logic clk_dut, rst_dut_n;

    // The build and runtime tools look for this instance name.
    aws_clk_gen AWS_CLK_GEN (
        .i_clk_main_a0       (clk_main_a0),
        .i_rst_main_n        (rst_main_n_sync),
        .i_clk_hbm_ref       (clk_hbm_ref),
        .s_axil_ctrl_awaddr  (sda_cl_awaddr),
        .s_axil_ctrl_awvalid (sda_cl_awvalid),
        .s_axil_ctrl_awready (cl_sda_awready),
        .s_axil_ctrl_wdata   (sda_cl_wdata),
        .s_axil_ctrl_wstrb   (4'hF),
        .s_axil_ctrl_wvalid  (sda_cl_wvalid),
        .s_axil_ctrl_wready  (cl_sda_wready),
        .s_axil_ctrl_bresp   (cl_sda_bresp),
        .s_axil_ctrl_bvalid  (cl_sda_bvalid),
        .s_axil_ctrl_bready  (sda_cl_bready),
        .s_axil_ctrl_araddr  (sda_cl_araddr),
        .s_axil_ctrl_arvalid (sda_cl_arvalid),
        .s_axil_ctrl_arready (cl_sda_arready),
        .s_axil_ctrl_rdata   (cl_sda_rdata),
        .s_axil_ctrl_rresp   (cl_sda_rresp),
        .s_axil_ctrl_rvalid  (cl_sda_rvalid),
        .s_axil_ctrl_rready  (sda_cl_rready),
        .o_clk_hbm_ref       (),
        .o_clk_main_a0       (),
        .o_clk_extra_a1      (),
        .o_clk_extra_a2      (),
        .o_clk_extra_a3      (),
        .o_clk_extra_b0      (clk_dut),
        .o_clk_extra_b1      (),
        .o_clk_extra_c0      (),
        .o_clk_extra_c1      (),
        .o_clk_hbm_axi       (),
        .o_cl_rst_hbm_axi_n  (),
        .o_cl_rst_hbm_ref_n  (),
        .o_cl_rst_c1_n       (),
        .o_cl_rst_c0_n       (),
        .o_cl_rst_b1_n       (),
        .o_cl_rst_b0_n       (rst_dut_n),
        .o_cl_rst_a3_n       (),
        .o_cl_rst_a2_n       (),
        .o_cl_rst_a1_n       (),
        .o_cl_rst_main_n     ()
    );

    // The bridge uses the reset of the shell, not that of AWS_CLK_GEN: it must answer on OCL also
    // while the generated clocks are held in reset.
    `FV_DUT #(.BUILD_ID(`FV_BUILD_ID)) u_dut (
        .clk_main   (clk_main_a0),
        .rst_main_n (rst_main_n_sync),
        .s_awaddr   (ocl_cl_awaddr),
        .s_awvalid  (ocl_cl_awvalid),
        .s_awready  (cl_ocl_awready),
        .s_wdata    (ocl_cl_wdata),
        .s_wvalid   (ocl_cl_wvalid),
        .s_wready   (cl_ocl_wready),
        .s_bresp    (cl_ocl_bresp),
        .s_bvalid   (cl_ocl_bvalid),
        .s_bready   (ocl_cl_bready),
        .s_araddr   (ocl_cl_araddr),
        .s_arvalid  (ocl_cl_arvalid),
        .s_arready  (cl_ocl_arready),
        .s_rdata    (cl_ocl_rdata),
        .s_rresp    (cl_ocl_rresp),
        .s_rvalid   (cl_ocl_rvalid),
        .s_rready   (ocl_cl_rready),
        .clk_dut    (clk_dut),
        .rst_dut_n  (rst_dut_n)
    );
