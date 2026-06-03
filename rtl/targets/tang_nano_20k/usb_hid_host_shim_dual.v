// Verilog shim around the dual-speed (LS + FS) usb_hid_host core
// at third_party/usb_hid_host_dual/rtl/usb_hid_host.v.
//
// Two responsibilities:
//
//  1. Convert the core's split tristate (usb_dm_i/o/oe + usb_dp_i/o/oe)
//     into the bidirectional `inout` pads the VHDL wrapper and target
//     top use today, by instantiating Gowin tristate IO macros.
//
//  2. Re-export the core's 6-key + modifier-byte output as flat 8-bit
//     ports the VHDL wrapper can declare cleanly. Also rename
//     `full_report` to `pkt_rdy` to dodge VHDL's reserved word.
//
// The microcode ROM is also instantiated here so the wrapper doesn't
// need to know about its existence.

`default_nettype none
`timescale 1ns / 1ps

module usb_hid_host_shim_dual (
  input  wire       usbclk,        // 60 MHz
  input  wire       usbrst_n,      // active-low; shim inverts for the core

  // Split tristate USB pins. Top-level inout is wrapped by the target
  // VHDL with a conditional-assign that yosys-himbaechel reliably
  // infers as a Gowin IOBUF when the assign lives on the same module
  // that owns the pin constraint.
  input  wire       usb_dm_i,
  input  wire       usb_dp_i,
  output wire       usb_dm_o,
  output wire       usb_dp_o,
  output wire       usb_oe,

  output wire [1:0] typ,           // 00 none, 01 keyboard, 10 mouse, 11 gamepad
  output wire       pkt_rdy,       // pulses on each full HID report
  output wire       conerr,
  output wire       enum_ok,       // sticky: '1' once any keyboard report seen

  // Bring-up diagnostics — drives LED2..5.
  output wire       dbg_connected,
  output wire       dbg_full_speed,
  output wire [63:0] dbg_hid_regs,    // {regs[7..0]} from upper level;
                                      // |regs[] tells us whether any save
                                      // op completed, i.e. whether
                                      // enumeration got past the first
                                      // GET_DESCRIPTOR Device.

  output wire [7:0] key_modifiers,
  output wire [7:0] key_0,
  output wire [7:0] key_1,
  output wire [7:0] key_2,
  output wire [7:0] key_3,
  output wire [7:0] key_4,
  output wire [7:0] key_5
);

  // -----------------------------------------------------------------
  // Microcode ROM
  // -----------------------------------------------------------------
  wire [9:0] rom_addr;
  wire [3:0] rom_dout;
  wire       rom_en;

  usb_hid_host_rom u_rom (
    .clk  (usbclk),
    .addr (rom_addr),
    .en   (rom_en),
    .dout (rom_dout)
  );

  // -----------------------------------------------------------------
  // The dual-speed core
  // -----------------------------------------------------------------
  wire        full_report_w;
  wire [1:0]  typ_w;

  usb_hid_host #(
    .FULL_SPEED       (1),
    .KEYBOARD_SUPPORT (1),
    .MOUSE_SUPPORT    (0),
    .GAME_SUPPORT     (0)
  ) u_core (
    .clk        (usbclk),
    .reset      (~usbrst_n),
    .cs         (1'b1),

    .usb_dm_i   (usb_dm_i),
    .usb_dp_i   (usb_dp_i),
    .usb_dm_o   (usb_dm_o),
    .usb_dp_o   (usb_dp_o),
    .usb_oe     (usb_oe),

    .typ            (typ_w),
    .full_report    (full_report_w),
    .connerr        (conerr),
    .busy           (),

    .key_modifiers  (key_modifiers),
    .key_0          (key_0),
    .key_1          (key_1),
    .key_2          (key_2),
    .key_3          (key_3),
    .key_4          (key_4),
    .key_5          (key_5),

    // Mouse outputs unused with MOUSE_SUPPORT=0
    .mouse_btn      (),
    .mouse_dx       (),
    .mouse_dy       (),

    // Gamepad outputs unused with GAME_SUPPORT=0
    .game_l (), .game_r (), .game_u (), .game_d (),
    .game_a (), .game_b (), .game_x (), .game_y (),
    .game_sel (), .game_sta (),
    .game_extra (),

    .dbg_hid_report  (),
    .dbg_hid_regs    (dbg_hid_regs),
    .dbg_connected   (dbg_connected),
    .dbg_full_speed  (dbg_full_speed),

    .rom_addr (rom_addr),
    .rom_dout (rom_dout),
    .rom_en   (rom_en)
  );

  assign typ     = typ_w;
  assign pkt_rdy = full_report_w;

  // -----------------------------------------------------------------
  // Enumeration-OK status: latch to '1' on the first keyboard report.
  // Cleared by reset. This drives a board status LED so first-light
  // testing on the new breakout PCB is one glance.
  // -----------------------------------------------------------------
  reg enum_ok_r = 1'b0;
  always @(posedge usbclk or negedge usbrst_n)
    if (!usbrst_n)
      enum_ok_r <= 1'b0;
    else if (full_report_w && typ_w == 2'b01)
      enum_ok_r <= 1'b1;

  assign enum_ok = enum_ok_r;

endmodule

`default_nettype wire
