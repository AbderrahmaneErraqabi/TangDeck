/**
 * Machined Hardware Controls for TangDeck Studio (Zero native range sliders)
 *  - RotaryKnob: Knurled-edge SVG encoder with radial shadow, tick marks, end labels,
 *    and iridescent cyan->rose->amber bipolar filter arc
 *  - HardwareFader: Calibrated dual-flank tick track with recessed slot glow & sculpted cap
 *  - JogWheel: Photorealistic brushed-metal platter (310-326px), 120-tooth knurled rim,
 *    glowing rim capsule indicator (33.333 RPM), and clean A/B center hub
 */

const SVG_NS = "http://www.w3.org/2000/svg";
const SAMPLE_RATE = 48000;
const FRAMES_PER_REV = Math.round(SAMPLE_RATE * (60 / 33.3333)); // 86400 frames @ 33.333 RPM

function clamp(v, lo, hi) {
  return Math.max(lo, Math.min(hi, v));
}

function quantize(v, step, min, max) {
  const s = step > 0 ? step : 1;
  const q = Math.round((v - min) / s) * s + min;
  return clamp(Number(q.toFixed(6)), min, max);
}

function polarToXY(cx, cy, r, deg) {
  const rad = ((deg - 90) * Math.PI) / 180;
  return {
    x: cx + r * Math.cos(rad),
    y: cy + r * Math.sin(rad),
  };
}

function describeArc(cx, cy, r, startDeg, endDeg) {
  if (Math.abs(endDeg - startDeg) < 0.25) return "";
  const a0 = Math.min(startDeg, endDeg);
  const a1 = Math.max(startDeg, endDeg);
  const p0 = polarToXY(cx, cy, r, a0);
  const p1 = polarToXY(cx, cy, r, a1);
  const largeArc = a1 - a0 > 180 ? 1 : 0;
  return `M ${p0.x.toFixed(2)} ${p0.y.toFixed(2)} A ${r} ${r} 0 ${largeArc} 1 ${p1.x.toFixed(2)} ${p1.y.toFixed(2)}`;
}

let knobUid = 0;

export class RotaryKnob {
  constructor(opts) {
    this.container = opts.container;
    this.min = opts.min ?? 0;
    this.max = opts.max ?? 65535;
    this.defaultValue = opts.defaultValue ?? 32768;
    this.step = opts.step ?? 1;
    this.accent = opts.accent || "#e588a8";
    this.hpfAccent = opts.hpfAccent || "#f59e0b";
    this.mode = opts.mode || "bipolar"; // "bipolar" | "unipolar" | "filter"
    this.size = opts.size || (this.mode === "filter" ? 46 : this.mode === "unipolar" ? 42 : 44);
    this.label = opts.label || "";
    this.endLabelLeft = opts.endLabelLeft || "";
    this.endLabelRight = opts.endLabelRight || "";
    this.formatValue = opts.formatValue || ((v) => String(Math.round(v)));
    this.onChange = opts.onChange || (() => {});

    this.value = clamp(opts.value ?? this.defaultValue, this.min, this.max);
    this.isDragging = false;
    this._uid = ++knobUid;

    this._buildDom();
    this._bindEvents();
    this._render();
  }

  _buildDom() {
    this.container.innerHTML = "";
    this.container.classList.add("knob-cell");

    if (this.label) {
      const lbl = document.createElement("div");
      lbl.className = "knob-label";
      lbl.textContent = this.label;
      this.container.appendChild(lbl);
    }

    const svg = document.createElementNS(SVG_NS, "svg");
    svg.setAttribute("viewBox", "0 0 64 64");
    svg.setAttribute("width", String(this.size));
    svg.setAttribute("height", String(this.size));
    svg.classList.add("knob-svg");

    const defs = document.createElementNS(SVG_NS, "defs");

    // Machined brushed cap gradient
    const capGrad = document.createElementNS(SVG_NS, "radialGradient");
    capGrad.setAttribute("id", `knob-cap-${this._uid}`);
    capGrad.setAttribute("cx", "38%");
    capGrad.setAttribute("cy", "30%");
    capGrad.setAttribute("r", "70%");
    const c1 = document.createElementNS(SVG_NS, "stop");
    c1.setAttribute("offset", "0%");
    c1.setAttribute("stop-color", "#363a42");
    const c2 = document.createElementNS(SVG_NS, "stop");
    c2.setAttribute("offset", "65%");
    c2.setAttribute("stop-color", "#1d1f24");
    const c3 = document.createElementNS(SVG_NS, "stop");
    c3.setAttribute("offset", "100%");
    c3.setAttribute("stop-color", "#111216");
    capGrad.append(c1, c2, c3);
    defs.appendChild(capGrad);

    // Soft cast drop shadow filter
    const shadowFilter = document.createElementNS(SVG_NS, "filter");
    shadowFilter.setAttribute("id", `knob-sh-${this._uid}`);
    shadowFilter.setAttribute("x", "-25%");
    shadowFilter.setAttribute("y", "-25%");
    shadowFilter.setAttribute("width", "150%");
    shadowFilter.setAttribute("height", "150%");
    const drop = document.createElementNS(SVG_NS, "feDropShadow");
    drop.setAttribute("dx", "0");
    drop.setAttribute("dy", "2.2");
    drop.setAttribute("stdDeviation", "2.0");
    drop.setAttribute("flood-color", "#000000");
    drop.setAttribute("flood-opacity", "0.75");
    shadowFilter.appendChild(drop);
    defs.appendChild(shadowFilter);

    // Iridescent cyan -> rose -> amber gradient for Filter bipolar arc
    const fltGradId = `flt-grad-${this._uid}`;
    if (this.mode === "filter") {
      const fltGrad = document.createElementNS(SVG_NS, "linearGradient");
      fltGrad.setAttribute("id", fltGradId);
      fltGrad.setAttribute("x1", "0%");
      fltGrad.setAttribute("y1", "50%");
      fltGrad.setAttribute("x2", "100%");
      fltGrad.setAttribute("y2", "50%");
      const fg1 = document.createElementNS(SVG_NS, "stop");
      fg1.setAttribute("offset", "0%");
      fg1.setAttribute("stop-color", "#38bdf8");
      const fg2 = document.createElementNS(SVG_NS, "stop");
      fg2.setAttribute("offset", "50%");
      fg2.setAttribute("stop-color", "#e588a8");
      const fg3 = document.createElementNS(SVG_NS, "stop");
      fg3.setAttribute("offset", "100%");
      fg3.setAttribute("stop-color", "#f59e0b");
      fltGrad.append(fg1, fg2, fg3);
      defs.appendChild(fltGrad);
    }
    this._fltGradId = fltGradId;

    svg.appendChild(defs);

    // 21 outer radial tick marks (-135 to +135 deg)
    const ticksGroup = document.createElementNS(SVG_NS, "g");
    for (let i = 0; i <= 20; i++) {
      const deg = -135 + (i / 20) * 270;
      const isCenter = i === 10;
      const isMajor = i % 5 === 0;
      const rIn = isCenter ? 25.0 : isMajor ? 25.6 : 26.5;
      const rOut = 29.6;
      const p0 = polarToXY(32, 32, rIn, deg);
      const p1 = polarToXY(32, 32, rOut, deg);
      const line = document.createElementNS(SVG_NS, "line");
      line.setAttribute("x1", p0.x.toFixed(2));
      line.setAttribute("y1", p0.y.toFixed(2));
      line.setAttribute("x2", p1.x.toFixed(2));
      line.setAttribute("y2", p1.y.toFixed(2));
      line.setAttribute(
        "stroke",
        isCenter ? "rgba(241, 245, 249, 0.58)" : isMajor ? "rgba(148, 163, 184, 0.34)" : "rgba(148, 163, 184, 0.16)"
      );
      line.setAttribute("stroke-width", isCenter ? "1.5" : "1.0");
      line.setAttribute("stroke-linecap", "round");
      ticksGroup.appendChild(line);
    }
    svg.appendChild(ticksGroup);

    // Recessed arc groove
    const bgArc = document.createElementNS(SVG_NS, "path");
    bgArc.setAttribute("d", describeArc(32, 32, 23.0, -135, 135));
    bgArc.setAttribute("fill", "none");
    bgArc.setAttribute("stroke", "rgba(255, 255, 255, 0.07)");
    bgArc.setAttribute("stroke-width", "2.4");
    bgArc.setAttribute("stroke-linecap", "round");
    svg.appendChild(bgArc);

    // Dynamic active arc
    this._valArc = document.createElementNS(SVG_NS, "path");
    this._valArc.setAttribute("fill", "none");
    this._valArc.setAttribute("stroke-width", "2.6");
    this._valArc.setAttribute("stroke-linecap", "round");
    svg.appendChild(this._valArc);

    // Rotating knurled cap group with cast shadow
    const capGroup = document.createElementNS(SVG_NS, "g");
    capGroup.setAttribute("filter", `url(#knob-sh-${this._uid})`);

    // Subtle 24-tooth knurled outer grip ring
    const knurlRing = document.createElementNS(SVG_NS, "circle");
    knurlRing.setAttribute("cx", "32");
    knurlRing.setAttribute("cy", "32");
    knurlRing.setAttribute("r", "18.2");
    knurlRing.setAttribute("fill", "#15171c");
    knurlRing.setAttribute("stroke", "#393e48");
    knurlRing.setAttribute("stroke-width", "1.8");
    knurlRing.setAttribute("stroke-dasharray", "1.6 3.16");
    capGroup.appendChild(knurlRing);

    // Inner machined skirt & cap
    const cap = document.createElementNS(SVG_NS, "circle");
    cap.setAttribute("cx", "32");
    cap.setAttribute("cy", "32");
    cap.setAttribute("r", "16.8");
    cap.setAttribute("fill", `url(#knob-cap-${this._uid})`);
    cap.setAttribute("stroke", "#404551");
    cap.setAttribute("stroke-width", "0.9");
    capGroup.appendChild(cap);

    const bevel = document.createElementNS(SVG_NS, "circle");
    bevel.setAttribute("cx", "32");
    bevel.setAttribute("cy", "32");
    bevel.setAttribute("r", "14.2");
    bevel.setAttribute("fill", "none");
    bevel.setAttribute("stroke", "rgba(255, 255, 255, 0.06)");
    bevel.setAttribute("stroke-width", "0.75");
    capGroup.appendChild(bevel);

    svg.appendChild(capGroup);

    // Crisp matte-white radial pointer notch
    this._pointerGroup = document.createElementNS(SVG_NS, "g");
    const ptr = document.createElementNS(SVG_NS, "line");
    ptr.setAttribute("x1", "32");
    ptr.setAttribute("y1", "26");
    ptr.setAttribute("x2", "32");
    ptr.setAttribute("y2", "16.4");
    ptr.setAttribute("stroke", "#f1f5f9");
    ptr.setAttribute("stroke-width", "2.2");
    ptr.setAttribute("stroke-linecap", "round");
    this._pointerGroup.appendChild(ptr);
    svg.appendChild(this._pointerGroup);

    this._svg = svg;
    this.container.appendChild(svg);

    const footer = document.createElement("div");
    footer.className = "knob-footer";

    if (this.endLabelLeft || this.endLabelRight) {
      const lEl = document.createElement("span");
      lEl.className = "knob-end";
      lEl.textContent = this.endLabelLeft;
      footer.appendChild(lEl);
    }

    this._readout = document.createElement("span");
    this._readout.className = "knob-readout mono";
    footer.appendChild(this._readout);

    if (this.endLabelLeft || this.endLabelRight) {
      const rEl = document.createElement("span");
      rEl.className = "knob-end";
      rEl.textContent = this.endLabelRight;
      footer.appendChild(rEl);
    }

    this.container.appendChild(footer);
  }

  _valueToDeg(val) {
    if (this.mode === "filter") {
      if (val === 31 || val === 32) return 0;
      if (val < 31) return -135 + (val / 31) * 135;
      return ((val - 32) / (this.max - 32)) * 135;
    }
    const norm = (val - this.min) / Math.max(1e-9, this.max - this.min);
    return -135 + norm * 270;
  }

  _bindEvents() {
    let startY = 0;
    let startVal = this.value;

    const onMove = (e) => {
      if (!this.isDragging) return;
      const dy = startY - e.clientY;
      const range = this.max - this.min;
      const sensitivity = e.shiftKey ? 480 : 140;
      const next = quantize(startVal + (dy / sensitivity) * range, this.step, this.min, this.max);
      if (next !== this.value) {
        this.value = next;
        this._render();
        this.onChange(this.value, false);
      }
    };

    const onUp = (e) => {
      if (!this.isDragging) return;
      this.isDragging = false;
      this.container.classList.remove("dragging");
      try {
        this._svg.releasePointerCapture(e.pointerId);
      } catch (_err) {
        // Ignore
      }
      this.onChange(this.value, true);
    };

    this._svg.addEventListener("pointerdown", (e) => {
      if (e.button !== 0) return;
      e.preventDefault();
      this.isDragging = true;
      this.container.classList.add("dragging");
      startY = e.clientY;
      startVal = this.value;
      try {
        this._svg.setPointerCapture(e.pointerId);
      } catch (_err) {
        // Ignore
      }
    });
    this._svg.addEventListener("pointermove", onMove);
    this._svg.addEventListener("pointerup", onUp);
    this._svg.addEventListener("pointercancel", onUp);

    this._svg.addEventListener(
      "wheel",
      (e) => {
        e.preventDefault();
        const range = this.max - this.min;
        const baseStep = Math.max(this.step, range / 48);
        const delta = (e.deltaY < 0 ? 1 : -1) * (e.shiftKey ? this.step : baseStep);
        const next = quantize(this.value + delta, this.step, this.min, this.max);
        if (next !== this.value) {
          this.value = next;
          this._render();
          this.onChange(this.value, true);
        }
      },
      { passive: false }
    );

    this._svg.addEventListener("dblclick", (e) => {
      e.preventDefault();
      this.value = this.defaultValue;
      this._render();
      this.onChange(this.value, true);
    });
  }

  _render() {
    const deg = this._valueToDeg(this.value);
    this._pointerGroup.setAttribute("transform", `rotate(${deg.toFixed(2)} 32 32)`);

    let arcPath = "";
    let arcStroke = this.accent;
    if (this.mode === "unipolar") {
      arcPath = describeArc(32, 32, 23.0, -135, deg);
    } else if (this.mode === "filter") {
      arcStroke = `url(#${this._fltGradId})`;
      if (this.value <= 30) {
        arcPath = describeArc(32, 32, 23.0, deg, 0);
      } else if (this.value >= 33) {
        arcPath = describeArc(32, 32, 23.0, 0, deg);
      }
    } else {
      arcPath = describeArc(32, 32, 23.0, 0, deg);
    }

    if (arcPath) {
      this._valArc.setAttribute("d", arcPath);
      this._valArc.setAttribute("stroke", arcStroke);
      this._valArc.style.display = "";
    } else {
      this._valArc.style.display = "none";
    }

    this._readout.textContent = this.formatValue(this.value);
  }

  setValue(val) {
    if (this.isDragging) return;
    const clamped = quantize(val, this.step, this.min, this.max);
    if (clamped !== this.value) {
      this.value = clamped;
      this._render();
    } else {
      this._readout.textContent = this.formatValue(this.value);
    }
  }

  getValue() {
    return this.value;
  }
}

export class HardwareFader {
  constructor(opts) {
    this.container = opts.container;
    this.orientation = opts.orientation || "vertical";
    this.min = opts.min ?? 0;
    this.max = opts.max ?? 65535;
    this.defaultValue = opts.defaultValue ?? 32768;
    this.step = opts.step ?? 1;
    this.accent = opts.accent || "#e588a8";
    this.centerDetent = opts.centerDetent !== undefined ? Boolean(opts.centerDetent) : true;
    this.ticks = opts.ticks ?? 9;
    this.showScale = Boolean(opts.showScale);
    this.scaleTop = opts.scaleTop || "";
    this.scaleMid = opts.scaleMid || "";
    this.scaleBot = opts.scaleBot || "";
    this.onChange = opts.onChange || (() => {});

    this.value = clamp(opts.value ?? this.defaultValue, this.min, this.max);
    this.isDragging = false;

    this._buildDom();
    this._bindEvents();
    this._render();
  }

  _buildDom() {
    this.container.innerHTML = "";
    const isVert = this.orientation === "vertical";

    const root = document.createElement("div");
    root.className = `hw-fader ${isVert ? "hw-fader-vert" : "hw-fader-horiz"}`;

    const buildTickBank = (sideClass) => {
      const bank = document.createElement("div");
      bank.className = `hw-fader-ticks ${sideClass}`;
      const count = Math.max(3, this.ticks);
      for (let i = 0; i < count; i++) {
        const t = document.createElement("span");
        const frac = i / (count - 1);
        const isCenter = this.centerDetent && Math.abs(frac - 0.5) < 0.001;
        const isEnd = i === 0 || i === count - 1;
        t.className = "hw-fader-tick" + (isCenter ? " center" : isEnd ? " major" : "");
        bank.appendChild(t);
      }
      return bank;
    };

    root.appendChild(buildTickBank("ticks-a"));
    root.appendChild(buildTickBank("ticks-b"));

    if (this.showScale && isVert) {
      const scaleEl = document.createElement("div");
      scaleEl.className = "hw-fader-scale mono";
      scaleEl.innerHTML = `<span>${this.scaleTop}</span><span>${this.scaleMid}</span><span>${this.scaleBot}</span>`;
      root.appendChild(scaleEl);
    }

    const track = document.createElement("div");
    track.className = "hw-fader-track";

    const fill = document.createElement("div");
    fill.className = "hw-fader-fill";
    fill.style.setProperty("--fader-accent", this.accent);
    track.appendChild(fill);

    const cap = document.createElement("div");
    cap.className = "hw-fader-cap";
    const groove = document.createElement("div");
    groove.className = "hw-fader-cap-line";
    cap.appendChild(groove);
    track.appendChild(cap);

    root.appendChild(track);
    this.container.appendChild(root);

    this._root = root;
    this._track = track;
    this._fill = fill;
    this._cap = cap;
  }

  _normFromEvent(e) {
    const rect = this._track.getBoundingClientRect();
    if (this.orientation === "vertical") {
      const pad = 11;
      const span = Math.max(1, rect.height - pad * 2);
      return clamp((rect.bottom - pad - e.clientY) / span, 0, 1);
    }
    const pad = 12;
    const span = Math.max(1, rect.width - pad * 2);
    return clamp((e.clientX - rect.left - pad) / span, 0, 1);
  }

  _bindEvents() {
    let anchorPos = 0;
    let anchorVal = this.value;

    const onMove = (e) => {
      if (!this.isDragging) return;
      const rect = this._track.getBoundingClientRect();
      const range = this.max - this.min;
      const isVert = this.orientation === "vertical";
      const trackSpan = Math.max(1, (isVert ? rect.height : rect.width) - 22);
      const deltaPx = isVert ? anchorPos - e.clientY : e.clientX - anchorPos;
      const scale = e.shiftKey ? 0.25 : 1.0;
      const next = quantize(anchorVal + (deltaPx / trackSpan) * range * scale, this.step, this.min, this.max);
      if (next !== this.value) {
        this.value = next;
        this._render();
        this.onChange(this.value, false);
      }
    };

    const onUp = (e) => {
      if (!this.isDragging) return;
      this.isDragging = false;
      this._root.classList.remove("dragging");
      try {
        this._root.releasePointerCapture(e.pointerId);
      } catch (_err) {
        // Ignore
      }
      this.onChange(this.value, true);
    };

    this._root.addEventListener("pointerdown", (e) => {
      if (e.button !== 0) return;
      e.preventDefault();
      this.isDragging = true;
      this._root.classList.add("dragging");

      if (!this._cap.contains(e.target) && !e.shiftKey) {
        const norm = this._normFromEvent(e);
        const jumped = quantize(this.min + norm * (this.max - this.min), this.step, this.min, this.max);
        if (jumped !== this.value) {
          this.value = jumped;
          this._render();
          this.onChange(this.value, false);
        }
      }

      anchorPos = this.orientation === "vertical" ? e.clientY : e.clientX;
      anchorVal = this.value;
      try {
        this._root.setPointerCapture(e.pointerId);
      } catch (_err) {
        // Ignore
      }
    });
    this._root.addEventListener("pointermove", onMove);
    this._root.addEventListener("pointerup", onUp);
    this._root.addEventListener("pointercancel", onUp);

    this._root.addEventListener(
      "wheel",
      (e) => {
        e.preventDefault();
        const range = this.max - this.min;
        const baseStep = Math.max(this.step, range / 50);
        const delta = (e.deltaY < 0 ? 1 : -1) * (e.shiftKey ? this.step : baseStep);
        const next = quantize(this.value + delta, this.step, this.min, this.max);
        if (next !== this.value) {
          this.value = next;
          this._render();
          this.onChange(this.value, true);
        }
      },
      { passive: false }
    );

    this._root.addEventListener("dblclick", (e) => {
      e.preventDefault();
      this.value = this.defaultValue;
      this._render();
      this.onChange(this.value, true);
    });
  }

  _render() {
    const norm = (this.value - this.min) / Math.max(1e-9, this.max - this.min);
    const pct = clamp(norm, 0, 1) * 100;

    if (this.orientation === "vertical") {
      this._cap.style.bottom = `calc(${pct.toFixed(2)}% - 10px)`;
      if (this.centerDetent) {
        const lo = Math.min(50, pct);
        const hi = Math.max(50, pct);
        this._fill.style.bottom = `${lo.toFixed(2)}%`;
        this._fill.style.height = `${(hi - lo).toFixed(2)}%`;
      } else {
        this._fill.style.bottom = "0%";
        this._fill.style.height = `${pct.toFixed(2)}%`;
      }
    } else {
      this._cap.style.left = `calc(${pct.toFixed(2)}% - 10px)`;
      if (this.centerDetent) {
        const lo = Math.min(50, pct);
        const hi = Math.max(50, pct);
        this._fill.style.left = `${lo.toFixed(2)}%`;
        this._fill.style.width = `${(hi - lo).toFixed(2)}%`;
      } else {
        this._fill.style.left = "0%";
        this._fill.style.width = `${pct.toFixed(2)}%`;
      }
    }
  }

  setValue(val) {
    if (this.isDragging) return;
    const clamped = quantize(val, this.step, this.min, this.max);
    if (clamped !== this.value) {
      this.value = clamped;
      this._render();
    }
  }

  getValue() {
    return this.value;
  }
}

let jogUid = 0;

export class JogWheel {
  constructor(opts) {
    this.container = opts.container;
    this.deckLabel = opts.deckLabel || "A";
    this.accent = opts.accent || "#e588a8";
    this.onScrub = opts.onScrub || (() => {});
    this.onScrubEnd = opts.onScrubEnd || (() => {});

    this.pos = 0;
    this.frames = 0;
    this.playing = false;
    this.loopEn = false;
    this.loaded = false;
    this.isDragging = false;
    this._uid = ++jogUid;

    this._buildDom();
    this._bindEvents();
    this._render();
  }

  _buildDom() {
    this.container.innerHTML = "";
    const wheel = document.createElement("div");
    wheel.className = "jog-wheel";
    wheel.style.setProperty("--jog-accent", this.accent);

    const svg = document.createElementNS(SVG_NS, "svg");
    svg.setAttribute("viewBox", "0 0 320 320");
    svg.classList.add("jog-svg");

    const defs = document.createElementNS(SVG_NS, "defs");
    const glow = document.createElementNS(SVG_NS, "filter");
    glow.setAttribute("id", `jog-cap-glow-${this._uid}`);
    glow.setAttribute("x", "-80%");
    glow.setAttribute("y", "-40%");
    glow.setAttribute("width", "260%");
    glow.setAttribute("height", "180%");
    const ds = document.createElementNS(SVG_NS, "feDropShadow");
    ds.setAttribute("dx", "0");
    ds.setAttribute("dy", "0");
    ds.setAttribute("stdDeviation", "2.6");
    ds.setAttribute("flood-color", this.accent);
    ds.setAttribute("flood-opacity", "0.85");
    glow.appendChild(ds);
    defs.appendChild(glow);
    svg.appendChild(defs);

    // 120 dense machined gear-tooth knurl grooves on outer rim
    const knurl = document.createElementNS(SVG_NS, "g");
    for (let i = 0; i < 120; i++) {
      const deg = i * 3;
      const rad = (deg * Math.PI) / 180;
      const studioLight = 0.08 + 0.14 * Math.max(0, Math.cos(rad));
      const isMajor = i % 10 === 0;
      const p0 = polarToXY(160, 160, isMajor ? 148.5 : 150.0, deg);
      const p1 = polarToXY(160, 160, 157.5, deg);
      const line = document.createElementNS(SVG_NS, "line");
      line.setAttribute("x1", p0.x.toFixed(2));
      line.setAttribute("y1", p0.y.toFixed(2));
      line.setAttribute("x2", p1.x.toFixed(2));
      line.setAttribute("y2", p1.y.toFixed(2));
      line.setAttribute("stroke", `rgba(255, 255, 255, ${(isMajor ? studioLight + 0.07 : studioLight).toFixed(3)})`);
      line.setAttribute("stroke-width", isMajor ? "1.35" : "0.95");
      knurl.appendChild(line);
    }
    svg.appendChild(knurl);

    // Micro-bevel hairline deck accent ring
    const rim = document.createElementNS(SVG_NS, "circle");
    rim.setAttribute("cx", "160");
    rim.setAttribute("cy", "160");
    rim.setAttribute("r", "143.5");
    rim.setAttribute("fill", "none");
    rim.setAttribute("stroke", this.accent);
    rim.setAttribute("stroke-opacity", "0.38");
    rim.setAttribute("stroke-width", "1.1");
    this._rim = rim;
    svg.appendChild(rim);

    // Subtle dark recessed bevel shadow ring
    const innerBevel = document.createElementNS(SVG_NS, "circle");
    innerBevel.setAttribute("cx", "160");
    innerBevel.setAttribute("cy", "160");
    innerBevel.setAttribute("r", "141.5");
    innerBevel.setAttribute("fill", "none");
    innerBevel.setAttribute("stroke", "rgba(0, 0, 0, 0.7)");
    innerBevel.setAttribute("stroke-width", "1.4");
    svg.appendChild(innerBevel);

    // Fine concentric machined lathe grooves on platter surface
    for (const r of [132, 118, 104, 90, 76, 62]) {
      const gRing = document.createElementNS(SVG_NS, "circle");
      gRing.setAttribute("cx", "160");
      gRing.setAttribute("cy", "160");
      gRing.setAttribute("r", String(r));
      gRing.setAttribute("fill", "none");
      gRing.setAttribute("stroke", "rgba(255, 255, 255, 0.036)");
      gRing.setAttribute("stroke-width", "0.85");
      svg.appendChild(gRing);
    }

    // Inner knurled border around recessed center hub
    const hubKnurl = document.createElementNS(SVG_NS, "circle");
    hubKnurl.setAttribute("cx", "160");
    hubKnurl.setAttribute("cy", "160");
    hubKnurl.setAttribute("r", "50.5");
    hubKnurl.setAttribute("fill", "none");
    hubKnurl.setAttribute("stroke", "rgba(255, 255, 255, 0.14)");
    hubKnurl.setAttribute("stroke-width", "2.4");
    hubKnurl.setAttribute("stroke-dasharray", "1.4 3.0");
    svg.appendChild(hubKnurl);

    // Rotating rim capsule marker (replaces clock-hand needle)
    const rotor = document.createElementNS(SVG_NS, "g");
    rotor.classList.add("jog-rotor");

    const capsule = document.createElementNS(SVG_NS, "rect");
    capsule.setAttribute("x", "158.4");
    capsule.setAttribute("y", "21");
    capsule.setAttribute("width", "3.2");
    capsule.setAttribute("height", "18");
    capsule.setAttribute("rx", "1.6");
    capsule.setAttribute("fill", "#f1f5f9");
    capsule.setAttribute("filter", `url(#jog-cap-glow-${this._uid})`);
    rotor.appendChild(capsule);

    const accentCore = document.createElementNS(SVG_NS, "rect");
    accentCore.setAttribute("x", "159.1");
    accentCore.setAttribute("y", "23");
    accentCore.setAttribute("width", "1.8");
    accentCore.setAttribute("height", "7");
    accentCore.setAttribute("rx", "0.9");
    accentCore.setAttribute("fill", this.accent);
    rotor.appendChild(accentCore);

    this._rotor = rotor;
    svg.appendChild(rotor);
    wheel.appendChild(svg);

    // Deep recessed inner center hub displaying ONLY clean A or B
    const hub = document.createElement("div");
    hub.className = "jog-hub";
    hub.innerHTML = `<span class="jog-hub-deck">${this.deckLabel}</span>`;
    wheel.appendChild(hub);

    this._wheel = wheel;
    this.container.appendChild(wheel);
  }

  _pointerAngle(e) {
    const rect = this._wheel.getBoundingClientRect();
    const cx = rect.left + rect.width * 0.5;
    const cy = rect.top + rect.height * 0.5;
    return Math.atan2(e.clientY - cy, e.clientX - cx);
  }

  _bindEvents() {
    let prevAngle = 0;

    const onMove = (e) => {
      if (!this.isDragging || !this.loaded || this.frames <= 1) return;
      const cur = this._pointerAngle(e);
      let dAngle = cur - prevAngle;
      if (dAngle > Math.PI) dAngle -= 2 * Math.PI;
      if (dAngle < -Math.PI) dAngle += 2 * Math.PI;
      prevAngle = cur;

      const dFrames = Math.round((dAngle / (2 * Math.PI)) * FRAMES_PER_REV);
      if (dFrames !== 0) {
        this.pos = clamp(this.pos + dFrames, 0, this.frames - 1);
        this._render();
        this.onScrub(this.pos);
      }
    };

    const onUp = (e) => {
      if (!this.isDragging) return;
      this.isDragging = false;
      this._wheel.classList.remove("dragging");
      try {
        this._wheel.releasePointerCapture(e.pointerId);
      } catch (_err) {
        // Ignore
      }
      if (this.loaded && this.frames > 0) {
        this.onScrubEnd(this.pos);
      }
    };

    this._wheel.addEventListener("pointerdown", (e) => {
      if (e.button !== 0 || !this.loaded || this.frames <= 1) return;
      e.preventDefault();
      this.isDragging = true;
      this._wheel.classList.add("dragging");
      prevAngle = this._pointerAngle(e);
      try {
        this._wheel.setPointerCapture(e.pointerId);
      } catch (_err) {
        // Ignore
      }
    });
    this._wheel.addEventListener("pointermove", onMove);
    this._wheel.addEventListener("pointerup", onUp);
    this._wheel.addEventListener("pointercancel", onUp);
  }

  _render() {
    const angleDeg = (((this.pos / SAMPLE_RATE) * (33.3333 / 60) * 360) % 360 + 360) % 360;
    this._rotor.setAttribute("transform", `rotate(${angleDeg.toFixed(2)} 160 160)`);
    this._wheel.classList.toggle("playing", Boolean(this.playing));
    this._rim.setAttribute("stroke-opacity", this.playing ? "0.78" : this.loaded ? "0.38" : "0.20");
  }

  update({ pos, frames, playing, loopEn, loaded }) {
    if (!this.isDragging) {
      this.pos = pos || 0;
    }
    this.frames = frames || 0;
    this.playing = Boolean(playing);
    this.loopEn = Boolean(loopEn);
    this.loaded = Boolean(loaded);
    this._render();
  }
}
