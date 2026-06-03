// Verilog shim around the LS-only nand2mario usb_hid_host core at
// third_party/usb_hid_host_ls/rtl/usb_hid_host.v (vendored as
// usb_hid_host_ls, ukp_ls, usb_hid_host_rom_ls — see that file's
// Local-patch header).
//
// Responsibilities:
//   1. Re-export `report` as `pkt_rdy` so the VHDL wrapper can declare
//      it without hitting VHDL's reserved word.
//   2. Drop mouse / gamepad outputs (KEYBOARD-only build).
//   3. Tie key_5 and key_6 to 0 so the existing 6-key VHDL wrapper
//      can stay unchanged — nand2mario only exposes 4 simultaneous
//      keys (key1..key4); the wrapper's pressed-bitmap logic
//      gracefully handles 0 = "no key".

`default_nettype none
`timescale 1ns / 1ps

module usb_hid_host_shim_ls (
  input  wire       usbclk,        // 12 MHz — note: this is HALF the
                                    // m1nl shim's clock; LS-only core
                                    // expects 12 MHz directly (no
                                    // internal prescaler)
  input  wire       usbrst_n,      // active-low

  // Split tristate USB pins. The conditional-assign at the target top
  // converts these back to a bidirectional `inout` port that yosys
  // infers as a Gowin IOBUF.
  input  wire       usb_dm_i,
  input  wire       usb_dp_i,
  output wire       usb_dm_o,
  output wire       usb_dp_o,
  output wire       usb_oe,

  output wire [1:0] typ,           // 00 none, 01 keyboard, 10 mouse, 11 gamepad
  output wire       pkt_rdy,       // pulses on each full HID report (= `report`)
  output wire       conerr,
  output wire       enum_ok,       // sticky: '1' once any keyboard report seen

  // Bring-up diagnostics (debug).
  output wire [63:0] dbg_hid_report,

  output wire [7:0] key_modifiers,
  output wire [7:0] key_0,
  output wire [7:0] key_1,
  output wire [7:0] key_2,
  output wire [7:0] key_3,
  output wire [7:0] key_4,
  output wire [7:0] key_5
);

  // -----------------------------------------------------------------
  // The LS-only core (nand2mario's usb_hid_host, renamed _ls)
  // -----------------------------------------------------------------
  wire        report_w;
  wire [1:0]  typ_w;
  wire [7:0]  k1_w, k2_w, k3_w, k4_w;
  wire [7:0]  mb_w; wire signed [7:0] mdx_w, mdy_w;
  wire        gl_w, gr_w, gu_w, gd_w;
  wire        ga_w, gb_w, gx_w, gy_w, gsel_w, gsta_w;

  usb_hid_host_ls u_core (
    .usbclk        (usbclk),
    .usbrst_n      (usbrst_n),

    .usb_dm_i      (usb_dm_i),
    .usb_dp_i      (usb_dp_i),
    .usb_dm_o      (usb_dm_o),
    .usb_dp_o      (usb_dp_o),
    .usb_oe        (usb_oe),

    .typ           (typ_w),
    .report        (report_w),
    .conerr        (conerr),

    .key_modifiers (key_modifiers),
    .key1          (k1_w),
    .key2          (k2_w),
    .key3          (k3_w),
    .key4          (k4_w),

    .mouse_btn     (mb_w),
    .mouse_dx      (mdx_w),
    .mouse_dy      (mdy_w),

    .game_l (gl_w), .game_r (gr_w), .game_u (gu_w), .game_d (gd_w),
    .game_a (ga_w), .game_b (gb_w), .game_x (gx_w), .game_y (gy_w),
    .game_sel (gsel_w), .game_sta (gsta_w),

    .dbg_hid_report (dbg_hid_report)
  );

  // 6-key facade for the existing VHDL wrapper. The nand2mario core
  // exposes 4 simultaneous keys; pad with zeros so the wrapper's
  // pressed-bitmap loop (which skips keys == 0) stays unchanged.
  assign typ     = typ_w;
  assign pkt_rdy = report_w;
  assign key_0   = k1_w;
  assign key_1   = k2_w;
  assign key_2   = k3_w;
  assign key_3   = k4_w;
  assign key_4   = 8'h00;
  assign key_5   = 8'h00;

  // -----------------------------------------------------------------
  // Enumeration-OK status: latch to '1' on the first keyboard report.
  // Cleared by reset.
  // -----------------------------------------------------------------
  reg enum_ok_r = 1'b0;
  always @(posedge usbclk or negedge usbrst_n)
    if (!usbrst_n)
      enum_ok_r <= 1'b0;
    else if (report_w && typ_w == 2'b01)
      enum_ok_r <= 1'b1;

  assign enum_ok = enum_ok_r;

endmodule

`default_nettype wire
