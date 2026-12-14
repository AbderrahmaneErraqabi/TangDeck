// Phase 5A + 6 Timing Constraints:
//   clk_27m:      27.000 MHz input
//   rPLL #1:      72.000 MHz clk_sys (CLKOUT) + clk_sdram_out (CLKOUTP, 135.0 deg)
//   rPLL #2:      12.294643 MHz clk_i2s (CLKOUTD = 27 * 51 / 112)
create_clock -name clk_27m -period 37.037 -waveform {0 18.518} [get_ports {clk_27m}]
create_generated_clock -name clk_sys -source [get_ports {clk_27m}] -master_clock clk_27m -divide_by 3 -multiply_by 8 [get_pins {u_rpll/CLKOUT}]
create_generated_clock -name clk_sdram_out -source [get_ports {clk_27m}] -master_clock clk_27m -divide_by 3 -multiply_by 8 [get_pins {u_rpll/CLKOUTP}]
create_generated_clock -name clk_i2s -source [get_ports {clk_27m}] -master_clock clk_27m -divide_by 112 -multiply_by 51 [get_pins {u_rpll_i2s/CLKOUTD}]

set_clock_groups -asynchronous -group [get_clocks {clk_27m}] -group [get_clocks {clk_sys clk_sdram_out}] -group [get_clocks {clk_i2s}]

set_false_path -from [get_ports {uart_rx btn_s1 btn_s2}]
set_false_path -to [get_ports {uart_tx led_n[*] i2s_bck i2s_lrck i2s_data}]
// SDRAM SiP die internal IO timing is governed by O_sdram_clk phase alignment (calibrated via CLKOUTP PSDA_SEL)
set_false_path -from [get_ports {IO_sdram_dq[*]}]
set_false_path -to [get_ports {O_sdram_clk O_sdram_cke O_sdram_cs_n O_sdram_cas_n O_sdram_ras_n O_sdram_wen_n O_sdram_dqm[*] O_sdram_addr[*] O_sdram_ba[*] IO_sdram_dq[*]}]
