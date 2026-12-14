/**
 * Safe Bounded HTML5 <canvas> Visualizers for TangDeck Studio:
 *  - fitCanvasDpr() measures parentElement only, clamps DPR <= 2 and size <= 2048px
 *  - drawWaveform: Dual-layer OLED waveform (warm rose-cream / cool ice-cream studio tint)
 *  - SpectrumRenderer: 60 fps 32-band segmented hardware FFT analyzer on #090a0d glass
 *  - drawSegmentedVu / drawVerticalVu: 20-segment softly diffused LED VU ladder
 *  - drawGainReductionMeter: 16-segment quiet warm-amber GR LED bar
 */

const SAMPLE_RATE = 48000;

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

function drawWaveformBand(ctx, w, y0, bandH, dpr, deckState, accentHex, isOverview) {
  const frames = Math.max(1, deckState.frames || 0);
  const env = deckState.waveform || [];
  const nBins = env.length;
  const mid = y0 + bandH * 0.5;

  // Subtle grid ticks
  ctx.strokeStyle = isOverview ? "rgba(255, 255, 255, 0.025)" : "rgba(255, 255, 255, 0.042)";
  ctx.lineWidth = Math.max(1, dpr * 0.75);
  ctx.beginPath();
  ctx.moveTo(0, mid);
  ctx.lineTo(w, mid);
  if (!isOverview) {
    if (deckState.loaded && frames >= SAMPLE_RATE) {
      const secCount = Math.min(24, Math.floor(frames / SAMPLE_RATE));
      for (let s = 1; s <= secCount; s++) {
        const gx = Math.round(((s * SAMPLE_RATE) / frames) * w) + 0.5;
        ctx.moveTo(gx, y0);
        ctx.lineTo(gx, y0 + bandH);
      }
    } else {
      for (const frac of [0.25, 0.5, 0.75]) {
        const gx = Math.round(w * frac) + 0.5;
        ctx.moveTo(gx, y0);
        ctx.lineTo(gx, y0 + bandH);
      }
    }
  }
  ctx.stroke();

  // Loop overlay
  if (deckState.loop_en && deckState.loop_end > deckState.loop_start && frames > 0) {
    const x0 = (deckState.loop_start / frames) * w;
    const x1 = (deckState.loop_end / frames) * w;
    ctx.fillStyle = isOverview ? "rgba(82, 201, 158, 0.18)" : "rgba(82, 201, 158, 0.12)";
    ctx.fillRect(x0, y0, Math.max(2 * dpr, x1 - x0), bandH);
    if (!isOverview) {
      ctx.strokeStyle = "rgba(82, 201, 158, 0.65)";
      ctx.lineWidth = Math.max(1, dpr);
      ctx.beginPath();
      ctx.moveTo(x0, y0);
      ctx.lineTo(x0, y0 + bandH);
      ctx.moveTo(x1, y0);
      ctx.lineTo(x1, y0 + bandH);
      ctx.stroke();
    }
  }

  // Dual-tone studio-tinted envelope bars
  if (nBins > 0 && deckState.loaded) {
    const bw = w / nBins;
    const playNorm = frames > 0 ? deckState.pos / frames : 0;
    const scale = isOverview ? 0.42 : 0.45;

    for (let i = 0; i < nBins; i++) {
      const b = env[i];
      const pkH = Math.max(1 * dpr, (b.pk || 0) * (bandH * scale));
      const rmsH = Math.max(1 * dpr, (b.rms || 0) * (bandH * scale));
      const x = i * bw;
      const barW = Math.max(1, bw - 0.45 * dpr);
      const past = i / nBins < playNorm;

      if (past) {
        ctx.fillStyle = "rgba(155, 148, 152, 0.28)";
        ctx.fillRect(x, mid - pkH, barW, pkH * 2);
        ctx.fillStyle = "rgba(155, 148, 152, 0.55)";
        ctx.fillRect(x, mid - rmsH, barW, rmsH * 2);
      } else {
        ctx.fillStyle = accentHex;
        ctx.globalAlpha = isOverview ? 0.30 : 0.36;
        ctx.fillRect(x, mid - pkH, barW, pkH * 2);
        ctx.globalAlpha = isOverview ? 0.72 : 0.86;
        ctx.fillRect(x, mid - rmsH, barW, rmsH * 2);
        ctx.globalAlpha = 1.0;
      }
    }
  }

  // Cue hairline
  if (deckState.loaded && frames > 0) {
    const cx = Math.max(1, Math.min(w - 1, (deckState.cue_pos / frames) * w));
    ctx.strokeStyle = "rgba(220, 226, 236, 0.65)";
    ctx.lineWidth = Math.max(1, dpr);
    ctx.beginPath();
    ctx.moveTo(cx, y0);
    ctx.lineTo(cx, y0 + bandH);
    ctx.stroke();

    if (!isOverview) {
      ctx.fillStyle = "rgba(220, 226, 236, 0.85)";
      ctx.beginPath();
      ctx.moveTo(cx - 2.8 * dpr, y0);
      ctx.lineTo(cx + 2.8 * dpr, y0);
      ctx.lineTo(cx, y0 + 4.2 * dpr);
      ctx.closePath();
      ctx.fill();
    }
  }

  // Soft crisp playhead line
  if (deckState.loaded && frames > 0) {
    const px = Math.max(1, Math.min(w - 1, (deckState.pos / frames) * w));
    ctx.strokeStyle = "rgba(235, 240, 248, 0.90)";
    ctx.lineWidth = Math.max(1.4, 1.5 * dpr);
    ctx.beginPath();
    ctx.moveTo(px, y0);
    ctx.lineTo(px, y0 + bandH);
    ctx.stroke();

    if (!isOverview) {
      ctx.fillStyle = accentHex;
      ctx.fillRect(px - 2 * dpr, y0, 4 * dpr, 3 * dpr);
    }
  }
}

export function drawWaveform(canvas, deckState, accentHex) {
  const fit = fitCanvasDpr(canvas);
  if (!fit) return;
  const { ctx, w, h, dpr } = fit;

  ctx.fillStyle = "#090a0d";
  ctx.fillRect(0, 0, w, h);

  const primaryH = Math.round(h * 0.74);
  const gapY = primaryH;
  const divH = Math.max(1, Math.round(dpr));
  const overviewY = gapY + divH;
  const overviewH = Math.max(8, h - overviewY);

  drawWaveformBand(ctx, w, 0, primaryH, dpr, deckState, accentHex, false);

  if (!deckState.loaded) {
    ctx.fillStyle = "#4a505c";
    ctx.font = `600 ${Math.round(9.5 * dpr)}px "JetBrains Mono", Consolas, monospace`;
    ctx.textAlign = "center";
    ctx.fillText("DROP .WAV FILE", w * 0.5, primaryH * 0.5 + 3.5 * dpr);
  }

  // Faint hairline divider + overview strip background
  ctx.fillStyle = "rgba(255, 255, 255, 0.055)";
  ctx.fillRect(0, gapY, w, divH);
  ctx.fillStyle = "#07080b";
  ctx.fillRect(0, overviewY, w, overviewH);

  drawWaveformBand(ctx, w, overviewY, overviewH, dpr, deckState, accentHex, true);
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

    ctx.fillStyle = "#090a0d";
    ctx.fillRect(0, 0, w, h);

    const padB = 15 * dpr;
    const padT = 7 * dpr;
    const padX = 7 * dpr;
    const plotW = Math.max(16, w - padX * 2);
    const plotH = Math.max(16, h - padB - padT);

    ctx.strokeStyle = "rgba(255, 255, 255, 0.04)";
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
    grad.addColorStop(0.0, "#e1657c");
    grad.addColorStop(0.26, "#eab308");
    grad.addColorStop(0.58, "#52c99e");
    grad.addColorStop(1.0, "#7aa8e8");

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
        ctx.fillStyle = "#dce2ec";
        ctx.fillRect(x, py - 1.4 * dpr, barW, 1.8 * dpr);
      }
    }

    // Fine LED segment scan gaps
    ctx.fillStyle = "rgba(9, 10, 13, 0.56)";
    const segStep = Math.max(3, Math.round(3.2 * dpr));
    const gapH = Math.max(1, Math.round(1.0 * dpr));
    for (let sy = padT; sy < padT + plotH; sy += segStep) {
      ctx.fillRect(padX, sy, plotW, gapH);
    }

    ctx.fillStyle = "#5d6470";
    ctx.font = `600 ${Math.round(8.2 * dpr)}px "JetBrains Mono", Consolas, monospace`;
    ctx.textAlign = "center";
    for (const lbl of FFT_BAND_LABELS) {
      const cx = padX + (lbl.idx + 0.5) * barSlot;
      ctx.fillText(lbl.text, cx, h - 3 * dpr);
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

  ctx.fillStyle = "#0c0e12";
  ctx.fillRect(0, 0, w, h);

  const segments = 20;
  const padX = Math.max(1, 1.2 * dpr);
  const padY = Math.max(1, 1.8 * dpr);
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
    if (frac > 0.88) color = "#dc5d75";
    else if (frac > 0.65) color = "#e5a93c";

    const isLit = i < litCount;
    const isPeak = i === pkIdx;
    if (isPeak) {
      const pkColor = frac > 0.88 ? "#dc5d75" : "#dce2ec";
      ctx.save();
      ctx.shadowColor = pkColor;
      ctx.shadowBlur = 3 * dpr;
      ctx.fillStyle = pkColor;
      ctx.fillRect(padX, y, innerW, segH);
      ctx.restore();
    } else if (isLit) {
      ctx.save();
      ctx.shadowColor = color;
      ctx.shadowBlur = 2.5 * dpr;
      ctx.fillStyle = color;
      ctx.fillRect(padX, y, innerW, segH);
      ctx.restore();
    } else {
      ctx.fillStyle = "#15181e";
      ctx.fillRect(padX, y, innerW, segH);
    }
  }
}

export const drawVerticalVu = drawSegmentedVu;

export function drawGainReductionMeter(canvas, grQ15) {
  const fit = fitCanvasDpr(canvas);
  if (!fit) return;
  const { ctx, w, h, dpr } = fit;

  ctx.fillStyle = "#0c0e12";
  ctx.fillRect(0, 0, w, h);

  const ratio = Math.max(0.05, Math.min(1.0, (grQ15 || 32768) / 32768.0));
  const grDb = Math.max(0, -20 * Math.log10(ratio));
  const fillN = Math.min(1.0, grDb / 12.0);

  const segments = 16;
  const padX = Math.max(1, 1.2 * dpr);
  const padY = Math.max(1, 1.2 * dpr);
  const innerW = Math.max(segments * 2, w - padX * 2);
  const innerH = Math.max(2, h - padY * 2);
  const gap = Math.max(1, 1.2 * dpr);
  const segW = Math.max(1, (innerW - gap * (segments - 1)) / segments);
  const lit = Math.round(fillN * segments);

  for (let i = 0; i < segments; i++) {
    const idxFromRight = segments - 1 - i;
    const x = padX + i * (segW + gap);
    ctx.fillStyle = idxFromRight < lit ? "#d49a45" : "#15181e";
    ctx.fillRect(x, padY, segW, innerH);
  }
}
