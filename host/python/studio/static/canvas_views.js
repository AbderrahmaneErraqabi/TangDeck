/**
 * Safe Bounded HTML5 <canvas> Visualizers for TangDeck Studio:
 *  - fitCanvasDpr() strictly measures parentElement (never the canvas itself),
 *    clamps DPR <= 2 and backing store <= 2048px, and skips hidden/zero-size frames.
 *  - drawWaveform: Dual-tone OLED waveform with loop band, cue pip, and live playhead
 *  - SpectrumRenderer: 60 fps 32-band segmented hardware FFT analyzer
 *  - drawSegmentedVu / drawVerticalVu: 18-segment LED peak/RMS VU meter
 *  - drawGainReductionMeter: 16-segment amber soft-limiter GR meter
 */

export const FFT_BAND_LABELS = [
  { idx: 0, text: "90" },
  { idx: 4, text: "375" },
  { idx: 8, text: "938" },
  { idx: 12, text: "1.9k" },
  { idx: 16, text: "3.3k" },
  { idx: 21, text: "6.4k" },
  { idx: 26, text: "11.6k" },
  { idx: 31, text: "20k" },
];

function fitCanvasDpr(canvas) {
  if (!canvas || !canvas.parentElement) return null;
  const rect = canvas.parentElement.getBoundingClientRect();
  if (rect.width <= 0 || rect.height <= 0) return null;

  const dpr = Math.min(window.devicePixelRatio || 1, 2);
  const w = Math.max(1, Math.min(2048, Math.round(rect.width * dpr)));
  const h = Math.max(1, Math.min(2048, Math.round(rect.height * dpr)));

  if (canvas.width !== w || canvas.height !== h) {
    canvas.width = w;
    canvas.height = h;
  }
  const ctx = canvas.getContext("2d");
  if (!ctx) return null;
  return { ctx, w, h, dpr };
}

export function drawWaveform(canvas, deckState, accentHex) {
  const fit = fitCanvasDpr(canvas);
  if (!fit) return;
  const { ctx, w, h, dpr } = fit;

  ctx.fillStyle = "#07090c";
  ctx.fillRect(0, 0, w, h);

  // Subtle horizontal centerline & vertical quarter grid ticks
  ctx.strokeStyle = "rgba(255, 255, 255, 0.06)";
  ctx.lineWidth = Math.max(1, dpr);
  ctx.beginPath();
  ctx.moveTo(0, h * 0.5);
  ctx.lineTo(w, h * 0.5);
  for (const frac of [0.25, 0.5, 0.75]) {
    const gx = Math.round(w * frac) + 0.5;
    ctx.moveTo(gx, 0);
    ctx.lineTo(gx, h);
  }
  ctx.stroke();

  const frames = Math.max(1, deckState.frames || 0);
  const env = deckState.waveform || [];

  // Loop overlay band
  if (deckState.loop_en && deckState.loop_end > deckState.loop_start && frames > 0) {
    const x0 = (deckState.loop_start / frames) * w;
    const x1 = (deckState.loop_end / frames) * w;
    ctx.fillStyle = "rgba(52, 211, 153, 0.16)";
    ctx.fillRect(x0, 0, Math.max(2 * dpr, x1 - x0), h);
    ctx.strokeStyle = "rgba(52, 211, 153, 0.85)";
    ctx.lineWidth = Math.max(1, 1.2 * dpr);
    ctx.beginPath();
    ctx.moveTo(x0, 0);
    ctx.lineTo(x0, h);
    ctx.moveTo(x1, 0);
    ctx.lineTo(x1, h);
    ctx.stroke();
  }

  // Dual-tone envelope bars (played dimmed, unplayed bright)
  const nBins = env.length;
  if (nBins > 0 && deckState.loaded) {
    const bw = w / nBins;
    const mid = h * 0.5;
    const playNorm = frames > 0 ? deckState.pos / frames : 0;

    for (let i = 0; i < nBins; i++) {
      const b = env[i];
      const pkH = Math.max(1 * dpr, (b.pk || 0) * (h * 0.45));
      const rmsH = Math.max(1 * dpr, (b.rms || 0) * (h * 0.45));
      const x = i * bw;
      const barW = Math.max(1, bw - 0.5 * dpr);
      const past = i / nBins < playNorm;

      if (past) {
        ctx.fillStyle = "rgba(148, 163, 184, 0.25)";
        ctx.globalAlpha = 1.0;
        ctx.fillRect(x, mid - pkH, barW, pkH * 2);

        ctx.fillStyle = "rgba(148, 163, 184, 0.45)";
        ctx.fillRect(x, mid - rmsH, barW, rmsH * 2);
      } else {
        ctx.fillStyle = accentHex;
        ctx.globalAlpha = 0.42;
        ctx.fillRect(x, mid - pkH, barW, pkH * 2);

        ctx.globalAlpha = 0.92;
        ctx.fillRect(x, mid - rmsH, barW, rmsH * 2);
      }
    }
    ctx.globalAlpha = 1.0;
  } else {
    ctx.fillStyle = "#566070";
    ctx.font = `600 ${Math.round(10 * dpr)}px "Inter", "Segoe UI", system-ui, sans-serif`;
    ctx.textAlign = "center";
    ctx.fillText("DROP .WAV OR LOAD DEMO STEMS", w * 0.5, h * 0.5 + 3.5 * dpr);
  }

  // Cue hairline + top pip
  if (deckState.loaded && frames > 0) {
    const cx = Math.max(1, Math.min(w - 1, (deckState.cue_pos / frames) * w));
    ctx.strokeStyle = "rgba(241, 245, 249, 0.78)";
    ctx.lineWidth = Math.max(1, 1.1 * dpr);
    ctx.beginPath();
    ctx.moveTo(cx, 0);
    ctx.lineTo(cx, h);
    ctx.stroke();

    ctx.fillStyle = "#f1f5f9";
    ctx.beginPath();
    ctx.moveTo(cx - 3.5 * dpr, 0);
    ctx.lineTo(cx + 3.5 * dpr, 0);
    ctx.lineTo(cx, 5 * dpr);
    ctx.closePath();
    ctx.fill();
  }

  // Live vertical playhead line + accent cap
  if (deckState.loaded && frames > 0) {
    const px = Math.max(1, Math.min(w - 1, (deckState.pos / frames) * w));
    ctx.strokeStyle = "#f1f5f9";
    ctx.lineWidth = Math.max(1.5, 1.6 * dpr);
    ctx.beginPath();
    ctx.moveTo(px, 0);
    ctx.lineTo(px, h);
    ctx.stroke();

    ctx.fillStyle = accentHex;
    ctx.fillRect(px - 2.5 * dpr, 0, 5 * dpr, 4 * dpr);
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
    const fit = fitCanvasDpr(this.canvas);
    if (!fit) return;
    const { ctx, w, h, dpr } = fit;

    ctx.fillStyle = "#07090c";
    ctx.fillRect(0, 0, w, h);

    const padB = 16 * dpr;
    const padT = 8 * dpr;
    const padX = 8 * dpr;
    const plotW = Math.max(16, w - padX * 2);
    const plotH = Math.max(16, h - padB - padT);

    // Subtle dB reference gridlines
    ctx.strokeStyle = "rgba(255, 255, 255, 0.055)";
    ctx.lineWidth = Math.max(1, dpr * 0.75);
    for (const frac of [0.25, 0.5, 0.75]) {
      const y = Math.round(padT + plotH * frac) + 0.5;
      ctx.beginPath();
      ctx.moveTo(padX, y);
      ctx.lineTo(w - padX, y);
      ctx.stroke();
    }

    const barSlot = plotW / 32;
    const barW = Math.max(2 * dpr, barSlot * 0.72);

    const grad = ctx.createLinearGradient(0, padT, 0, padT + plotH);
    grad.addColorStop(0.0, "#f43f5e");
    grad.addColorStop(0.24, "#f59e0b");
    grad.addColorStop(0.55, "#34d399");
    grad.addColorStop(1.0, "#38bdf8");

    for (let i = 0; i < 32; i++) {
      const tgt = this.target[i];
      if (tgt >= this.display[i]) {
        this.display[i] += (tgt - this.display[i]) * 0.55;
      } else {
        this.display[i] += (tgt - this.display[i]) * 0.24;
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

      if (bh > 0.5) {
        ctx.fillStyle = grad;
        ctx.fillRect(x, y, barW, bh);
      }

      if (pkNorm > 0.015) {
        const py = padT + plotH - pkNorm * plotH;
        ctx.fillStyle = "#f1f5f9";
        ctx.fillRect(x, py - 1.5 * dpr, barW, 2 * dpr);
      }
    }

    // Crisp horizontal LED-segment scan gaps over bars
    ctx.fillStyle = "rgba(7, 9, 12, 0.55)";
    const segStep = Math.max(3, Math.round(3.5 * dpr));
    const gapH = Math.max(1, Math.round(1.1 * dpr));
    for (let sy = padT; sy < padT + plotH; sy += segStep) {
      ctx.fillRect(padX, sy, plotW, gapH);
    }

    // Frequency scale labels
    ctx.fillStyle = "#7a8290";
    ctx.font = `600 ${Math.round(8.5 * dpr)}px "JetBrains Mono", Consolas, monospace`;
    ctx.textAlign = "center";
    for (const lbl of FFT_BAND_LABELS) {
      const cx = padX + (lbl.idx + 0.5) * barSlot;
      ctx.fillText(lbl.text, cx, h - 3.5 * dpr);
    }
  }
}

export function q15ToDbNorm(q15) {
  if (!q15 || q15 <= 0) return 0;
  const db = 20 * Math.log10(Math.min(32768, q15) / 32768);
  return Math.max(0, Math.min(1, (db + 54) / 54));
}

export function drawSegmentedVu(canvas, peakQ15, rmsQ15, _accentHex) {
  const fit = fitCanvasDpr(canvas);
  if (!fit) return;
  const { ctx, w, h, dpr } = fit;

  ctx.fillStyle = "#080a0d";
  ctx.fillRect(0, 0, w, h);

  const segments = 18;
  const padX = Math.max(1, 1.5 * dpr);
  const padY = Math.max(1, 2 * dpr);
  const innerW = Math.max(2, w - padX * 2);
  const innerH = Math.max(segments * 2, h - padY * 2);
  const gap = Math.max(1, 1.4 * dpr);
  const segH = Math.max(1, (innerH - gap * (segments - 1)) / segments);

  const rmsN = q15ToDbNorm(rmsQ15);
  const pkN = q15ToDbNorm(peakQ15);
  const litCount = Math.round(rmsN * segments);
  const pkIdx = pkN > 0.02 ? Math.min(segments - 1, Math.floor(pkN * segments)) : -1;

  for (let i = 0; i < segments; i++) {
    const y = h - padY - (i + 1) * segH - i * gap;
    const frac = (i + 1) / segments;
    let color = "#34d399";
    if (frac > 0.88) color = "#f43f5e";
    else if (frac > 0.65) color = "#f59e0b";

    const isLit = i < litCount;
    const isPeak = i === pkIdx;
    if (isPeak) {
      ctx.fillStyle = frac > 0.88 ? "#f43f5e" : "#f1f5f9";
    } else if (isLit) {
      ctx.fillStyle = color;
    } else {
      ctx.fillStyle = "#171b22";
    }
    ctx.fillRect(padX, y, innerW, segH);
  }
}

export const drawVerticalVu = drawSegmentedVu;

export function drawGainReductionMeter(canvas, grQ15) {
  const fit = fitCanvasDpr(canvas);
  if (!fit) return;
  const { ctx, w, h, dpr } = fit;

  ctx.fillStyle = "#080a0d";
  ctx.fillRect(0, 0, w, h);

  const ratio = Math.max(0.05, Math.min(1.0, (grQ15 || 32768) / 32768.0));
  const grDb = Math.max(0, -20 * Math.log10(ratio));
  const fillN = Math.min(1.0, grDb / 12.0);

  const segments = 16;
  const padX = Math.max(1, 1.5 * dpr);
  const padY = Math.max(1, 1.5 * dpr);
  const innerW = Math.max(segments * 2, w - padX * 2);
  const innerH = Math.max(2, h - padY * 2);
  const gap = Math.max(1, 1.2 * dpr);
  const segW = Math.max(1, (innerW - gap * (segments - 1)) / segments);
  const lit = Math.round(fillN * segments);

  // Classic right-to-left gain reduction LED bar
  for (let i = 0; i < segments; i++) {
    const idxFromRight = segments - 1 - i;
    const x = padX + i * (segW + gap);
    ctx.fillStyle = idxFromRight < lit ? "#f59e0b" : "#171b22";
    ctx.fillRect(x, padY, segW, innerH);
  }
}
