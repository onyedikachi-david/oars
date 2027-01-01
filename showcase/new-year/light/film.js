// "dark" or "light": the theme the app was filmed in. build-light.sh swaps it.
const THEME = "light";
const L = THEME === "light";
const INK = L ? "#0f172a" : "#f4f2ee", SOFT = L ? "#52607a" : "#b9b5ac", G = L ? "246 248 252" : "6 6 7";
const LOGO = "<svg\n   width=\"100%\"\n   height=\"100%\"\n   viewBox=\"172 172 680 680\"\n   role=\"img\"\n   aria-labelledby=\"title desc\"\n   version=\"1.1\"\n   id=\"svg45\"\n   xmlns=\"http://www.w3.org/2000/svg\"\n   xmlns:svg=\"http://www.w3.org/2000/svg\">\n  \n  \n  <defs\n     id=\"defs19\">\n    <linearGradient\n       id=\"bg\"\n       x1=\"230\"\n       y1=\"230\"\n       x2=\"794\"\n       y2=\"794\"\n       gradientUnits=\"userSpaceOnUse\">\n      <stop\n         stop-color=\"#312E29\"\n         id=\"stop4\" />\n      <stop\n         offset=\"1\"\n         stop-color=\"#130E09\"\n         id=\"stop6\" />\n    </linearGradient>\n    <linearGradient\n       id=\"oa\"\n       x1=\"340\"\n       y1=\"260\"\n       x2=\"670\"\n       y2=\"760\"\n       gradientUnits=\"userSpaceOnUse\">\n      <stop\n         stop-color=\"#C49753\"\n         id=\"stop9\" />\n      <stop\n         offset=\"1\"\n         stop-color=\"#9E6D28\"\n         id=\"stop11\" />\n    </linearGradient>\n    <linearGradient\n       id=\"ob\"\n       x1=\"690\"\n       y1=\"260\"\n       x2=\"350\"\n       y2=\"760\"\n       gradientUnits=\"userSpaceOnUse\">\n      <stop\n         stop-color=\"#E4E2DC\"\n         id=\"stop14\" />\n      <stop\n         offset=\"1\"\n         stop-color=\"#6E675D\"\n         id=\"stop16\" />\n    </linearGradient>\n  </defs>\n  <rect\n     x=\"172\"\n     y=\"172\"\n     width=\"680\"\n     height=\"680\"\n     rx=\"170\"\n     fill=\"url(#bg)\"\n     id=\"rect21\" />\n  <circle\n     cx=\"512\"\n     cy=\"512\"\n     r=\"236\"\n     fill=\"none\"\n     stroke=\"#F8F6F0\"\n     stroke-opacity=\".13\"\n     stroke-width=\"18\"\n     id=\"circle23\" />\n  <g\n     transform=\"rotate(-42,512,512)\"\n     fill=\"url(#oa)\"\n     id=\"g31\">\n    <path\n       id=\"rect25\"\n       d=\"m 512,254 c 9.972,0 18,8.028 18,18 v 314 c 0,9.972 -8.028,18 -18,18 -9.972,0 -18,-8.028 -18,-18 V 272 c 0,-9.972 8.028,-18 18,-18 z\" />\n    <path\n       id=\"rect27\"\n       d=\"m 489,246 h 46 c 11.634,0 21,9.366 21,21 0,11.634 -9.366,21 -21,21 h -46 c -11.634,0 -21,-9.366 -21,-21 0,-11.634 9.366,-21 21,-21 z\" />\n    <path\n       d=\"m 438,588 c 0,-41 33,-74 74,-74 41,0 74,33 74,74 l -21,125 c -6,37 -27,57 -53,57 -26,0 -47,-20 -53,-57 z\"\n       id=\"path29\" />\n  </g>\n  <g\n     transform=\"rotate(42,512,512)\"\n     fill=\"url(#ob)\"\n     id=\"g39\">\n    <path\n       id=\"rect33\"\n       d=\"m 512,254 c 9.972,0 18,8.028 18,18 v 314 c 0,9.972 -8.028,18 -18,18 -9.972,0 -18,-8.028 -18,-18 V 272 c 0,-9.972 8.028,-18 18,-18 z\" />\n    <path\n       id=\"rect35\"\n       d=\"m 489,246 h 46 c 11.634,0 21,9.366 21,21 0,11.634 -9.366,21 -21,21 h -46 c -11.634,0 -21,-9.366 -21,-21 0,-11.634 9.366,-21 21,-21 z\" />\n    <path\n       d=\"m 438,588 c 0,-41 33,-74 74,-74 41,0 74,33 74,74 l -21,125 c -6,37 -27,57 -53,57 -26,0 -47,-20 -53,-57 z\"\n       id=\"path37\" />\n  </g>\n  <circle\n     cx=\"512\"\n     cy=\"512\"\n     r=\"60\"\n     fill=\"#130E09\"\n     id=\"circle41\" />\n  <circle\n     cx=\"512\"\n     cy=\"512\"\n     r=\"23\"\n     fill=\"#3CDB97\"\n     id=\"circle43\" />\n</svg>\n";
// Oars, New Year 2027 launch film. Every app picture is a screenshot of the released v0.9.0 native binary;
// the website pictures are screenshots of website/. Captions, title cards and sparks are drawn by this file.
const C = { // shot starts
  term: 0, title: 5.2, over: 9.2, mon: 12.0, files: 14.5, logs: 17.3, ask: 20.3, run: 23.0, cast: 27.4,
  plan: 30.9, bak: 33.3, keys: 35.5, vnc: 37.7, site: 40.3, wide: 43.9, end: 52.5,
};
const CAP = [
  [2.75, C.title, "Happy New Year."],
  [C.over, C.mon, "Your whole fleet, in one window."],
  [C.mon, C.files, "Live health for every server."],
  [C.files, C.logs, "Local and remote files, side by side."],
  [C.logs, C.ask, "Jump straight to the errors."],
  [C.ask, C.run, "Ask AI what went wrong."],
  [C.run, C.cast, "It runs only what you approve."],
  [C.cast, C.plan, "One script. Every server."],
  [C.plan, C.bak, "See the deploy plan before it runs."],
  [C.bak, C.keys, "Back up, verify and restore."],
  [C.keys, C.vnc, "Know who holds a key."],
  [C.vnc, C.site, "Remote desktops, built in."],
  [C.site, C.wide, "And a brand new website."],
  [C.wide, C.wide + 3.9, "72 MiB of memory, with 15 SSH sessions open."],
];
const END = C.wide + 4.3;
const BURSTS = [[2.95, 0.74, 0.3, 300], [3.45, 0.9, 0.52, 220], [3.9, 0.66, 0.66, 240], [C.title + 0.25, 0.24, 0.3, 300], [C.title + 0.75, 0.78, 0.24, 340], [C.title + 1.45, 0.87, 0.8, 240], [C.title + 1.9, 0.12, 0.8, 220],
  [END + 0.3, 0.77, 0.3, 320], [END + 0.85, 0.22, 0.26, 300], [END + 1.5, 0.9, 0.84, 230], [END + 2.0, 0.1, 0.84, 220]];
const P = (x, y) => ({ x: x + 238, y: y + 31 }); // app window pixels -> film pixels
let ui;

showcase.film({
  title: "Oars New Year launch", format: "wide", ground: L ? "#f6f8fc" : "black", color: "source", timbre: "wood", fps: 60, frameless: true,
  setup(s) {
    const stage = document.querySelector("#sc-stage");
    const o = document.createElement("div");
    o.style.cssText = `position:absolute;inset:0;container-type:size;font-family:Geist;color:${INK};pointer-events:none`;
    const center = "position:absolute;inset:0;display:flex;flex-direction:column;align-items:center;justify-content:center;text-align:center;opacity:0";
    const h = "font-weight:600;letter-spacing:-.035em;line-height:1.05";
    o.innerHTML = `<i data-far style="position:absolute;inset:0;background:linear-gradient(to bottom,rgb(${G}/.75) 0,rgb(${G}/0) 22%),radial-gradient(ellipse 100% 100% at 50% 45%,rgb(${G}/0) 62%,rgb(${G}/.8) 105%)"></i><i data-scrim style="position:absolute;inset:0;background:linear-gradient(to top,rgb(${G}/.96) 0,rgb(${G}/.88) 16%,rgb(${G}/0) 36%)"></i>
      <canvas width="3840" height="2160" style="position:absolute;inset:0;width:100%;height:100%"></canvas>` +
      CAP.map((c) => `<div data-cap style="position:absolute;left:5cqw;bottom:7.2cqh;font-size:7.4cqh;${h};opacity:0">${c[2]}</div>`).join("") +
      `<div data-title style="${center}"><div style="width:17cqh;height:17cqh">${LOGO}</div>
         <div style="font-size:14cqh;${h};margin-top:3.5cqh">Oars is now native.</div>
         <div style="font-size:4.6cqh;color:${SOFT};letter-spacing:-.015em;margin-top:2.6cqh">On macOS, Linux and, for the first time, Windows.</div></div>
       <div data-end style="${center}"><div style="width:17cqh;height:17cqh">${LOGO}</div>
         <div style="font-size:14cqh;${h};margin-top:3.5cqh">getoars.app</div>
         <div style="font-size:4.6cqh;color:${SOFT};letter-spacing:-.015em;margin-top:2.6cqh">Free and open source. Windows, macOS and Linux.</div></div>`;
    stage.append(o);
    const q = (x) => o.querySelector(x);
    ui = { far: q("[data-far]"), scrim: q("[data-scrim]"), caps: [...o.querySelectorAll("[data-cap]")], title: q("[data-title]"), end: q("[data-end]"), ctx: q("canvas").getContext("2d") };
    return {};
  },
  timeline(s) {
    const { E } = s;
    const im = {};
    for (const el of s.$$ ? s.$$("img") : s.subject.querySelectorAll("img")) { im[el.dataset.s] = el; s.bind(el, el.dataset.s); s.init(`${el.dataset.s}.o`, 0); }
    // A picture is on from `a` (over `d` seconds) until the cut at `b`.
    const on = (n, a, b, d = 0) => { s.to(`${n}.o`, a, d, 1, E.out); if (b !== undefined) s.to(`${n}.o`, b, 0, 0); };
    const cues = [];
    const cue = (t, c, x = {}) => cues.push({ t: +t.toFixed(3), cue: c, emphasis: "subtle", ...x });
    let n = 0;
    // The control under the pointer takes a tint for the length of a press.
    const tap = (t, x, y, w, h, c = "tap") => {
      const e = document.createElement("i"); const p = P(x, y); const k = `tap${n++}`;
      e.style.cssText = `position:absolute;left:${p.x - w / 2}px;top:${p.y - h / 2}px;width:${w}px;height:${h}px;border-radius:7px;background:${L ? "#0f172a" : "#fff"}`;
      s.fx.append(e); s.bind(e, k); s.init(`${k}.o`, 0); s.to(`${k}.o`, t - 0.07, 0.07, 0.34); s.to(`${k}.o`, t + 0.06, 0.32, 0);
      if (c) cue(t, c);
    };
    // 1. the clock turns
    on("t0", 0, C.title);
    [1.25, 1.41, 1.55, 1.72].forEach((t, i) => { on(`t${i + 1}`, t, C.title); cue(t, "type"); });
    on("t5", 2.25, C.title); cue(2.25, "select"); cue(2.75, "success", { volume: 0.6 });
    // 3-5
    on("over6", C.over, C.mon); on("mon1", C.mon, C.files);
    on("files0", C.files, C.logs); tap(C.files + 0.8, 1339, 279, 88, 28); on("files1", C.files + 0.9, C.logs, 0.18);
    on("logs0", C.logs, C.ask); tap(C.logs + 1.0, 1210, 335, 46, 26); on("logs1", C.logs + 1.1, C.ask, 0.18);
    // AI
    on("ai0", C.ask, C.run);
    [0.6, 0.86, 1.14, 1.5].forEach((d, i) => { on(`ai${i + 1}`, C.ask + d, C.run); cue(C.ask + d, "type"); });
    on("ai5", C.run, C.cast); tap(C.run + 1.7, 619, 711, 118, 30); on("ai6", C.run + 2.05, C.cast, 0.18); cue(C.run + 2.15, "success", { volume: 0.6 });
    // fleet
    on("auto0", C.cast, C.plan); tap(C.cast + 0.85, 1326, 270, 152, 28); on("auto1", C.cast + 1.15, C.plan, 0.2); cue(C.cast + 1.3, "success", { volume: 0.6 });
    on("deploy", C.plan, C.bak); on("bak1", C.bak, C.keys); on("keys1", C.keys, C.vnc); on("vnc1", C.vnc, C.site);
    if (L) on("site-light", C.site, C.wide); // the light film stays light
    else { on("site-dark", C.site, C.wide); on("site-light", C.site + 1.7, C.wide, 0.35); cue(C.site + 1.7, "toggle"); }
    on("mosaic", C.wide); s.to("mosaic.o", C.wide + 3.7, 0.6, 0, E.inOut);

    const shot = (a, b, x, y, z, more = {}) => {
      const p = P(x, y);
      return { t0: a, t1: b, pitch: 30, yaw: -10, a: { ...p, z }, b: { x: p.x + 14, y: p.y - 8, z: z * 1.07 }, k: 0, ...more };
    };
    const z = s.fitZ();
    const shots = [
      shot(0, C.title, 470, 345, 3.0, { fadeIn: 1, fadeOut: 0.3 }),
      shot(C.title, C.over, 700, 500, 1.7),
      shot(C.over, C.mon, 690, 420, 1.85),
      shot(C.mon, C.files, 690, 530, 1.75),
      shot(C.files, C.logs, 850, 500, 1.55),
      shot(C.logs, C.ask, 920, 470, 1.95),
      shot(C.ask, C.run, 800, 885, 2.5),
      shot(C.run, C.cast, 850, 640, 1.85),
      shot(C.cast, C.plan, 900, 590, 1.72),
      shot(C.plan, C.bak, 860, 665, 1.8),
      shot(C.bak, C.keys, 930, 470, 1.65),
      shot(C.keys, C.vnc, 650, 655, 1.8),
      shot(C.vnc, C.site, 820, 660, 1.5),
      shot(C.site, C.wide, 720, 400, 1.65),
      { t0: C.wide, t1: C.end, a: { x: s.W / 2, y: s.H / 2 + 30, z: z * 1.38 }, b: { x: s.W / 2, y: s.H / 2 + 50, z: z * 1.18 }, ease: (u) => E.out(s.clamp(u / 0.6)), fadeIn: 0.6, fadeOut: 0.9 },
    ];
    return {
      duration: C.end, shots, cues: cues.sort((a, b) => a.t - b.t),
      scenes: [["New Year", 0], ["Native", C.title], ["Fleet", C.over], ["Monitor", C.mon], ["Files", C.files], ["Logs", C.logs], ["AI", C.ask], ["Broadcast", C.cast], ["Deploy", C.plan], ["Backups", C.bak], ["Keys", C.keys], ["Desktop", C.vnc], ["Website", C.site], ["Wide", C.wide], ["End", END]],
    };
  },
  frame(t, s) {
    const { E, clamp } = s;
    const env = (a, b, i = 0.45, o = 0.25) => E.out(clamp((t - a) / i)) * (1 - clamp((t - (b - o)) / o));
    let most = 0;
    ui.caps.forEach((el, i) => {
      const [a, b] = CAP[i];
      const v = t >= a && t < b ? env(a + 0.1, b) : 0;
      most = Math.max(most, v);
      el.style.opacity = v.toFixed(3);
      el.style.translate = `0 ${((1 - E.out(clamp((t - a - 0.1) / 0.6))) * 2.2).toFixed(3)}cqh`;
    });
    const inCard = (t >= C.title && t < C.over) || t >= C.wide + 4;
    ui.scrim.style.opacity = inCard || t < 2.75 ? most.toFixed(3) : "1";
    ui.far.style.opacity = t < C.wide && !inCard ? "1" : "0";
    const card = (el, a, b, o) => {
      const v = t >= a && t < b ? env(a, b, 0.6, o) : 0;
      el.style.opacity = v.toFixed(3);
      el.style.scale = (0.97 + 0.03 * E.out(clamp((t - a) / 1.4))).toFixed(4);
    };
    card(ui.title, C.title + 0.1, C.over, 0.3);
    card(ui.end, END, C.end + 0.001, 0.7);
    // Brass sparks: a pure function of the time.
    const g = ui.ctx;
    g.clearRect(0, 0, 3840, 2160);
    const dim = t < C.over ? 1 - clamp((t - (C.over - 0.3)) / 0.3) : 1 - clamp((t - (C.end - 0.7)) / 0.7);
    BURSTS.forEach(([t0, bx, by, size], k) => {
      const u = t - t0;
      if (u <= 0 || u > 2.4 || dim <= 0) return;
      for (let i = 0; i < 64; i++) {
        const r = (n) => { const v = Math.sin((k * 97 + i) * 12.9898 + n * 78.233) * 43758.5453; return v - Math.floor(v); };
        const ang = (i / 64) * Math.PI * 2 + r(1) * 0.16;
        const reach = size * 2 * (0.55 + 0.45 * r(2));
        const at = (w) => { const d = reach * (1 - Math.exp(-3.2 * Math.max(0, w))); return [bx * 3840 + Math.cos(ang) * d, by * 2160 + Math.sin(ang) * d + 70 * w * w]; };
        const life = clamp(1 - u / (1.5 + 0.9 * r(3)));
        const [x1, y1] = at(u); const [x0, y0] = at(u - 0.11);
        g.strokeStyle = `rgb(${i % 4 ? (L ? "176 120 40" : "214 170 102") : (L ? "110 78 30" : "240 232 214")} / ${(life * life * 0.8 * dim).toFixed(3)})`;
        g.lineWidth = 2.5 + 2.5 * life; g.lineCap = "round";
        g.beginPath(); g.moveTo(x0, y0); g.lineTo(x1, y1); g.stroke();
      }
    });
  },
});
