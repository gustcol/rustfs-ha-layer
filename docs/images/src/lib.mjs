// Small SVG helpers shared by build.mjs. Plain strings, no dependencies.
// Every file written from here is self-contained: system fonts, no scripts, no external references.

export const themes = {
  light: {
    bg: '#ffffff', ink: '#1f2328', muted: '#59636e', line: '#59636e',
    box: { fill: '#f6f8fa', stroke: '#afb8c1' },
    blue: { fill: '#ddf4ff', stroke: '#0969da' },
    green: { fill: '#dafbe1', stroke: '#1a7f37' },
    amber: { fill: '#fff8c5', stroke: '#9a6700' },
    purple: { fill: '#fbefff', stroke: '#8250df' },
    red: { fill: '#ffebe9', stroke: '#cf222e' },
    chipText: '#1f2328',
  },
  dark: {
    bg: '#0d1117', ink: '#e6edf3', muted: '#9198a1', line: '#9198a1',
    box: { fill: '#161b22', stroke: '#3d444d' },
    blue: { fill: '#0c2d6b', stroke: '#58a6ff' },
    green: { fill: '#0f2d1a', stroke: '#3fb950' },
    amber: { fill: '#3a2e05', stroke: '#d29922' },
    purple: { fill: '#2b1744', stroke: '#a371f7' },
    red: { fill: '#3d1418', stroke: '#f85149' },
    chipText: '#e6edf3',
  },
};

export const chipW = (label, size = 14) => Math.round(label.length * size * 0.68 + 20);

export const esc = (s) => String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');

const FONT = "system-ui, -apple-system, 'Segoe UI', Roboto, 'Helvetica Neue', Arial, sans-serif";

export class Canvas {
  constructor(t, w, h, title, desc) {
    this.t = t; this.w = w; this.h = h; this.title = title; this.desc = desc; this.parts = [];
  }
  add(s) { this.parts.push(s); return this; }

  // Text block. lines: array of strings; opts: size, weight, fill, anchor, gap
  text(x, y, lines, { size = 16, weight = 400, fill, anchor = 'start', gap } = {}) {
    const arr = Array.isArray(lines) ? lines : [lines];
    const g = gap ?? Math.round(size * 1.3);
    const f = fill ?? this.t.ink;
    const tsp = arr.map((l, i) => `<tspan x="${x}" y="${y + i * g}">${esc(l)}</tspan>`).join('');
    return this.add(`<text font-size="${size}" font-weight="${weight}" fill="${f}" text-anchor="${anchor}">${tsp}</text>`);
  }

  // Box with a bold title and muted lines under it.
  box({ x, y, w, h, kind = 'box', title, lines = [], dashed = false, align = 'center', tsize = 18, lsize = 15, rx = 10, pad = 14 }) {
    const c = this.t[kind];
    this.add(`<rect x="${x}" y="${y}" width="${w}" height="${h}" rx="${rx}" fill="${c.fill}" stroke="${c.stroke}" stroke-width="1.6"${dashed ? ' stroke-dasharray="7 5"' : ''}/>`);
    const tx = align === 'center' ? x + w / 2 : x + pad;
    const anchor = align === 'center' ? 'middle' : 'start';
    let cy = y + pad + tsize * 0.85;
    if (title) { this.text(tx, cy, title, { size: tsize, weight: 650, anchor }); cy += tsize * 0.35 + lsize * 1.25; }
    if (lines.length) this.text(tx, cy, lines, { size: lsize, fill: this.t.muted, anchor, gap: Math.round(lsize * 1.3) });
    return this;
  }

  // Group frame without fill emphasis, label at the top left.
  frame({ x, y, w, h, label, kind = 'box', dashed = false, lsize = 15, fillOpacity = 0.35 }) {
    const c = this.t[kind];
    this.add(`<rect x="${x}" y="${y}" width="${w}" height="${h}" rx="14" fill="${c.fill}" fill-opacity="${fillOpacity}" stroke="${c.stroke}" stroke-width="1.6"${dashed ? ' stroke-dasharray="7 5"' : ''}/>`);
    if (label) this.text(x + 14, y + 8 + lsize, label, { size: lsize, weight: 650, fill: c.stroke === this.t.box.stroke ? this.t.muted : c.stroke });
    return this;
  }

  // Polyline arrow. pts: [[x,y],...]
  arrow(pts, { dashed = false, both = false, color } = {}) {
    const col = color ?? this.t.line;
    const d = pts.map((p, i) => `${i ? 'L' : 'M'}${p[0]} ${p[1]}`).join(' ');
    this.add(`<path d="${d}" fill="none" stroke="${col}" stroke-width="1.8"${dashed ? ' stroke-dasharray="6 5"' : ''} marker-end="url(#ah)"${both ? ' marker-start="url(#ahs)"' : ''}/>`);
    return this;
  }

  // Pill label. kind picks the colors. Returns width.
  chip(cx, cy, label, kind = 'blue', size = 14) {
    const c = this.t[kind];
    const w = chipW(label, size);
    const h = size + 10;
    this.add(`<rect x="${cx - w / 2}" y="${cy - h / 2}" width="${w}" height="${h}" rx="${h / 2}" fill="${c.fill}" stroke="${c.stroke}" stroke-width="1.4"/>`);
    this.add(`<text x="${cx}" y="${cy + size * 0.35}" font-size="${size}" font-weight="650" fill="${this.t.chipText}" text-anchor="middle">${esc(label)}</text>`);
    return w;
  }

  // Small numbered badge
  badge(cx, cy, n, kind = 'blue') {
    const c = this.t[kind];
    this.add(`<circle cx="${cx}" cy="${cy}" r="12" fill="${c.stroke}"/>`);
    this.add(`<text x="${cx}" y="${cy + 5}" font-size="14" font-weight="700" fill="${this.t.bg}" text-anchor="middle">${esc(n)}</text>`);
    return this;
  }

  render() {
    const t = this.t;
    return `<?xml version="1.0" encoding="UTF-8"?>
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${this.w} ${this.h}" width="${this.w}" height="${this.h}" role="img" aria-labelledby="ttl dsc" font-family="${FONT}">
<title id="ttl">${esc(this.title)}</title>
<desc id="dsc">${esc(this.desc)}</desc>
<defs>
<marker id="ah" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="8" markerHeight="8" orient="auto"><path d="M0 0 L10 5 L0 10 z" fill="${t.line}"/></marker>
<marker id="ahs" viewBox="0 0 10 10" refX="1" refY="5" markerWidth="8" markerHeight="8" orient="auto-start-reverse"><path d="M0 0 L10 5 L0 10 z" fill="${t.line}"/></marker>
</defs>
<rect width="${this.w}" height="${this.h}" fill="${t.bg}"/>
${this.parts.join('\n')}
</svg>
`;
  }
}
