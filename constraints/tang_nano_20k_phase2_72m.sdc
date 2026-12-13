// Phase 2 Timing Constraints: 27.000 MHz input + 72.000 MHz rPLL generated clock
create_clock -name clk_27m -period 37.037 -waveform {0 18.518} [get_ports {clk_27m}]
create_generated_clock -name clk_sys -source [get_ports {clk_27m}] -master_clock clk_27m -divide_by 3 -multiply_by 8 [get_pins {u_rpll/CLKOUT}]
set_clock_groups -asynchronous -group [get_clocks {clk_27m}] -group [get_clocks {clk_sys}]
set_false_path -from [get_ports {uart_rx btn_s1 btn_s2}]
set_false_path -to [get_ports {uart_tx led_n[*]}]
