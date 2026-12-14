"""Automated verification suite for TangDeck Phase 7 Web View DJ Studio.

Includes:
  - Pytest Mock Mode API + WebSocket + WAV upload + 0-LSB verification tests.
  - Live COM9 end-to-end integration runner (--live-hw) against a real uvicorn server.
"""

from __future__ import annotations

import argparse
import asyncio
import io
import json
import os
import subprocess
import sys
import tempfile
import time
import wave
from pathlib import Path

import httpx
import numpy as np
import pytest
import websockets
from fastapi.testclient import TestClient

ROOT = Path(__file__).resolve().parents[3]
HOST_PY = ROOT / "host" / "python"
if str(HOST_PY) not in sys.path:
    sys.path.insert(0, str(HOST_PY))

from studio.presets import synthesize_demo_stems  # noqa: E402
from studio.server import create_app  # noqa: E402
from tangdeck_wav_tool import SAMPLE_RATE_HZ, pack_stereo_words, save_stereo_wav  # noqa: E402


def _make_wav_bytes(freq_hz: float = 440.0, duration_s: float = 0.5) -> bytes:
    n = int(round(duration_s * SAMPLE_RATE_HZ))
    t = np.arange(n, dtype=np.float64) / SAMPLE_RATE_HZ
    l_q15 = np.rint(18000.0 * np.sin(2.0 * np.pi * freq_hz * t)).astype("<i2")
    r_q15 = np.rint(18000.0 * np.cos(2.0 * np.pi * freq_hz * t)).astype("<i2")
    words = pack_stereo_words(l_q15, r_q15)
    with tempfile.NamedTemporaryFile(suffix=".wav", delete=False) as tf:
        tmp = Path(tf.name)
    try:
        save_stereo_wav(str(tmp), words, SAMPLE_RATE_HZ)
        return tmp.read_bytes()
    finally:
        if tmp.exists():
            tmp.unlink()


def test_mock_static_and_state() -> None:
    app = create_app(mock=True)
    with TestClient(app) as client:
        for path in ("/", "/static/style.css", "/static/app.js", "/static/canvas_views.js"):
            r = client.get(path)
            assert r.status_code == 200, f"GET {path} failed: {r.status_code}"

        st = client.get("/api/state").json()
        assert st["mode"] == "mock"
        assert st["connected"] is True
        assert st["ping"]["phase"] == 0x56
        assert st["ping"]["clk_mhz"] == 72
        assert st["ping"]["sdram_ok"] == 1


def test_mock_websocket_telemetry_and_controls() -> None:
    app = create_app(mock=True)
    with TestClient(app) as client:
        with client.websocket_connect("/ws") as ws:
            sync = json.loads(ws.receive_text())
            assert sync["type"] == "state_sync"
            assert sync["state"]["mode"] == "mock"

            telem = None
            for _ in range(15):
                msg = json.loads(ws.receive_text())
                if msg.get("type") == "telemetry":
                    telem = msg
                    break
            assert telem is not None
            assert len(telem["fft_bands"]) == 32
            assert telem["pll2_lock"] is True
            assert telem["actual_poll_hz"] > 0

            ws.send_text(json.dumps({"type": "mixer", "xfade_pos": 0x4000, "gain_a": 0x9000}))
            ws.send_text(json.dumps({"type": "deck_dsp", "deck": "a", "bass_kill": True, "filter_pos": 42, "filter_res": 2}))
            ws.send_text(json.dumps({"type": "deck_speed", "deck": "b", "speed_ratio": 0.96}))
            ws.send_text(json.dumps({"type": "audio_cfg", "limiter_enable": True}))
            ws.send_text(json.dumps({"type": "request_state"}))

            updated = None
            for _ in range(20):
                msg = json.loads(ws.receive_text())
                if msg.get("type") == "state_sync":
                    updated = msg["state"]
                    break
            assert updated is not None
            assert updated["mixer"]["xfade_pos"] == 0x4000
            assert updated["decks"]["a"]["bass_kill"] is True
            assert updated["decks"]["a"]["filter_pos"] == 42
            assert abs(updated["decks"]["b"]["speed_ratio"] - 0.96) < 1e-6
            assert updated["audio_cfg"]["limiter_enable"] is True


def test_mock_presets_upload_and_0lsb_verify() -> None:
    app = create_app(mock=True)
    with TestClient(app) as client:
        # 1. Load preset stems
        pr = client.post("/api/presets/load?duration_s=1.5&prefilter_20k=true")
        assert pr.status_code == 200
        pj = pr.json()
        assert pj["ok"] is True
        assert pj["deck_a"]["crc_match"] is True
        assert pj["deck_b"]["crc_match"] is True
        assert len(pj["deck_a"]["waveform"]) == 400
        assert len(pj["deck_b"]["waveform"]) == 400

        # 2. Custom multipart WAV upload to Deck A
        wav_bytes = _make_wav_bytes(freq_hz=220.0, duration_s=1.0)
        up = client.post(
            "/api/upload/a",
            files={"file": ("test_tone_220.wav", wav_bytes, "audio/wav")},
            data={"prefilter_20k": "false"},
        )
        assert up.status_code == 200
        uj = up.json()
        assert uj["crc_match"] is True
        assert uj["frames"] == 48000
        assert len(uj["waveform"]) == 400

        # 3. Record + Live WS controls + Stop + Verify 0-LSB + Playable WAV
        with client.websocket_connect("/ws") as ws:
            _ = ws.receive_text()  # state_sync
            assert client.post("/api/record/start").status_code == 200
            ws.send_text(json.dumps({"type": "audio_cfg", "limiter_enable": True}))
            ws.send_text(json.dumps({"type": "deck_cmd", "deck": "a", "action": "play"}))
            ws.send_text(json.dumps({"type": "deck_cmd", "deck": "b", "action": "play"}))
            time.sleep(0.15)
            ws.send_text(json.dumps({"type": "deck_dsp", "deck": "a", "bass_kill": True}))
            ws.send_text(json.dumps({"type": "mixer", "xfade_pos": 0xA000}))
            time.sleep(0.15)

        stop_r = client.post("/api/record/stop")
        assert stop_r.status_code == 200
        rj = stop_r.json()["recording"]
        assert rj["has_wav"] is True
        assert rj["frames"] >= 1024

        vr = client.post("/api/record/verify")
        assert vr.status_code == 200
        vj = vr.json()
        assert vj["max_abs_err"] == 0
        assert vj["mismatches"] == 0
        assert vj["verified_0lsb"] is True
        assert vj["hw_crc32"] == vj["ref_crc32"]

        wav_resp = client.get("/api/recordings/latest.wav")
        assert wav_resp.status_code == 200
        with wave.open(io.BytesIO(wav_resp.content), "rb") as wf:
            assert wf.getnchannels() == 2
            assert wf.getsampwidth() == 2
            assert wf.getframerate() == 48000
            assert wf.getnframes() == vj["total_frames"]


async def _run_live_hw_async(port: str, http_port: int) -> dict:
    base_url = f"http://127.0.0.1:{http_port}"
    ws_url = f"ws://127.0.0.1:{http_port}/ws"

    # Wait for uvicorn server + COM9 bridge startup
    async with httpx.AsyncClient(base_url=base_url, timeout=60.0) as client:
        st = None
        for _ in range(40):
            try:
                r = await client.get("/api/state")
                if r.status_code == 200:
                    st = r.json()
                    break
            except Exception:
                pass
            await asyncio.sleep(0.25)
        if st is None:
            raise RuntimeError("Studio server failed to start in time")

        assert st["mode"] == "hardware", f"Expected hardware mode, got {st['mode']}"
        assert st["connected"] is True, f"COM9 not connected: {st.get('last_error')}"
        assert st["ping"]["phase"] == 0x56, f"Unexpected phase: {st['ping']}"
        assert st["ping"]["clk_mhz"] == 72
        assert st["ping"]["sdram_ok"] == 1
        print(f"[LIVE] Connected to COM9: {st['ping']}")

        # Prepare 4.0 s preset stems on disk and upload via HTTP multipart
        tmp_a = ROOT / "artifacts" / "studio" / "live_test_stem_a.wav"
        tmp_b = ROOT / "artifacts" / "studio" / "live_test_stem_b.wav"
        synthesize_demo_stems(tmp_a, tmp_b, duration_s=4.0)

        with open(tmp_a, "rb") as fa:
            up_a = (await client.post("/api/upload/a", files={"file": ("stem_a.wav", fa, "audio/wav")}, data={"prefilter_20k": "true"})).json()
        with open(tmp_b, "rb") as fb:
            up_b = (await client.post("/api/upload/b", files={"file": ("stem_b.wav", fb, "audio/wav")}, data={"prefilter_20k": "true"})).json()

        assert up_a["crc_match"] is True and up_b["crc_match"] is True
        assert len(up_a["waveform"]) == 400 and len(up_b["waveform"]) == 400
        print(f"[LIVE] Uploaded A ({up_a['goodput_kib_s']} KiB/s, crc={up_a['hw_crc32']}) & B ({up_b['goodput_kib_s']} KiB/s, crc={up_b['hw_crc32']})")

        # Connect WebSocket, start recording, drive live DJ controls, monitor telemetry
        telem_frames = []
        async with websockets.connect(ws_url) as ws:
            sync_msg = json.loads(await ws.recv())
            assert sync_msg["type"] == "state_sync"

            # Drain ~1.2 s of baseline telemetry to measure live poll Hz
            t_idle0 = time.perf_counter()
            while time.perf_counter() - t_idle0 < 1.2:
                raw = await asyncio.wait_for(ws.recv(), timeout=2.0)
                m = json.loads(raw)
                if m.get("type") == "telemetry":
                    telem_frames.append(m)

            assert len(telem_frames) >= 15, f"Too few telemetry frames: {len(telem_frames)}"
            assert all(m["pll2_lock"] is True for m in telem_frames)
            assert all(len(m["fft_bands"]) == 32 for m in telem_frames)
            idle_hz = telem_frames[-1]["actual_poll_hz"]
            assert idle_hz >= 15.0, f"Low COM9 poll rate: {idle_hz} Hz"
            print(f"[LIVE] Baseline WS telemetry verified: {idle_hz:.2f} Hz, pll2_lock=True")

            # Start SDRAM recording
            rec_st = (await client.post("/api/record/start")).json()
            assert rec_st["ok"] is True

            # Drive live DJ session over WebSocket for ~2.0 s
            await ws.send(json.dumps({"type": "audio_cfg", "limiter_enable": True, "audio_pace_mode": True, "clear_i2s_err": True}))
            await ws.send(json.dumps({"type": "mixer", "gain_a": 0x8000, "gain_b": 0x8000, "master_gain": 0x8000, "xfade_pos": 0x2000}))
            await ws.send(json.dumps({"type": "deck_speed", "deck": "a", "speed_ratio": 1.06}))
            await ws.send(json.dumps({"type": "deck_speed", "deck": "b", "speed_ratio": 0.96}))
            await ws.send(json.dumps({"type": "deck_cmd", "deck": "a", "action": "play"}))
            await ws.send(json.dumps({"type": "deck_cmd", "deck": "b", "action": "play"}))

            live_play_msgs = []
            t_p0 = time.perf_counter()
            step_stage = 0
            und_start = None
            ovf_start = None
            while time.perf_counter() - t_p0 < 2.0:
                elapsed = time.perf_counter() - t_p0
                if step_stage == 0 and elapsed > 0.65:
                    await ws.send(json.dumps({"type": "deck_dsp", "deck": "a", "bass_kill": True, "filter_pos": 40, "filter_res": 2}))
                    await ws.send(json.dumps({"type": "mixer", "xfade_pos": 0x8000}))
                    step_stage = 1
                elif step_stage == 1 and elapsed > 1.35:
                    await ws.send(json.dumps({"type": "deck_dsp", "deck": "a", "bass_kill": False, "filter_pos": 26, "filter_res": 1}))
                    await ws.send(json.dumps({"type": "mixer", "xfade_pos": 0xB800}))
                    step_stage = 2
                try:
                    raw = await asyncio.wait_for(ws.recv(), timeout=0.3)
                    m = json.loads(raw)
                    if m.get("type") == "telemetry":
                        live_play_msgs.append(m)
                        if (
                            und_start is None
                            and elapsed > 0.15
                            and m.get("audio_cfg", {}).get("audio_pace_mode") is True
                        ):
                            und_start = int(m["i2s_underrun"])
                            ovf_start = int(m["i2s_overflow"])
                except asyncio.TimeoutError:
                    pass

            # Pause decks and stop recording
            await ws.send(json.dumps({"type": "deck_cmd", "deck": "a", "action": "pause"}))
            await ws.send(json.dumps({"type": "deck_cmd", "deck": "b", "action": "pause"}))
            await asyncio.sleep(0.08)

        stop_res = (await client.post("/api/record/stop")).json()
        rec = stop_res["recording"]
        assert rec["has_wav"] is True
        assert rec["frames"] > 48000, f"Expected > 1s recorded, got {rec['frames']}"
        assert rec["events_count"] > 0

        # Restore clean audio defaults
        await client.post("/api/control", json={"type": "audio_cfg", "limiter_enable": False, "audio_pace_mode": False})

        # Verify 0-LSB bit-exact match vs C++20 tangdeck_ref_cli
        ver = (await client.post("/api/record/verify")).json()
        print(f"[LIVE] 0-LSB Verify Result: {ver}")
        assert ver["max_abs_err"] == 0, f"0-LSB FAILED: {ver}"
        assert ver["mismatches"] == 0
        assert ver["verified_0lsb"] is True
        assert ver["hw_crc32"] == ver["ref_crc32"]

        # Verify playable WAV download endpoint
        wav_r = await client.get("/api/recordings/latest.wav")
        assert wav_r.status_code == 200
        with wave.open(io.BytesIO(wav_r.content), "rb") as wf:
            assert wf.getnchannels() == 2
            assert wf.getsampwidth() == 2
            assert wf.getframerate() == 48000
            assert wf.getnframes() == ver["total_frames"]

        peak_ml_max = max(m["vu_peaks"]["ml"] for m in live_play_msgs)
        fft_peak_max = max(max(m["fft_bands"]) for m in live_play_msgs)
        max_cyc = max(m["max_cyc"] for m in live_play_msgs)
        assert und_start is not None and ovf_start is not None, "Did not observe audio_pace_mode=True telemetry"
        und_end = int(live_play_msgs[-1]["i2s_underrun"])
        ovf_end = int(live_play_msgs[-1]["i2s_overflow"])
        und_delta = und_end - und_start
        ovf_delta = ovf_end - ovf_start
        assert peak_ml_max > 5000, f"Expected live VU activity, got {peak_ml_max}"
        assert fft_peak_max > 100, f"Expected live FFT activity, got {fft_peak_max}"
        assert und_delta == 0 and ovf_delta == 0, (
            f"CDC FIFO zero-drift errors during audio_pace_mode=1: und_delta={und_delta}, ovf_delta={ovf_delta}"
        )

        summary = {
            "port": port,
            "ping": st["ping"],
            "telemetry_poll_hz": idle_hz,
            "upload_a_kib_s": up_a["goodput_kib_s"],
            "upload_b_kib_s": up_b["goodput_kib_s"],
            "upload_a_retries": up_a["retries"],
            "upload_b_retries": up_b["retries"],
            "download_kib_s": rec["download_kib_s"],
            "live_peak_ml_max": peak_ml_max,
            "live_fft_peak_max": fft_peak_max,
            "max_cyc": max_cyc,
            "i2s_underrun_delta": und_delta,
            "i2s_overflow_delta": ovf_delta,
            "i2s_underrun_raw": und_end,
            "i2s_overflow_raw": ovf_end,
            "verify_0lsb": ver,
        }
        out_json = ROOT / "artifacts" / "phase7_studio_hw_results.json"
        out_json.parent.mkdir(parents=True, exist_ok=True)
        out_json.write_text(json.dumps(summary, indent=2), encoding="utf-8")
        print(f"[LIVE] ALL LIVE COM9 STUDIO CHECKS PASSED! Saved -> {out_json}")
        return summary


def run_live_hw_test(port: str = "COM9", http_port: int = 8766) -> int:
    env = os.environ.copy()
    env["PYTHONPATH"] = str(HOST_PY)
    proc = subprocess.Popen(
        [
            sys.executable,
            "-m",
            "studio.server",
            "--port",
            port,
            "--http-port",
            str(http_port),
        ],
        cwd=str(ROOT),
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    try:
        asyncio.run(_run_live_hw_async(port, http_port))
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=5.0)
        except subprocess.TimeoutExpired:
            proc.kill()
    return 0


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description="TangDeck Phase 7 Studio Live Hardware Test")
    ap.add_argument("--live-hw", action="store_true", help="Run end-to-end live COM9 test")
    ap.add_argument("--port", default="COM9")
    ap.add_argument("--http-port", type=int, default=8766)
    args = ap.parse_args()
    if args.live_hw:
        raise SystemExit(run_live_hw_test(args.port, args.http_port))
    raise SystemExit(pytest.main([__file__, "-v"]))
