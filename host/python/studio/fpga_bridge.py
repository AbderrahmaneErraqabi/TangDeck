"""Thread-safe COM9 hardware bridge and --mock preview bridge for TangDeck Studio."""

from __future__ import annotations

import collections
import dataclasses
import math
import queue
import struct
import subprocess
import sys
import threading
import time
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Sequence, Tuple

import numpy as np

ROOT = Path(__file__).resolve().parents[3]
HOST_PY = ROOT / "host" / "python"
if str(HOST_PY) not in sys.path:
    sys.path.insert(0, str(HOST_PY))

from tangdeck_v3 import (
    DECK_CFG_SLOT,
    DECK_JUMP_CUE,
    DECK_PAUSE,
    DECK_PLAY,
    DECK_SEEK,
    DECK_SET_CUE,
    DECK_SET_LOOP,
    DECK_SET_SPEED,
    EV_AUDIO_CFG,
    EV_DECK_CMD,
    EV_DECK_DSP,
    EV_MIXER_CTRL,
    REC_ARM,
    REC_CFG,
    REC_START,
    REC_STOP,
    SPEED_UNITY_Q24,
    HwEvent128,
    TangDeckV3,
    save_events_json,
    speed_ratio_to_q24,
    stereo_crc32,
)
from tangdeck_wav_tool import (
    SAMPLE_RATE_HZ,
    compute_sdram_layout,
    pack_stereo_words,
    prepare_wav_words,
    save_stereo_wav,
    unpack_stereo_words,
)

from studio.presets import (
    compute_waveform_envelope,
    decode_hw_event,
    filter_pos_to_info,
    numpy_fft256_bands,
    synthesize_demo_stems,
    write_events_bin,
)

REF_CLI = ROOT / "artifacts" / "build_ref_model" / "tangdeck_ref_cli.exe"
STUDIO_ARTIFACTS = ROOT / "artifacts" / "studio"

HW_REFERENCE_SPECS: Dict[str, Any] = {
    "device": "GW2AR-LV18QN88C8/I7 (Tang Nano 20K)",
    "phase": "0x56 (Milestone 3)",
    "clk_sys_mhz": 72.000,
    "clk_sys_fmax_mhz": 81.219,
    "clk_i2s_mhz": 12.295,
    "clk_i2s_fmax_mhz": 109.029,
    "wns_ns": 1.576,
    "whs_ns": 0.060,
    "logic_lut_alu": "15,668 / 20,736 (76%)",
    "registers_ff": "8,179 / 15,915 (52%)",
    "bsram": "27 / 46 (59%)",
    "dsp_primitives": "14.5 / 24 (61%)",
    "rpll": "2 / 2 (100%)",
}


def _default_deck_state(deck_key: str, slot_base: int, max_words: int) -> Dict[str, Any]:
    return {
        "deck": deck_key,
        "loaded": False,
        "filename": "No Track Loaded",
        "slot_base": slot_base,
        "max_words": max_words,
        "frames": 0,
        "duration_s": 0.0,
        "host_crc32": 0,
        "hw_crc32": 0,
        "crc_match": False,
        "base_bpm": None,
        "waveform": [{"pk": 0.0, "rms": 0.0} for _ in range(400)],
        "playing": False,
        "pos": 0,
        "cue_pos": 0,
        "loop_en": False,
        "loop_start": 0,
        "loop_end": 0,
        "speed_ratio": 1.0,
        "eq_low": 0x8000,
        "eq_mid": 0x8000,
        "eq_high": 0x8000,
        "filter_pos": 32,
        "filter_res": 0,
        "bass_kill": False,
        "eq_bypass": False,
    }


class BaseStudioBridge:
    """Shared state, validation, WAV preparation, and 0-LSB verification logic."""

    mode: str = "base"

    def __init__(self, port: str = "COM9", baud: int = 3_000_000) -> None:
        self.port = port
        self.baud = baud
        STUDIO_ARTIFACTS.mkdir(parents=True, exist_ok=True)
        self.layout = compute_sdram_layout(10.0, 10.0, 20.0)

        self._broadcast_cb: Optional[Callable[[Dict[str, Any]], None]] = None
        self._state_lock = threading.RLock()

        self.connected: bool = False
        self.last_error: Optional[str] = None
        self.ping_info: Dict[str, Any] = {
            "magic": "",
            "proto_ver": 0,
            "phase": 0,
            "clk_mhz": 0,
            "sdram_ok": 0,
            "max_sector_bytes": 4096,
            "tx_max_payload": 48,
        }
        self.mixer: Dict[str, Any] = {
            "gain_a": 0x8000,
            "gain_b": 0x8000,
            "master_gain": 0x8000,
            "xfade_pos": 0x8000,
            "xfade_linear": False,
        }
        self.decks: Dict[str, Dict[str, Any]] = {
            "a": _default_deck_state("a", self.layout["a_base"], self.layout["a_max_words"]),
            "b": _default_deck_state("b", self.layout["b_base"], self.layout["b_max_words"]),
        }
        self.audio_cfg: Dict[str, bool] = {
            "i2s_enable": True,
            "i2s_mute": False,
            "i2s_swap_bck_data": False,
            "i2s_test_tone": False,
            "audio_pace_mode": False,
            "limiter_enable": False,
        }
        self.recording: Dict[str, Any] = {
            "active": False,
            "armed": False,
            "flushing": False,
            "done": False,
            "frames": 0,
            "max_frames": self.layout["rec_max_words"],
            "duration_s": 0.0,
            "hw_crc32": 0,
            "events_count": 0,
            "has_wav": False,
            "download_kib_s": 0.0,
            "last_verify": None,
        }
        self.latest_telemetry: Dict[str, Any] = {
            "type": "telemetry",
            "mode": self.mode,
            "connected": False,
            "deck_a_pos": 0,
            "deck_b_pos": 0,
            "deck_a_playing": False,
            "deck_b_playing": False,
            "deck_a_loop": False,
            "deck_b_loop": False,
            "rec_frames": 0,
            "rec_active": False,
            "vu_peaks": {"a": 0, "b": 0, "ml": 0, "mr": 0},
            "vu_rms": {"a": 0, "b": 0, "ml": 0, "mr": 0},
            "clips": 0,
            "limiter_gr_q15": 0x8000,
            "limiter_gr_min_q15": 0x8000,
            "fft_bands": [0] * 32,
            "fft_frame_cnt": 0,
            "max_cyc": 0,
            "i2s_underrun": 0,
            "i2s_overflow": 0,
            "pll2_lock": False,
            "fft_valid_seen": False,
            "actual_poll_hz": 0.0,
        }
        self._deck_words: Dict[str, Optional[np.ndarray]] = {"a": None, "b": None}
        self.recent_events: List[Dict[str, Any]] = []

    def set_broadcast_callback(self, cb: Optional[Callable[[Dict[str, Any]], None]]) -> None:
        self._broadcast_cb = cb

    def _emit(self, msg: Dict[str, Any]) -> None:
        cb = self._broadcast_cb
        if cb is not None:
            cb(msg)

    @staticmethod
    def _norm_deck(deck: str) -> str:
        d = str(deck).strip().lower()
        if d in ("0", "a"):
            return "a"
        if d in ("1", "b"):
            return "b"
        raise ValueError(f"Invalid deck '{deck}' (expected 'a' or 'b')")

    @staticmethod
    def _deck_id(deck: str) -> int:
        return 0 if BaseStudioBridge._norm_deck(deck) == "a" else 1

    def get_full_state(self) -> Dict[str, Any]:
        with self._state_lock:
            return {
                "mode": self.mode,
                "port": self.port,
                "baud": self.baud,
                "connected": self.connected,
                "last_error": self.last_error,
                "ping": dict(self.ping_info),
                "mixer": dict(self.mixer),
                "decks": {
                    "a": dict(self.decks["a"]),
                    "b": dict(self.decks["b"]),
                },
                "audio_cfg": dict(self.audio_cfg),
                "recording": dict(self.recording),
                "telemetry": dict(self.latest_telemetry),
                "events": list(self.recent_events[-100:]),
                "hw_specs": dict(HW_REFERENCE_SPECS),
            }

    def start(self) -> None:
        raise NotImplementedError

    def stop(self) -> None:
        raise NotImplementedError

    def reconnect(self) -> Dict[str, Any]:
        raise NotImplementedError

    def queue_mixer(self, params: Dict[str, Any]) -> None:
        raise NotImplementedError

    def queue_deck_dsp(self, deck: str, params: Dict[str, Any]) -> None:
        raise NotImplementedError

    def queue_deck_speed(self, deck: str, speed_ratio: float, snap: bool = False) -> None:
        raise NotImplementedError

    def queue_deck_cmd(self, deck: str, action: str, params: Optional[Dict[str, Any]] = None) -> None:
        raise NotImplementedError

    def queue_audio_cfg(self, params: Dict[str, Any]) -> None:
        raise NotImplementedError

    def upload_wav_file(
        self,
        deck: str,
        wav_path: Path,
        filename: str,
        prefilter_20k: bool = True,
        base_bpm: Optional[float] = None,
    ) -> Dict[str, Any]:
        d = self._norm_deck(deck)
        max_words = self.decks[d]["max_words"]
        words = prepare_wav_words(str(wav_path), max_words=max_words, prefilter_20k=prefilter_20k)
        return self.upload_words_to_deck(d, words, filename=filename, base_bpm=base_bpm)

    def upload_words_to_deck(
        self,
        deck: str,
        words: np.ndarray,
        filename: str,
        base_bpm: Optional[float] = None,
    ) -> Dict[str, Any]:
        raise NotImplementedError

    def load_demo_stems(self, duration_s: float = 10.0, prefilter_20k: bool = True) -> Dict[str, Any]:
        duration_s = max(0.5, min(10.0, float(duration_s)))
        raw_a = STUDIO_ARTIFACTS / "preset_deck_a_raw.wav"
        raw_b = STUDIO_ARTIFACTS / "preset_deck_b_raw.wav"
        synthesize_demo_stems(raw_a, raw_b, duration_s=duration_s)
        res_a = self.upload_wav_file(
            "a", raw_a, "Demo_125BPM_Kick_Bass.wav", prefilter_20k=prefilter_20k, base_bpm=125.0
        )
        res_b = self.upload_wav_file(
            "b", raw_b, "Demo_128BPM_Chords_Arp.wav", prefilter_20k=prefilter_20k, base_bpm=128.0
        )
        return {"deck_a": res_a, "deck_b": res_b}

    def start_recording(self) -> Dict[str, Any]:
        raise NotImplementedError

    def stop_recording(self) -> Dict[str, Any]:
        raise NotImplementedError

    def _snapshot_deck_wavs_for_recording(self) -> Tuple[Path, Path]:
        snap_a = STUDIO_ARTIFACTS / "rec_snap_a.wav"
        snap_b = STUDIO_ARTIFACTS / "rec_snap_b.wav"
        silence = np.zeros(4096, dtype="<u4")
        with self._state_lock:
            wa = self._deck_words["a"] if self._deck_words["a"] is not None else silence
            wb = self._deck_words["b"] if self._deck_words["b"] is not None else silence
        save_stereo_wav(str(snap_a), wa, SAMPLE_RATE_HZ)
        save_stereo_wav(str(snap_b), wb, SAMPLE_RATE_HZ)
        return snap_a, snap_b

    def verify_last_recording(self) -> Dict[str, Any]:
        t0 = time.perf_counter()
        hw_wav = STUDIO_ARTIFACTS / "last_hw_mix.wav"
        ref_wav = STUDIO_ARTIFACTS / "last_ref_mix.wav"
        snap_a = STUDIO_ARTIFACTS / "rec_snap_a.wav"
        snap_b = STUDIO_ARTIFACTS / "rec_snap_b.wav"
        ev_bin = STUDIO_ARTIFACTS / "last_hw_events.bin"

        if not hw_wav.exists() or not ev_bin.exists() or not snap_a.exists() or not snap_b.exists():
            raise RuntimeError("No completed recording found to verify. Record a mix first.")
        if not REF_CLI.exists():
            raise FileNotFoundError(f"C++20 reference CLI not found at {REF_CLI}")

        hw_words = prepare_wav_words(str(hw_wav), prefilter_20k=False)
        n_frames = len(hw_words)
        if n_frames == 0:
            raise RuntimeError("Recorded WAV has 0 frames.")

        cmd = [
            str(REF_CLI),
            "replay-session",
            "--deck-a",
            str(snap_a),
            "--deck-b",
            str(snap_b),
            "--events",
            str(ev_bin),
            "--frames",
            str(n_frames),
            "--out",
            str(ref_wav),
        ]
        subprocess.run(cmd, capture_output=True, text=True, check=True)

        ref_words = prepare_wav_words(str(ref_wav), max_words=n_frames, prefilter_20k=False)
        if len(ref_words) != n_frames:
            raise RuntimeError(f"Frame count mismatch: hw={n_frames} ref={len(ref_words)}")

        hl, hr = unpack_stereo_words(hw_words)
        rl, rr = unpack_stereo_words(ref_words)
        dl = np.abs(hl.astype(np.int32) - rl.astype(np.int32))
        dr = np.abs(hr.astype(np.int32) - rr.astype(np.int32))
        max_abs_err = int(max(int(np.max(dl)), int(np.max(dr))))
        mismatches = int(np.sum((dl != 0) | (dr != 0)))
        hw_crc32 = stereo_crc32(hw_words)
        ref_crc32 = stereo_crc32(ref_words)

        ev_count = ev_bin.stat().st_size // 16
        verified = bool(max_abs_err == 0 and mismatches == 0 and hw_crc32 == ref_crc32)
        result = {
            "max_abs_err": max_abs_err,
            "mismatches": mismatches,
            "total_frames": int(n_frames),
            "events_count": int(ev_count),
            "hw_crc32": f"0x{hw_crc32:08X}",
            "ref_crc32": f"0x{ref_crc32:08X}",
            "verified_0lsb": verified,
            "elapsed_s": round(time.perf_counter() - t0, 3),
        }
        with self._state_lock:
            self.recording["last_verify"] = result
        self._emit({"type": "verify_result", "result": result})
        return result


class HardwareBridge(BaseStudioBridge):
    """Real COM9 @ 3 Mbaud FPGA bridge with serialized I/O worker & coalesced controls."""

    mode: str = "hardware"

    def __init__(self, port: str = "COM9", baud: int = 3_000_000) -> None:
        super().__init__(port=port, baud=baud)
        self._td: Optional[TangDeckV3] = None
        self._io_lock = threading.RLock()
        self._ctrl_lock = threading.Lock()
        self._cmd_queue: "queue.Queue[Tuple[str, Any]]" = queue.Queue()
        self._wake_event = threading.Event()
        self._bulk_active = threading.Event()
        self._stop_event = threading.Event()
        self._worker_thread: Optional[threading.Thread] = None

        self._dirty_mixer: bool = False
        self._mixer_snap: bool = False
        self._dirty_dsp: Dict[str, bool] = {"a": False, "b": False}
        self._dsp_snap: Dict[str, bool] = {"a": False, "b": False}
        self._dirty_speed: Dict[str, bool] = {"a": False, "b": False}
        self._speed_snap: Dict[str, bool] = {"a": False, "b": False}

        self._poll_times: "collections.deque[float]" = collections.deque(maxlen=60)
        self._status_div: int = 0
        self._force_status: bool = True

    def start(self) -> None:
        self._stop_event.clear()
        self._connect_serial()
        self._worker_thread = threading.Thread(
            target=self._io_worker_loop, name="tangdeck-com9-io", daemon=True
        )
        self._worker_thread.start()

    def stop(self) -> None:
        self._stop_event.set()
        self._wake_event.set()
        if self._worker_thread and self._worker_thread.is_alive():
            self._worker_thread.join(timeout=2.5)
        with self._io_lock:
            if self._td is not None:
                try:
                    self._td.close()
                except Exception:
                    pass
                self._td = None
            with self._state_lock:
                self.connected = False

    def _connect_serial(self) -> Dict[str, Any]:
        with self._io_lock:
            if self._td is not None:
                try:
                    self._td.close()
                except Exception:
                    pass
                self._td = None
            try:
                td = TangDeckV3(port=self.port, baud=self.baud)
                ping = td.ping()
                if not str(ping.get("magic", "")).startswith("TD4") or ping.get("sdram_ok") != 1:
                    td.close()
                    raise RuntimeError(f"Unexpected FPGA ping response: {ping}")
                # Sync initial mixer, DSP, audio cfg & recorder configuration cleanly
                with self._state_lock:
                    mx = dict(self.mixer)
                    da = dict(self.decks["a"])
                    db = dict(self.decks["b"])
                    ac = dict(self.audio_cfg)
                td.set_ctrl(
                    gain_a=int(mx["gain_a"]),
                    gain_b=int(mx["gain_b"]),
                    master_gain=int(mx["master_gain"]),
                    xfade_pos=int(mx["xfade_pos"]),
                    xfade_linear=bool(mx["xfade_linear"]),
                    snap=True,
                )
                for did, dk in ((0, da), (1, db)):
                    td.set_deck_dsp(
                        did,
                        eq_low=int(dk["eq_low"]),
                        eq_mid=int(dk["eq_mid"]),
                        eq_high=int(dk["eq_high"]),
                        filter_pos=int(dk["filter_pos"]),
                        filter_res=int(dk["filter_res"]),
                        bass_kill=bool(dk["bass_kill"]),
                        eq_bypass=bool(dk["eq_bypass"]),
                        snap=True,
                        clear_states=True,
                    )
                    td.deck_cmd(
                        did,
                        DECK_SET_SPEED,
                        1,
                        speed_ratio_to_q24(float(dk["speed_ratio"])),
                        0,
                    )
                td.set_audio_cfg(
                    i2s_enable=bool(ac["i2s_enable"]),
                    i2s_mute=bool(ac["i2s_mute"]),
                    i2s_swap_bck_data=bool(ac["i2s_swap_bck_data"]),
                    i2s_test_tone=bool(ac["i2s_test_tone"]),
                    audio_pace_mode=bool(ac["audio_pace_mode"]),
                    limiter_enable=bool(ac["limiter_enable"]),
                    clear_i2s_err=True,
                )
                td.rec_cmd(REC_CFG, self.layout["rec_base"], self.layout["rec_max_words"])
                st = td.status()
                self._td = td
                with self._state_lock:
                    self.connected = True
                    self.last_error = None
                    self.ping_info = ping
                    self.latest_telemetry["connected"] = True
                    self.latest_telemetry["max_cyc"] = st.max_cyc
                self._force_status = True
                return ping
            except Exception as exc:
                with self._state_lock:
                    self.connected = False
                    self.last_error = str(exc)
                    self.latest_telemetry["connected"] = False
                return {"error": str(exc)}

    def reconnect(self) -> Dict[str, Any]:
        self._bulk_active.set()
        try:
            with self._io_lock:
                res = self._connect_serial()
        finally:
            self._poll_times.clear()
            self._bulk_active.clear()
            self._wake_event.set()
        self._emit({"type": "state_sync", "state": self.get_full_state()})
        return res

    # --- Coalesced Real-Time Controls ---
    def queue_mixer(self, params: Dict[str, Any]) -> None:
        with self._ctrl_lock:
            with self._state_lock:
                for key in ("gain_a", "gain_b", "master_gain", "xfade_pos"):
                    if key in params and params[key] is not None:
                        self.mixer[key] = max(0, min(0xFFFF, int(params[key])))
                if "xfade_linear" in params and params["xfade_linear"] is not None:
                    self.mixer["xfade_linear"] = bool(params["xfade_linear"])
            self._dirty_mixer = True
            self._mixer_snap = self._mixer_snap or bool(params.get("snap", False))
        self._wake_event.set()

    def queue_deck_dsp(self, deck: str, params: Dict[str, Any]) -> None:
        d = self._norm_deck(deck)
        with self._ctrl_lock:
            with self._state_lock:
                dk = self.decks[d]
                for key in ("eq_low", "eq_mid", "eq_high"):
                    if key in params and params[key] is not None:
                        dk[key] = max(0, min(0xFFFF, int(params[key])))
                if "filter_pos" in params and params["filter_pos"] is not None:
                    dk["filter_pos"] = max(0, min(63, int(params["filter_pos"])))
                if "filter_res" in params and params["filter_res"] is not None:
                    dk["filter_res"] = max(0, min(3, int(params["filter_res"])))
                if "bass_kill" in params and params["bass_kill"] is not None:
                    dk["bass_kill"] = bool(params["bass_kill"])
                if "eq_bypass" in params and params["eq_bypass"] is not None:
                    dk["eq_bypass"] = bool(params["eq_bypass"])
            self._dirty_dsp[d] = True
            self._dsp_snap[d] = self._dsp_snap[d] or bool(params.get("snap", False))
        self._wake_event.set()

    def queue_deck_speed(self, deck: str, speed_ratio: float, snap: bool = False) -> None:
        d = self._norm_deck(deck)
        ratio = max(0.84, min(1.16, float(speed_ratio)))
        with self._ctrl_lock:
            with self._state_lock:
                self.decks[d]["speed_ratio"] = ratio
            self._dirty_speed[d] = True
            self._speed_snap[d] = self._speed_snap[d] or bool(snap)
        self._wake_event.set()

    def queue_deck_cmd(self, deck: str, action: str, params: Optional[Dict[str, Any]] = None) -> None:
        d = self._norm_deck(deck)
        self._cmd_queue.put(("deck_cmd", (d, str(action).lower(), dict(params or {}))))
        self._wake_event.set()

    def queue_audio_cfg(self, params: Dict[str, Any]) -> None:
        self._cmd_queue.put(("audio_cfg", dict(params)))
        self._wake_event.set()

    # --- Internal Hardware Execution Helpers ---
    def _flush_dirty_controls_locked(self, td: TangDeckV3) -> None:
        with self._ctrl_lock:
            do_mix = self._dirty_mixer
            mix_snap = self._mixer_snap
            self._dirty_mixer = False
            self._mixer_snap = False

            do_dsp = dict(self._dirty_dsp)
            dsp_snap = dict(self._dsp_snap)
            self._dirty_dsp = {"a": False, "b": False}
            self._dsp_snap = {"a": False, "b": False}

            do_spd = dict(self._dirty_speed)
            spd_snap = dict(self._speed_snap)
            self._dirty_speed = {"a": False, "b": False}
            self._speed_snap = {"a": False, "b": False}

            with self._state_lock:
                mx = dict(self.mixer)
                dk_copy = {"a": dict(self.decks["a"]), "b": dict(self.decks["b"])}

        if do_mix:
            td.set_ctrl(
                gain_a=int(mx["gain_a"]),
                gain_b=int(mx["gain_b"]),
                master_gain=int(mx["master_gain"]),
                xfade_pos=int(mx["xfade_pos"]),
                xfade_linear=bool(mx["xfade_linear"]),
                snap=mix_snap,
            )
        for d, did in (("a", 0), ("b", 1)):
            if do_dsp[d]:
                dk = dk_copy[d]
                td.set_deck_dsp(
                    did,
                    eq_low=int(dk["eq_low"]),
                    eq_mid=int(dk["eq_mid"]),
                    eq_high=int(dk["eq_high"]),
                    filter_pos=int(dk["filter_pos"]),
                    filter_res=int(dk["filter_res"]),
                    bass_kill=bool(dk["bass_kill"]),
                    eq_bypass=bool(dk["eq_bypass"]),
                    snap=dsp_snap[d],
                )
            if do_spd[d]:
                dk = dk_copy[d]
                td.deck_cmd(
                    did,
                    DECK_SET_SPEED,
                    1 if spd_snap[d] else 0,
                    speed_ratio_to_q24(float(dk["speed_ratio"])),
                    0,
                )

    def _exec_discrete_cmd_locked(self, td: TangDeckV3, kind: str, payload: Any) -> None:
        if kind == "audio_cfg":
            p: Dict[str, Any] = payload
            clear_err = bool(p.get("clear_i2s_err", False))
            with self._state_lock:
                for k in (
                    "i2s_enable",
                    "i2s_mute",
                    "i2s_swap_bck_data",
                    "i2s_test_tone",
                    "audio_pace_mode",
                    "limiter_enable",
                ):
                    if k in p and p[k] is not None:
                        self.audio_cfg[k] = bool(p[k])
                ac = dict(self.audio_cfg)
            td.set_audio_cfg(
                i2s_enable=ac["i2s_enable"] if "i2s_enable" in p else None,
                i2s_mute=ac["i2s_mute"] if "i2s_mute" in p else None,
                i2s_swap_bck_data=ac["i2s_swap_bck_data"] if "i2s_swap_bck_data" in p else None,
                i2s_test_tone=ac["i2s_test_tone"] if "i2s_test_tone" in p else None,
                audio_pace_mode=ac["audio_pace_mode"] if "audio_pace_mode" in p else None,
                limiter_enable=ac["limiter_enable"] if "limiter_enable" in p else None,
                clear_i2s_err=clear_err,
            )
            self._force_status = True
            return

        if kind == "deck_cmd":
            d, action, p = payload
            did = 0 if d == "a" else 1
            with self._state_lock:
                dk = self.decks[d]
                frames = int(dk["frames"])
                cur_pos = int(dk["pos"])
                cur_playing = bool(dk["playing"])
                cur_loop = bool(dk["loop_en"])
                l_start = int(dk["loop_start"])
                l_end = int(dk["loop_end"])

            if action == "play":
                td.deck_cmd(did, DECK_PLAY)
                with self._state_lock:
                    self.decks[d]["playing"] = True
            elif action == "pause":
                td.deck_cmd(did, DECK_PAUSE)
                with self._state_lock:
                    self.decks[d]["playing"] = False
            elif action == "toggle_play":
                if cur_playing:
                    td.deck_cmd(did, DECK_PAUSE)
                    with self._state_lock:
                        self.decks[d]["playing"] = False
                else:
                    td.deck_cmd(did, DECK_PLAY)
                    with self._state_lock:
                        self.decks[d]["playing"] = True
            elif action == "seek":
                pos = max(0, min(max(0, frames - 1), int(p.get("pos", 0))))
                td.deck_cmd(did, DECK_SEEK, 0, pos, 0)
                with self._state_lock:
                    self.decks[d]["pos"] = pos
            elif action == "set_cue":
                # Read exact hardware position first so Cue matches live playhead
                pos_arg = p.get("pos")
                if pos_arg is None:
                    st = td.status()
                    pos = st.a_pos if did == 0 else st.b_pos
                else:
                    pos = max(0, min(max(0, frames - 1), int(pos_arg)))
                td.deck_cmd(did, DECK_SET_CUE, 0, pos, 0)
                with self._state_lock:
                    self.decks[d]["cue_pos"] = pos
            elif action == "jump_cue":
                play_after = bool(p.get("play_after", cur_playing))
                td.deck_cmd(did, DECK_JUMP_CUE, 1 if play_after else 0, 0, 0)
                with self._state_lock:
                    self.decks[d]["pos"] = self.decks[d]["cue_pos"]
                    self.decks[d]["playing"] = play_after
            elif action == "loop_toggle":
                new_en = not cur_loop
                if l_end <= l_start:
                    l_start = cur_pos
                    l_end = min(frames, l_start + 2 * SAMPLE_RATE_HZ) if frames > 0 else l_start + SAMPLE_RATE_HZ
                td.deck_cmd(did, DECK_SET_LOOP, 1 if new_en else 0, l_start, l_end)
                with self._state_lock:
                    self.decks[d]["loop_en"] = new_en
                    self.decks[d]["loop_start"] = l_start
                    self.decks[d]["loop_end"] = l_end
            elif action == "loop_set":
                en = bool(p.get("enable", True))
                if "start" in p and "end" in p:
                    ls = max(0, int(p["start"]))
                    le = max(ls + 1, int(p["end"]))
                else:
                    dur_s = float(p.get("duration_s", 1.0))
                    st = td.status()
                    ls = st.a_pos if did == 0 else st.b_pos
                    span = max(128, int(round(dur_s * SAMPLE_RATE_HZ)))
                    if frames > 0 and ls + span > frames:
                        ls = max(0, frames - span)
                    le = min(frames, ls + span) if frames > 0 else (ls + span)
                td.deck_cmd(did, DECK_SET_LOOP, 1 if en else 0, ls, le)
                with self._state_lock:
                    self.decks[d]["loop_en"] = en
                    self.decks[d]["loop_start"] = ls
                    self.decks[d]["loop_end"] = le
            self._force_status = True

    def _drain_cmds_and_controls_locked(self, td: TangDeckV3) -> None:
        while True:
            try:
                kind, payload = self._cmd_queue.get_nowait()
            except queue.Empty:
                break
            self._exec_discrete_cmd_locked(td, kind, payload)
        self._flush_dirty_controls_locked(td)

    def _io_worker_loop(self) -> None:
        while not self._stop_event.is_set():
            if self._bulk_active.is_set():
                self._poll_times.clear()
                self._wake_event.wait(0.02)
                self._wake_event.clear()
                continue

            t_loop = time.perf_counter()
            telem_msg: Optional[Dict[str, Any]] = None

            acquired = self._io_lock.acquire(timeout=0.02)
            if acquired:
                try:
                    td = self._td
                    if td is not None and not self._bulk_active.is_set():
                        self._drain_cmds_and_controls_locked(td)
                        m = td.get_meters(no_clear=False)
                        sp = td.get_spectrum()

                        self._status_div += 1
                        need_st = self._force_status or self._status_div >= 10 or self.recording["active"]
                        st = None
                        if need_st:
                            st = td.status()
                            self._status_div = 0
                            self._force_status = False

                        now = time.perf_counter()
                        self._poll_times.append(now)
                        while len(self._poll_times) > 2 and (now - self._poll_times[0]) > 1.0:
                            self._poll_times.popleft()
                        if len(self._poll_times) >= 2:
                            dt_win = max(1e-6, self._poll_times[-1] - self._poll_times[0])
                            poll_hz = (len(self._poll_times) - 1) / dt_win
                        else:
                            poll_hz = 0.0

                        with self._state_lock:
                            acfg = m.audio_cfg_byte
                            self.audio_cfg["i2s_enable"] = bool(acfg & 0x01)
                            self.audio_cfg["i2s_mute"] = bool(acfg & 0x02)
                            self.audio_cfg["i2s_swap_bck_data"] = bool(acfg & 0x04)
                            self.audio_cfg["i2s_test_tone"] = bool(acfg & 0x08)
                            self.audio_cfg["audio_pace_mode"] = bool(acfg & 0x10)
                            self.audio_cfg["limiter_enable"] = bool(acfg & 0x20)

                            self.decks["a"]["pos"] = int(m.a_pos)
                            self.decks["b"]["pos"] = int(m.b_pos)
                            self.recording["frames"] = int(m.rec_frames)
                            self.recording["duration_s"] = round(m.rec_frames / float(SAMPLE_RATE_HZ), 3)

                            if st is not None:
                                self.decks["a"]["playing"] = bool(st.deck_flags & 0x01)
                                self.decks["b"]["playing"] = bool(st.deck_flags & 0x02)
                                self.decks["a"]["loop_en"] = bool(st.deck_flags & 0x04)
                                self.decks["b"]["loop_en"] = bool(st.deck_flags & 0x08)
                                self.recording["active"] = st.rec_active
                                self.recording["armed"] = st.rec_armed
                                self.recording["flushing"] = st.rec_flushing
                                self.recording["done"] = st.rec_done
                                self.latest_telemetry["max_cyc"] = int(st.max_cyc)
                                self.latest_telemetry["clips"] = int(st.clip_cnt)

                            self.latest_telemetry.update(
                                {
                                    "type": "telemetry",
                                    "mode": self.mode,
                                    "connected": True,
                                    "deck_a_pos": int(m.a_pos),
                                    "deck_b_pos": int(m.b_pos),
                                    "deck_a_playing": self.decks["a"]["playing"],
                                    "deck_b_playing": self.decks["b"]["playing"],
                                    "deck_a_loop": self.decks["a"]["loop_en"],
                                    "deck_b_loop": self.decks["b"]["loop_en"],
                                    "rec_frames": int(m.rec_frames),
                                    "rec_active": self.recording["active"],
                                    "vu_peaks": {
                                        "a": int(m.peak_a_q15),
                                        "b": int(m.peak_b_q15),
                                        "ml": int(m.peak_ml_q15),
                                        "mr": int(m.peak_mr_q15),
                                    },
                                    "vu_rms": {
                                        "a": int(m.rms_a_q15),
                                        "b": int(m.rms_b_q15),
                                        "ml": int(m.rms_ml_q15),
                                        "mr": int(m.rms_mr_q15),
                                    },
                                    "clip_flags": int(m.clip_flags),
                                    "limiter_gr_q15": int(m.limiter_gr_cur_q15),
                                    "limiter_gr_min_q15": int(m.limiter_gr_min_q15),
                                    "fft_bands": [int(x) for x in sp.bands],
                                    "fft_frame_cnt": int(sp.frame_cnt),
                                    "i2s_underrun": int(m.i2s_underrun_cnt),
                                    "i2s_overflow": int(m.i2s_overflow_cnt),
                                    "pll2_lock": bool(m.pll2_lock),
                                    "fft_valid_seen": bool(m.fft_valid_seen),
                                    "audio_cfg": dict(self.audio_cfg),
                                    "actual_poll_hz": round(poll_hz, 2),
                                }
                            )
                            telem_msg = dict(self.latest_telemetry)
                except Exception as exc:
                    with self._state_lock:
                        self.last_error = str(exc)
                        self.connected = False
                        self.latest_telemetry["connected"] = False
                finally:
                    self._io_lock.release()

            if telem_msg is not None:
                self._emit(telem_msg)

            # Target ~30 Hz max (COM9 round-trip naturally sits around ~28-29 Hz)
            elapsed = time.perf_counter() - t_loop
            rem = 0.033 - elapsed
            if rem > 0.001:
                self._wake_event.wait(rem)
                self._wake_event.clear()

    def upload_words_to_deck(
        self,
        deck: str,
        words: np.ndarray,
        filename: str,
        base_bpm: Optional[float] = None,
    ) -> Dict[str, Any]:
        d = self._norm_deck(deck)
        did = 0 if d == "a" else 1
        base_addr = self.decks[d]["slot_base"]
        n_frames = int(len(words))
        if n_frames == 0:
            raise ValueError("WAV file contains 0 audio frames")
        if n_frames > self.decks[d]["max_words"]:
            words = words[: self.decks[d]["max_words"]]
            n_frames = len(words)

        envelope = compute_waveform_envelope(words, num_bins=400)
        host_crc = stereo_crc32(words)

        self._bulk_active.set()
        last_prog_t = 0.0
        try:
            with self._io_lock:
                td = self._td
                if td is None:
                    raise RuntimeError("FPGA is not connected on " + self.port)
                self._drain_cmds_and_controls_locked(td)
                td.deck_cmd(did, DECK_PAUSE)

                def _on_prog(done: int, total: int, retries: int, kib_s: float) -> None:
                    nonlocal last_prog_t
                    now = time.perf_counter()
                    if done < total and (now - last_prog_t) < 0.06:
                        return
                    last_prog_t = now
                    pct = round(100.0 * done / max(1, total), 1)
                    eta = round((total - done) / max(1.0, kib_s * 1024.0), 2)
                    self._emit(
                        {
                            "type": "upload_progress",
                            "deck": d,
                            "done_bytes": int(done),
                            "total_bytes": int(total),
                            "pct": pct,
                            "kib_s": round(float(kib_s), 1),
                            "eta_s": eta,
                            "retries": int(retries),
                        }
                    )

                stats = td.upload_words(base_addr, words, sector_bytes=4096, progress_cb=_on_prog)
                hw_crc = td.sdram_crc32(base_addr, n_frames)
                if hw_crc != host_crc:
                    raise RuntimeError(
                        f"Deck {d.upper()} SDRAM CRC32 mismatch: host=0x{host_crc:08X} hw=0x{hw_crc:08X}"
                    )
                td.deck_cmd(did, DECK_CFG_SLOT, 0, base_addr, n_frames)
                td.deck_cmd(did, DECK_SEEK, 0, 0, 0)
                td.deck_cmd(did, DECK_SET_CUE, 0, 0, 0)
                td.deck_cmd(did, DECK_SET_LOOP, 0, 0, n_frames)
                td.deck_cmd(
                    did,
                    DECK_SET_SPEED,
                    1,
                    speed_ratio_to_q24(float(self.decks[d]["speed_ratio"])),
                    0,
                )
                self._force_status = True
        finally:
            self._poll_times.clear()
            self._bulk_active.clear()
            self._wake_event.set()

        save_stereo_wav(str(STUDIO_ARTIFACTS / f"deck_{d}_uploaded.wav"), words, SAMPLE_RATE_HZ)

        with self._state_lock:
            self._deck_words[d] = words
            self.decks[d].update(
                {
                    "loaded": True,
                    "filename": filename,
                    "frames": n_frames,
                    "duration_s": round(n_frames / float(SAMPLE_RATE_HZ), 3),
                    "host_crc32": host_crc,
                    "hw_crc32": hw_crc,
                    "crc_match": True,
                    "base_bpm": base_bpm,
                    "waveform": envelope,
                    "playing": False,
                    "pos": 0,
                    "cue_pos": 0,
                    "loop_en": False,
                    "loop_start": 0,
                    "loop_end": n_frames,
                    "upload_kib_s": round(float(stats["goodput_kib_s"]), 2),
                    "upload_retries": int(stats["retries"]),
                }
            )
            deck_snap = dict(self.decks[d])

        self._emit({"type": "deck_loaded", "deck": d, "deck_state": deck_snap})
        return {
            "deck": d,
            "filename": filename,
            "frames": n_frames,
            "duration_s": deck_snap["duration_s"],
            "host_crc32": f"0x{host_crc:08X}",
            "hw_crc32": f"0x{hw_crc:08X}",
            "crc_match": True,
            "goodput_kib_s": round(float(stats["goodput_kib_s"]), 2),
            "retries": int(stats["retries"]),
            "waveform": envelope,
        }

    def start_recording(self) -> Dict[str, Any]:
        self._bulk_active.set()
        try:
            with self._io_lock:
                td = self._td
                if td is None:
                    raise RuntimeError("FPGA is not connected on " + self.port)
                self._drain_cmds_and_controls_locked(td)
                st = td.status()
                was_a_play = bool(st.deck_flags & 0x01)
                was_b_play = bool(st.deck_flags & 0x02)

                # Pause and align both decks to integer positions (frac_q24=0, s_m1=s_0)
                # so DR_SNAP frame=0 matches tangdeck_ref bit-for-bit to 0 LSB.
                if was_a_play:
                    td.deck_cmd(0, DECK_PAUSE)
                if was_b_play:
                    td.deck_cmd(1, DECK_PAUSE)
                if st.a_pos > 0 or self.decks["a"]["loaded"]:
                    td.deck_cmd(0, DECK_SEEK, 0, st.a_pos, 0)
                if st.b_pos > 0 or self.decks["b"]["loaded"]:
                    td.deck_cmd(1, DECK_SEEK, 0, st.b_pos, 0)

                self._snapshot_deck_wavs_for_recording()

                td.rec_cmd(REC_ARM, self.layout["rec_base"], self.layout["rec_max_words"])
                td.rec_cmd(REC_START)

                if was_a_play:
                    td.deck_cmd(0, DECK_PLAY)
                if was_b_play:
                    td.deck_cmd(1, DECK_PLAY)

                with self._state_lock:
                    self.recording.update(
                        {
                            "active": True,
                            "armed": True,
                            "done": False,
                            "frames": 0,
                            "duration_s": 0.0,
                            "last_verify": None,
                        }
                    )
                self._force_status = True
        finally:
            self._poll_times.clear()
            self._bulk_active.clear()
            self._wake_event.set()

        self._emit({"type": "rec_state", "recording": dict(self.recording)})
        return dict(self.recording)

    def stop_recording(self) -> Dict[str, Any]:
        self._bulk_active.set()
        try:
            with self._io_lock:
                td = self._td
                if td is None:
                    raise RuntimeError("FPGA is not connected on " + self.port)
                self._drain_cmds_and_controls_locked(td)
                td.rec_cmd(REC_STOP)

                st = td.status()
                t_wait = time.perf_counter() + 3.0
                while (not st.rec_done or st.rec_flushing) and time.perf_counter() < t_wait:
                    time.sleep(0.015)
                    st = td.status()

                if not st.rec_done or st.rec_frames == 0:
                    raise RuntimeError(f"Recording stop did not complete cleanly: {st}")

                rec_frames = int(st.rec_frames)
                rec_base = int(self.layout["rec_base"])
                hw_words = np.zeros(rec_frames, dtype="<u4")
                chunk_words = 16384
                t_dl0 = time.perf_counter()
                off = 0
                while off < rec_frames:
                    cnt = min(chunk_words, rec_frames - off)
                    hw_words[off : off + cnt] = td.read_words(
                        rec_base + off, cnt, window_words=512, inter_pkt_us=60
                    )
                    off += cnt
                    elapsed = max(1e-6, time.perf_counter() - t_dl0)
                    dl_kib_s = ((off * 4) / 1024.0) / elapsed
                    eta = ((rec_frames - off) * 4) / max(1.0, dl_kib_s * 1024.0)
                    self._emit(
                        {
                            "type": "download_progress",
                            "frames_done": off,
                            "frames_total": rec_frames,
                            "pct": round(100.0 * off / rec_frames, 1),
                            "kib_s": round(dl_kib_s, 1),
                            "eta_s": round(eta, 2),
                        }
                    )

                dl_elapsed = max(1e-6, time.perf_counter() - t_dl0)
                dl_kib_s = ((rec_frames * 4) / 1024.0) / dl_elapsed
                read_crc = stereo_crc32(hw_words)
                if read_crc != st.rec_crc32:
                    raise RuntimeError(
                        f"SDRAM mix download CRC32 mismatch: read=0x{read_crc:08X} hw=0x{st.rec_crc32:08X}"
                    )

                events = td.read_event_log(st.ev_count)
                self._force_status = True
        finally:
            self._poll_times.clear()
            self._bulk_active.clear()
            self._wake_event.set()

        hw_wav = STUDIO_ARTIFACTS / "last_hw_mix.wav"
        ev_bin = STUDIO_ARTIFACTS / "last_hw_events.bin"
        ev_json = STUDIO_ARTIFACTS / "last_hw_events.json"
        save_stereo_wav(str(hw_wav), hw_words, SAMPLE_RATE_HZ)
        write_events_bin(events, ev_bin)
        save_events_json(events, str(ev_json))
        decoded = [decode_hw_event(e) for e in events]

        with self._state_lock:
            self.recent_events = decoded
            self.recording.update(
                {
                    "active": False,
                    "armed": False,
                    "flushing": False,
                    "done": True,
                    "frames": rec_frames,
                    "duration_s": round(rec_frames / float(SAMPLE_RATE_HZ), 3),
                    "hw_crc32": int(st.rec_crc32),
                    "hw_crc32_hex": f"0x{st.rec_crc32:08X}",
                    "events_count": len(events),
                    "has_wav": True,
                    "download_kib_s": round(dl_kib_s, 2),
                }
            )
            rec_snap = dict(self.recording)

        self._emit({"type": "rec_state", "recording": rec_snap, "events": decoded[-100:]})
        return rec_snap


class MockBridge(BaseStudioBridge):
    """UI Preview / Mock Mode (--mock ONLY). Synthesizes real audio & 0-LSB reference mix."""

    mode: str = "mock"

    def __init__(self, port: str = "MOCK", baud: int = 3_000_000) -> None:
        super().__init__(port="MOCK", baud=baud)
        self._stop_event = threading.Event()
        self._thread: Optional[threading.Thread] = None
        self._rec_events: List[HwEvent128] = []
        self._rec_start_t: float = 0.0
        self._fft_frame_cnt: int = 0
        self._a_frac: float = 0.0
        self._b_frac: float = 0.0

    def start(self) -> None:
        self._stop_event.clear()
        with self._state_lock:
            self.connected = True
            self.last_error = None
            self.ping_info = {
                "magic": "MOCK",
                "proto_ver": 3,
                "phase": 0x56,
                "clk_mhz": 72,
                "sdram_ok": 1,
                "max_sector_bytes": 4096,
                "tx_max_payload": 48,
            }
            self.latest_telemetry["connected"] = True
            self.latest_telemetry["pll2_lock"] = True
            self.latest_telemetry["fft_valid_seen"] = True
            self.latest_telemetry["max_cyc"] = 347
        self._thread = threading.Thread(target=self._sim_loop, name="tangdeck-mock", daemon=True)
        self._thread.start()

    def stop(self) -> None:
        self._stop_event.set()
        if self._thread and self._thread.is_alive():
            self._thread.join(timeout=2.0)

    def reconnect(self) -> Dict[str, Any]:
        return dict(self.ping_info)

    def _current_rec_frame_locked(self) -> int:
        if not self.recording["active"]:
            return 0
        dt = max(0.0, time.perf_counter() - self._rec_start_t)
        return min(self.recording["max_frames"], int(round(dt * SAMPLE_RATE_HZ)))

    def _log_event_locked(
        self, ev_type: int, sub_id: int, deck_id: int, arg0: int, w2: int, w3: int
    ) -> None:
        if not self.recording["active"]:
            return
        fidx = self._current_rec_frame_locked()
        ev = HwEvent128(fidx, ev_type, sub_id, deck_id, arg0, w2 & 0xFFFFFFFF, w3 & 0xFFFFFFFF)
        self._rec_events.append(ev)

    def queue_mixer(self, params: Dict[str, Any]) -> None:
        with self._state_lock:
            for key in ("gain_a", "gain_b", "master_gain", "xfade_pos"):
                if key in params and params[key] is not None:
                    self.mixer[key] = max(0, min(0xFFFF, int(params[key])))
            if "xfade_linear" in params and params["xfade_linear"] is not None:
                self.mixer["xfade_linear"] = bool(params["xfade_linear"])
            sub = (0x01 if self.mixer["xfade_linear"] else 0) | (0x02 if params.get("snap") else 0)
            w2 = (int(self.mixer["gain_b"]) << 16) | int(self.mixer["gain_a"])
            w3 = (int(self.mixer["xfade_pos"]) << 16) | int(self.mixer["master_gain"])
            self._log_event_locked(EV_MIXER_CTRL, sub, 0, 0, w2, w3)

    def queue_deck_dsp(self, deck: str, params: Dict[str, Any]) -> None:
        d = self._norm_deck(deck)
        did = 0 if d == "a" else 1
        with self._state_lock:
            dk = self.decks[d]
            for key in ("eq_low", "eq_mid", "eq_high"):
                if key in params and params[key] is not None:
                    dk[key] = max(0, min(0xFFFF, int(params[key])))
            if "filter_pos" in params and params["filter_pos"] is not None:
                dk["filter_pos"] = max(0, min(63, int(params["filter_pos"])))
            if "filter_res" in params and params["filter_res"] is not None:
                dk["filter_res"] = max(0, min(3, int(params["filter_res"])))
            if "bass_kill" in params and params["bass_kill"] is not None:
                dk["bass_kill"] = bool(params["bass_kill"])
            if "eq_bypass" in params and params["eq_bypass"] is not None:
                dk["eq_bypass"] = bool(params["eq_bypass"])
            sub = (
                did
                | (0x02 if dk["bass_kill"] else 0)
                | (0x04 if dk["eq_bypass"] else 0)
                | (0x08 if params.get("snap") else 0)
            )
            arg0 = ((int(dk["filter_res"]) & 0x03) << 6) | (int(dk["filter_pos"]) & 0x3F)
            w2 = (int(dk["eq_mid"]) << 16) | int(dk["eq_low"])
            w3 = int(dk["eq_high"])
            self._log_event_locked(EV_DECK_DSP, sub, did, arg0, w2, w3)

    def queue_deck_speed(self, deck: str, speed_ratio: float, snap: bool = False) -> None:
        d = self._norm_deck(deck)
        did = 0 if d == "a" else 1
        ratio = max(0.84, min(1.16, float(speed_ratio)))
        with self._state_lock:
            self.decks[d]["speed_ratio"] = ratio
            self._log_event_locked(
                EV_DECK_CMD, DECK_SET_SPEED, did, 1 if snap else 0, speed_ratio_to_q24(ratio), 0
            )

    def queue_deck_cmd(self, deck: str, action: str, params: Optional[Dict[str, Any]] = None) -> None:
        d = self._norm_deck(deck)
        did = 0 if d == "a" else 1
        p = dict(params or {})
        act = str(action).lower()
        with self._state_lock:
            dk = self.decks[d]
            frames = int(dk["frames"])
            if act == "play":
                dk["playing"] = True
                self._log_event_locked(EV_DECK_CMD, DECK_PLAY, did, 0, 0, 0)
            elif act == "pause":
                dk["playing"] = False
                self._log_event_locked(EV_DECK_CMD, DECK_PAUSE, did, 0, 0, 0)
            elif act == "toggle_play":
                dk["playing"] = not dk["playing"]
                op = DECK_PLAY if dk["playing"] else DECK_PAUSE
                self._log_event_locked(EV_DECK_CMD, op, did, 0, 0, 0)
            elif act == "seek":
                pos = max(0, min(max(0, frames - 1), int(p.get("pos", 0))))
                dk["pos"] = pos
                self._log_event_locked(EV_DECK_CMD, DECK_SEEK, did, 0, pos, 0)
            elif act == "set_cue":
                pos = int(dk["pos"]) if p.get("pos") is None else max(0, min(max(0, frames - 1), int(p["pos"])))
                dk["cue_pos"] = pos
                self._log_event_locked(EV_DECK_CMD, DECK_SET_CUE, did, 0, pos, 0)
            elif act == "jump_cue":
                play_after = bool(p.get("play_after", dk["playing"]))
                dk["pos"] = int(dk["cue_pos"])
                dk["playing"] = play_after
                self._log_event_locked(EV_DECK_CMD, DECK_JUMP_CUE, did, 1 if play_after else 0, 0, 0)
            elif act == "loop_toggle":
                dk["loop_en"] = not dk["loop_en"]
                if dk["loop_end"] <= dk["loop_start"]:
                    dk["loop_start"] = int(dk["pos"])
                    dk["loop_end"] = min(frames, dk["loop_start"] + 2 * SAMPLE_RATE_HZ) if frames > 0 else dk["loop_start"] + SAMPLE_RATE_HZ
                self._log_event_locked(
                    EV_DECK_CMD, DECK_SET_LOOP, did, 1 if dk["loop_en"] else 0, dk["loop_start"], dk["loop_end"]
                )
            elif act == "loop_set":
                en = bool(p.get("enable", True))
                if "start" in p and "end" in p:
                    ls = max(0, int(p["start"]))
                    le = max(ls + 1, int(p["end"]))
                else:
                    span = max(128, int(round(float(p.get("duration_s", 1.0)) * SAMPLE_RATE_HZ)))
                    ls = int(dk["pos"])
                    if frames > 0 and ls + span > frames:
                        ls = max(0, frames - span)
                    le = min(frames, ls + span) if frames > 0 else (ls + span)
                dk["loop_en"] = en
                dk["loop_start"] = ls
                dk["loop_end"] = le
                self._log_event_locked(EV_DECK_CMD, DECK_SET_LOOP, did, 1 if en else 0, ls, le)

    def queue_audio_cfg(self, params: Dict[str, Any]) -> None:
        with self._state_lock:
            for k in (
                "i2s_enable",
                "i2s_mute",
                "i2s_swap_bck_data",
                "i2s_test_tone",
                "audio_pace_mode",
                "limiter_enable",
            ):
                if k in params and params[k] is not None:
                    self.audio_cfg[k] = bool(params[k])
            flags = (
                (0x01 if self.audio_cfg["i2s_enable"] else 0)
                | (0x02 if self.audio_cfg["i2s_mute"] else 0)
                | (0x04 if self.audio_cfg["i2s_swap_bck_data"] else 0)
                | (0x08 if self.audio_cfg["i2s_test_tone"] else 0)
                | (0x10 if self.audio_cfg["audio_pace_mode"] else 0)
                | (0x20 if self.audio_cfg["limiter_enable"] else 0)
            )
            self._log_event_locked(EV_AUDIO_CFG, flags, 0xFF, 0, 0, 0)

    def upload_words_to_deck(
        self,
        deck: str,
        words: np.ndarray,
        filename: str,
        base_bpm: Optional[float] = None,
    ) -> Dict[str, Any]:
        d = self._norm_deck(deck)
        n_frames = int(len(words))
        if n_frames == 0:
            raise ValueError("WAV file contains 0 audio frames")
        if n_frames > self.decks[d]["max_words"]:
            words = words[: self.decks[d]["max_words"]]
            n_frames = len(words)

        envelope = compute_waveform_envelope(words, num_bins=400)
        crc = stereo_crc32(words)
        save_stereo_wav(str(STUDIO_ARTIFACTS / f"deck_{d}_uploaded.wav"), words, SAMPLE_RATE_HZ)

        self._emit(
            {
                "type": "upload_progress",
                "deck": d,
                "done_bytes": n_frames * 4,
                "total_bytes": n_frames * 4,
                "pct": 100.0,
                "kib_s": 135.0,
                "eta_s": 0.0,
                "retries": 0,
            }
        )

        with self._state_lock:
            self._deck_words[d] = words
            self.decks[d].update(
                {
                    "loaded": True,
                    "filename": filename,
                    "frames": n_frames,
                    "duration_s": round(n_frames / float(SAMPLE_RATE_HZ), 3),
                    "host_crc32": crc,
                    "hw_crc32": crc,
                    "crc_match": True,
                    "base_bpm": base_bpm,
                    "waveform": envelope,
                    "playing": False,
                    "pos": 0,
                    "cue_pos": 0,
                    "loop_en": False,
                    "loop_start": 0,
                    "loop_end": n_frames,
                }
            )
            deck_snap = dict(self.decks[d])
        self._emit({"type": "deck_loaded", "deck": d, "deck_state": deck_snap})
        return {
            "deck": d,
            "filename": filename,
            "frames": n_frames,
            "duration_s": deck_snap["duration_s"],
            "host_crc32": f"0x{crc:08X}",
            "hw_crc32": f"0x{crc:08X}",
            "crc_match": True,
            "goodput_kib_s": 135.0,
            "retries": 0,
            "waveform": envelope,
        }

    def start_recording(self) -> Dict[str, Any]:
        self._snapshot_deck_wavs_for_recording()
        with self._state_lock:
            self._rec_start_t = time.perf_counter()
            mx = self.mixer
            da = self.decks["a"]
            db = self.decks["b"]
            evs: List[HwEvent128] = [
                HwEvent128(
                    0,
                    EV_MIXER_CTRL,
                    0x02 | (0x01 if mx["xfade_linear"] else 0),
                    0,
                    0,
                    (int(mx["gain_b"]) << 16) | int(mx["gain_a"]),
                    (int(mx["xfade_pos"]) << 16) | int(mx["master_gain"]),
                ),
                HwEvent128(
                    0,
                    EV_DECK_DSP,
                    0x08 | (0x02 if da["bass_kill"] else 0) | (0x04 if da["eq_bypass"] else 0),
                    0,
                    ((int(da["filter_res"]) & 3) << 6) | (int(da["filter_pos"]) & 0x3F),
                    (int(da["eq_mid"]) << 16) | int(da["eq_low"]),
                    int(da["eq_high"]),
                ),
                HwEvent128(
                    0,
                    EV_DECK_DSP,
                    0x09 | (0x02 if db["bass_kill"] else 0) | (0x04 if db["eq_bypass"] else 0),
                    1,
                    ((int(db["filter_res"]) & 3) << 6) | (int(db["filter_pos"]) & 0x3F),
                    (int(db["eq_mid"]) << 16) | int(db["eq_low"]),
                    int(db["eq_high"]),
                ),
                HwEvent128(0, EV_DECK_CMD, DECK_CFG_SLOT, 0, 0, da["slot_base"], da["frames"]),
                HwEvent128(0, EV_DECK_CMD, DECK_CFG_SLOT, 1, 0, db["slot_base"], db["frames"]),
                HwEvent128(0, EV_DECK_CMD, DECK_SET_CUE, 0, 0, da["cue_pos"], 0),
                HwEvent128(0, EV_DECK_CMD, DECK_SET_CUE, 1, 0, db["cue_pos"], 0),
                HwEvent128(0, EV_DECK_CMD, DECK_SET_LOOP, 0, 1 if da["loop_en"] else 0, da["loop_start"], da["loop_end"]),
                HwEvent128(0, EV_DECK_CMD, DECK_SET_LOOP, 1, 1 if db["loop_en"] else 0, db["loop_start"], db["loop_end"]),
                HwEvent128(0, EV_DECK_CMD, DECK_SET_SPEED, 0, 1, speed_ratio_to_q24(da["speed_ratio"]), 0),
                HwEvent128(0, EV_DECK_CMD, DECK_SET_SPEED, 1, 1, speed_ratio_to_q24(db["speed_ratio"]), 0),
            ]
            if da["pos"] > 0:
                evs.append(HwEvent128(0, EV_DECK_CMD, DECK_SEEK, 0, 0, da["pos"], 0))
            if db["pos"] > 0:
                evs.append(HwEvent128(0, EV_DECK_CMD, DECK_SEEK, 1, 0, db["pos"], 0))
            evs.append(HwEvent128(0, EV_DECK_CMD, DECK_PLAY if da["playing"] else DECK_PAUSE, 0, 0, 0, 0))
            evs.append(HwEvent128(0, EV_DECK_CMD, DECK_PLAY if db["playing"] else DECK_PAUSE, 1, 0, 0, 0))
            if self.audio_cfg["limiter_enable"]:
                evs.append(HwEvent128(0, EV_AUDIO_CFG, 0x20, 0x20, 0, 0, 0))

            self._rec_events = evs
            self.recording.update(
                {
                    "active": True,
                    "armed": True,
                    "done": False,
                    "frames": 0,
                    "duration_s": 0.0,
                    "last_verify": None,
                }
            )
            rec_snap = dict(self.recording)
        self._emit({"type": "rec_state", "recording": rec_snap})
        return rec_snap

    def stop_recording(self) -> Dict[str, Any]:
        snap_a = STUDIO_ARTIFACTS / "rec_snap_a.wav"
        snap_b = STUDIO_ARTIFACTS / "rec_snap_b.wav"
        hw_wav = STUDIO_ARTIFACTS / "last_hw_mix.wav"
        ev_bin = STUDIO_ARTIFACTS / "last_hw_events.bin"
        ev_json = STUDIO_ARTIFACTS / "last_hw_events.json"

        with self._state_lock:
            n_frames = max(1024, self._current_rec_frame_locked())
            events = list(self._rec_events)
            self.recording["active"] = False
            self.recording["armed"] = False

        write_events_bin(events, ev_bin)
        save_events_json(events, str(ev_json))
        if REF_CLI.exists():
            subprocess.run(
                [
                    str(REF_CLI),
                    "replay-session",
                    "--deck-a",
                    str(snap_a),
                    "--deck-b",
                    str(snap_b),
                    "--events",
                    str(ev_bin),
                    "--frames",
                    str(n_frames),
                    "--out",
                    str(hw_wav),
                ],
                capture_output=True,
                text=True,
                check=True,
            )
            words = prepare_wav_words(str(hw_wav), max_words=n_frames, prefilter_20k=False)
        else:
            words = np.zeros(n_frames, dtype="<u4")
            save_stereo_wav(str(hw_wav), words, SAMPLE_RATE_HZ)

        crc = stereo_crc32(words)
        decoded = [decode_hw_event(e) for e in events]
        with self._state_lock:
            self.recent_events = decoded
            self.recording.update(
                {
                    "active": False,
                    "armed": False,
                    "done": True,
                    "frames": n_frames,
                    "duration_s": round(n_frames / float(SAMPLE_RATE_HZ), 3),
                    "hw_crc32": crc,
                    "hw_crc32_hex": f"0x{crc:08X}",
                    "events_count": len(events),
                    "has_wav": True,
                    "download_kib_s": 22.0,
                }
            )
            rec_snap = dict(self.recording)

        self._emit({"type": "rec_state", "recording": rec_snap, "events": decoded[-100:]})
        return rec_snap

    def _sim_loop(self) -> None:
        last_t = time.perf_counter()
        while not self._stop_event.is_set():
            now = time.perf_counter()
            dt = min(0.1, max(0.005, now - last_t))
            last_t = now

            with self._state_lock:
                # Advance playheads
                for d, frac_attr in (("a", "_a_frac"), ("b", "_b_frac")):
                    dk = self.decks[d]
                    if dk["playing"] and dk["frames"] > 0:
                        adv_f = dt * SAMPLE_RATE_HZ * float(dk["speed_ratio"]) + getattr(self, frac_attr)
                        adv_i = int(adv_f)
                        setattr(self, frac_attr, adv_f - adv_i)
                        nxt = int(dk["pos"]) + adv_i
                        if dk["loop_en"] and dk["loop_end"] > dk["loop_start"]:
                            span = dk["loop_end"] - dk["loop_start"]
                            if nxt >= dk["loop_end"]:
                                nxt = dk["loop_start"] + ((nxt - dk["loop_start"]) % span)
                        elif nxt >= dk["frames"]:
                            nxt = dk["frames"]
                            dk["playing"] = False
                        dk["pos"] = nxt

                if self.recording["active"]:
                    rf = self._current_rec_frame_locked()
                    self.recording["frames"] = rf
                    self.recording["duration_s"] = round(rf / float(SAMPLE_RATE_HZ), 3)

                # Compute genuine VU & 32-band FFT from loaded buffers at current playheads
                def _deck_slice(d: str) -> Tuple[np.ndarray, np.ndarray]:
                    w = self._deck_words[d]
                    dk = self.decks[d]
                    if w is None or not dk["playing"] or len(w) == 0:
                        z = np.zeros(256, dtype=np.int16)
                        return z, z
                    pos = int(dk["pos"]) % len(w)
                    idx = (np.arange(256) + pos) % len(w)
                    lq, rq = unpack_stereo_words(w[idx])
                    return lq, rq

                al, ar = _deck_slice("a")
                bl, br = _deck_slice("b")
                if self.decks["a"]["bass_kill"]:
                    al = (al.astype(np.int32) // 2).astype(np.int16)
                    ar = (ar.astype(np.int32) // 2).astype(np.int16)
                if self.decks["b"]["bass_kill"]:
                    bl = (bl.astype(np.int32) // 2).astype(np.int16)
                    br = (br.astype(np.int32) // 2).astype(np.int16)

                xf = self.mixer["xfade_pos"] / 65535.0
                ga = (self.mixer["gain_a"] / 32768.0) * math.cos(xf * math.pi * 0.5)
                gb = (self.mixer["gain_b"] / 32768.0) * math.sin(xf * math.pi * 0.5)
                mg = self.mixer["master_gain"] / 32768.0
                ml = np.clip((al.astype(np.float64) * ga + bl.astype(np.float64) * gb) * mg, -32768, 32767).astype(np.int16)
                mr = np.clip((ar.astype(np.float64) * ga + br.astype(np.float64) * gb) * mg, -32768, 32767).astype(np.int16)

                mono_a = ((al.astype(np.int32) + ar.astype(np.int32)) >> 1).astype(np.int16)
                mono_b = ((bl.astype(np.int32) + br.astype(np.int32)) >> 1).astype(np.int16)
                mono_m = ((ml.astype(np.int32) + mr.astype(np.int32)) >> 1).astype(np.int16)
                bands = numpy_fft256_bands(mono_m)
                self._fft_frame_cnt = (self._fft_frame_cnt + 5) & 0xFFFF

                pk_ml = int(np.max(np.abs(ml.astype(np.int32))))
                gr_q15 = 0x8000
                if self.audio_cfg["limiter_enable"] and pk_ml > 23170:
                    gr_q15 = max(0x6000, int(round(32768.0 * (23170.0 / pk_ml) ** 0.5)))

                self.latest_telemetry.update(
                    {
                        "type": "telemetry",
                        "mode": "mock",
                        "connected": True,
                        "deck_a_pos": int(self.decks["a"]["pos"]),
                        "deck_b_pos": int(self.decks["b"]["pos"]),
                        "deck_a_playing": bool(self.decks["a"]["playing"]),
                        "deck_b_playing": bool(self.decks["b"]["playing"]),
                        "deck_a_loop": bool(self.decks["a"]["loop_en"]),
                        "deck_b_loop": bool(self.decks["b"]["loop_en"]),
                        "rec_frames": int(self.recording["frames"]),
                        "rec_active": bool(self.recording["active"]),
                        "vu_peaks": {
                            "a": int(np.max(np.abs(mono_a.astype(np.int32)))),
                            "b": int(np.max(np.abs(mono_b.astype(np.int32)))),
                            "ml": pk_ml,
                            "mr": int(np.max(np.abs(mr.astype(np.int32)))),
                        },
                        "vu_rms": {
                            "a": int(np.sqrt(np.mean(mono_a.astype(np.float64) ** 2))),
                            "b": int(np.sqrt(np.mean(mono_b.astype(np.float64) ** 2))),
                            "ml": int(np.sqrt(np.mean(ml.astype(np.float64) ** 2))),
                            "mr": int(np.sqrt(np.mean(mr.astype(np.float64) ** 2))),
                        },
                        "clip_flags": 0,
                        "limiter_gr_q15": gr_q15,
                        "limiter_gr_min_q15": gr_q15,
                        "fft_bands": bands,
                        "fft_frame_cnt": self._fft_frame_cnt,
                        "max_cyc": 347,
                        "i2s_underrun": 0,
                        "i2s_overflow": 0,
                        "pll2_lock": True,
                        "fft_valid_seen": True,
                        "audio_cfg": dict(self.audio_cfg),
                        "actual_poll_hz": 28.0,
                    }
                )
                msg = dict(self.latest_telemetry)
            self._emit(msg)
            self._stop_event.wait(0.035)
