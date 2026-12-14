/**
 * HTML5 <canvas> visualizers for TangDeck Studio:
 *  - Waveform display (envelope + loop overlay + cue + live playhead + click-to-seek)
 *  - 32-band 60 fps hardware FFT spectrum analyzer with peak-hold caps
 *  - Vertical Peak/RMS and Soft-Limiter Gain-Reduction VU meters
 */

export const FFT_BAND_LABELS = [
  { idx: 0, text: "188" },
  { idx: 4, text: "938" },
  { idx: 9, text: "1.9k" },
  { idx: 15, text: "3.3k" },
  { idx: 21, text: "6.4k" },
  { idx: 26, text: "11.6k" },
  { idx: 31, text: "20k" },
];

function fitCanvasDpr(canvas) {
  const rect = canvas.getBoundingClientRect();
  const dpr = window.devicePixelRatio || 1;
  const w = Math.max(10, Math.round(rect.width * dpr));
  const h = Math.max(10, Math.round(rect.height * dpr));
  if (canvas.width !== w || canvas.height !== h) {
    canvas.width = w;
    canvas.height = h;
  }
  return { ctx: canvas.getContext("2d"), w, h, dpr };
}

export function drawWaveform(canvas, deckState, accentHex) {
  const { ctx, w, h, dpr } = fitCanvasDpr(canvas);
  ctx.clearRect(0, 0, w, h);

  // Background grid
  ctx.fillStyle = "#080b10";
  ctx.fillRect(0, 0, w, h);
  ctx.strokeStyle = "rgba(255,255,255,0.06)";
  ctx.lineWidth = 1;
  ctx.beginPath();
  ctx.moveTo(0, h * 0.5);
  ctx.lineTo(w, h * 0.5);
  ctx.stroke();

  const frames = Math.max(1, deckState.frames || 0);
  const env = deckState.waveform || [];

  // Loop overlay
  if (deckState.loop_en && deckState.loop_end > deckState.loop_start && frames > 0) {
    const x0 = (deckState.loop_start / frames) * w;
    const x1 = (deckState.loop_end / frames) * w;
    ctx.fillStyle = "rgba(0, 230, 118, 0.16)";
    ctx.fillRect(x0, 0, Math.max(2, x1 - x0), h);
    ctx.strokeStyle = "rgba(0, 230, 118, 0.7)";
    ctx.lineWidth = 1.2 * dpr;
    ctx.beginPath();
    ctx.moveTo(x0, 0);
    ctx.lineTo(x0, h);
    ctx.moveTo(x1, 0);
    ctx.lineTo(x1, h);
    ctx.stroke();
  }

  // Envelope bars
  const nBins = env.length;
  if (nBins > 0 && deckState.loaded) {
    const bw = w / nBins;
    const mid = h * 0.5;
    const playNorm = frames > 0 ? deckState.pos / frames : 0;

    for (let i = 0; i < nBins; i++) {
      const b = env[i];
      const pkH = Math.max(1 * dpr, (b.pk || 0) * (h * 0.46));
      const rmsH = Math.max(1 * dpr, (b.rms || 0) * (h * 0.46));
      const x = i * bw;
      const past = i / nBins < playNorm;

      ctx.fillStyle = past ? "rgba(255,255,255,0.20)" : accentHex;
      ctx.globalAlpha = past ? 0.55 : 0.45;
      ctx.fillRect(x, mid - pkH, Math.max(1, bw - 0.5), pkH * 2);

      ctx.globalAlpha = past ? 0.75 : 0.92;
      ctx.fillRect(x, mid - rmsH, Math.max(1, bw - 0.5), rmsH * 2);
    }
    ctx.globalAlpha = 1.0;
  } else {
    ctx.fillStyle = "#485466";
    ctx.font = `${Math.round(11 * dpr)}px sans-serif`;
    ctx.textAlign = "center";
    ctx.fillText("Drop a .wav file or click Load Demo Stems", w * 0.5, h * 0.5 + 4 * dpr);
  }

  // Cue marker
  if (deckState.loaded && frames > 0) {
    const cx = Math.max(0, Math.min(w - 1, (deckState.cue_pos / frames) * w));
    ctx.strokeStyle = "rgba(255,255,255,0.85)";
    ctx.lineWidth = 1.2 * dpr;
    ctx.beginPath();
    ctx.moveTo(cx, 0);
    ctx.lineTo(cx, h);
    ctx.stroke();

    ctx.fillStyle = "#ffffff";
    ctx.beginPath();
    ctx.moveTo(cx - 4 * dpr, 0);
    ctx.lineTo(cx + 4 * dpr, 0);
    ctx.lineTo(cx, 6 * dpr);
    ctx.closePath();
    ctx.fill();
  }

  // Live Playhead
  if (deckState.loaded && frames > 0) {
    const px = Math.max(1, Math.min(w - 1, (deckState.pos / frames) * w));
    ctx.strokeStyle = "#ffffff";
    ctx.lineWidth = 2 * dpr;
    ctx.beginPath();
    ctx.moveTo(px, 0);
    ctx.lineTo(px, h);
    ctx.stroke();

    ctx.fillStyle = accentHex;
    ctx.fillRect(px - 2 * dpr, 0, 4 * dpr, 5 * dpr);
  }
}

export class SpectrumRenderer {
  constructor(canvas) {
    this.canvas = canvas;
    this.display = new Float32Array(32);
    this.peaks = new Float32Array(32);
    this.peakHold = new Int32Array(32);
    this.target = new Float32Array(32);
  }

  setTarget(bands) {
    if (!bands || bands.length !== 32) return;
    for (let i = 0; i < 32; i++) {
      this.target[i] = Math.max(0, Math.min(255, bands[i] || 0));
    }
  }

  stepAndDraw() {
    const { ctx, w, h, dpr } = fitCanvasDpr(this.canvas);
    ctx.fillStyle = "#080b10";
    ctx.fillRect(0, 0, w, h);

    const padB = 18 * dpr;
    const padT = 8 * dpr;
    const padX = 8 * dpr;
    const plotW = w - padX * 2;
    const plotH = Math.max(10, h - padB - padT);

    // Horizontal dB grid (-18, -36, -54 dBFS)
    ctx.strokeStyle = "rgba(255,255,255,0.06)";
    ctx.lineWidth = 1;
    ctx.fillStyle = "#525f72";
    ctx.font = `${Math.round(9 * dpr)}px monospace`;
    ctx.textAlign = "left";
    for (const frac of [0.25, 0.5, 0.75]) {
      const y = padT + plotH * frac;
      ctx.beginPath();
      ctx.moveTo(padX, y);
      ctx.lineTo(w - padX, y);
      ctx.stroke();
    }

    const barSlot = plotW / 32;
    const barW = Math.max(2 * dpr, barSlot * 0.72);

    const grad = ctx.createLinearGradient(0, padT, 0, padT + plotH);
    grad.addColorStop(0.0, "#ff1744");
    grad.addColorStop(0.22, "#ff9100");
    grad.addColorStop(0.55, "#00e676");
    grad.addColorStop(1.0, "#00e5ff");

    for (let i = 0; i < 32; i++) {
      const tgt = this.target[i];
      if (tgt >= this.display[i]) {
        this.display[i] += (tgt - this.display[i]) * 0.55;
      } else {
        this.display[i] += (tgt - this.display[i]) * 0.25;
      }

      if (this.display[i] >= this.peaks[i]) {
        this.peaks[i] = this.display[i];
        this.peakHold[i] = 18;
      } else if (this.peakHold[i] > 0) {
        this.peakHold[i] -= 1;
      } else {
        this.peaks[i] = Math.max(0, this.peaks[i] - 2.4);
      }

      const norm = this.display[i] / 255.0;
      const pkNorm = this.peaks[i] / 255.0;
      const bh = norm * plotH;
      const x = padX + i * barSlot + (barSlot - barW) * 0.5;
      const y = padT + plotH - bh;

      ctx.fillStyle = grad;
      if (bh > 0.5) {
        ctx.fillRect(x, y, barW, bh);
      }

      if (pkNorm > 0.01) {
        const py = padT + plotH - pkNorm * plotH;
        ctx.fillStyle = "#e6edf3";
        ctx.fillRect(x, py - 1.5 * dpr, barW, 2 * dpr);
      }
    }

    // Frequency axis labels
    ctx.fillStyle = "#7a8699";
    ctx.font = `${Math.round(9 * dpr)}px monospace`;
    ctx.textAlign = "center";
    for (const lbl of FFT_BAND_LABELS) {
      const cx = padX + (lbl.idx + 0.5) * barSlot;
      ctx.fillText(lbl.text, cx, h - 4 * dpr);
    }
  }
}

export function q15ToDbNorm(q15) {
  if (!q15 || q15 <= 0) return 0;
  const db = 20 * Math.log10(Math.min(32768, q15) / 32768);
  return Math.max(0, Math.min(1, (db + 60) / 60));
}

export function drawVerticalVu(canvas, peakQ15, rmsQ15, accentHex) {
  const { ctx, w, h, dpr } = fitCanvasDpr(canvas);
  ctx.fillStyle = "#080b10";
  ctx.fillRect(0, 0, w, h);

  const pkN = q15ToDbNorm(peakQ15);
  const rmsN = q15ToDbNorm(rmsQ15);
  const pad = 2 * dpr;
  const innerH = h - pad * 2;
  const innerW = w - pad * 2;

  const rmsH = rmsN * innerH;
  if (rmsH > 0.5) {
    const grad = ctx.createLinearGradient(0, pad, 0, h - pad);
    grad.addColorStop(0.0, "#ff1744");
    grad.addColorStop(0.18, "#ff9100");
    grad.addColorStop(0.45, "#00e676");
    grad.addColorStop(1.0, accentHex || "#00e5ff");
    ctx.fillStyle = grad;
    ctx.fillRect(pad, h - pad - rmsH, innerW, rmsH);
  }

  if (pkN > 0.01) {
    const py = h - pad - pkN * innerH;
    ctx.fillStyle = pkN > 0.94 ? "#ff1744" : "#ffffff";
    ctx.fillRect(pad, py - 1.5 * dpr, innerW, 2.5 * dpr);
  }
}

export function drawGainReductionMeter(canvas, grQ15) {
  const { ctx, w, h, dpr } = fitCanvasDpr(canvas);
  ctx.fillStyle = "#080b10";
  ctx.fillRect(0, 0, w, h);

  const ratio = Math.max(0.05, Math.min(1.0, (grQ15 || 32768) / 32768.0));
  const grDb = Math.max(0, -20 * Math.log10(ratio));
  const fillN = Math.min(1.0, grDb / 12.0);
  const pad = 2 * dpr;
  const barH = fillN * (h - pad * 2);
  if (barH > 0.5) {
    ctx.fillStyle = "#ff9100";
    ctx.fillRect(pad, pad, w - pad * 2, barH);
  }
}
