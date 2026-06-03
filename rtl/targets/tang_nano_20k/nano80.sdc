# Timing constraints for nano80 on Tang Nano 20k.
#
# Clock domains (PLL outputs / derived strobes):
#   pix_clk     74.25 MHz  — pixel clock + Z80 + SoC + cassette + video controller
#   pix_clk_5x  371.25 MHz — TMDS serial clock (5x pix_clk, for hdmi serializer)
#   sdram_clk    48 MHz    — SDRAM byte-port controller + PicoRV32 SoC
#   usb_clk      12 MHz    — UKP microcode core in usb_hid_host
#
# aud_clk is a 48 kHz STROBE register-derived from pix_clk inside
# nano80_tn20k.vhd; nextpnr treats its register output as a clock
# (yielding nonsense Fmax in the unconstrained report). We don't
# constrain it: the HDMI shim consumes the strobe inside the pix_clk
# domain.

create_clock -name pix_clk    -period 13.468 [get_nets pix_clk]
create_clock -name pix_clk_5x -period  2.694 [get_nets pix_clk_5x]
create_clock -name sdram_clk  -period 20.833 [get_nets sdram_clk]
create_clock -name usb_clk    -period 83.333 [get_nets usb_clk_12]
