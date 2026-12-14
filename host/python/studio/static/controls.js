/**
 * Velvet Matte Studio Hardware Controls for TangDeck Studio (Zero native range sliders)
 *  - RotaryKnob: Smooth 3D cylindrical matte-black cap with hover/drag floating readout,
 *    quiet MIN/MAX end labels, and continuous pastel filter arc
 *  - HardwareFader: Dual-flank calibrated ticks with soft pastel slot glow & sculpted cap
 *  - JogWheel: Sculptural 3D knurled bezel, silky conic brushed satin face,
 *    recessed matte center hub (A/B), and soft-glowing rim capsule marker (33.333 RPM)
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
    this.accent = opts.accent || "#e8a0bc";
    this.hpfAccent = opts.hpfAccent || "#fdba74";
    this.mode = opts.mode || "bipolar"; // "bipolar" | "unipolar" | "filter"
    this.size = opts.size || (this.mode === "filter" ? 46 : 44);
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

    const wrap = document.createElement("div");
    wrap.className = "knob-wrap";

    this._tooltip = document.createElement("div");
    this._tooltip.className = "knob-tooltip mono";
    wrap.appendChild(this._tooltip);

    const svg = document.createElementNS(SVG_NS, "svg");
    svg.setAttribute("viewBox", "0 0 64 64");
    svg.setAttribute("width", String(this.size));
    svg.setAttribute("height", String(this.size));
    svg.classList.add("knob-svg");

    const defs = document.createElementNS(SVG_NS, "defs");

    // Smooth cylindrical matte top bevel gradient
    const capGrad = document.createElementNS(SVG_NS, "radialGradient");
    capGrad.setAttribute("id", `knob-cap-${this._uid}`);
    capGrad.setAttribute("cx", "38%");
    capGrad.setAttribute("cy", "28%");
    capGrad.setAttribute("r", "74%");
    const c1 = document.createElementNS(SVG_NS, "stop");
    c1.setAttribute("offset", "0%");
    c1.setAttribute("stop-color", "#2d3038");
    const c2 = document.createElementNS(SVG_NS, "stop");
    c2.setAttribute("offset", "64%");
    c2.setAttribute("stop-color", "#1a1c21");
    const c3 = document.createElementNS(SVG_NS, "stop");
    c3.setAttribute("offset", "100%");
    c3.setAttribute("stop-color", "#121418");
    capGrad.append(c1, c2, c3);
    defs.appendChild(capGrad);

    // Soft studio drop shadow
    const shadowFilter = document.createElementNS(SVG_NS, "filter");
    shadowFilter.setAttribute("id", `knob-sh-${this._uid}`);
    shadowFilter.setAttribute("x", "-30%");
    shadowFilter.setAttribute("y", "-30%");
    shadowFilter.setAttribute("width", "160%");
    shadowFilter.setAttribute("height", "160%");
    const drop = document.createElementNS(SVG_NS, "feDropShadow");
    drop.setAttribute("dx", "0");
    drop.setAttribute("dy", "3.0");
    drop.setAttribute("stdDeviation", "2.5");
    drop.setAttribute("flood-color", "#000000");
    drop.setAttribute("flood-opacity", "0.68");
    shadowFilter.appendChild(drop);
    defs.appendChild(shadowFilter);

    // Continuous pastel filter gradient: soft cyan -> cool lavender -> soft rose -> warm peach
    const fltGradId = `flt-grad-${this._uid}`;
    if (this.mode === "filter") {
      const fltGrad = document.createElementNS(SVG_NS, "linearGradient");
      fltGrad.setAttribute("id", fltGradId);
      fltGrad.setAttribute("x1", "0%");
      fltGrad.setAttribute("y1", "55%");
      fltGrad.setAttribute("x2", "100%");
      fltGrad.setAttribute("y2", "45%");
      const stops = [
        ["0%", "#7dd3fc"],
        ["38%", "#c4b5fd"],
        ["62%", "#e8a0bc"],
        ["100%", "#fdba74"],
      ];
      for (const [off, col] of stops) {
        const s = document.createElementNS(SVG_NS, "stop");
        s.setAttribute("offset", off);
        s.setAttribute("stop-color", col);
        fltGrad.appendChild(s);
      }
      defs.appendChild(fltGrad);
    }
    this._fltGradId = fltGradId;

    svg.appendChild(defs);

    // 11 refined radial ticks from -135 to +135 deg
    const ticksGroup = document.createElementNS(SVG_NS, "g");
    for (let i = 0; i <= 10; i++) {
      const deg = -135 + (i / 10) * 270;
      const isCenter = i === 5;
      const rIn = isCenter ? 25.4 : 26.2;
      const rOut = 29.2;
      const p0 = polarToXY(32, 32, rIn, deg);
      const p1 = polarToXY(32, 32, rOut, deg);
      const line = document.createElementNS(SVG_NS, "line");
      line.setAttribute("x1", p0.x.toFixed(2));
      line.setAttribute("y1", p0.y.toFixed(2));
      line.setAttribute("x2", p1.x.toFixed(2));
      line.setAttribute("y2", p1.y.toFixed(2));
      line.setAttribute(
        "stroke",
        isCenter ? "rgba(216, 221, 230, 0.45)" : "rgba(156, 163, 175, 0.22)"
      );
      line.setAttribute("stroke-width", isCenter ? "1.35" : "1.0");
      line.setAttribute("stroke-linecap", "round");
      ticksGroup.appendChild(line);
    }
    svg.appendChild(ticksGroup);

    // Arc track (continuous soft pastel for filter, recessed dark track otherwise)
    const bgArc = document.createElementNS(SVG_NS, "path");
    bgArc.setAttribute("d", describeArc(32, 32, 23.0, -135, 135));
    bgArc.setAttribute("fill", "none");
    if (this.mode === "filter") {
      bgArc.setAttribute("stroke", `url(#${this._fltGradId})`);
      bgArc.setAttribute("stroke-opacity", "0.22");
    } else {
      bgArc.setAttribute("stroke", "rgba(255, 255, 255, 0.055)");
    }
    bgArc.setAttribute("stroke-width", "2.2");
    bgArc.setAttribute("stroke-linecap", "round");
    svg.appendChild(bgArc);

    // Dynamic active arc
    this._valArc = document.createElementNS(SVG_NS, "path");
    this._valArc.setAttribute("fill", "none");
    this._valArc.setAttribute("stroke-width", "2.4");
    this._valArc.setAttribute("stroke-linecap", "round");
    svg.appendChild(this._valArc);

    // Smooth 3D cylindrical matte cap with cast shadow (no jagged knurl ring)
    const capGroup = document.createElementNS(SVG_NS, "g");
    capGroup.setAttribute("filter", `url(#knob-sh-${this._uid})`);

    const skirt = document.createElementNS(SVG_NS, "circle");
    skirt.setAttribute("cx", "32");
    skirt.setAttribute("cy", "32");
    skirt.setAttribute("r", "17.8");
    skirt.setAttribute("fill", "#101216");
    skirt.setAttribute("stroke", "rgba(0, 0, 0, 0.7)");
    skirt.setAttribute("stroke-width", "0.8");
    capGroup.appendChild(skirt);

    const topFace = document.createElementNS(SVG_NS, "circle");
    topFace.setAttribute("cx", "32");
    topFace.setAttribute("cy", "31.5");
    topFace.setAttribute("r", "15.8");
    topFace.setAttribute("fill", `url(#knob-cap-${this._uid})`);
    topFace.setAttribute("stroke", "rgba(255, 255, 255, 0.08)");
    topFace.setAttribute("stroke-width", "0.75");
    capGroup.appendChild(topFace);

    svg.appendChild(capGroup);

    // Clean soft-white radial pointer tick
    this._pointerGroup = document.createElementNS(SVG_NS, "g");
    const ptr = document.createElementNS(SVG_NS, "line");
    ptr.setAttribute("x1", "32");
    ptr.setAttribute("y1", "25");
    ptr.setAttribute("x2", "32");
    ptr.setAttribute("y2", "16.8");
    ptr.setAttribute("stroke", "#d8dde6");
    ptr.setAttribute("stroke-width", "2.0");
    ptr.setAttribute("stroke-linecap", "round");
    this._pointerGroup.appendChild(ptr);
    svg.appendChild(this._pointerGroup);

    this._svg = svg;
    wrap.appendChild(svg);
    this.container.appendChild(wrap);

    if (this.endLabelLeft || this.endLabelRight) {
      const ends = document.createElement("div");
      ends.className = "knob-ends";
      const lEl = document.createElement("span");
      lEl.className = "knob-end";
      lEl.textContent = this.endLabelLeft;
      const rEl = document.createElement("span");
      rEl.className = "knob-end";
      rEl.textContent = this.endLabelRight;
      ends.append(lEl, rEl);
      this.container.appendChild(ends);
    }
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
    let arcOpacity = "0.72";
    if (this.mode === "unipolar") {
      arcPath = describeArc(32, 32, 23.0, -135, deg);
      arcStroke = this.accent || "#9ca3af";
      arcOpacity = "0.62";
    } else if (this.mode === "filter") {
      arcStroke = `url(#${this._fltGradId})`;
      arcOpacity = "0.92";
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
      this._valArc.setAttribute("stroke-opacity", arcOpacity);
      this._valArc.style.display = "";
    } else {
      this._valArc.style.display = "none";
    }

    this._tooltip.textContent = this.formatValue(this.value);
  }

  setValue(val) {
    if (this.isDragging) return;
    const clamped = quantize(val, this.step, this.min, this.max);
    if (clamped !== this.value) {
      this.value = clamped;
      this._render();
    } else {
      this._tooltip.textContent = this.formatValue(this.value);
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
    this.accent = opts.accent || "#e8a0bc";
    this.pastelTrack = Boolean(opts.pastelTrack);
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
    track.className = "hw-fader-track" + (this.pastelTrack ? " pastel-slot" : "");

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
      this._cap.style.bottom = `calc(${pct.toFixed(2)}% - 9px)`;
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
      this._cap.style.left = `calc(${pct.toFixed(2)}% - 9px)`;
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
    this.accent = opts.accent || "#e8a0bc";
    this.pillColor = opts.pillColor || (this.deckLabel === "A" ? "#f2cddb" : "#d4e6fc");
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

    // Silky brushed satin-metal platter face inside the 3D knurled bezel
    const face = document.createElement("div");
    face.className = "jog-face";
    wheel.appendChild(face);

    const svg = document.createElementNS(SVG_NS, "svg");
    svg.setAttribute("viewBox", "0 0 360 360");
    svg.classList.add("jog-svg");

    const defs = document.createElementNS(SVG_NS, "defs");

    // Soft pastel glow for rim capsule marker
    const glow = document.createElementNS(SVG_NS, "filter");
    glow.setAttribute("id", `jog-pill-glow-${this._uid}`);
    glow.setAttribute("x", "-140%");
    glow.setAttribute("y", "-60%");
    glow.setAttribute("width", "380%");
    glow.setAttribute("height", "220%");
    const ds = document.createElementNS(SVG_NS, "feDropShadow");
    ds.setAttribute("dx", "0");
    ds.setAttribute("dy", "0");
    ds.setAttribute("stdDeviation", "3.2");
    ds.setAttribute("flood-color", this.accent);
    ds.setAttribute("flood-opacity", "0.75");
    glow.appendChild(ds);
    defs.appendChild(glow);

    // Sculpted bezel gradient
    const bezelGrad = document.createElementNS(SVG_NS, "linearGradient");
    bezelGrad.setAttribute("id", `jog-bezel-${this._uid}`);
    bezelGrad.setAttribute("x1", "18%");
    bezelGrad.setAttribute("y1", "10%");
    bezelGrad.setAttribute("x2", "82%");
    bezelGrad.setAttribute("y2", "90%");
    const bg1 = document.createElementNS(SVG_NS, "stop");
    bg1.setAttribute("offset", "0%");
    bg1.setAttribute("stop-color", "#2d3038");
    const bg2 = document.createElementNS(SVG_NS, "stop");
    bg2.setAttribute("offset", "55%");
    bg2.setAttribute("stop-color", "#17191e");
    const bg3 = document.createElementNS(SVG_NS, "stop");
    bg3.setAttribute("offset", "100%");
    bg3.setAttribute("stop-color", "#0f1014");
    bezelGrad.append(bg1, bg2, bg3);
    defs.appendChild(bezelGrad);

    svg.appendChild(defs);

    // Thicker 3D sculptural outer bezel collar (~15px)
    const bezelBase = document.createElementNS(SVG_NS, "circle");
    bezelBase.setAttribute("cx", "180");
    bezelBase.setAttribute("cy", "180");
    bezelBase.setAttribute("r", "170");
    bezelBase.setAttribute("fill", "none");
    bezelBase.setAttribute("stroke", `url(#jog-bezel-${this._uid})`);
    bezelBase.setAttribute("stroke-width", "16");
    svg.appendChild(bezelBase);

    // 144 top-down studio-shaded radial knurl teeth on the 15px outer bezel
    const knurl = document.createElementNS(SVG_NS, "g");
    for (let i = 0; i < 144; i++) {
      const deg = i * 2.5;
      const rad = ((deg - 35) * Math.PI) / 180;
      const light = 0.04 + 0.14 * Math.max(0, Math.cos(rad));
      const p0 = polarToXY(180, 180, 163.2, deg);
      const p1 = polarToXY(180, 180, 177.2, deg);
      const line = document.createElementNS(SVG_NS, "line");
      line.setAttribute("x1", p0.x.toFixed(2));
      line.setAttribute("y1", p0.y.toFixed(2));
      line.setAttribute("x2", p1.x.toFixed(2));
      line.setAttribute("y2", p1.y.toFixed(2));
      line.setAttribute("stroke", `rgba(255, 255, 255, ${light.toFixed(3)})`);
      line.setAttribute("stroke-width", "0.9");
      knurl.appendChild(line);
    }
    svg.appendChild(knurl);

    // Inner beveled step separating sculptural bezel from satin platter face
    const stepShadow = document.createElementNS(SVG_NS, "circle");
    stepShadow.setAttribute("cx", "180");
    stepShadow.setAttribute("cy", "180");
    stepShadow.setAttribute("r", "161.2");
    stepShadow.setAttribute("fill", "none");
    stepShadow.setAttribute("stroke", "rgba(0, 0, 0, 0.72)");
    stepShadow.setAttribute("stroke-width", "1.6");
    svg.appendChild(stepShadow);

    // Single razor-thin hairline micro-rim accent (no concentric grooves)
    const rim = document.createElementNS(SVG_NS, "circle");
    rim.setAttribute("cx", "180");
    rim.setAttribute("cy", "180");
    rim.setAttribute("r", "158.8");
    rim.setAttribute("fill", "none");
    rim.setAttribute("stroke", this.accent);
    rim.setAttribute("stroke-opacity", "0.28");
    rim.setAttribute("stroke-width", "0.95");
    this._rim = rim;
    svg.appendChild(rim);

    // Subtle radial tick ring around recessed center hub collar
    const collarTicks = document.createElementNS(SVG_NS, "g");
    for (let i = 0; i < 48; i++) {
      const deg = i * 7.5;
      const isQuad = i % 12 === 0;
      const p0 = polarToXY(180, 180, isQuad ? 51.5 : 52.4, deg);
      const p1 = polarToXY(180, 180, 55.2, deg);
      const line = document.createElementNS(SVG_NS, "line");
      line.setAttribute("x1", p0.x.toFixed(2));
      line.setAttribute("y1", p0.y.toFixed(2));
      line.setAttribute("x2", p1.x.toFixed(2));
      line.setAttribute("y2", p1.y.toFixed(2));
      line.setAttribute("stroke", isQuad ? "rgba(255, 255, 255, 0.22)" : "rgba(255, 255, 255, 0.08)");
      line.setAttribute("stroke-width", isQuad ? "1.1" : "0.75");
      collarTicks.appendChild(line);
    }
    svg.appendChild(collarTicks);

    // Sleek soft-glowing pill/capsule position marker near outer brushed edge
    const rotor = document.createElementNS(SVG_NS, "g");
    rotor.classList.add("jog-rotor");

    const capsule = document.createElementNS(SVG_NS, "rect");
    capsule.setAttribute("x", "178");
    capsule.setAttribute("y", "28");
    capsule.setAttribute("width", "4");
    capsule.setAttribute("height", "19");
    capsule.setAttribute("rx", "2");
    capsule.setAttribute("fill", this.pillColor);
    capsule.setAttribute("filter", `url(#jog-pill-glow-${this._uid})`);
    rotor.appendChild(capsule);

    this._rotor = rotor;
    svg.appendChild(rotor);
    wheel.appendChild(svg);

    // Deep recessed matte center hub displaying understated pastel A / B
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
    this._rotor.setAttribute("transform", `rotate(${angleDeg.toFixed(2)} 180 180)`);
    this._wheel.classList.toggle("playing", Boolean(this.playing));
    this._rim.setAttribute("stroke-opacity", this.playing ? "0.55" : this.loaded ? "0.28" : "0.18");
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
