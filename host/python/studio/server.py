"""FastAPI + WebSocket server for TangDeck Web View DJ Studio."""

from __future__ import annotations

import argparse
import asyncio
import json
import os
import sys
import tempfile
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Any, Dict, Optional, Set

import uvicorn
from fastapi import FastAPI, File, Form, HTTPException, UploadFile, WebSocket, WebSocketDisconnect
from fastapi.concurrency import run_in_threadpool
from fastapi.responses import FileResponse, JSONResponse, Response
from fastapi.staticfiles import StaticFiles

HOST_PY = Path(__file__).resolve().parents[1]
if str(HOST_PY) not in sys.path:
    sys.path.insert(0, str(HOST_PY))

from studio.fpga_bridge import (  # noqa: E402
    STUDIO_ARTIFACTS,
    BaseStudioBridge,
    HardwareBridge,
    MockBridge,
)

STATIC_DIR = Path(__file__).resolve().parent / "static"


class NoCacheStaticFiles(StaticFiles):
    """Serve static frontend assets with Cache-Control: no-store to prevent stale JS/CSS."""

    async def get_response(self, path: str, scope: Any) -> Response:
        resp = await super().get_response(path, scope)
        resp.headers["Cache-Control"] = "no-store"
        return resp

FAVICON_SVG = """<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32">
  <rect width="32" height="32" rx="7" fill="#111316" stroke="#2c313c" stroke-width="1.5"/>
  <path d="M6 16a10 10 0 0 1 10-10" fill="none" stroke="#f472b6" stroke-width="2.2" stroke-linecap="round"/>
  <path d="M26 16a10 10 0 0 1-10 10" fill="none" stroke="#60a5fa" stroke-width="2.2" stroke-linecap="round"/>
  <text x="16" y="20" text-anchor="middle" font-family="system-ui,sans-serif" font-size="11" font-weight="800" fill="#e6edf3">TD</text>
</svg>"""


class ConnectionManager:
    """Thread-safe WebSocket connection registry and broadcaster."""

    def __init__(self) -> None:
        self.clients: Set[WebSocket] = set()
        self.loop: Optional[asyncio.AbstractEventLoop] = None

    def set_loop(self, loop: asyncio.AbstractEventLoop) -> None:
        self.loop = loop

    async def connect(self, ws: WebSocket) -> None:
        await ws.accept()
        self.clients.add(ws)

    def disconnect(self, ws: WebSocket) -> None:
        self.clients.discard(ws)

    async def broadcast(self, msg: Dict[str, Any]) -> None:
        if not self.clients:
            return
        payload = json.dumps(msg, separators=(",", ":"))
        dead: Set[WebSocket] = set()
        for ws in list(self.clients):
            try:
                await ws.send_text(payload)
            except Exception:
                dead.add(ws)
        for ws in dead:
            self.clients.discard(ws)

    def broadcast_threadsafe(self, msg: Dict[str, Any]) -> None:
        loop = self.loop
        if loop is None or loop.is_closed() or not self.clients:
            return
        try:
            loop.call_soon_threadsafe(asyncio.ensure_future, self.broadcast(msg))
        except RuntimeError:
            pass


def _dispatch_control_msg(bridge: BaseStudioBridge, msg: Dict[str, Any]) -> None:
    mtype = str(msg.get("type", "")).lower()
    if mtype == "mixer":
        bridge.queue_mixer(msg)
    elif mtype == "deck_dsp":
        deck = msg.get("deck", "a")
        bridge.queue_deck_dsp(deck, msg)
    elif mtype == "deck_speed":
        deck = msg.get("deck", "a")
        ratio = float(msg.get("speed_ratio", 1.0))
        snap = bool(msg.get("snap", False))
        bridge.queue_deck_speed(deck, ratio, snap=snap)
    elif mtype == "deck_cmd":
        deck = msg.get("deck", "a")
        action = str(msg.get("action", ""))
        bridge.queue_deck_cmd(deck, action, msg)
    elif mtype == "audio_cfg":
        bridge.queue_audio_cfg(msg)
    else:
        raise ValueError(f"Unknown control message type: '{mtype}'")


def create_app(port: str = "COM9", baud: int = 3_000_000, mock: bool = False) -> FastAPI:
    """Create configured TangDeck Studio FastAPI application."""
    manager = ConnectionManager()
    bridge: BaseStudioBridge = MockBridge(port=port, baud=baud) if mock else HardwareBridge(port=port, baud=baud)

    @asynccontextmanager
    async def lifespan(_app: FastAPI):
        manager.set_loop(asyncio.get_running_loop())
        bridge.set_broadcast_callback(manager.broadcast_threadsafe)
        bridge.start()
        try:
            yield
        finally:
            bridge.set_broadcast_callback(None)
            bridge.stop()

    app = FastAPI(title="TangDeck Web View DJ Studio", version="0.7.0", lifespan=lifespan)
    app.state.bridge = bridge
    app.state.manager = manager

    STATIC_DIR.mkdir(parents=True, exist_ok=True)
    app.mount("/static", NoCacheStaticFiles(directory=str(STATIC_DIR)), name="static")

    @app.get("/")
    async def index() -> FileResponse:
        return FileResponse(str(STATIC_DIR / "index.html"), headers={"Cache-Control": "no-store"})

    @app.get("/favicon.ico")
    async def favicon() -> Response:
        return Response(
            content=FAVICON_SVG,
            media_type="image/svg+xml",
            headers={"Cache-Control": "public, max-age=86400"},
        )

    @app.get("/api/state")
    async def get_state() -> JSONResponse:
        return JSONResponse(bridge.get_full_state())

    @app.post("/api/reconnect")
    async def reconnect() -> JSONResponse:
        res = await run_in_threadpool(bridge.reconnect)
        return JSONResponse({"ok": "error" not in res, "result": res, "state": bridge.get_full_state()})

    @app.post("/api/presets/load")
    async def load_presets(duration_s: float = 10.0, prefilter_20k: bool = True) -> JSONResponse:
        try:
            res = await run_in_threadpool(bridge.load_demo_stems, duration_s, prefilter_20k)
            return JSONResponse({"ok": True, **res})
        except Exception as exc:
            raise HTTPException(status_code=500, detail=str(exc))

    @app.post("/api/upload/{deck}")
    async def upload_wav(
        deck: str,
        file: UploadFile = File(...),
        prefilter_20k: bool = Form(True),
    ) -> JSONResponse:
        try:
            norm_deck = bridge._norm_deck(deck)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc))

        suffix = Path(file.filename or "track.wav").suffix or ".wav"
        STUDIO_ARTIFACTS.mkdir(parents=True, exist_ok=True)
        fd, tmp_name = tempfile.mkstemp(prefix=f"up_{norm_deck}_", suffix=suffix, dir=str(STUDIO_ARTIFACTS))
        os.close(fd)
        tmp_path = Path(tmp_name)
        try:
            data = await file.read()
            tmp_path.write_bytes(data)
            res = await run_in_threadpool(
                bridge.upload_wav_file,
                norm_deck,
                tmp_path,
                file.filename or f"deck_{norm_deck}.wav",
                prefilter_20k,
                None,
            )
            return JSONResponse({"ok": True, **res})
        except Exception as exc:
            raise HTTPException(status_code=400, detail=str(exc))
        finally:
            try:
                if tmp_path.exists():
                    tmp_path.unlink()
            except OSError:
                pass

    @app.post("/api/record/start")
    async def record_start() -> JSONResponse:
        try:
            res = await run_in_threadpool(bridge.start_recording)
            return JSONResponse({"ok": True, "recording": res})
        except Exception as exc:
            raise HTTPException(status_code=500, detail=str(exc))

    @app.post("/api/record/stop")
    async def record_stop() -> JSONResponse:
        try:
            res = await run_in_threadpool(bridge.stop_recording)
            return JSONResponse({"ok": True, "recording": res})
        except Exception as exc:
            raise HTTPException(status_code=500, detail=str(exc))

    @app.post("/api/record/verify")
    async def record_verify() -> JSONResponse:
        try:
            res = await run_in_threadpool(bridge.verify_last_recording)
            return JSONResponse({"ok": True, **res})
        except Exception as exc:
            raise HTTPException(status_code=400, detail=str(exc))

    @app.get("/api/recordings/latest.wav")
    async def get_latest_wav() -> FileResponse:
        wav_path = STUDIO_ARTIFACTS / "last_hw_mix.wav"
        if not wav_path.exists():
            raise HTTPException(status_code=404, detail="No recorded mix WAV available yet.")
        return FileResponse(
            str(wav_path),
            media_type="audio/wav",
            filename="tangdeck_hw_mix.wav",
            headers={"Cache-Control": "no-store"},
        )

    @app.get("/api/events")
    async def get_events() -> JSONResponse:
        st = bridge.get_full_state()
        return JSONResponse({"events": st["events"], "recording": st["recording"]})

    @app.post("/api/control")
    async def post_control(msg: Dict[str, Any]) -> JSONResponse:
        try:
            _dispatch_control_msg(bridge, msg)
            return JSONResponse({"ok": True})
        except Exception as exc:
            raise HTTPException(status_code=400, detail=str(exc))

    @app.websocket("/ws")
    async def ws_endpoint(ws: WebSocket) -> None:
        await manager.connect(ws)
        try:
            await ws.send_text(
                json.dumps({"type": "state_sync", "state": bridge.get_full_state()}, separators=(",", ":"))
            )
            while True:
                raw = await ws.receive_text()
                try:
                    msg = json.loads(raw)
                    if msg.get("type") == "ping":
                        await ws.send_text(json.dumps({"type": "pong"}))
                    elif msg.get("type") == "request_state":
                        await ws.send_text(
                            json.dumps(
                                {"type": "state_sync", "state": bridge.get_full_state()},
                                separators=(",", ":"),
                            )
                        )
                    else:
                        _dispatch_control_msg(bridge, msg)
                except Exception as exc:
                    await ws.send_text(json.dumps({"type": "error", "detail": str(exc)}))
        except WebSocketDisconnect:
            manager.disconnect(ws)
        except Exception:
            manager.disconnect(ws)

    return app


def main() -> int:
    ap = argparse.ArgumentParser(description="TangDeck Web View DJ Studio Server")
    ap.add_argument("--port", default="COM9", help="Serial COM port (default: COM9)")
    ap.add_argument("--baud", type=int, default=3_000_000, help="UART baud rate (default: 3000000)")
    ap.add_argument("--host", default="127.0.0.1", help="HTTP bind address")
    ap.add_argument("--http-port", type=int, default=8765, help="HTTP server port (default: 8765)")
    ap.add_argument("--mock", action="store_true", help="Run in UI Preview / Mock Mode without hardware")
    args = ap.parse_args()

    app = create_app(port=args.port, baud=args.baud, mock=args.mock)
    uvicorn.run(app, host=args.host, port=args.http_port, log_level="info")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
