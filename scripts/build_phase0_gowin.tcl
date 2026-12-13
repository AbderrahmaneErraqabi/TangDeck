# Gowin EDA CLI build script (gw_sh.exe) for TangDeck Phase 0
# Usage: gw_sh.exe scripts/build_phase0_gowin.tcl <CFG_27M|CFG_72M|CFG_96M>

set cfg "CFG_72M"
if {$argc > 0} {
    set cfg [lindex $argv 0]
}

set_device -name GW2AR-18C GW2AR-LV18QN88C8/I7

add_file -type verilog "rtl/common/reset_sync.sv"
add_file -type verilog "rtl/common/uart_tx.sv"
add_file -type verilog "rtl/common/uart_rx.sv"
add_file -type verilog "rtl/common/crc16_ccitt.sv"
add_file -type verilog "rtl/common/sync_fifo.sv"
add_file -type verilog "rtl/common/phase0_diag_engine.sv"
add_file -type verilog "rtl/top/tangdeck_phase0_top.sv"
add_file -type cst     "constraints/tang_nano_20k_phase0.cst"

if {$cfg eq "CFG_27M"} {
    add_file -type sdc "constraints/tang_nano_20k_phase0_27m.sdc"
    set_option -verilog_std sysv2017
    set_option -top_module tangdeck_phase0_top
    set_option -include_path "rtl/common"
    set_option -define "CFG_27M"
    set_option -output_base_name "tangdeck_phase0_27m"
} elseif {$cfg eq "CFG_96M"} {
    add_file -type sdc "constraints/tang_nano_20k_phase0_96m.sdc"
    set_option -verilog_std sysv2017
    set_option -top_module tangdeck_phase0_top
    set_option -include_path "rtl/common"
    set_option -define "CFG_96M"
    set_option -output_base_name "tangdeck_phase0_96m"
} else {
    add_file -type sdc "constraints/tang_nano_20k_phase0_72m.sdc"
    set_option -verilog_std sysv2017
    set_option -top_module tangdeck_phase0_top
    set_option -include_path "rtl/common"
    set_option -define "CFG_72M"
    set_option -output_base_name "tangdeck_phase0_72m"
}

run all
