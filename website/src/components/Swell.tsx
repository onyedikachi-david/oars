import { useEffect, useRef, useState } from "react";
import { downloads, formatDownloadCount } from "../downloads";

export function Setup({
  command,
  downloadCount,
  onDownload,
}: {
  command: string;
  downloadCount: number | null;
  onDownload: (platform: "macos" | "linux") => void;
}) {
  const [direct, setDirect] = useState(false);
  const countSuffix = downloadCount !== null && downloadCount > 0 ? ` · ${formatDownloadCount(downloadCount)}` : "";

  return (
    <div className="setup-command" id="download">
      <button
        type="button"
        className="get-command"
        data-copy={command}
        aria-label="Copy Homebrew install command"
      >
        <span aria-hidden="true">$</span>
        <span data-label="" role="status">
          {command}
        </span>
        <svg viewBox="0 0 24 24" width="20" height="20" aria-hidden="true" fill="none" stroke="currentColor" strokeWidth="1.8">
          <rect x="8" y="8" width="13" height="13" rx="3" />
          <path d="M15 5a2 2 0 0 0-2-2H5a2 2 0 0 0-2 2v8a2 2 0 0 0 2 2" />
        </svg>
      </button>
      <div className="direct-links">
        <a href={downloads.macos} onClick={() => onDownload("macos")}>
          Download for macOS
        </a>
        <span aria-hidden="true">·</span>
        <a href={downloads.linux} onClick={() => onDownload("linux")}>
          Download for Linux
        </a>
      </div>
      <button type="button" className="change-setup inline-toggle" aria-expanded={direct} onClick={() => setDirect(!direct)}>
        {direct ? "Hide requirements" : `MIT · Free${countSuffix}`}
      </button>
      {direct && (
        <p className="agent-prompt">
          macOS (Apple Silicon &amp; Intel) or Linux x86_64 (GTK4 + WebKitGTK 6.0). No account needed; no remote server agent required.
        </p>
      )}
    </div>
  );
}

export function Swell() {
  const canvas = useRef<HTMLCanvasElement>(null);
  const drop = useRef<HTMLButtonElement>(null);
  useEffect(() => {
    const el = canvas.current!;
    const trigger = drop.current!;
    const host = el.parentElement!;
    const ctx = el.getContext("2d");
    if (!ctx) return;
    const reduce = matchMedia("(prefers-reduced-motion: reduce)");
    const { sin, cos, exp, hypot, PI } = Math;
    const fine = matchMedia("(hover:hover) and (pointer:fine)");
    const dot = trigger.firstElementChild!;
    let flight: Animation | undefined;
    let impact = 0;
    let splashTime = -Infinity;
    let visible = false;
    let last = 0;
    let frame = 0;
    let phase = 0;
    let target = 0;
    let start = -5000;
    let source = 0;
    let compact = false;
    let height = 320;

    function draw(now: number) {
      const g = ctx!;
      frame = 0;
      const settle = 1 - exp(-Math.max(0, Math.min(50, now - last)) / 160);
      last = now;
      phase += (target - phase) * settle;
      const angle = phase;
      const age = (now - start) / 1000;
      const n = compact ? 87 : 204;
      const step = 1440 / n;
      const rows = Math.max(18, Math.ceil((height / step) * 0.64));
      const seam = (u: number) => {
        const swell = 0.06 * sin(2 * PI * u - 0.52 + angle * 0.6) + 0.049 * cos(4 * PI * u + 1.25 - angle);
        return height * (0.61 + swell);
      };
      g.clearRect(0, 0, 1440, height);
      g.fillStyle = "#141412";
      g.beginPath();
      g.moveTo(0, height);
      for (let i = 0; i <= n; i++) g.lineTo(i * step, seam(i / n));
      g.lineTo(1440, height);
      g.fill();
      // Oars burnished brass wave dots
      g.fillStyle = "#cf993c";
      for (let j = -rows; j <= rows * 0.77; j++) {
        const t = j / rows;
        const f = t < 0 ? -t : t / 0.77;
        const r = step * (0.664 * (1 - f) ** 1.85 + 0.045);
        g.beginPath();
        for (let i = -3; i < n + 4; i++) {
          const u = (i + 0.5 * (j % 2)) / n;
          const a = u * 2 * PI + angle * 0.49;
          const x = u * 1440 + 14 * sin(16 * u + 3 * t + angle) * t;
          const crest =
            0.327 +
            0.163 * cos(a + 0.98 + 2.25 * (1 + t)) +
            0.09 * sin(1.8 * a - 0.45 - 1.25 * (1 + t)) +
            0.17 * (2 * u - 1) ** 4;
          const depth = 0.229 + 0.117 * cos(1.57 * a + 1.8 * t + 1.2) + 0.035 * sin(3.2 * a + angle);
          const d = age >= 0 && age < 1.65 ? hypot(x - source, (t + 0.52) * 480) - 560 * age : 0;
          const impulse =
            age >= 0 && age < 1.65 ? 0.1 * Math.min(1, age * 15) * sin(0.041 * d) * exp((-d * d) / 24000) * (1 - age / 1.65) : 0;
          const y = seam(x / 1440) + height * (t * (t < 0 ? crest : depth) - impulse * f);
          g.moveTo(x + r, y);
          g.arc(x, y, r, 0, PI * 2);
        }
        g.fill();
      }
      if ((age > -0.05 && age < 1.65) || Math.abs(target - phase) > 0.002) wake();
    }

    function wake() {
      if (visible && !frame && !reduce.matches) frame = requestAnimationFrame(draw);
    }

    function size() {
      compact = el.offsetWidth <= 760;
      if (!el.offsetWidth || !el.offsetHeight) return;
      height = (1440 * el.offsetHeight) / el.offsetWidth;
      const pixels = Math.min(3000, Math.ceil(el.offsetWidth * Math.min(devicePixelRatio, 2)));
      if (el.width === pixels && el.height === Math.round((pixels * height) / 1440)) return;
      el.width = pixels;
      el.height = Math.round((el.width * height) / 1440);
      ctx!.setTransform(el.width / 1440, 0, 0, el.height / height, 0, 0);
      cancelAnimationFrame(frame);
      draw(performance.now());
    }

    function move(e: PointerEvent) {
      if (!fine.matches || reduce.matches) return;
      target = (e.clientX / innerWidth - 0.5) * 1.5;
      wake();
    }

    function leave() {
      target = 0;
      wake();
    }

    function splash(e: MouseEvent) {
      if (reduce.matches) {
        dot.animate([{ opacity: 0.4 }, { opacity: 1 }], { duration: 160 });
        return;
      }
      const r = el.getBoundingClientRect();
      const falling = e.currentTarget === trigger;
      const now = performance.now();
      if (now < splashTime) return;
      source = falling ? 1140 : (1440 * (e.clientX - r.left)) / r.width;
      start = now + (falling ? 600 : 0);
      splashTime = start + 400;
      if (falling) {
        const b = trigger.getBoundingClientRect();
        const dx = r.left + (source * r.width) / 1440 - (b.left + b.width / 2);
        const dy = r.top + r.height * 0.58 - (b.top + b.height / 2);
        const arc = Array.from({ length: 31 }, (_, i) => {
          const t = i / 30;
          return {
            transform: `translate(${dx * (1 - (1 - t) ** 2)}px,${dy * (1.45 * t * t - 0.45 * t)}px)`,
            offset: t * 0.6,
            opacity: 1,
          };
        });
        flight?.cancel();
        flight = dot.animate(
          [
            ...arc,
            { ...arc[30], offset: 0.61, opacity: 0 },
            { transform: "translateY(-50%)", opacity: 0, offset: 0.8, easing: "cubic-bezier(.23,1,.32,1)" },
            { transform: "translateY(0)", opacity: 1 },
          ],
          { duration: 1000 },
        );
      }
      if (falling) impact = window.setTimeout(wake, 600);
      else wake();
    }

    function motion() {
      if (reduce.matches || !visible) {
        clearTimeout(impact);
        cancelAnimationFrame(frame);
        frame = 0;
        flight?.cancel();
        target = phase = 0;
        start = splashTime = -Infinity;
        draw(performance.now());
      }
    }

    const io = new IntersectionObserver(([entry]) => {
      visible = entry.isIntersecting;
      motion();
    });
    size();
    io.observe(host);
    reduce.addEventListener("change", motion);
    const ro = new ResizeObserver(size);
    ro.observe(el);
    host.addEventListener("pointermove", move);
    host.addEventListener("pointerleave", leave);
    el.addEventListener("click", splash);
    trigger.addEventListener("click", splash);
    return () => {
      clearTimeout(impact);
      io.disconnect();
      reduce.removeEventListener("change", motion);
      flight?.cancel();
      ro.disconnect();
      cancelAnimationFrame(frame);
      host.removeEventListener("pointermove", move);
      host.removeEventListener("pointerleave", leave);
      el.removeEventListener("click", splash);
      trigger.removeEventListener("click", splash);
    };
  }, []);

  return (
    <>
      <canvas ref={canvas} aria-hidden="true" />
      <button type="button" className="drop-dot" ref={drop} aria-label="Drop the dot into the wave">
        <span />
      </button>
    </>
  );
}
