// Phase 4A Timing Constraints: 27.000 MHz input + 72.000 MHz rPLL #1 (CLKOUT=clk_sys, CLKOUTP=O_sdram_clk)
create_clock -name clk_27m -period 37.037 -waveform {0 18.518} [get_ports {clk_27m}]
create_generated_clock -name clk_sys -source [get_ports {clk_27m}] -master_clock clk_27m -divide_by 3 -multiply_by 8 [get_pins {u_rpll/CLKOUT}]
create_generated_clock -name clk_sdram_out -source [get_ports {clk_27m}] -master_clock clk_27m -divide_by 3 -multiply_by 8 [get_pins {u_rpll/CLKOUTP}]
set_clock_groups -asynchronous -group [get_clocks {clk_27m}] -group [get_clocks {clk_sys clk_sdram_out}]
set_false_path -from [get_ports {uart_rx btn_s1 btn_s2}]
set_false_path -to [get_ports {uart_tx led_n[*]}]
// SDRAM SiP die internal IO timing is governed by O_sdram_clk phase alignment (calibrated via CLKOUTP PSDA_SEL)
set_false_path -from [get_ports {IO_sdram_dq[*]}]
set_false_path -to [get_ports {O_sdram_clk O_sdram_cke O_sdram_cs_n O_sdram_cas_n O_sdram_ras_n O_sdram_wen_n O_sdram_dqm[*] O_sdram_addr[*] O_sdram_ba[*] IO_sdram_dq[*]}]
