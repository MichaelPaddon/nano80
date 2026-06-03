// Gowin-friendly variant of the upstream usb_hid_host_rom module.
//
// Differences from third_party/usb_hid_host_dual/rtl/usb_hid_host_rom.v
// (which we removed from the vendor copy because its $readmemh expects
// the .mem file in the current synthesis working directory):
//
//   - Initialises from a project-rooted path so the `find third_party
//     rtl/targets/$(TARGET) -name '*.v'` glob in the top-level Makefile
//     can synth this from the project root without copying the .mem
//     around the tree.
//
// Functionally identical: 1024 x 4-bit synchronous-read ROM.

`default_nettype none
`timescale 1ns / 1ps

module usb_hid_host_rom (
  input  wire       clk,
  input  wire [9:0] addr,
  output reg  [3:0] dout,
  input  wire       en
);

  reg [3:0] mem [0:1023];

  initial
    $readmemh("third_party/usb_hid_host_dual/rom/usb_hid_host_rom.mem", mem);

  always @(posedge clk)
    if (en)
      dout <= mem[addr];

endmodule

`default_nettype wire
