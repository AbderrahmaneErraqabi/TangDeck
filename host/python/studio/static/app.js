/**
 * TangDeck Studio — Live Web View DJ Frontend (Vanilla ES6)
 * Connects via WebSocket (/ws) + REST (/api/*) to FastAPI / COM9 FPGA bridge.
 */
import { HardwareFader, JogWheel, RotaryKnob } from "/static/controls.js?v=431";
import {
  SpectrumRenderer,
  drawGainReductionMeter,
  drawSegmentedVu,
  drawWaveform,
} from "/static/canvas_views.js?v=431";

const SAMPLE_RATE = 48000;
const DECK_ACCENT = { a: "#e8a0bc", b: "#94b8ec" };
const WAVEFORM_ACCENT = { a: "#f0cdd8", b: "#cddff5" };

const state = {
  mode: "hardware",
  port: "COM9",
  connected: false,
  ping: {},
  mixer: { gain_a: 32768, gain_b: 32768, master_gain: 32768, xfade_pos: 32768, xfade_linear: false },
  decks: {
    a: {
      loaded: false,
      frames: 0,
      pos: 0,
      cue_pos: 0,
      loop_en: false,
      loop_start: 0,
      loop_end: 0,
      speed_ratio: 1.0,
      eq_low: 32768,
      eq_mid: 32768,
      eq_high: 32768,
      filter_pos: 32,
      filter_res: 0,
      bass_kill: false,
      waveform: [],
    },
    b: {
      loaded: false,
      frames: 0,
      pos: 0,
      cue_pos: 0,
      loop_en: false,
      loop_start: 0,
      loop_end: 0,
      speed_ratio: 1.0,
      eq_low: 32768,
      eq_mid: 32768,
      eq_high: 32768,
      filter_pos: 32,
      filter_res: 0,
      bass_kill: false,
      waveform: [],
    },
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
let activeOledTab = "spectrum";
const fftRenderer = new SpectrumRenderer(document.getElementById("fft-canvas"));

const ui = {
  knobs: { a: {}, b: {}, master: null },
  faders: { pitchA: null, pitchB: null, gainA: null, gainB: null, xfade: null },
  jogs: { a: null, b: null },
};

// --- Formatting Helpers ---
function fmtTime(frames) {
  const s = Math.max(0, frames / SAMPLE_RATE);
  const m = Math.floor(s / 60);
  const r = (s - m * 60).toFixed(1).padStart(4, "0");
  return `${String(m).padStart(2, "0")}:${r}`;
}

function u15ToDbShort(val) {
  if (val <= 16) return "-∞";
  const db = 20 * Math.log10(val / 32768.0);
  if (Math.abs(db) < 0.05) return "0.0";
  return `${db > 0 ? "+" : ""}${db.toFixed(1)}`;
}

function filterPosLabel(pos) {
  if (pos <= 30) {
    const fc = 80.0 * Math.pow(18000.0 / 80.0, pos / 30.0);
    return `LP ${fc >= 1000 ? (fc / 1000).toFixed(1) + "k" : Math.round(fc)}`;
  }
  if (pos === 31 || pos === 32) return "OFF";
  const fc = 40.0 * Math.pow(12000.0 / 40.0, (pos - 33) / 30.0);
  return `HP ${fc >= 1000 ? (fc / 1000).toFixed(1) + "k" : Math.round(fc)}`;
}

// --- WebSocket & Coalesced Control Dispatch ---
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

const sendSeekThrottled = {
  a: createCoalescedSender(45, (pos) => ({ type: "deck_cmd", deck: "a", action: "seek", pos })),
  b: createCoalescedSender(45, (pos) => ({ type: "deck_cmd", deck: "b", action: "seek", pos })),
};

// --- Center OLED Tab Switcher ---
function setOledTab(name) {
  activeOledTab = name;
  document.querySelectorAll(".oled-tab").forEach((btn) => {
    btn.classList.toggle("active", btn.dataset.oledTab === name);
  });
  document.querySelectorAll(".oled-pane").forEach((pane) => {
    pane.classList.toggle("active", pane.id === `oled-pane-${name}`);
  });
  renderOledStatusPill();
}

function renderOledStatusPill() {
  const pill = document.getElementById("oled-status-pill");
  const rec = state.recording;
  const t = state.telemetry;
  pill.classList.remove("rec", "ok");

  if (rec.active) {
    pill.classList.add("rec");
    pill.textContent = `REC ${(rec.frames / SAMPLE_RATE).toFixed(1)}s`;
  } else if (rec.last_verify && rec.last_verify.verified_0lsb) {
    pill.classList.add("ok");
    pill.textContent = "0-LSB VERIFIED";
  } else if (activeOledTab === "hardware") {
    pill.textContent = `EV ${state.events ? state.events.length : 0}`;
  } else {
    pill.textContent = `FRAME #${t.fft_frame_cnt || 0}`;
  }
}

// --- Custom Hardware Controls Initialization ---
function buildHardwareControls() {
  for (const d of ["a", "b"]) {
    const accent = DECK_ACCENT[d];

    ui.knobs[d].hi = new RotaryKnob({
      container: document.getElementById(`${d}-knob-hi`),
      min: 0,
      max: 65535,
      value: state.decks[d].eq_high,
      defaultValue: 32768,
      step: 128,
      accent,
      mode: "bipolar",
      size: 44,
      label: "HI",
      endLabelLeft: "MIN",
      endLabelRight: "MAX",
      formatValue: u15ToDbShort,
      onChange: (val, final) => {
        state.decks[d].eq_high = val;
        if (final) sendWs({ type: "deck_dsp", deck: d, ...state.decks[d] });
        else sendDspThrottled[d]();
      },
    });

    ui.knobs[d].mid = new RotaryKnob({
      container: document.getElementById(`${d}-knob-mid`),
      min: 0,
      max: 65535,
      value: state.decks[d].eq_mid,
      defaultValue: 32768,
      step: 128,
      accent,
      mode: "bipolar",
      size: 44,
      label: "MID",
      endLabelLeft: "MIN",
      endLabelRight: "MAX",
      formatValue: u15ToDbShort,
      onChange: (val, final) => {
        state.decks[d].eq_mid = val;
        if (final) sendWs({ type: "deck_dsp", deck: d, ...state.decks[d] });
        else sendDspThrottled[d]();
      },
    });

    ui.knobs[d].low = new RotaryKnob({
      container: document.getElementById(`${d}-knob-low`),
      min: 0,
      max: 65535,
      value: state.decks[d].eq_low,
      defaultValue: 32768,
      step: 128,
      accent,
      mode: "bipolar",
      size: 44,
      label: "LOW",
      endLabelLeft: "MIN",
      endLabelRight: "MAX",
      formatValue: u15ToDbShort,
      onChange: (val, final) => {
        state.decks[d].eq_low = val;
        if (final) sendWs({ type: "deck_dsp", deck: d, ...state.decks[d] });
        else sendDspThrottled[d]();
      },
    });

    ui.knobs[d].flt = new RotaryKnob({
      container: document.getElementById(`${d}-knob-flt`),
      min: 0,
      max: 63,
      value: state.decks[d].filter_pos,
      defaultValue: 32,
      step: 1,
      accent,
      hpfAccent: "#f59e0b",
      mode: "filter",
      size: 46,
      label: "FILTER",
      endLabelLeft: "LPF",
      endLabelRight: "HPF",
      formatValue: filterPosLabel,
      onChange: (val, final) => {
        state.decks[d].filter_pos = val;
        if (final) sendWs({ type: "deck_dsp", deck: d, ...state.decks[d] });
        else sendDspThrottled[d]();
      },
    });

    ui.jogs[d] = new JogWheel({
      container: document.getElementById(`${d}-jog`),
      deckLabel: d.toUpperCase(),
      accent,
      onScrub: (newPos) => {
        state.decks[d].pos = newPos;
        document.getElementById(`${d}-time`).textContent = fmtTime(newPos);
        sendSeekThrottled[d](newPos);
      },
      onScrubEnd: (finalPos) => {
        state.decks[d].pos = finalPos;
        document.getElementById(`${d}-time`).textContent = fmtTime(finalPos);
        sendWs({ type: "deck_cmd", deck: d, action: "seek", pos: finalPos });
      },
    });
  }

  ui.knobs.master = new RotaryKnob({
    container: document.getElementById("mix-knob-master"),
    min: 0,
    max: 65535,
    value: state.mixer.master_gain,
    defaultValue: 32768,
    step: 128,
    accent: "#9ca3af",
    mode: "unipolar",
    size: 44,
    label: "MASTER",
    endLabelLeft: "-∞",
    endLabelRight: "0",
    formatValue: (v) => (v / 32768).toFixed(2),
    onChange: (val, final) => {
      state.mixer.master_gain = val;
      if (final) sendWs({ type: "mixer", ...state.mixer });
      else sendMixerThrottled();
    },
  });

  ui.faders.pitchA = new HardwareFader({
    container: document.getElementById("a-pitch-fader"),
    orientation: "vertical",
    min: -16,
    max: 16,
    value: 0,
    defaultValue: 0,
    step: 0.1,
    accent: DECK_ACCENT.a,
    centerDetent: true,
    ticks: 11,
    showScale: true,
    scaleTop: "+16",
    scaleMid: "0",
    scaleBot: "-16",
    onChange: (pct, final) => {
      state.decks.a.speed_ratio = 1.0 + pct / 100.0;
      renderPitchReadout("a");
      if (final) sendWs({ type: "deck_speed", deck: "a", speed_ratio: state.decks.a.speed_ratio });
      else sendSpeedThrottled.a();
    },
  });

  ui.faders.pitchB = new HardwareFader({
    container: document.getElementById("b-pitch-fader"),
    orientation: "vertical",
    min: -16,
    max: 16,
    value: 0,
    defaultValue: 0,
    step: 0.1,
    accent: DECK_ACCENT.b,
    centerDetent: true,
    ticks: 11,
    showScale: true,
    scaleTop: "+16",
    scaleMid: "0",
    scaleBot: "-16",
    onChange: (pct, final) => {
      state.decks.b.speed_ratio = 1.0 + pct / 100.0;
      renderPitchReadout("b");
      if (final) sendWs({ type: "deck_speed", deck: "b", speed_ratio: state.decks.b.speed_ratio });
      else sendSpeedThrottled.b();
    },
  });

  ui.faders.gainA = new HardwareFader({
    container: document.getElementById("mix-fader-a"),
    orientation: "vertical",
    min: 0,
    max: 65535,
    value: state.mixer.gain_a,
    defaultValue: 32768,
    step: 128,
    accent: DECK_ACCENT.a,
    pastelTrack: true,
    centerDetent: false,
    ticks: 9,
    onChange: (val, final) => {
      state.mixer.gain_a = val;
      document.getElementById("mix-gain-a-val").textContent = (val / 32768).toFixed(2);
      if (final) sendWs({ type: "mixer", ...state.mixer });
      else sendMixerThrottled();
    },
  });

  ui.faders.gainB = new HardwareFader({
    container: document.getElementById("mix-fader-b"),
    orientation: "vertical",
    min: 0,
    max: 65535,
    value: state.mixer.gain_b,
    defaultValue: 32768,
    step: 128,
    accent: DECK_ACCENT.b,
    pastelTrack: true,
    centerDetent: false,
    ticks: 9,
    onChange: (val, final) => {
      state.mixer.gain_b = val;
      document.getElementById("mix-gain-b-val").textContent = (val / 32768).toFixed(2);
      if (final) sendWs({ type: "mixer", ...state.mixer });
      else sendMixerThrottled();
    },
  });

  ui.faders.xfade = new HardwareFader({
    container: document.getElementById("mix-xfade"),
    orientation: "horizontal",
    min: 0,
    max: 65535,
    value: state.mixer.xfade_pos,
    defaultValue: 32768,
    step: 128,
    accent: "#94a3b8",
    centerDetent: true,
    ticks: 9,
    onChange: (val, final) => {
      state.mixer.xfade_pos = val;
      if (final) sendWs({ type: "mixer", ...state.mixer });
      else sendMixerThrottled();
    },
  });
}

// --- UI Render Functions ---
function renderTopBar() {
  const badge = document.getElementById("conn-badge");
  const text = document.getElementById("conn-text");
  badge.classList.remove("status-live", "status-mock", "status-offline");

  if (!state.connected) {
    badge.classList.add("status-offline");
    text.textContent = "OFFLINE";
  } else if (state.mode === "mock") {
    badge.classList.add("status-mock");
    text.textContent = "MOCK";
  } else {
    badge.classList.add("status-live");
    text.textContent = `LIVE · ${state.port || "COM9"}`;
  }

  const ping = state.ping || {};
  const t = state.telemetry || {};
  const clkMhz = ping.clk_mhz || 72;
  document.getElementById("chip-clk").textContent = `GW2AR-18C · ${clkMhz}MHz`;

  const dotSdram = document.getElementById("dot-sdram");
  const sdramOk = ping.sdram_ok === 1;
  dotSdram.className = "micro-dot " + (sdramOk ? "ok" : "warn");
  document.getElementById("chip-sdram").textContent = "SDRAM 8MiB";

  const dotPll = document.getElementById("dot-pll2");
  dotPll.className = "micro-dot " + (t.pll2_lock ? "ok" : "warn");
  document.getElementById("chip-pll2").textContent = "rPLL2";

  const maxCyc = t.max_cyc || 0;
  const pct = Math.round((maxCyc / 1500.0) * 100);
  document.getElementById("chip-dsp").textContent = `DSP ${pct}%`;
  document.getElementById("chip-hz").textContent = `${Math.round(t.actual_poll_hz || 0)}Hz`;
}

function renderPitchReadout(d) {
  const dk = state.decks[d];
  const pct = (dk.speed_ratio - 1.0) * 100.0;
  const pctText = `${pct >= 0 ? "+" : ""}${pct.toFixed(1)}%`;
  document.getElementById(`${d}-pitch-readout`).textContent = pctText;
  document.getElementById(`${d}-pitch-oled`).textContent = pctText;
  const bpmTxt = dk.base_bpm ? `${(dk.base_bpm * dk.speed_ratio).toFixed(1)} BPM · ` : "";
  document.getElementById(`${d}-bpm-oled`).textContent = `${bpmTxt}${dk.speed_ratio.toFixed(3)}x`;
}

function renderDeckControls(d) {
  const dk = state.decks[d];
  document.getElementById(`${d}-filename`).textContent = dk.filename || "No Track Loaded";
  document.getElementById(`${d}-time`).textContent = fmtTime(dk.pos || 0);
  document.getElementById(`${d}-dur`).textContent = fmtTime(dk.frames || 0);

  const crcHex = dk.hw_crc32 ? `0x${Number(dk.hw_crc32).toString(16).toUpperCase().padStart(8, "0")}` : "--------";
  document.getElementById(`${d}-crc`).textContent = `CRC ${crcHex}`;
  document.getElementById(`${d}-lib-meta`).textContent = dk.loaded
    ? `${dk.filename} · ${fmtTime(dk.frames)} · ${crcHex}`
    : "Empty — drop .wav file";

  const btnPlay = document.getElementById(`${d}-btn-play`);
  btnPlay.classList.toggle("active", Boolean(dk.playing));
  document.getElementById(`${d}-play-icon`).textContent = dk.playing ? "❚❚" : "▶";
  document.getElementById(`${d}-play-label`).textContent = dk.playing ? "PAUSE" : "PLAY";

  document.getElementById(`${d}-loop-badge`).classList.toggle("active", Boolean(dk.loop_en));
  document.getElementById(`${d}-bass-kill`).classList.toggle("active", Boolean(dk.bass_kill));

  const loopSpanS = dk.loop_en && dk.loop_end > dk.loop_start ? (dk.loop_end - dk.loop_start) / SAMPLE_RATE : 0;
  document.querySelectorAll(`.pad-loop[data-deck="${d}"]`).forEach((btn) => {
    const dur = Number(btn.dataset.loopS);
    const active = Boolean(dk.loop_en) && Math.abs(loopSpanS - dur) < 0.08;
    btn.classList.toggle("active", active);
    const stateSpan = btn.querySelector(".pad-loop-state");
    if (stateSpan) stateSpan.textContent = active ? "ACTIVE" : "LOOP";
  });
  document.querySelectorAll(`.loop-hdr-tab[data-deck="${d}"]`).forEach((tab) => {
    const dur = Number(tab.dataset.loopS);
    tab.classList.toggle("active", Boolean(dk.loop_en) && Math.abs(loopSpanS - dur) < 0.08);
  });

  const pct = (dk.speed_ratio - 1.0) * 100.0;
  const pitchFader = d === "a" ? ui.faders.pitchA : ui.faders.pitchB;
  if (pitchFader) pitchFader.setValue(pct);
  renderPitchReadout(d);

  ui.knobs[d].hi?.setValue(dk.eq_high);
  ui.knobs[d].mid?.setValue(dk.eq_mid);
  ui.knobs[d].low?.setValue(dk.eq_low);
  ui.knobs[d].flt?.setValue(dk.filter_pos);

  document.querySelectorAll(`.q-pill[data-deck="${d}"]`).forEach((btn) => {
    btn.classList.toggle("active", Number(btn.dataset.q) === Number(dk.filter_res));
  });
}

function renderMixerAndAudioCfg() {
  const mx = state.mixer;
  ui.faders.gainA?.setValue(mx.gain_a);
  ui.faders.gainB?.setValue(mx.gain_b);
  ui.knobs.master?.setValue(mx.master_gain);
  ui.faders.xfade?.setValue(mx.xfade_pos);

  document.getElementById("mix-gain-a-val").textContent = (mx.gain_a / 32768).toFixed(2);
  document.getElementById("mix-gain-b-val").textContent = (mx.gain_b / 32768).toFixed(2);
  document.getElementById("btn-xfade-curve").textContent = mx.xfade_linear ? "LIN" : "EQ-PWR";

  const ac = state.audio_cfg;
  const limBtn = document.getElementById("btn-limiter");
  limBtn.classList.toggle("active", Boolean(ac.limiter_enable));

  const pacePill = document.getElementById("btn-dac-pace-pill");
  pacePill.textContent = ac.audio_pace_mode ? "I2S" : "72M";
  pacePill.classList.toggle("locked", Boolean(ac.audio_pace_mode));

  document.getElementById("btn-pace-0").classList.toggle("active", !ac.audio_pace_mode);
  document.getElementById("btn-pace-1").classList.toggle("active", Boolean(ac.audio_pace_mode));

  const setToggle = (id, label, val) => {
    const el = document.getElementById(id);
    el.classList.toggle("active", Boolean(val));
    el.textContent = `${label}: ${val ? "ON" : "OFF"}`;
  };
  setToggle("btn-i2s-en", "I2S", ac.i2s_enable);
  setToggle("btn-i2s-mute", "MUTE", ac.i2s_mute);
  setToggle("btn-i2s-swap", "SWAP", ac.i2s_swap_bck_data);
  setToggle("btn-i2s-tone", "TONE", ac.i2s_test_tone);
}

function renderRecordingPanel() {
  const rec = state.recording;
  const btnRec = document.getElementById("btn-rec-toggle");
  const mixRec = document.getElementById("btn-mixer-rec");

  btnRec.classList.toggle("active", Boolean(rec.active));
  btnRec.textContent = rec.active ? "STOP REC" : "START REC";
  mixRec.classList.toggle("active", Boolean(rec.active));

  document.getElementById("rec-status-lbl").textContent = rec.active
    ? "RECORDING"
    : rec.has_wav
      ? `READY (${rec.frames} fr)`
      : "IDLE";

  const maxF = rec.max_frames || 960000;
  const pct = Math.min(100, (rec.frames / maxF) * 100);
  document.getElementById("rec-cap-fill").style.width = `${pct.toFixed(1)}%`;
  const durS = (rec.frames / SAMPLE_RATE).toFixed(2);
  document.getElementById("rec-stats").textContent = `${durS} / ${(maxF / SAMPLE_RATE).toFixed(2)} s · ${rec.frames} fr`;

  document.getElementById("btn-verify-0lsb").disabled = !rec.has_wav || rec.active;
  document.getElementById("rec-download-link").classList.toggle("disabled", !rec.has_wav || rec.active);

  if (rec.last_verify) {
    renderVerifyResult(rec.last_verify);
  }
  renderOledStatusPill();
}

function renderVerifyResult(res) {
  const banner = document.getElementById("verify-banner");
  const badge = document.getElementById("verify-badge");
  const details = document.getElementById("verify-details");
  banner.classList.remove("hidden", "fail");
  if (res.verified_0lsb) {
    badge.textContent = "0-LSB BIT-EXACT";
  } else {
    banner.classList.add("fail");
    badge.textContent = `MISMATCH (${res.max_abs_err} LSB)`;
  }
  details.textContent =
    `err=${res.max_abs_err} · ${res.total_frames} fr · ev=${res.events_count} · ${res.hw_crc32}==${res.ref_crc32}`;
  renderOledStatusPill();
}

function renderEventsTable() {
  const tbody = document.getElementById("evlog-tbody");
  const evs = state.events || [];
  if (evs.length === 0) return;
  const rows = evs
    .slice(-50)
    .reverse()
    .map(
      (e) =>
        `<tr><td>${e.frame_idx}</td><td>${Number(e.time_s).toFixed(2)}s</td><td>${e.type}</td><td>${e.deck}</td><td>${e.summary}</td></tr>`
    );
  tbody.innerHTML = rows.join("");
}

function renderTelemetryValues() {
  const t = state.telemetry;
  if (!ui.jogs.a?.isDragging) {
    document.getElementById("a-time").textContent = fmtTime(state.decks.a.pos || 0);
  }
  if (!ui.jogs.b?.isDragging) {
    document.getElementById("b-time").textContent = fmtTime(state.decks.b.pos || 0);
  }

  const cf = t.clip_flags || 0;
  document.getElementById("a-clip-led").classList.toggle("on", Boolean(cf & 0x01));
  document.getElementById("b-clip-led").classList.toggle("on", Boolean(cf & 0x02));
  document.getElementById("ml-clip-led").classList.toggle("on", Boolean(cf & 0x04));
  document.getElementById("mr-clip-led").classList.toggle("on", Boolean(cf & 0x08));

  const grRatio = Math.max(0.01, (t.limiter_gr_q15 || 32768) / 32768.0);
  const grDb = Math.min(0, 20 * Math.log10(grRatio));
  document.getElementById("gr-db-val").textContent = `${grDb.toFixed(1)} dB`;

  document.getElementById("i2s-und-cnt").textContent = String(t.i2s_underrun || 0);
  document.getElementById("i2s-ovf-cnt").textContent = String(t.i2s_overflow || 0);
  renderOledStatusPill();
}

// --- 60 fps Animation Loop ---
function animationLoop() {
  if (activeOledTab === "spectrum") {
    fftRenderer.stepAndDraw();
  }
  drawWaveform(document.getElementById("a-waveform"), state.decks.a, WAVEFORM_ACCENT.a);
  drawWaveform(document.getElementById("b-waveform"), state.decks.b, WAVEFORM_ACCENT.b);

  const pk = state.telemetry.vu_peaks || {};
  const rms = state.telemetry.vu_rms || {};
  drawSegmentedVu(document.getElementById("a-vu"), pk.a || 0, rms.a || 0, DECK_ACCENT.a);
  drawSegmentedVu(document.getElementById("b-vu"), pk.b || 0, rms.b || 0, DECK_ACCENT.b);
  drawSegmentedVu(document.getElementById("ml-vu"), pk.ml || 0, rms.ml || 0, "#34d399");
  drawSegmentedVu(document.getElementById("mr-vu"), pk.mr || 0, rms.mr || 0, "#34d399");
  drawGainReductionMeter(document.getElementById("gr-vu"), state.telemetry.limiter_gr_q15 || 32768);

  for (const d of ["a", "b"]) {
    const dk = state.decks[d];
    ui.jogs[d]?.update({
      pos: dk.pos,
      frames: dk.frames,
      playing: dk.playing,
      loopEn: dk.loop_en,
      loaded: dk.loaded,
    });
  }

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
      if (!ui.jogs.a?.isDragging) state.decks.a.pos = msg.deck_a_pos || 0;
      if (!ui.jogs.b?.isDragging) state.decks.b.pos = msg.deck_b_pos || 0;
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
      setOledTab("library");
      const wrap = document.getElementById(`${msg.deck}-upload-wrap`);
      const fill = document.getElementById(`${msg.deck}-upload-fill`);
      const txt = document.getElementById(`${msg.deck}-upload-text`);
      wrap.classList.remove("hidden");
      fill.style.width = `${msg.pct}%`;
      txt.textContent = `${msg.pct.toFixed(0)}%`;
      if (msg.pct >= 100) {
        setTimeout(() => wrap.classList.add("hidden"), 900);
      }
    } else if (msg.type === "download_progress") {
      setOledTab("record");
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
        document.getElementById("rec-audio").src = `/api/recordings/latest.wav?t=${Date.now()}`;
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

// --- Upload & Demo Stem Helpers ---
async function uploadDeckFile(deck, file) {
  setOledTab("library");
  const prefilter = document.getElementById("prefilter-20k").checked;
  const wrap = document.getElementById(`${deck}-upload-wrap`);
  wrap.classList.remove("hidden");
  document.getElementById(`${deck}-upload-fill`).style.width = "4%";
  document.getElementById(`${deck}-upload-text`).textContent = "...";

  const fd = new FormData();
  fd.append("file", file);
  fd.append("prefilter_20k", prefilter ? "true" : "false");
  const resp = await fetch(`/api/upload/${deck}`, { method: "POST", body: fd });
  if (!resp.ok) {
    const err = await resp.json().catch(() => ({ detail: resp.statusText }));
    document.getElementById(`${deck}-upload-text`).textContent = "ERR";
    document.getElementById(`${deck}-lib-meta`).textContent = `Error: ${err.detail}`;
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

async function loadDemoStemsAction() {
  const btn = document.getElementById("btn-load-presets");
  btn.disabled = true;
  btn.textContent = "LOADING...";
  try {
    const prefilter = document.getElementById("prefilter-20k").checked;
    const r = await fetch(`/api/presets/load?prefilter_20k=${prefilter ? "true" : "false"}`, { method: "POST" });
    if (r.ok) {
      const st = await (await fetch("/api/state")).json();
      Object.assign(state, st);
      renderDeckControls("a");
      renderDeckControls("b");
    }
  } finally {
    btn.disabled = false;
    btn.textContent = "LOAD DEMO";
  }
}

function triggerLoopDuration(d, dur) {
  const dk = state.decks[d];
  const curSpanS = dk.loop_en && dk.loop_end > dk.loop_start ? (dk.loop_end - dk.loop_start) / SAMPLE_RATE : 0;
  if (dk.loop_en && Math.abs(curSpanS - dur) < 0.08) {
    dk.loop_en = false;
    sendWs({ type: "deck_cmd", deck: d, action: "loop_toggle" });
  } else {
    const span = Math.round(dur * SAMPLE_RATE);
    dk.loop_en = true;
    dk.loop_start = dk.pos;
    dk.loop_end = Math.min(dk.frames || dk.pos + span, dk.pos + span);
    sendWs({ type: "deck_cmd", deck: d, action: "loop_set", enable: true, duration_s: dur });
  }
  renderDeckControls(d);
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
  const oled = document.getElementById(`oled-deck-${d}`);
  for (const target of [dz, panel, oled]) {
    target.addEventListener("dragover", (e) => {
      e.preventDefault();
      target.classList.add("dragover");
    });
    target.addEventListener("dragleave", () => target.classList.remove("dragover"));
    target.addEventListener("drop", (e) => {
      e.preventDefault();
      target.classList.remove("dragover");
      const f = e.dataTransfer?.files?.[0];
      if (f) uploadDeckFile(d, f);
    });
  }

  document.getElementById(`${d}-waveform-frame`).addEventListener("click", (e) => {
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

  document.getElementById(`${d}-loop-badge`).addEventListener("click", () => {
    sendWs({ type: "deck_cmd", deck: d, action: "loop_toggle" });
  });

  document.querySelectorAll(`.pad-loop[data-deck="${d}"], .loop-hdr-tab[data-deck="${d}"]`).forEach((btn) => {
    btn.addEventListener("click", () => triggerLoopDuration(d, Number(btn.dataset.loopS)));
  });

  document.getElementById(`${d}-pitch-reset`).addEventListener("click", () => {
    state.decks[d].speed_ratio = 1.0;
    const fader = d === "a" ? ui.faders.pitchA : ui.faders.pitchB;
    fader?.setValue(0);
    renderPitchReadout(d);
    sendWs({ type: "deck_speed", deck: d, speed_ratio: 1.0 });
  });

  document.getElementById(`${d}-bass-kill`).addEventListener("click", () => {
    state.decks[d].bass_kill = !state.decks[d].bass_kill;
    renderDeckControls(d);
    sendWs({ type: "deck_dsp", deck: d, ...state.decks[d] });
  });

  document.querySelectorAll(`.q-pill[data-deck="${d}"]`).forEach((btn) => {
    btn.addEventListener("click", () => {
      state.decks[d].filter_res = Number(btn.dataset.q);
      renderDeckControls(d);
      sendWs({ type: "deck_dsp", deck: d, ...state.decks[d] });
    });
  });
}

// --- Recording Toggle Action ---
async function toggleRecording() {
  const btn = document.getElementById("btn-rec-toggle");
  const mixBtn = document.getElementById("btn-mixer-rec");
  btn.disabled = true;
  mixBtn.disabled = true;
  try {
    const url = state.recording.active ? "/api/record/stop" : "/api/record/start";
    const r = await fetch(url, { method: "POST" });
    if (r.ok) {
      const data = await r.json();
      if (data.recording) state.recording = data.recording;
      renderRecordingPanel();
      if (state.recording.has_wav && !state.recording.active) {
        setOledTab("record");
        document.getElementById("rec-audio").src = `/api/recordings/latest.wav?t=${Date.now()}`;
        const evRes = await (await fetch("/api/events")).json();
        state.events = evRes.events || [];
        renderEventsTable();
      }
    }
  } finally {
    btn.disabled = false;
    mixBtn.disabled = false;
  }
}

// --- Bind Global Controls & Tabs ---
function bindGlobalControls() {
  document.querySelectorAll(".oled-tab").forEach((btn) => {
    btn.addEventListener("click", () => setOledTab(btn.dataset.oledTab));
  });

  document.getElementById("btn-reconnect").addEventListener("click", async () => {
    const r = await fetch("/api/reconnect", { method: "POST" });
    const data = await r.json();
    if (data.state) Object.assign(state, data.state);
    renderTopBar();
  });

  const openLoadA = () => {
    setOledTab("library");
    document.getElementById("a-file-input").click();
  };
  const openLoadB = () => {
    setOledTab("library");
    document.getElementById("b-file-input").click();
  };

  document.getElementById("btn-load-a").addEventListener("click", openLoadA);
  document.getElementById("btn-load-b").addEventListener("click", openLoadB);
  document.getElementById("btn-lib-load-a").addEventListener("click", openLoadA);
  document.getElementById("btn-lib-load-b").addEventListener("click", openLoadB);

  document.getElementById("btn-load-presets").addEventListener("click", loadDemoStemsAction);
  document.getElementById("btn-preset-row-a").addEventListener("click", loadDemoStemsAction);
  document.getElementById("btn-preset-row-b").addEventListener("click", loadDemoStemsAction);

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

  document.getElementById("btn-dac-pace-pill").addEventListener("click", () => {
    state.audio_cfg.audio_pace_mode = !state.audio_cfg.audio_pace_mode;
    renderMixerAndAudioCfg();
    sendWs({ type: "audio_cfg", audio_pace_mode: state.audio_cfg.audio_pace_mode });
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

  document.getElementById("btn-rec-toggle").addEventListener("click", toggleRecording);
  document.getElementById("btn-mixer-rec").addEventListener("click", toggleRecording);

  document.getElementById("btn-verify-0lsb").addEventListener("click", async () => {
    const btn = document.getElementById("btn-verify-0lsb");
    btn.disabled = true;
    btn.textContent = "VERIFYING...";
    try {
      const r = await fetch("/api/record/verify", { method: "POST" });
      if (r.ok) {
        const res = await r.json();
        state.recording.last_verify = res;
        renderVerifyResult(res);
      }
    } finally {
      btn.disabled = false;
      btn.textContent = "VERIFY 0-LSB";
    }
  });

  // Keyboard DJ shortcuts
  window.addEventListener("keydown", (e) => {
    if (e.target && ["INPUT", "TEXTAREA"].includes(e.target.tagName)) return;
    if (e.code === "KeyQ") {
      sendWs({ type: "deck_cmd", deck: "a", action: "toggle_play" });
    } else if (e.code === "KeyP" || e.code === "KeyW") {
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
      toggleRecording();
    }
  });
}

buildHardwareControls();
bindDeckEvents("a");
bindDeckEvents("b");
bindGlobalControls();
setOledTab("spectrum");
connectWs();
requestAnimationFrame(animationLoop);
