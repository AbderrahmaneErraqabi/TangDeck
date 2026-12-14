/**
 * TangDeck Studio — Live Web View DJ Frontend (Vanilla ES6)
 * Connects via WebSocket (/ws) + REST (/api/*) to FastAPI / COM9 FPGA bridge.
 */
import {
  SpectrumRenderer,
  drawGainReductionMeter,
  drawVerticalVu,
  drawWaveform,
} from "/static/canvas_views.js";

const SAMPLE_RATE = 48000;
const Q_LABELS = ["0.71", "1.41", "2.50", "4.00"];

const state = {
  mode: "hardware",
  connected: false,
  ping: {},
  mixer: { gain_a: 32768, gain_b: 32768, master_gain: 32768, xfade_pos: 32768, xfade_linear: false },
  decks: {
    a: { loaded: false, frames: 0, pos: 0, cue_pos: 0, loop_en: false, loop_start: 0, loop_end: 0, speed_ratio: 1.0, eq_low: 32768, eq_mid: 32768, eq_high: 32768, filter_pos: 32, filter_res: 0, bass_kill: false, waveform: [] },
    b: { loaded: false, frames: 0, pos: 0, cue_pos: 0, loop_en: false, loop_start: 0, loop_end: 0, speed_ratio: 1.0, eq_low: 32768, eq_mid: 32768, eq_high: 32768, filter_pos: 32, filter_res: 0, bass_kill: false, waveform: [] },
  },
  audio_cfg: {
    i2s_enable: true,
    i2s_mute: false,
    i2s_swap_bck_data: false,
    i2s_test_tone: false,
    audio_pace_mode: false,
    limiter_enable: false,
  },
  recording: { active: false, frames: 0, max_frames: 960000, duration_s: 0, has_wav: false, last_verify: null },
  telemetry: {
    vu_peaks: { a: 0, b: 0, ml: 0, mr: 0 },
    vu_rms: { a: 0, b: 0, ml: 0, mr: 0 },
    clip_flags: 0,
    limiter_gr_q15: 32768,
    fft_bands: new Array(32).fill(0),
    fft_frame_cnt: 0,
    max_cyc: 0,
    i2s_underrun: 0,
    i2s_overflow: 0,
    pll2_lock: false,
    actual_poll_hz: 0,
  },
  events: [],
};

let ws = null;
let wsReconnectTimer = null;
const fftRenderer = new SpectrumRenderer(document.getElementById("fft-canvas"));

// --- Formatting Helpers ---
function fmtTime(frames) {
  const s = Math.max(0, frames / SAMPLE_RATE);
  const m = Math.floor(s / 60);
  const r = (s - m * 60).toFixed(1).padStart(4, "0");
  return `${String(m).padStart(2, "0")}:${r}`;
}

function u15ToDbText(val) {
  if (val <= 16) return "-∞ dB";
  const db = 20 * Math.log10(val / 32768.0);
  return `${db >= 0 ? "+" : ""}${db.toFixed(1)} dB`;
}

function filterPosLabel(pos) {
  if (pos <= 30) {
    const fc = 80.0 * Math.pow(18000.0 / 80.0, pos / 30.0);
    return `LPF ${fc >= 1000 ? (fc / 1000).toFixed(1) + "k" : Math.round(fc)}Hz`;
  }
  if (pos === 31 || pos === 32) return "OFF";
  const fc = 40.0 * Math.pow(12000.0 / 40.0, (pos - 33) / 30.0);
  return `HPF ${fc >= 1000 ? (fc / 1000).toFixed(1) + "k" : Math.round(fc)}Hz`;
}

// --- WebSocket & Control Dispatch ---
function sendWs(msg) {
  if (ws && ws.readyState === WebSocket.OPEN) {
    ws.send(JSON.stringify(msg));
    return true;
  }
  fetch("/api/control", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(msg),
  }).catch(() => {});
  return false;
}

function createCoalescedSender(delayMs, buildFn) {
  let timer = null;
  let lastSent = 0;
  return (...args) => {
    const now = performance.now();
    const fire = () => {
      timer = null;
      lastSent = performance.now();
      sendWs(buildFn(...args));
    };
    if (now - lastSent >= delayMs) {
      if (timer) clearTimeout(timer);
      fire();
    } else {
      if (timer) clearTimeout(timer);
      timer = setTimeout(fire, delayMs - (now - lastSent));
    }
  };
}

const sendMixerThrottled = createCoalescedSender(25, () => ({
  type: "mixer",
  ...state.mixer,
}));

const sendDspThrottled = {
  a: createCoalescedSender(25, () => ({ type: "deck_dsp", deck: "a", ...state.decks.a })),
  b: createCoalescedSender(25, () => ({ type: "deck_dsp", deck: "b", ...state.decks.b })),
};

const sendSpeedThrottled = {
  a: createCoalescedSender(25, () => ({ type: "deck_speed", deck: "a", speed_ratio: state.decks.a.speed_ratio })),
  b: createCoalescedSender(25, () => ({ type: "deck_speed", deck: "b", speed_ratio: state.decks.b.speed_ratio })),
};

// --- UI Sync Functions ---
function renderTopBar() {
  const badge = document.getElementById("conn-badge");
  const text = document.getElementById("conn-text");
  badge.classList.remove("status-live", "status-mock", "status-offline");

  if (!state.connected) {
    badge.classList.add("status-offline");
    text.textContent = "OFFLINE — NO LINK";
  } else if (state.mode === "mock") {
    badge.classList.add("status-mock");
    text.textContent = "MOCK MODE — NO HARDWARE";
  } else {
    badge.classList.add("status-live");
    text.textContent = `LIVE SILICON · ${state.port || "COM9"} @ 3 Mbaud`;
  }

  const ping = state.ping || {};
  const t = state.telemetry || {};
  const clkMhz = ping.clk_mhz || 72;
  document.getElementById("chip-clk").textContent = `GW2AR-18C @ ${clkMhz} MHz`;
  document.getElementById("chip-phase").textContent = ping.phase ? `0x${Number(ping.phase).toString(16).toUpperCase()}` : "0x--";

  const sdramEl = document.getElementById("chip-sdram");
  sdramEl.textContent = ping.sdram_ok === 1 ? "8 MiB OK" : "8 MiB --";
  sdramEl.className = "chip-val " + (ping.sdram_ok === 1 ? "ok" : "warn");

  const pllEl = document.getElementById("chip-pll2");
  pllEl.textContent = t.pll2_lock ? "LOCKED (12.29M)" : "UNLOCKED";
  pllEl.className = "chip-val " + (t.pll2_lock ? "ok" : "warn");

  const maxCyc = t.max_cyc || 0;
  const pct = Math.round((maxCyc / 1500.0) * 100);
  document.getElementById("chip-dsp").textContent = `${maxCyc}/1500 cyc (${pct}%)`;
  document.getElementById("chip-hz").textContent = `${(t.actual_poll_hz || 0).toFixed(1)} Hz`;
}

function renderDeckControls(d) {
  const dk = state.decks[d];
  document.getElementById(`${d}-filename`).textContent = dk.filename || "No Track Loaded";
  document.getElementById(`${d}-time`).textContent = fmtTime(dk.pos || 0);
  document.getElementById(`${d}-dur`).textContent = fmtTime(dk.frames || 0);
  const crcHex = dk.hw_crc32 ? `0x${Number(dk.hw_crc32).toString(16).toUpperCase().padStart(8, "0")}` : "--------";
  document.getElementById(`${d}-crc`).textContent = `CRC: ${crcHex}`;

  const btnPlay = document.getElementById(`${d}-btn-play`);
  btnPlay.classList.toggle("playing", Boolean(dk.playing));
  document.getElementById(`${d}-play-label`).textContent = dk.playing ? "PAUSE" : "PLAY";
  btnPlay.querySelector(".play-icon").textContent = dk.playing ? "⏸" : "▶";

  const btnLoop = document.getElementById(`${d}-btn-loop`);
  btnLoop.classList.toggle("active", Boolean(dk.loop_en));
  btnLoop.textContent = dk.loop_en ? "LOOP ON" : "LOOP OFF";

  const pct = (dk.speed_ratio - 1.0) * 100.0;
  document.getElementById(`${d}-pitch`).value = pct.toFixed(1);
  const bpmTxt = dk.base_bpm ? ` · ${(dk.base_bpm * dk.speed_ratio).toFixed(1)} BPM` : "";
  document.getElementById(`${d}-pitch-readout`).textContent = `${pct >= 0 ? "+" : ""}${pct.toFixed(1)}% · ${dk.speed_ratio.toFixed(3)}x${bpmTxt}`;

  document.getElementById(`${d}-eq-high`).value = dk.eq_high;
  document.getElementById(`${d}-eq-mid`).value = dk.eq_mid;
  document.getElementById(`${d}-eq-low`).value = dk.eq_low;
  document.getElementById(`${d}-eq-high-db`).textContent = u15ToDbText(dk.eq_high);
  document.getElementById(`${d}-eq-mid-db`).textContent = u15ToDbText(dk.eq_mid);
  document.getElementById(`${d}-eq-low-db`).textContent = u15ToDbText(dk.eq_low);

  document.getElementById(`${d}-bass-kill`).classList.toggle("active", Boolean(dk.bass_kill));
  document.getElementById(`${d}-flt-pos`).value = dk.filter_pos;
  document.getElementById(`${d}-flt-readout`).textContent = filterPosLabel(dk.filter_pos);
  document.getElementById(`${d}-flt-lpf`).classList.toggle("active", dk.filter_pos <= 30);
  document.getElementById(`${d}-flt-off`).classList.toggle("active", dk.filter_pos === 31 || dk.filter_pos === 32);
  document.getElementById(`${d}-flt-hpf`).classList.toggle("active", dk.filter_pos >= 33);

  document.querySelectorAll(`.btn-q[data-deck="${d}"]`).forEach((btn) => {
    btn.classList.toggle("active", Number(btn.dataset.q) === Number(dk.filter_res));
  });
}

function renderMixerAndAudioCfg() {
  const mx = state.mixer;
  document.getElementById("mix-gain-a").value = mx.gain_a;
  document.getElementById("mix-gain-b").value = mx.gain_b;
  document.getElementById("mix-master").value = mx.master_gain;
  document.getElementById("mix-xfade").value = mx.xfade_pos;
  document.getElementById("mix-gain-a-val").textContent = (mx.gain_a / 32768).toFixed(2);
  document.getElementById("mix-gain-b-val").textContent = (mx.gain_b / 32768).toFixed(2);
  document.getElementById("mix-master-val").textContent = (mx.master_gain / 32768).toFixed(2);
  document.getElementById("btn-xfade-curve").textContent = mx.xfade_linear ? "CURVE: LINEAR" : "CURVE: EQ-PWR";

  const ac = state.audio_cfg;
  const limBtn = document.getElementById("btn-limiter");
  limBtn.classList.toggle("active", Boolean(ac.limiter_enable));
  limBtn.textContent = `LIMITER: ${ac.limiter_enable ? "ON" : "OFF"}`;

  document.getElementById("btn-pace-0").classList.toggle("active", !ac.audio_pace_mode);
  document.getElementById("btn-pace-1").classList.toggle("active", Boolean(ac.audio_pace_mode));

  const setToggle = (id, label, val) => {
    const el = document.getElementById(id);
    el.classList.toggle("active", Boolean(val));
    el.textContent = `${label}: ${val ? "ON" : "OFF"}`;
  };
  setToggle("btn-i2s-en", "I2S OUTPUT", ac.i2s_enable);
  setToggle("btn-i2s-mute", "I2S MUTE", ac.i2s_mute);
  setToggle("btn-i2s-swap", "SWAP BCK↔DATA", ac.i2s_swap_bck_data);
  setToggle("btn-i2s-tone", "1kHz/500Hz TEST TONE", ac.i2s_test_tone);
}

function renderRecordingPanel() {
  const rec = state.recording;
  const btnRec = document.getElementById("btn-rec-toggle");
  btnRec.classList.toggle("active", Boolean(rec.active));
  btnRec.textContent = rec.active ? "■ STOP" : "● REC";

  document.getElementById("rec-status-lbl").textContent = rec.active
    ? "RECORDING TO SDRAM"
    : rec.has_wav
      ? `READY (${rec.frames} fr)`
      : "IDLE";

  const maxF = rec.max_frames || 960000;
  const pct = Math.min(100, (rec.frames / maxF) * 100);
  document.getElementById("rec-cap-fill").style.width = `${pct.toFixed(1)}%`;
  const durS = (rec.frames / SAMPLE_RATE).toFixed(2);
  document.getElementById("rec-stats").textContent = `${durS} s / ${(maxF / SAMPLE_RATE).toFixed(2)} s · ${rec.frames} frames`;

  document.getElementById("btn-verify-0lsb").disabled = !rec.has_wav || rec.active;
  const dlLink = document.getElementById("rec-download-link");
  dlLink.classList.toggle("disabled", !rec.has_wav || rec.active);

  if (rec.last_verify) {
    renderVerifyResult(rec.last_verify);
  }
}

function renderVerifyResult(res) {
  const banner = document.getElementById("verify-banner");
  const badge = document.getElementById("verify-badge");
  const details = document.getElementById("verify-details");
  banner.classList.remove("hidden", "fail");
  if (res.verified_0lsb) {
    badge.textContent = "0-LSB BIT-EXACT SILICON VERIFIED";
  } else {
    banner.classList.add("fail");
    badge.textContent = `VERIFICATION MISMATCH (max_abs_err=${res.max_abs_err} LSB)`;
  }
  details.textContent =
    `max_abs_err=${res.max_abs_err} LSB · mismatches=${res.mismatches}/${res.total_frames} fr · ` +
    `events=${res.events_count} · HW=${res.hw_crc32} == REF=${res.ref_crc32} (${res.elapsed_s}s)`;
}

function renderEventsTable() {
  const tbody = document.getElementById("evlog-tbody");
  const evs = state.events || [];
  document.getElementById("drawer-summary-stats").textContent =
    `Underrun: ${state.telemetry.i2s_underrun || 0} · Overflow: ${state.telemetry.i2s_overflow || 0} · Events: ${evs.length}`;
  if (evs.length === 0) return;
  const rows = evs.slice(-60).reverse().map((e) =>
    `<tr><td>${e.frame_idx}</td><td>${Number(e.time_s).toFixed(3)}s</td><td>${e.type}</td><td>${e.deck}</td><td>${e.summary}</td></tr>`
  );
  tbody.innerHTML = rows.join("");
}

function renderTelemetryValues() {
  const t = state.telemetry;
  document.getElementById("a-time").textContent = fmtTime(state.decks.a.pos || 0);
  document.getElementById("b-time").textContent = fmtTime(state.decks.b.pos || 0);

  const cf = t.clip_flags || 0;
  document.getElementById("a-clip-led").classList.toggle("on", Boolean(cf & 0x01));
  document.getElementById("b-clip-led").classList.toggle("on", Boolean(cf & 0x02));
  document.getElementById("ml-clip-led").classList.toggle("on", Boolean(cf & 0x04));
  document.getElementById("mr-clip-led").classList.toggle("on", Boolean(cf & 0x08));

  const grRatio = Math.max(0.01, (t.limiter_gr_q15 || 32768) / 32768.0);
  const grDb = Math.min(0, 20 * Math.log10(grRatio));
  document.getElementById("gr-db-val").textContent = `${grDb.toFixed(1)}dB`;

  document.getElementById("i2s-und-cnt").textContent = String(t.i2s_underrun || 0);
  document.getElementById("i2s-ovf-cnt").textContent = String(t.i2s_overflow || 0);
  document.getElementById("fft-frame-lbl").textContent = `FRAME #${t.fft_frame_cnt || 0}`;
  document.getElementById("drawer-summary-stats").textContent =
    `Underrun: ${t.i2s_underrun || 0} · Overflow: ${t.i2s_overflow || 0} · Events: ${(state.events || []).length}`;
}

// 60 fps animation loop for Spectrum + Waveforms + VU Meters
function animationLoop() {
  fftRenderer.stepAndDraw();
  drawWaveform(document.getElementById("a-waveform"), state.decks.a, "#00e5ff");
  drawWaveform(document.getElementById("b-waveform"), state.decks.b, "#ff9100");
  const pk = state.telemetry.vu_peaks || {};
  const rms = state.telemetry.vu_rms || {};
  drawVerticalVu(document.getElementById("a-vu"), pk.a || 0, rms.a || 0, "#00e5ff");
  drawVerticalVu(document.getElementById("b-vu"), pk.b || 0, rms.b || 0, "#ff9100");
  drawVerticalVu(document.getElementById("ml-vu"), pk.ml || 0, rms.ml || 0, "#00e676");
  drawVerticalVu(document.getElementById("mr-vu"), pk.mr || 0, rms.mr || 0, "#00e676");
  drawGainReductionMeter(document.getElementById("gr-vu"), state.telemetry.limiter_gr_q15 || 32768);
  requestAnimationFrame(animationLoop);
}

// --- WebSocket Connection ---
function connectWs() {
  if (wsReconnectTimer) {
    clearTimeout(wsReconnectTimer);
    wsReconnectTimer = null;
  }
  const proto = window.location.protocol === "https:" ? "wss" : "ws";
  ws = new WebSocket(`${proto}://${window.location.host}/ws`);

  ws.onmessage = (ev) => {
    const msg = JSON.parse(ev.data);
    if (msg.type === "telemetry") {
      state.telemetry = msg;
      state.connected = Boolean(msg.connected);
      state.mode = msg.mode || state.mode;
      state.decks.a.pos = msg.deck_a_pos || 0;
      state.decks.b.pos = msg.deck_b_pos || 0;
      state.decks.a.playing = Boolean(msg.deck_a_playing);
      state.decks.b.playing = Boolean(msg.deck_b_playing);
      state.decks.a.loop_en = Boolean(msg.deck_a_loop);
      state.decks.b.loop_en = Boolean(msg.deck_b_loop);
      state.recording.frames = msg.rec_frames || 0;
      state.recording.active = Boolean(msg.rec_active);
      if (msg.audio_cfg) state.audio_cfg = msg.audio_cfg;
      fftRenderer.setTarget(msg.fft_bands);
      renderTopBar();
      renderTelemetryValues();
      renderDeckControls("a");
      renderDeckControls("b");
      renderMixerAndAudioCfg();
      renderRecordingPanel();
    } else if (msg.type === "state_sync") {
      Object.assign(state, msg.state);
      renderTopBar();
      renderDeckControls("a");
      renderDeckControls("b");
      renderMixerAndAudioCfg();
      renderRecordingPanel();
      renderEventsTable();
    } else if (msg.type === "upload_progress") {
      const wrap = document.getElementById(`${msg.deck}-upload-wrap`);
      const fill = document.getElementById(`${msg.deck}-upload-fill`);
      const txt = document.getElementById(`${msg.deck}-upload-text`);
      wrap.classList.remove("hidden");
      fill.style.width = `${msg.pct}%`;
      txt.textContent = `${msg.pct.toFixed(1)}% · ${msg.kib_s} KiB/s · ETA ${msg.eta_s}s · retries=${msg.retries}`;
      if (msg.pct >= 100) {
        setTimeout(() => wrap.classList.add("hidden"), 900);
      }
    } else if (msg.type === "download_progress") {
      const wrap = document.getElementById("rec-dl-wrap");
      wrap.classList.remove("hidden");
      document.getElementById("rec-dl-fill").style.width = `${msg.pct}%`;
      document.getElementById("rec-dl-text").textContent =
        `SDRAM Readback ${msg.pct.toFixed(1)}% · ${msg.kib_s} KiB/s · ETA ${msg.eta_s}s`;
      if (msg.pct >= 100) {
        setTimeout(() => wrap.classList.add("hidden"), 1100);
      }
    } else if (msg.type === "deck_loaded") {
      state.decks[msg.deck] = msg.deck_state;
      renderDeckControls(msg.deck);
    } else if (msg.type === "rec_state") {
      state.recording = msg.recording;
      if (msg.events) state.events = msg.events;
      renderRecordingPanel();
      renderEventsTable();
      if (state.recording.has_wav && !state.recording.active) {
        const audioEl = document.getElementById("rec-audio");
        audioEl.src = `/api/recordings/latest.wav?t=${Date.now()}`;
      }
    } else if (msg.type === "verify_result") {
      state.recording.last_verify = msg.result;
      renderVerifyResult(msg.result);
    }
  };

  ws.onclose = () => {
    state.connected = false;
    renderTopBar();
    wsReconnectTimer = setTimeout(connectWs, 1500);
  };
}

// --- Upload Handler ---
async function uploadDeckFile(deck, file) {
  const prefilter = document.getElementById(`${deck}-prefilter`).checked;
  const wrap = document.getElementById(`${deck}-upload-wrap`);
  wrap.classList.remove("hidden");
  document.getElementById(`${deck}-upload-fill`).style.width = "4%";
  document.getElementById(`${deck}-upload-text`).textContent = `Preparing ${file.name}...`;

  const fd = new FormData();
  fd.append("file", file);
  fd.append("prefilter_20k", prefilter ? "true" : "false");
  const resp = await fetch(`/api/upload/${deck}`, { method: "POST", body: fd });
  if (!resp.ok) {
    const err = await resp.json().catch(() => ({ detail: resp.statusText }));
    document.getElementById(`${deck}-upload-text`).textContent = `Error: ${err.detail}`;
    return;
  }
  const data = await resp.json();
  state.decks[deck].loaded = true;
  state.decks[deck].filename = data.filename;
  state.decks[deck].frames = data.frames;
  state.decks[deck].hw_crc32 = parseInt(data.hw_crc32, 16);
  state.decks[deck].waveform = data.waveform;
  renderDeckControls(deck);
}

// --- Bind Deck UI Events ---
function bindDeckEvents(d) {
  const fileIn = document.getElementById(`${d}-file-input`);
  fileIn.addEventListener("change", () => {
    if (fileIn.files && fileIn.files[0]) uploadDeckFile(d, fileIn.files[0]);
    fileIn.value = "";
  });

  const dz = document.getElementById(`${d}-dropzone`);
  const panel = document.getElementById(`panel-deck-${d}`);
  for (const target of [dz, panel]) {
    target.addEventListener("dragover", (e) => {
      e.preventDefault();
      dz.classList.add("dragover");
    });
    target.addEventListener("dragleave", () => dz.classList.remove("dragover"));
    target.addEventListener("drop", (e) => {
      e.preventDefault();
      dz.classList.remove("dragover");
      const f = e.dataTransfer?.files?.[0];
      if (f) uploadDeckFile(d, f);
    });
  }

  // Click-to-seek on waveform
  document.getElementById(`${d}-waveform`).addEventListener("click", (e) => {
    const dk = state.decks[d];
    if (!dk.loaded || !dk.frames) return;
    const rect = e.currentTarget.getBoundingClientRect();
    const frac = Math.max(0, Math.min(1, (e.clientX - rect.left) / rect.width));
    const pos = Math.round(frac * (dk.frames - 1));
    dk.pos = pos;
    sendWs({ type: "deck_cmd", deck: d, action: "seek", pos });
  });

  document.getElementById(`${d}-btn-play`).addEventListener("click", () => {
    sendWs({ type: "deck_cmd", deck: d, action: "toggle_play" });
  });
  document.getElementById(`${d}-btn-set-cue`).addEventListener("click", () => {
    sendWs({ type: "deck_cmd", deck: d, action: "set_cue" });
    state.decks[d].cue_pos = state.decks[d].pos;
  });
  document.getElementById(`${d}-btn-jump-cue`).addEventListener("click", () => {
    sendWs({ type: "deck_cmd", deck: d, action: "jump_cue" });
  });
  document.getElementById(`${d}-btn-loop`).addEventListener("click", () => {
    sendWs({ type: "deck_cmd", deck: d, action: "loop_toggle" });
  });

  document.querySelectorAll(`.btn-pill[data-deck="${d}"]`).forEach((btn) => {
    btn.addEventListener("click", () => {
      const dur = Number(btn.dataset.loopS);
      const dk = state.decks[d];
      const span = Math.round(dur * SAMPLE_RATE);
      dk.loop_en = true;
      dk.loop_start = dk.pos;
      dk.loop_end = Math.min(dk.frames || dk.pos + span, dk.pos + span);
      sendWs({ type: "deck_cmd", deck: d, action: "loop_set", enable: true, duration_s: dur });
      renderDeckControls(d);
    });
  });

  const pitchEl = document.getElementById(`${d}-pitch`);
  pitchEl.addEventListener("input", () => {
    const ratio = 1.0 + Number(pitchEl.value) / 100.0;
    state.decks[d].speed_ratio = ratio;
    renderDeckControls(d);
    sendSpeedThrottled[d]();
  });
  const resetPitch = () => {
    state.decks[d].speed_ratio = 1.0;
    renderDeckControls(d);
    sendWs({ type: "deck_speed", deck: d, speed_ratio: 1.0 });
  };
  pitchEl.addEventListener("dblclick", resetPitch);
  document.getElementById(`${d}-pitch-reset`).addEventListener("click", resetPitch);

  for (const band of ["high", "mid", "low"]) {
    const sl = document.getElementById(`${d}-eq-${band}`);
    sl.addEventListener("input", () => {
      state.decks[d][`eq_${band}`] = Number(sl.value);
      renderDeckControls(d);
      sendDspThrottled[d]();
    });
    sl.addEventListener("dblclick", () => {
      state.decks[d][`eq_${band}`] = 32768;
      renderDeckControls(d);
      sendDspThrottled[d]();
    });
  }

  document.getElementById(`${d}-bass-kill`).addEventListener("click", () => {
    state.decks[d].bass_kill = !state.decks[d].bass_kill;
    renderDeckControls(d);
    sendWs({ type: "deck_dsp", deck: d, ...state.decks[d] });
  });

  const fltEl = document.getElementById(`${d}-flt-pos`);
  fltEl.addEventListener("input", () => {
    state.decks[d].filter_pos = Number(fltEl.value);
    renderDeckControls(d);
    sendDspThrottled[d]();
  });
  document.getElementById(`${d}-flt-lpf`).addEventListener("click", () => {
    state.decks[d].filter_pos = 18;
    renderDeckControls(d);
    sendWs({ type: "deck_dsp", deck: d, ...state.decks[d] });
  });
  document.getElementById(`${d}-flt-off`).addEventListener("click", () => {
    state.decks[d].filter_pos = 32;
    renderDeckControls(d);
    sendWs({ type: "deck_dsp", deck: d, ...state.decks[d] });
  });
  document.getElementById(`${d}-flt-hpf`).addEventListener("click", () => {
    state.decks[d].filter_pos = 45;
    renderDeckControls(d);
    sendWs({ type: "deck_dsp", deck: d, ...state.decks[d] });
  });

  document.querySelectorAll(`.btn-q[data-deck="${d}"]`).forEach((btn) => {
    btn.addEventListener("click", () => {
      state.decks[d].filter_res = Number(btn.dataset.q);
      renderDeckControls(d);
      sendWs({ type: "deck_dsp", deck: d, ...state.decks[d] });
    });
  });
}

// --- Bind Mixer, Recorder, Topbar & Audio Config ---
function bindGlobalControls() {
  document.getElementById("btn-reconnect").addEventListener("click", async () => {
    const r = await fetch("/api/reconnect", { method: "POST" });
    const data = await r.json();
    if (data.state) Object.assign(state, data.state);
    renderTopBar();
  });

  document.getElementById("btn-load-presets").addEventListener("click", async (e) => {
    const btn = e.currentTarget;
    btn.disabled = true;
    btn.textContent = "Uploading Stems...";
    try {
      const r = await fetch("/api/presets/load", { method: "POST" });
      if (r.ok) {
        const st = await (await fetch("/api/state")).json();
        Object.assign(state, st);
        renderDeckControls("a");
        renderDeckControls("b");
      }
    } finally {
      btn.disabled = false;
      btn.textContent = "Load Demo Stems";
    }
  });

  for (const [id, key] of [
    ["mix-gain-a", "gain_a"],
    ["mix-gain-b", "gain_b"],
    ["mix-master", "master_gain"],
    ["mix-xfade", "xfade_pos"],
  ]) {
    const el = document.getElementById(id);
    el.addEventListener("input", () => {
      state.mixer[key] = Number(el.value);
      renderMixerAndAudioCfg();
      sendMixerThrottled();
    });
    el.addEventListener("dblclick", () => {
      state.mixer[key] = 32768;
      renderMixerAndAudioCfg();
      sendWs({ type: "mixer", ...state.mixer });
    });
  }

  document.getElementById("btn-xfade-curve").addEventListener("click", () => {
    state.mixer.xfade_linear = !state.mixer.xfade_linear;
    renderMixerAndAudioCfg();
    sendWs({ type: "mixer", ...state.mixer });
  });

  document.getElementById("btn-limiter").addEventListener("click", () => {
    state.audio_cfg.limiter_enable = !state.audio_cfg.limiter_enable;
    renderMixerAndAudioCfg();
    sendWs({ type: "audio_cfg", limiter_enable: state.audio_cfg.limiter_enable });
  });

  document.getElementById("btn-pace-0").addEventListener("click", () => {
    state.audio_cfg.audio_pace_mode = false;
    renderMixerAndAudioCfg();
    sendWs({ type: "audio_cfg", audio_pace_mode: false });
  });
  document.getElementById("btn-pace-1").addEventListener("click", () => {
    state.audio_cfg.audio_pace_mode = true;
    renderMixerAndAudioCfg();
    sendWs({ type: "audio_cfg", audio_pace_mode: true });
  });

  for (const [id, key] of [
    ["btn-i2s-en", "i2s_enable"],
    ["btn-i2s-mute", "i2s_mute"],
    ["btn-i2s-swap", "i2s_swap_bck_data"],
    ["btn-i2s-tone", "i2s_test_tone"],
  ]) {
    document.getElementById(id).addEventListener("click", () => {
      state.audio_cfg[key] = !state.audio_cfg[key];
      renderMixerAndAudioCfg();
      sendWs({ type: "audio_cfg", [key]: state.audio_cfg[key] });
    });
  }

  document.getElementById("btn-clear-i2s-err").addEventListener("click", () => {
    sendWs({ type: "audio_cfg", clear_i2s_err: true });
  });

  // Recorder controls
  document.getElementById("btn-rec-toggle").addEventListener("click", async () => {
    const btn = document.getElementById("btn-rec-toggle");
    btn.disabled = true;
    try {
      const url = state.recording.active ? "/api/record/stop" : "/api/record/start";
      const r = await fetch(url, { method: "POST" });
      if (r.ok) {
        const data = await r.json();
        if (data.recording) state.recording = data.recording;
        renderRecordingPanel();
        if (state.recording.has_wav && !state.recording.active) {
          document.getElementById("rec-audio").src = `/api/recordings/latest.wav?t=${Date.now()}`;
          const evRes = await (await fetch("/api/events")).json();
          state.events = evRes.events || [];
          renderEventsTable();
        }
      }
    } finally {
      btn.disabled = false;
    }
  });

  document.getElementById("btn-verify-0lsb").addEventListener("click", async () => {
    const btn = document.getElementById("btn-verify-0lsb");
    btn.disabled = true;
    btn.textContent = "Verifying...";
    try {
      const r = await fetch("/api/record/verify", { method: "POST" });
      if (r.ok) {
        const res = await r.json();
        state.recording.last_verify = res;
        renderVerifyResult(res);
      }
    } finally {
      btn.disabled = false;
      btn.textContent = "Verify 0-LSB (C++20)";
    }
  });

  // Keyboard DJ shortcuts
  window.addEventListener("keydown", (e) => {
    if (e.target && ["INPUT", "TEXTAREA"].includes(e.target.tagName)) return;
    if (e.code === "KeyQ") {
      sendWs({ type: "deck_cmd", deck: "a", action: "toggle_play" });
    } else if (e.code === "KeyW") {
      sendWs({ type: "deck_cmd", deck: "b", action: "toggle_play" });
    } else if (e.code === "Space") {
      e.preventDefault();
      sendWs({ type: "deck_cmd", deck: "a", action: "toggle_play" });
      sendWs({ type: "deck_cmd", deck: "b", action: "toggle_play" });
    } else if (e.code === "Digit1") {
      state.decks.a.bass_kill = !state.decks.a.bass_kill;
      renderDeckControls("a");
      sendWs({ type: "deck_dsp", deck: "a", ...state.decks.a });
    } else if (e.code === "Digit2") {
      state.decks.b.bass_kill = !state.decks.b.bass_kill;
      renderDeckControls("b");
      sendWs({ type: "deck_dsp", deck: "b", ...state.decks.b });
    } else if (e.code === "ArrowLeft") {
      e.preventDefault();
      state.mixer.xfade_pos = Math.max(0, state.mixer.xfade_pos - 4096);
      renderMixerAndAudioCfg();
      sendMixerThrottled();
    } else if (e.code === "ArrowRight") {
      e.preventDefault();
      state.mixer.xfade_pos = Math.min(65535, state.mixer.xfade_pos + 4096);
      renderMixerAndAudioCfg();
      sendMixerThrottled();
    } else if (e.code === "KeyR") {
      document.getElementById("btn-rec-toggle").click();
    }
  });
}

bindDeckEvents("a");
bindDeckEvents("b");
bindGlobalControls();
connectWs();
requestAnimationFrame(animationLoop);
