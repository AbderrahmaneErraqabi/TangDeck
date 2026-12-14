set root [lindex $argv 0]
if {$root eq ""} {
    set root [file normalize [file join [file dirname [info script]] ".."]]
}

set gen_dir [file normalize [file join [pwd] "gen"]]
file mkdir $gen_dir
set cfg_sv [file join $gen_dir "cfg_define.sv"]
set fp [open $cfg_sv "w"]
if {$argc >= 2 && [lindex $argv 1] ne ""} {
    foreach m [split [lindex $argv 1] ";"] {
        set m_trim [string trim $m]
        if {$m_trim ne ""} {
            puts $fp "`define $m_trim"
        }
    }
}
close $fp

set_device GW2AR-LV18QN88C8/I7 -device_version C
set_option -output_base_name tangdeck_phase5_6_72m
set_option -top_module tangdeck_phase5_6_top
set_option -verilog_std sysv2017
set_option -multi_file_compilation_unit 1
set_option -include_path "$root/rtl/dsp"
set_option -use_mspi_as_gpio 1
set_option -use_sspi_as_gpio 1
set_option -use_ready_as_gpio 1
set_option -use_done_as_gpio 1
set_option -rw_check_on_ram 0
set_option -timing_driven 1
set_option -place_option 1
set_option -route_option 1
set_option -replicate_resources 1
set_option -gen_text_timing_rpt 1
set_option -bit_compress 0

add_file -type verilog $cfg_sv
add_file -type verilog "$root/rtl/common/reset_sync.sv"
add_file -type verilog "$root/rtl/common/sync_fifo.sv"
add_file -type verilog "$root/rtl/common/uart_rx.sv"
add_file -type verilog "$root/rtl/common/uart_tx.sv"
add_file -type verilog "$root/rtl/audio/async_fifo_gray.sv"
add_file -type verilog "$root/rtl/audio/i2s_tx_24bit.sv"
add_file -type verilog "$root/rtl/dsp/fixed_point_pkg.sv"
add_file -type verilog "$root/rtl/dsp/param_smoother.sv"
add_file -type verilog "$root/rtl/dsp/xfade_lut.sv"
add_file -type verilog "$root/rtl/dsp/dj_eq_filter_core.sv"
add_file -type verilog "$root/rtl/dsp/mixer_core.sv"
add_file -type verilog "$root/rtl/dsp/master_soft_limiter.sv"
add_file -type verilog "$root/rtl/dsp/vu_meter_bank.sv"
add_file -type verilog "$root/rtl/dsp/fft256_spectrum.sv"
add_file -type verilog "$root/rtl/dsp/dsp_perf_counters.sv"
add_file -type verilog "$root/rtl/dsp/deck_engine_dual.sv"
add_file -type verilog "$root/rtl/mem/gw2ar_sdram_ctrl.sv"
add_file -type verilog "$root/rtl/mem/sdram_stream_fifo.sv"
add_file -type verilog "$root/rtl/mem/sdram_arbiter.sv"
add_file -type verilog "$root/rtl/mem/mix_recorder.sv"
add_file -type verilog "$root/rtl/proto/hw_event_logger.sv"
add_file -type verilog "$root/rtl/proto/uart_proto_v3.sv"
add_file -type verilog "$root/rtl/top/tangdeck_phase5_6_top.sv"
add_file -type cst "$root/constraints/tang_nano_20k_phase5_6.cst"
add_file -type sdc "$root/constraints/tang_nano_20k_phase5_6_72m.sdc"

run all
