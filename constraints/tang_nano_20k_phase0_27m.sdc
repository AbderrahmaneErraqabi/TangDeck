// Config A: 27.000 MHz bare-metal clock constraints
create_clock -name clk_27m -period 37.037 -waveform {0 18.518} [get_ports {clk_27m}]
set_false_path -from [get_ports {uart_rx btn_s1 btn_s2}]
set_false_path -to [get_ports {uart_tx led_n[*]}]
