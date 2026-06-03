// Blackbox declarations for Gowin primitives instantiated from
// SystemVerilog. slang needs these to elaborate the parsing tree;
// the real primitives are resolved later by synth_gowin.

(* blackbox *)
module OSER10 (
    output Q,
    input  D0, D1, D2, D3, D4, D5, D6, D7, D8, D9,
    input  PCLK,
    input  FCLK,
    input  RESET
);
endmodule
