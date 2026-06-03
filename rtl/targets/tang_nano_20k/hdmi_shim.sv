// SystemVerilog shim around third_party/hdmi/hdmi.sv.
//
// Reasons this shim exists:
//   1) hdmi.sv declares its audio input as an unpacked array port
//        input logic [AUDIO_BIT_WIDTH-1:0] audio_sample_word [1:0]
//      which doesn't bind cleanly from VHDL through ghdl-yosys-plugin.
//      Here we accept two packed L/R words and assemble the unpacked
//      array internally.
//   2) Slang doesn't propagate SV `parameter` values back to a VHDL
//      generic across the read_slang / ghdl-import boundary. So this
//      shim hard-codes the HDMI mode (720p60 + 48 kHz 16-bit audio,
//      HDMI not DVI) — the only mode nano80 v1 uses on the Tang Nano
//      20k. Edit here for a future config switch.

module hdmi_shim (
    input  logic        clk_pixel_x5,
    input  logic        clk_pixel,
    input  logic        clk_audio,
    input  logic        reset,
    input  logic [23:0] rgb,
    input  logic [15:0] audio_l,
    input  logic [15:0] audio_r,
    output logic [2:0]  tmds,
    output logic        tmds_clock
);

    logic [15:0] audio_sample_word [1:0];
    assign audio_sample_word[0] = audio_l;
    assign audio_sample_word[1] = audio_r;

    hdmi #(
        .VIDEO_ID_CODE   (4),      // 1280x720p60
        .DVI_OUTPUT      (1'b0),   // HDMI mode (with audio data islands)
        .AUDIO_RATE      (48000),
        .AUDIO_BIT_WIDTH (16)
    ) u_hdmi (
        .clk_pixel_x5      (clk_pixel_x5),
        .clk_pixel         (clk_pixel),
        .clk_audio         (clk_audio),
        .reset             (reset),
        .rgb               (rgb),
        .audio_sample_word (audio_sample_word),
        .tmds              (tmds),
        .tmds_clock        (tmds_clock)
    );

endmodule
