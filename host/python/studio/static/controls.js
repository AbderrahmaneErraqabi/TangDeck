/**
 * Custom Tactile Hardware Controls for TangDeck Studio (Zero native range sliders)
 *  - RotaryKnob: SVG knurled rotary encoder with bipolar / unipolar / filter arcs
 *  - HardwareFader: Vertical & horizontal machined slot faders with center detent
 *  - JogWheel: Brushed-metal anodized platter with 33.3 RPM rotor & scratch/scrub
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
    this.accent = opts.accent || "#f472b6";
    this.hpfAccent = opts.hpfAccent || "#f59e0b";
    this.mode = opts.mode || "bipolar"; // "bipolar" | "unipolar" | "filter"
    this.size = opts.size || 44;
    this.label = opts.label || "";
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
    const grad = document.createElementNS(SVG_NS, "radialGradient");
    grad.setAttribute("id", `knob-cap-${this._uid}`);
    grad.setAttribute("cx", "38%");
    grad.setAttribute("cy", "32%");
    grad.setAttribute("r", "68%");

    const s1 = document.createElementNS(SVG_NS, "stop");
    s1.setAttribute("offset", "0%");
    s1.setAttribute("stop-color", "#363b45");
    const s2 = document.createElementNS(SVG_NS, "stop");
    s2.setAttribute("offset", "72%");
    s2.setAttribute("stop-color", "#1d2026");
    const s3 = document.createElementNS(SVG_NS, "stop");
    s3.setAttribute("offset", "100%");
    s3.setAttribute("stop-color", "#121418");
    grad.append(s1, s2, s3);
    defs.appendChild(grad);
    svg.appendChild(defs);

    // 21 outer tick marks (-135 to +135 deg)
    const ticksGroup = document.createElementNS(SVG_NS, "g");
    for (let i = 0; i <= 20; i++) {
      const deg = -135 + (i / 20) * 270;
      const isCenter = i === 10;
      const isMajor = i % 5 === 0;
      const rIn = isCenter ? 24.5 : isMajor ? 25.2 : 26.2;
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
        isCenter ? "rgba(241, 245, 249, 0.55)" : isMajor ? "rgba(148, 163, 184, 0.36)" : "rgba(148, 163, 184, 0.18)"
      );
      line.setAttribute("stroke-width", isCenter ? "1.6" : "1.1");
      line.setAttribute("stroke-linecap", "round");
      ticksGroup.appendChild(line);
    }
    svg.appendChild(ticksGroup);

    // Background arc track
    const bgArc = document.createElementNS(SVG_NS, "path");
    bgArc.setAttribute("d", describeArc(32, 32, 22.5, -135, 135));
    bgArc.setAttribute("fill", "none");
    bgArc.setAttribute("stroke", "rgba(255, 255, 255, 0.08)");
    bgArc.setAttribute("stroke-width", "2.6");
    bgArc.setAttribute("stroke-linecap", "round");
    svg.appendChild(bgArc);

    // Dynamic value arc
    this._valArc = document.createElementNS(SVG_NS, "path");
    this._valArc.setAttribute("fill", "none");
    this._valArc.setAttribute("stroke-width", "2.8");
    this._valArc.setAttribute("stroke-linecap", "round");
    svg.appendChild(this._valArc);

    // Shadow ring under cap
    const shadowCircle = document.createElementNS(SVG_NS, "circle");
    shadowCircle.setAttribute("cx", "32");
    shadowCircle.setAttribute("cy", "33.5");
    shadowCircle.setAttribute("r", "17.5");
    shadowCircle.setAttribute("fill", "rgba(0, 0, 0, 0.6)");
    svg.appendChild(shadowCircle);

    // Machined cap
    const cap = document.createElementNS(SVG_NS, "circle");
    cap.setAttribute("cx", "32");
    cap.setAttribute("cy", "32");
    cap.setAttribute("r", "17");
    cap.setAttribute("fill", `url(#knob-cap-${this._uid})`);
    cap.setAttribute("stroke", "#434956");
    cap.setAttribute("stroke-width", "1.1");
    svg.appendChild(cap);

    // Subtle inner bevel ring
    const bevel = document.createElementNS(SVG_NS, "circle");
    bevel.setAttribute("cx", "32");
    bevel.setAttribute("cy", "32");
    bevel.setAttribute("r", "14.5");
    bevel.setAttribute("fill", "none");
    bevel.setAttribute("stroke", "rgba(255, 255, 255, 0.06)");
    bevel.setAttribute("stroke-width", "0.8");
    svg.appendChild(bevel);

    // Pointer group rotated to exact angle
    this._pointerGroup = document.createElementNS(SVG_NS, "g");
    const ptr = document.createElementNS(SVG_NS, "line");
    ptr.setAttribute("x1", "32");
    ptr.setAttribute("y1", "32");
    ptr.setAttribute("x2", "32");
    ptr.setAttribute("y2", "17.5");
    ptr.setAttribute("stroke", "#f1f5f9");
    ptr.setAttribute("stroke-width", "2.3");
    ptr.setAttribute("stroke-linecap", "round");
    this._pointerGroup.appendChild(ptr);
    svg.appendChild(this._pointerGroup);

    this._svg = svg;
    this.container.appendChild(svg);

    this._readout = document.createElement("div");
    this._readout.className = "knob-readout mono";
    this.container.appendChild(this._readout);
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
        // Ignore if not captured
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
    let arcColor = this.accent;
    if (this.mode === "unipolar") {
      arcPath = describeArc(32, 32, 22.5, -135, deg);
    } else if (this.mode === "filter") {
      if (this.value <= 30) {
        arcColor = this.accent;
        arcPath = describeArc(32, 32, 22.5, deg, 0);
      } else if (this.value >= 33) {
        arcColor = this.hpfAccent;
        arcPath = describeArc(32, 32, 22.5, 0, deg);
      }
    } else {
      arcPath = describeArc(32, 32, 22.5, 0, deg);
    }

    if (arcPath) {
      this._valArc.setAttribute("d", arcPath);
      this._valArc.setAttribute("stroke", arcColor);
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
    this.orientation = opts.orientation || "vertical"; // "vertical" | "horizontal"
    this.min = opts.min ?? 0;
    this.max = opts.max ?? 65535;
    this.defaultValue = opts.defaultValue ?? 32768;
    this.step = opts.step ?? 1;
    this.accent = opts.accent || "#f472b6";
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

    const ticksEl = document.createElement("div");
    ticksEl.className = "hw-fader-ticks";
    const count = Math.max(3, this.ticks);
    for (let i = 0; i < count; i++) {
      const t = document.createElement("span");
      const frac = i / (count - 1);
      const isCenter = this.centerDetent && Math.abs(frac - 0.5) < 0.001;
      t.className = "hw-fader-tick" + (isCenter ? " center" : "");
      ticksEl.appendChild(t);
    }
    root.appendChild(ticksEl);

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
    fill.style.background = this.accent;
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
      const rel = clamp((rect.bottom - pad - e.clientY) / span, 0, 1);
      return rel;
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

      // Clicking the track jumps directly; grabbing the cap drags from current value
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
      this._cap.style.bottom = `calc(${pct.toFixed(2)}% - 11px)`;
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
      this._cap.style.left = `calc(${pct.toFixed(2)}% - 12px)`;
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

export class JogWheel {
  constructor(opts) {
    this.container = opts.container;
    this.deckLabel = opts.deckLabel || "A";
    this.accent = opts.accent || "#f472b6";
    this.onScrub = opts.onScrub || (() => {});
    this.onScrubEnd = opts.onScrubEnd || (() => {});

    this.pos = 0;
    this.frames = 0;
    this.playing = false;
    this.loopEn = false;
    this.loaded = false;
    this.isDragging = false;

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
    svg.setAttribute("viewBox", "0 0 220 220");
    svg.classList.add("jog-svg");

    // 72 knurled edge notches
    const knurl = document.createElementNS(SVG_NS, "g");
    for (let i = 0; i < 72; i++) {
      const deg = i * 5;
      const p0 = polarToXY(110, 110, 102, deg);
      const p1 = polarToXY(110, 110, 108, deg);
      const line = document.createElementNS(SVG_NS, "line");
      line.setAttribute("x1", p0.x.toFixed(2));
      line.setAttribute("y1", p0.y.toFixed(2));
      line.setAttribute("x2", p1.x.toFixed(2));
      line.setAttribute("y2", p1.y.toFixed(2));
      line.setAttribute("stroke", i % 6 === 0 ? "rgba(255,255,255,0.22)" : "rgba(255,255,255,0.09)");
      line.setAttribute("stroke-width", i % 6 === 0 ? "1.6" : "1.1");
      knurl.appendChild(line);
    }
    svg.appendChild(knurl);

    // Hairline accent rim
    const rim = document.createElementNS(SVG_NS, "circle");
    rim.setAttribute("cx", "110");
    rim.setAttribute("cy", "110");
    rim.setAttribute("r", "97.5");
    rim.setAttribute("fill", "none");
    rim.setAttribute("stroke", this.accent);
    rim.setAttribute("stroke-opacity", "0.42");
    rim.setAttribute("stroke-width", "1.4");
    this._rim = rim;
    svg.appendChild(rim);

    // Concentric machined platter grooves
    for (const r of [88, 76, 64, 52]) {
      const gRing = document.createElementNS(SVG_NS, "circle");
      gRing.setAttribute("cx", "110");
      gRing.setAttribute("cy", "110");
      gRing.setAttribute("r", String(r));
      gRing.setAttribute("fill", "none");
      gRing.setAttribute("stroke", "rgba(255,255,255,0.045)");
      gRing.setAttribute("stroke-width", "0.9");
      svg.appendChild(gRing);
    }

    // Rotating platter needle + rim marker
    const rotor = document.createElementNS(SVG_NS, "g");
    rotor.classList.add("jog-rotor");

    const needle = document.createElementNS(SVG_NS, "line");
    needle.setAttribute("x1", "110");
    needle.setAttribute("y1", "68");
    needle.setAttribute("x2", "110");
    needle.setAttribute("y2", "20");
    needle.setAttribute("stroke", "#f1f5f9");
    needle.setAttribute("stroke-width", "2.4");
    needle.setAttribute("stroke-linecap", "round");
    rotor.appendChild(needle);

    const tipDot = document.createElementNS(SVG_NS, "circle");
    tipDot.setAttribute("cx", "110");
    tipDot.setAttribute("cy", "18");
    tipDot.setAttribute("r", "3.6");
    tipDot.setAttribute("fill", this.accent);
    rotor.appendChild(tipDot);

    const oppMark = document.createElementNS(SVG_NS, "line");
    oppMark.setAttribute("x1", "110");
    oppMark.setAttribute("y1", "152");
    oppMark.setAttribute("x2", "110");
    oppMark.setAttribute("y2", "188");
    oppMark.setAttribute("stroke", "rgba(255,255,255,0.18)");
    oppMark.setAttribute("stroke-width", "1.5");
    oppMark.setAttribute("stroke-linecap", "round");
    rotor.appendChild(oppMark);

    this._rotor = rotor;
    svg.appendChild(rotor);
    wheel.appendChild(svg);

    // Center recessed OLED hub
    const hub = document.createElement("div");
    hub.className = "jog-hub";
    hub.innerHTML = `
      <div class="jog-hub-deck">${this.deckLabel}</div>
      <div class="jog-hub-state mono">IDLE</div>
      <div class="jog-hub-time mono">00:00.0</div>
    `;
    wheel.appendChild(hub);

    this._wheel = wheel;
    this._hubState = hub.querySelector(".jog-hub-state");
    this._hubTime = hub.querySelector(".jog-hub-time");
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
    this._rotor.setAttribute("transform", `rotate(${angleDeg.toFixed(2)} 110 110)`);
    this._wheel.classList.toggle("playing", Boolean(this.playing));
    this._rim.setAttribute("stroke-opacity", this.playing ? "0.92" : this.loaded ? "0.45" : "0.22");

    if (!this.loaded) {
      this._hubState.textContent = "EMPTY";
    } else if (this.isDragging) {
      this._hubState.textContent = "SCRUB";
    } else if (this.loopEn) {
      this._hubState.textContent = this.playing ? "LOOP" : "HOLD";
    } else {
      this._hubState.textContent = this.playing ? "PLAY" : "CUE";
    }

    const s = Math.max(0, this.pos / SAMPLE_RATE);
    const m = Math.floor(s / 60);
    const r = (s - m * 60).toFixed(1).padStart(4, "0");
    this._hubTime.textContent = `${String(m).padStart(2, "0")}:${r}`;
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
