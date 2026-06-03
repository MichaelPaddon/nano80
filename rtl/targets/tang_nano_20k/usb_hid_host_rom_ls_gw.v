// Gowin-friendly variant of the nand2mario usb_hid_host_rom module.
//
// Differences from the upstream nand2mario rom (which we removed from
// the vendor copy because its $readmemh expects the .hex file in the
// current synthesis working directory):
//
//   - Initialises from a project-rooted path so the
//     `find third_party rtl/targets/$(TARGET) -name '*.v'` glob in the
//     Makefile can synth this from the project root.
//   - Renamed to usb_hid_host_rom_ls so it doesn't collide with the
//     m1nl dual-speed core's `usb_hid_host_rom` module (a deliberate
//     local rename — see third_party/usb_hid_host_ls/rtl/usb_hid_host.v
//     for the matching renamings of usb_hid_host → _ls and ukp → _ls).
//
// Functionally identical: 536 x 4-bit synchronous-read ROM.

`default_nettype none
`timescale 1ns / 1ps

module usb_hid_host_rom_ls (
  input  wire        clk,
  input  wire [13:0] adr,
  output reg  [3:0]  data
);

  reg [3:0] mem [0:535];

  initial
    $readmemh("third_party/usb_hid_host_ls/rom/usb_hid_host_rom.hex", mem);

  always @(posedge clk)
    data <= mem[adr];

endmodule

`default_nettype wire
