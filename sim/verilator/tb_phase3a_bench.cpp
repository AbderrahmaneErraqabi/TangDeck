#include "Vtangdeck_phase3a_bench_top.h"
#include "verilated.h"

#include <cstdint>
#include <cstdlib>
#include <iostream>
#include <vector>

double sc_time_stamp() { return 0.0; }

namespace {

uint16_t crc16_ccitt_false(const uint8_t* data, size_t len) {
    uint16_t crc = 0xFFFFU;
    for (size_t i = 0; i < len; ++i) {
        crc ^= static_cast<uint16_t>(data[i]) << 8;
        for (int b = 0; b < 8; ++b) {
            if (crc & 0x8000U) {
                crc = static_cast<uint16_t>((crc << 1) ^ 0x1021U);
            } else {
                crc = static_cast<uint16_t>(crc << 1);
            }
        }
    }
    return crc;
}

void push_u16_le(std::vector<uint8_t>& buf, uint16_t v) {
    buf.push_back(static_cast<uint8_t>(v & 0xFFU));
    buf.push_back(static_cast<uint8_t>((v >> 8) & 0xFFU));
}

uint16_t read_u16_le(const uint8_t* p) {
    return static_cast<uint16_t>(p[0]) | (static_cast<uint16_t>(p[1]) << 8);
}

uint32_t read_u32_le(const uint8_t* p) {
    return static_cast<uint32_t>(p[0]) |
           (static_cast<uint32_t>(p[1]) << 8) |
           (static_cast<uint32_t>(p[2]) << 16) |
           (static_cast<uint32_t>(p[3]) << 24);
}

std::vector<uint8_t> build_cmd(uint8_t cmd, uint8_t seq, const std::vector<uint8_t>& pay, bool corrupt_crc = false) {
    std::vector<uint8_t> pkt;
    pkt.push_back(0xAA);
    pkt.push_back(0x55);
    pkt.push_back(0x01);
    pkt.push_back(cmd);
    pkt.push_back(seq);
    pkt.push_back(static_cast<uint8_t>(pay.size()));
    pkt.insert(pkt.end(), pay.begin(), pay.end());
    uint16_t crc = crc16_ccitt_false(pkt.data() + 2, pkt.size() - 2);
    if (corrupt_crc) crc ^= 0x0001U;
    pkt.push_back(static_cast<uint8_t>((crc >> 8) & 0xFFU));
    pkt.push_back(static_cast<uint8_t>(crc & 0xFFU));
    return pkt;
}

struct ReplyFrame {
    uint8_t cmd;
    uint8_t seq;
    std::vector<uint8_t> payload;
};

struct StreamPacket {
    uint16_t seq16;
    uint8_t flags;
    std::vector<uint8_t> payload;
};

class BenchSim {
public:
    BenchSim() : dut_(new Vtangdeck_phase3a_bench_top) {
        dut_->clk_27m = 0;
        dut_->uart_rx = 1;
        dut_->btn_s1 = 0;
        dut_->btn_s2 = 0;
        dut_->eval();
        step_cycles(40);
    }

    ~BenchSim() {
        dut_->final();
        delete dut_;
    }

    void set_bit_ticks(uint16_t bt) {
        bit_ticks_ = bt;
        // Re-sync TX byte decoder cleanly at baud transitions
        tx_in_frame_ = false;
    }

    void step_cycle(uint8_t rx_bit = 1) {
        dut_->clk_27m = 0;
        dut_->uart_rx = rx_bit;
        dut_->eval();
        poll_uart_tx();
        dut_->clk_27m = 1;
        dut_->eval();
        dut_->clk_27m = 0;
        dut_->eval();
    }

    void step_cycles(uint64_t n, uint8_t rx_bit = 1) {
        for (uint64_t i = 0; i < n; ++i) {
            step_cycle(rx_bit);
        }
    }

    void send_byte(uint8_t b) {
        step_cycles(bit_ticks_, 0);
        for (int i = 0; i < 8; ++i) {
            step_cycles(bit_ticks_, (b >> i) & 1U);
        }
        step_cycles(bit_ticks_, 1);
    }

    void send_packet(const std::vector<uint8_t>& pkt) {
        for (uint8_t b : pkt) send_byte(b);
    }

    void parse_rx_stream() {
        while (rx_buf_.size() >= 6) {
            if (rx_buf_[0] != 0xAA || (rx_buf_[1] != 0x55 && rx_buf_[1] != 0x56)) {
                rx_buf_.erase(rx_buf_.begin());
                continue;
            }
            if (rx_buf_[1] == 0x56) {
                const uint8_t len = rx_buf_[5];
                const size_t total = 8U + len;
                if (rx_buf_.size() < total) break;
                const uint16_t exp = crc16_ccitt_false(rx_buf_.data() + 2, 4U + len);
                const uint16_t got = (static_cast<uint16_t>(rx_buf_[6U + len]) << 8) | rx_buf_[7U + len];
                if (exp != got) {
                    std::cerr << "[FAIL] Reply CRC mismatch\n";
                    std::exit(1);
                }
                ReplyFrame r;
                r.cmd = rx_buf_[3];
                r.seq = rx_buf_[4];
                r.payload.assign(rx_buf_.begin() + 6, rx_buf_.begin() + 6 + len);
                replies_.push_back(std::move(r));
                rx_buf_.erase(rx_buf_.begin(), rx_buf_.begin() + static_cast<ptrdiff_t>(total));
            } else {
                const uint16_t pay_len = static_cast<uint16_t>(rx_buf_[5]) + 1U;
                const size_t total = 8U + pay_len;
                if (rx_buf_.size() < total) break;
                const uint16_t exp = crc16_ccitt_false(rx_buf_.data() + 2, 4U + pay_len);
                const uint16_t got = (static_cast<uint16_t>(rx_buf_[6U + pay_len]) << 8) | rx_buf_[7U + pay_len];
                if (exp != got) {
                    std::cerr << "[FAIL] Stream packet CRC mismatch\n";
                    std::exit(1);
                }
                StreamPacket sp;
                sp.seq16 = read_u16_le(rx_buf_.data() + 2);
                sp.flags = rx_buf_[4];
                sp.payload.assign(rx_buf_.begin() + 6, rx_buf_.begin() + 6 + pay_len);
                streams_.push_back(std::move(sp));
                rx_buf_.erase(rx_buf_.begin(), rx_buf_.begin() + static_cast<ptrdiff_t>(total));
            }
        }
    }

    ReplyFrame wait_reply(uint8_t exp_cmd, uint64_t max_cycles = 250000ULL) {
        for (uint64_t c = 0; c < max_cycles; ++c) {
            parse_rx_stream();
            for (size_t i = 0; i < replies_.size(); ++i) {
                if (replies_[i].cmd == exp_cmd) {
                    ReplyFrame r = replies_[i];
                    replies_.erase(replies_.begin() + static_cast<ptrdiff_t>(i));
                    return r;
                }
            }
            step_cycle(1);
        }
        std::cerr << "[FAIL] Timed out waiting for reply 0x" << std::hex << static_cast<int>(exp_cmd) << std::dec << "\n";
        std::exit(1);
    }

    std::vector<StreamPacket>& streams() { return streams_; }
    void clear_streams() { streams_.clear(); }
    void drain_uart(uint64_t cycles) {
        step_cycles(cycles, 1);
        parse_rx_stream();
    }

private:
    void poll_uart_tx() {
        const uint8_t tx = dut_->uart_tx ? 1U : 0U;
        if (!tx_in_frame_) {
            if (tx_prev_ == 1U && tx == 0U) {
                tx_in_frame_ = true;
                tx_tick_ = 1;
                tx_bit_idx_ = 0;
                tx_shift_ = 0;
            }
        } else {
            ++tx_tick_;
            if (tx_bit_idx_ == 0) {
                if (tx_tick_ == (bit_ticks_ / 2U)) {
                    if (tx != 0U) {
                        tx_in_frame_ = false;
                    } else {
                        tx_bit_idx_ = 1;
                        tx_tick_ = 0;
                    }
                }
            } else if (tx_bit_idx_ <= 8) {
                if (tx_tick_ == bit_ticks_) {
                    tx_shift_ |= static_cast<uint8_t>(tx << (tx_bit_idx_ - 1));
                    ++tx_bit_idx_;
                    tx_tick_ = 0;
                }
            } else {
                if (tx_tick_ == bit_ticks_) {
                    if (tx != 1U) {
                        std::cerr << "[FAIL] TX framing error on uart_tx\n";
                        std::exit(1);
                    }
                    rx_buf_.push_back(tx_shift_);
                    tx_in_frame_ = false;
                }
            }
        }
        tx_prev_ = tx;
    }

    Vtangdeck_phase3a_bench_top* dut_;
    uint16_t bit_ticks_ = 24U;
    uint8_t tx_prev_ = 1;
    bool tx_in_frame_ = false;
    uint32_t tx_tick_ = 0;
    int tx_bit_idx_ = 0;
    uint8_t tx_shift_ = 0;
    std::vector<uint8_t> rx_buf_;
    std::vector<ReplyFrame> replies_;
    std::vector<StreamPacket> streams_;
};

}  // namespace

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    BenchSim sim;
    uint8_t seq = 1;

    // 1. PING at default 3.0M baud (BIT_TICKS=24)
    sim.send_packet(build_cmd(0x01, seq++, {}));
    auto p1 = sim.wait_reply(0x81);
    if (read_u32_le(p1.payload.data()) != 0x54443342U || read_u16_le(p1.payload.data() + 5) != 24U) {
        std::cerr << "[FAIL] PING mismatch\n";
        return 1;
    }
    std::cout << "[PASS] Test 1: PING OK (TD3B, BIT_TICKS=24)\n";

    // 2. Start timed stream (48 B payload, period = 10,000 cycles, inter_byte = 8, ramp mode) + concurrent SET_CTRL
    std::vector<uint8_t> cfg(10, 0);
    cfg[0] = 1;          // enable
    cfg[1] = 47;         // 48 B payload
    cfg[2] = 0x10; cfg[3] = 0x27; // period = 10000 cycles
    cfg[6] = 8;          // inter_byte_ticks = 8
    cfg[8] = 1;          // ramp mode
    sim.send_packet(build_cmd(0x03, seq++, cfg));
    sim.wait_reply(0x83);

    // Inject 3 valid SET_CTRL + 1 bad CRC SET_CTRL during active streaming
    std::vector<uint8_t> ctrl_pay(8, 0x42);
    for (int k = 0; k < 3; ++k) {
        sim.send_packet(build_cmd(0x04, seq++, ctrl_pay, false));
        sim.drain_uart(8000);
    }
    sim.send_packet(build_cmd(0x04, seq++, ctrl_pay, true));
    sim.drain_uart(12000);

    // Stop stream
    cfg[0] = 0;
    sim.send_packet(build_cmd(0x03, seq++, cfg));
    sim.wait_reply(0x83);
    sim.drain_uart(20000);

    // Query stats
    sim.send_packet(build_cmd(0x05, seq++, {}));
    auto st = sim.wait_reply(0x85);
    const uint32_t tx_pkts = read_u32_le(st.payload.data() + 0);
    const uint32_t tx_ovf  = read_u32_le(st.payload.data() + 4);
    const uint32_t ctrl_ok = read_u32_le(st.payload.data() + 8);
    const uint32_t crc_err = read_u32_le(st.payload.data() + 12);
    if (sim.streams().size() != tx_pkts || tx_pkts < 5 || tx_ovf != 0 || ctrl_ok != 3 || crc_err != 1) {
        std::cerr << "[FAIL] Stream/CTRL stats mismatch: rx=" << sim.streams().size()
                  << " tx=" << tx_pkts << " ovf=" << tx_ovf
                  << " ctrl=" << ctrl_ok << " crc_err=" << crc_err << "\n";
        return 1;
    }
    for (size_t i = 0; i < sim.streams().size(); ++i) {
        if (sim.streams()[i].seq16 != i || sim.streams()[i].payload.size() != 48) {
            std::cerr << "[FAIL] Sequence or length error at i=" << i << "\n";
            return 1;
        }
    }
    std::cout << "[PASS] Test 2: Timed stream + pacing + concurrent SET_CTRL OK (pkts="
              << tx_pkts << ", ctrl_ok=" << ctrl_ok << ", crc_err=" << crc_err << ")\n";

    // 3. SET_BAUD to 6.0M (BIT_TICKS=12), confirm with PING, then test auto-revert watchdog
    sim.clear_streams();
    std::vector<uint8_t> b12;
    push_u16_le(b12, 12);
    sim.send_packet(build_cmd(0x02, seq++, b12));
    sim.wait_reply(0x82);
    sim.drain_uart(1200);
    sim.set_bit_ticks(12);

    sim.send_packet(build_cmd(0x01, seq++, {}));
    auto p2 = sim.wait_reply(0x81);
    if (read_u16_le(p2.payload.data() + 5) != 12U) {
        std::cerr << "[FAIL] Baud switch to 12 failed\n";
        return 1;
    }

    // Switch to BIT_TICKS=16 without confirming -> SIM_BAUD_REVERT=50000 should revert back to 24
    std::vector<uint8_t> b16;
    push_u16_le(b16, 16);
    sim.send_packet(build_cmd(0x02, seq++, b16));
    sim.wait_reply(0x82);
    sim.drain_uart(60000);
    sim.set_bit_ticks(24);
    sim.send_packet(build_cmd(0x01, seq++, {}));
    auto p3 = sim.wait_reply(0x81);
    if (read_u16_le(p3.payload.data() + 5) != 24U) {
        std::cerr << "[FAIL] Baud auto-revert to 24 failed\n";
        return 1;
    }
    std::cout << "[PASS] Test 3: SET_BAUD (12) + auto-revert watchdog (16->24) OK\n";
    std::cout << "ALL PHASE 3A BENCH VERILATOR TESTS PASSED.\n";
    return 0;
}
