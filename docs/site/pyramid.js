// Archify's pyramid, drawn the way the app draws it (ArchifyPyramid in Look.swift).

/** One color as light falls on it: top, left and right. */
export const TONES = {
  blue: ["#8fd8ff", "#3e9bff", "#1e5fe0"],
  teal: ["#a4f2dc", "#35c7a6", "#14856f"],
  amber: ["#ffdda6", "#ffa347", "#d06a1b"],
  violet: ["#cfc4ff", "#8e7bff", "#5743cc"],
  rose: ["#ffc9d2", "#f7748d", "#be3f5e"],
  sky: ["#e2f6ff", "#9ddcff", "#5fb4ea"],
  slate: ["#ccd6e8", "#8d9ab6", "#5b6886"],
};
const GLASS = {
  dark: ["rgba(221,235,255,.55)", "rgba(127,166,221,.38)"],
  light: ["rgba(187,214,248,.9)", "rgba(109,159,227,.75)"],
};

const reduced = matchMedia("(prefers-reduced-motion: reduce)");
const isDark = () => document.documentElement.dataset.theme === "dark";
const clamp = (n) => Math.min(Math.max(n, 0), 1);

/** A color with its alpha scaled, for hex and rgba() values. */
function fade(color, alpha) {
  if (color[0] !== "#") return color;
  const n = parseInt(color.slice(1), 16);
  return `rgba(${n >> 16},${(n >> 8) & 255},${n & 255},${alpha})`;
}

/**
 * A pyramid in a canvas. Layers go from the bottom up, each as thick as its
 * share: { tone, share, color } where color 0 is clear glass and 1 is full.
 */
export class Pyramid {
  constructor(canvas, { layers, spread = 1, glow = true }) {
    this.canvas = canvas;
    this.glow = glow;
    this.focus = null;
    this.shapes = [];
    this.tones = layers.map((l) => l.tone);
    this.now = this.pack(layers, spread);
    new ResizeObserver(() => this.draw()).observe(canvas);
    addEventListener("themechange", () => this.draw());
  }

  pack(layers, spread) {
    return [...layers.map((l) => l.share), ...layers.map((l) => l.color ?? 1), spread];
  }

  /** Moves to new shares and colors. */
  show(layers, { spread = 1, time = 600 } = {}) {
    const to = this.pack(layers, spread);
    this.tones = layers.map((l) => l.tone);
    cancelAnimationFrame(this.frame);
    if (reduced.matches || to.length !== this.now.length || document.hidden) {
      this.now = to;
      return this.draw();
    }
    const from = this.now, start = performance.now();
    const step = (t) => {
      const p = Math.min((t - start) / time, 1), e = 1 - (1 - p) ** 3;
      this.now = to.map((v, i) => (from[i] ?? 0) + (v - (from[i] ?? 0)) * e);
      this.draw();
      if (p < 1) this.frame = requestAnimationFrame(step);
    };
    this.frame = requestAnimationFrame(step);
  }

  point(index) {
    if (this.focus === index) return;
    this.focus = index;
    this.draw();
  }

  /** The layer under a point of the canvas, or null. */
  at(x, y) {
    for (let i = this.shapes.length - 1; i >= 0; i--) {
      const s = this.shapes[i];
      if (s && this.canvas.getContext("2d").isPointInPath(s, x * this.ratio, y * this.ratio)) return i;
    }
    return null;
  }

  draw() {
    const { canvas } = this;
    const w = canvas.clientWidth, h = canvas.clientHeight;
    if (!w || !h) return;
    const ratio = (this.ratio = Math.min(devicePixelRatio || 1, 3));
    if (canvas.width !== Math.round(w * ratio) || canvas.height !== Math.round(h * ratio)) {
      canvas.width = Math.round(w * ratio);
      canvas.height = Math.round(h * ratio);
    }
    const c = canvas.getContext("2d");
    c.setTransform(ratio, 0, 0, ratio, 0, 0);
    c.clearRect(0, 0, w, h);

    const count = this.tones.length;
    const shares = this.now.slice(0, count).map((n) => Math.max(n, 0));
    const colors = this.now.slice(count, count * 2).map(clamp);
    const spread = this.now[count * 2];
    const total = shares.reduce((a, b) => a + b, 0);
    this.shapes = [];
    if (!total) return;

    const unit = Math.min(w / 2.2, h / 2.15), base = 0.56 * unit, height = 1.28 * unit;
    // Thin layers stay thick enough to see, and shrink away as they empty.
    const thick = shares.map((s) => { const p = s / total; return p < 0.0005 ? 0 : Math.max(p, 0.11 * Math.min(p / 0.002, 1)); });
    const scale = height / thick.reduce((a, b) => a + b, 0);
    const gaps = thick.map((t) => 0.085 * unit * spread * Math.min(t / 0.11, 1));
    const tallest = height + gaps.slice(1).reduce((a, b) => a + b, 0);
    const ox = w / 2, oy = h / 2 + tallest / 2 - 0.42 * base; // centered, with its front corner
    const at = (x, y, z) => [ox + (x - y) * 0.94, oy + (x + y) * 0.42 - z];
    const path = (points, closed = true) => {
      const p = new Path2D();
      points.forEach(([x, y], i) => (i ? p.lineTo(x, y) : p.moveTo(x, y)));
      if (closed) p.closePath();
      return p;
    };
    const blend = (a, b, [x0, y0], [x1, y1]) => {
      const g = c.createLinearGradient(x0, y0, x1, y1);
      g.addColorStop(0, a);
      g.addColorStop(1, b);
      return g;
    };

    const first = shares.findIndex((s) => s > 0);
    if (this.glow && first >= 0) {
      const tint = colors[first] > 0.5 ? TONES[this.tones[first]][1] : TONES.blue[1];
      c.save();
      c.translate(ox, oy + base * 0.15);
      c.scale(1, 0.44);
      const g = c.createRadialGradient(0, 0, base * 0.5, 0, 0, base * 1.55);
      g.addColorStop(0, fade(tint, 0.42));
      g.addColorStop(1, fade(tint, 0));
      c.fillStyle = g;
      c.fillRect(-base * 1.6, -base * 1.6, base * 3.2, base * 3.2);
      c.restore();
    }

    const glass = GLASS[isDark() ? "dark" : "light"];
    c.lineJoin = c.lineCap = "round";
    let z = 0, lift = 0, lowest = true;
    for (let i = 0; i < count; i++) {
      if (!thick[i]) continue;
      const low = z, high = (z += thick[i] * scale), gap = lowest ? 0 : gaps[i];
      lift += gap;
      const wide = base * (1 - low / height), narrow = base * Math.max(1 - high / height, 0);
      const back = at(-narrow, -narrow, high + lift), right = at(narrow, -narrow, high + lift);
      const front = at(narrow, narrow, high + lift), left = at(-narrow, narrow, high + lift);
      const lowRight = at(wide, -wide, low + lift), lowFront = at(wide, wide, low + lift), lowLeft = at(-wide, wide, low + lift);
      const opacity = this.focus === null || this.focus === i ? 1 : 0.35;

      // The shadow it drops on the layer below.
      if (gap > 0) {
        c.save();
        c.globalAlpha = opacity * Math.min(spread, 1);
        c.shadowColor = "rgba(4,16,42,.34)";
        c.shadowBlur = 0.06 * unit * ratio;
        c.shadowOffsetX = 9000 * ratio;
        c.fill(path([[-wide, -wide], [wide, -wide], [wide, wide], [-wide, wide]].map(([x, y]) => { const q = at(x, y, low + lift - gap); return [q[0] - 9000, q[1]]; })));
        c.restore();
      }
      lowest = false;

      const fill = (points, from, to, start, end) => {
        const p = path(points);
        const paint = ([a, b], alpha) => {
          if (alpha <= 0) return;
          c.globalAlpha = opacity * alpha;
          c.fillStyle = c.strokeStyle = blend(a, b, start, end);
          c.lineWidth = 0.022 * unit;
          c.fill(p);
          c.stroke(p);
        };
        paint(glass, 1 - colors[i]);
        paint([from, to], colors[i]);
      };
      const [top, side, shade] = TONES[this.tones[i]];
      fill([left, front, lowFront, lowLeft], top, side, left, lowFront);
      fill([right, front, lowFront, lowRight], side, shade, right, lowFront);
      if (narrow > 0.01) fill([back, right, front, left], top, side, back, front);

      // Light caught by the edges.
      c.globalAlpha = opacity;
      c.lineWidth = Math.max(0.008 * unit, 0.5);
      c.strokeStyle = "rgba(255,255,255,.75)";
      c.stroke(path([left, front, right], false));
      c.strokeStyle = blend("rgba(255,255,255,.6)", "rgba(255,255,255,.05)", front, lowFront);
      c.stroke(path([front, lowFront], false));
      c.globalAlpha = 1;
      this.shapes[i] = path([back, right, lowRight, lowFront, lowLeft, left].map(([x, y]) => [x, y]));
    }
  }
}
