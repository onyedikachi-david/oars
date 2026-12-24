export const ACCENT = "#c48e32";

type Pt = [number, number, number];
type Glyph = { w: number; c: Pt[][] };
export type Dot = { x: number; y: number; r: number; u: number; i?: number; j?: number };

const X = 100;
const D = 10;
const A = 116;
const S = 24;
const H = 19;
const W = 80;
const K = 38;
const k = 13;
const G = 12;
const SQUIRCLE = 0.7;

export const METRICS = { X, D, A, S, W, top: -A, bottom: D, height: A + D };

const f = (v: number) => Math.round(v * 100) / 100;
const box = (x0: number, y0: number, x1: number, y1: number, r: number): Pt[] => [
  [x0, y0, r],
  [x1, y0, r],
  [x1, y1, r],
  [x0, y1, r],
];
const shift = (c: Pt[], dx: number, dy = 0): Pt[] => c.map(([x, y, r]) => [x + dx, y + dy, r]);

type Seg = { a: [number, number]; c0?: [number, number]; c1?: [number, number]; b: [number, number] };

function segments(pts: Pt[]): Seg[] {
  const n = pts.length;
  const out: Seg[] = [];
  let first: [number, number] | null = null;
  let pen: [number, number] | null = null;
  const lineTo = (p: [number, number]) => {
    if (pen) out.push({ a: pen, b: p });
    else first = p;
    pen = p;
  };
  pts.forEach(([x, y, r], i) => {
    if (!r) return lineTo([x, y]);
    const p = pts[(i - 1 + n) % n];
    const q = pts[(i + 1) % n];
    const lp = Math.hypot(p[0] - x, p[1] - y);
    const lq = Math.hypot(q[0] - x, q[1] - y);
    const rr = Math.min(r, lp / 2, lq / 2);
    const a: [number, number] = [x + ((p[0] - x) / lp) * rr, y + ((p[1] - y) / lp) * rr];
    const b: [number, number] = [x + ((q[0] - x) / lq) * rr, y + ((q[1] - y) / lq) * rr];
    lineTo(a);
    out.push({
      a,
      c0: [a[0] + (x - a[0]) * SQUIRCLE, a[1] + (y - a[1]) * SQUIRCLE],
      c1: [b[0] + (x - b[0]) * SQUIRCLE, b[1] + (y - b[1]) * SQUIRCLE],
      b,
    });
    pen = b;
  });
  if (pen && first) out.push({ a: pen, b: first });
  return out;
}

function contourPath(pts: Pt[]): string {
  const segs = segments(pts);
  let d = `M${f(segs[0].a[0])} ${f(segs[0].a[1])}`;
  for (const s of segs.slice(0, -1)) {
    d +=
      s.c0 && s.c1
        ? `C${f(s.c0[0])} ${f(s.c0[1])} ${f(s.c1[0])} ${f(s.c1[1])} ${f(s.b[0])} ${f(s.b[1])}`
        : `L${f(s.b[0])} ${f(s.b[1])}`;
  }
  return d + "Z";
}

function flatten(pts: Pt[]): [number, number][] {
  const out: [number, number][] = [];
  for (const s of segments(pts)) {
    if (!s.c0 || !s.c1) {
      out.push(s.a);
      continue;
    }
    for (let i = 0; i < 10; i++) {
      const t = i / 10;
      const m = 1 - t;
      out.push([
        m * m * m * s.a[0] + 3 * m * m * t * s.c0[0] + 3 * m * t * t * s.c1[0] + t * t * t * s.b[0],
        m * m * m * s.a[1] + 3 * m * m * t * s.c0[1] + 3 * m * t * t * s.c1[1] + t * t * t * s.b[1],
      ]);
    }
  }
  return out;
}

const eye = box(S, -X + H, W - S, -H, k);
const R_W = 60;
const S_W = 76;

const GLYPHS: Record<string, Glyph> = {
  o: { w: W, c: [box(0, -X, W, 0, K), eye] },
  a: {
    w: W,
    c: [
      [
        [6, -X, 0],
        [W, -X, 34],
        [W, 0, 0],
        [0, 0, 26],
        [0, -56, 26],
        [W - S, -56, 0],
        [W - S, -X + H, 9],
        [6, -X + H, 0],
      ],
      box(S, -39, W - S, -18, 9),
    ],
  },
  r: {
    w: R_W,
    c: [
      [
        [0, 0, 0],
        [0, -X, 0],
        [R_W, -X, 30],
        [R_W, -X + 40, 0],
        [R_W - S, -X + 40, 0],
        [R_W - S, -X + H, 10],
        [S, -X + H, 0],
        [S, 0, 0],
      ],
    ],
  },
  s: {
    w: S_W,
    c: [
      [
        [0, -X, 26],
        [S_W - 2, -X, 0],
        [S_W - 2, -X + H, 0],
        [S, -X + H, 9],
        [S, -60, 9],
        [S_W, -60, 26],
        [S_W, 0, 26],
        [0, 0, 0],
        [0, -H, 0],
        [S_W - S, -H, 9],
        [S_W - S, -41, 9],
        [0, -41, 26],
      ],
    ],
  },
};

const WORD = "oars";

function layout() {
  let x = 0;
  const parts = [...WORD].map((ch, i) => {
    const part = { ch, x, g: GLYPHS[ch] };
    x += GLYPHS[ch].w + (i < WORD.length - 1 ? G : 0);
    return part;
  });
  return { lettersWidth: x, parts };
}

const LAYOUT = layout();
export const LETTERS_WIDTH = LAYOUT.lettersWidth; // 332
export const BEACON = { x: LETTERS_WIDTH + 24, y: -14, r: 14 }; // x=356, y=-14, r=14
export const WIDTH = BEACON.x + BEACON.r + 6; // 376

function contours(): Pt[][] {
  return LAYOUT.parts.flatMap((p) => p.g.c.map((c) => shift(c, p.x)));
}

const beaconPath = (r = BEACON.r) =>
  `M${f(BEACON.x - r)} ${f(BEACON.y)}a${r} ${r} 0 1 0 ${2 * r} 0a${r} ${r} 0 1 0 ${-2 * r} 0Z`;

export function wordPath(withDot = true): string {
  return contours().map(contourPath).join("") + (withDot ? beaconPath() : "");
}

function inside(polys: [number, number][][], x: number, y: number): boolean {
  let hit = false;
  for (const poly of polys) {
    for (let i = 0, j = poly.length - 1; i < poly.length; j = i++) {
      const [xi, yi] = poly[i];
      const [xj, yj] = poly[j];
      if (yi > y !== yj > y && x < ((xj - xi) * (y - yi)) / (yj - yi) + xi) hit = !hit;
    }
  }
  return hit;
}

export function halftone(pitch: number, ramp: (u: number) => number, includeBeacon = false): Dot[] {
  const glyphs = LAYOUT.parts.map((p) => ({
    x0: p.x,
    x1: p.x + p.g.w,
    polys: p.g.c.map((c) => flatten(shift(c, p.x))),
  }));
  if (includeBeacon) {
    glyphs.push({
      x0: BEACON.x - BEACON.r,
      x1: BEACON.x + BEACON.r,
      polys: [
        Array.from({ length: 24 }, (_, i) => [
          BEACON.x + Math.cos((i / 24) * Math.PI * 2) * BEACON.r,
          BEACON.y + Math.sin((i / 24) * Math.PI * 2) * BEACON.r,
        ] as [number, number]),
      ],
    });
  }
  const dots: Dot[] = [];
  const sub = 4;
  for (let j = 0, y = -X - 6 + pitch / 2; y < D; y += pitch, j++) {
    for (let i = 0, x = pitch / 2; x < WIDTH; x += pitch, i++) {
      const g = glyphs.find((g) => x + pitch / 2 > g.x0 && x - pitch / 2 < g.x1);
      if (!g) continue;
      let cover = 0;
      for (let l = 0; l < sub; l++)
        for (let m = 0; m < sub; m++)
          if (inside(g.polys, x - pitch / 2 + ((l + 0.5) * pitch) / sub, y - pitch / 2 + ((m + 0.5) * pitch) / sub)) cover++;
      if (!cover) continue;
      const u = x / WIDTH;
      const r = (pitch / 2) * ramp(u) * Math.sqrt(cover / (sub * sub));
      if (r > pitch * 0.06) dots.push({ x, y, r, u, i, j });
    }
  }
  return dots;
}

const smooth = (a: number, b: number, v: number) => {
  const t = Math.min(1, Math.max(0, (v - a) / (b - a)));
  return t * t * (3 - 2 * t);
};

export const DISPLAY_RAMP = (u: number) => 0.34 + 1.4 * smooth(0, 0.62, u);
const BAYER = [0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5];
export const lit = (d: Dot) => (BAYER[((d.j ?? 0) % 4) * 4 + ((d.i ?? 0) % 4)] + 0.5) / 16 > smooth(0.03, 0.34, d.u);
