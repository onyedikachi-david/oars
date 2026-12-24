import { useEffect, useRef, type CSSProperties } from "react";
import { ACCENT, DISPLAY_RAMP, halftone, lit, METRICS, WIDTH, wordPath } from "../lib/brand";

const VIEW = `0 ${METRICS.top} ${WIDTH} ${METRICS.height}`;
const SOLID = wordPath(true);
const DOTS = halftone(6.5, DISPLAY_RAMP, true);
const SWEEP = Math.round(WIDTH * 0.62);

export function FootMark() {
  const ref = useRef<HTMLDivElement>(null);

  useEffect(() => {
    const el = ref.current;
    if (!el || matchMedia("(prefers-reduced-motion: reduce)").matches) return;
    el.dataset.arm = "";
    const io = new IntersectionObserver(
      ([e]) => {
        if (!e.isIntersecting) return;
        el.dataset.in = "";
        io.disconnect();
      },
      { threshold: 0.3 },
    );
    io.observe(el);
    return () => io.disconnect();
  }, []);

  return (
    <div ref={ref} className="fmark" aria-hidden="true" style={{ "--sweep": `${SWEEP}px` } as CSSProperties}>
      <svg viewBox={VIEW}>
        <defs>
          <linearGradient id="oars-fm-g" gradientUnits="userSpaceOnUse" x1="0" x2={WIDTH} y1="0" y2="0">
            <stop offset="0.5" stopColor="#fff" stopOpacity="0" />
            <stop offset="0.76" stopColor="#fff" />
          </linearGradient>
          <mask id="oars-fm-m" maskUnits="userSpaceOnUse" x={-WIDTH} y={METRICS.top - 20} width={WIDTH * 3} height={METRICS.height + 40}>
            <rect className="sweep" x={-WIDTH} y={METRICS.top - 20} width={WIDTH * 3} height={METRICS.height + 40} fill="url(#oars-fm-g)" />
          </mask>
          <clipPath id="oars-fm-c">
            <path clipRule="evenodd" d={SOLID} />
          </clipPath>
        </defs>
        <g fill="currentColor">
          <g clipPath="url(#oars-fm-c)" className="dots">
            {DOTS.map((d, idx) => {
              const delay = Math.round(d.u * 850 + ((d.y - METRICS.top) / METRICS.height) * 140);
              return (
                <circle
                  key={idx}
                  cx={Math.round(d.x * 100) / 100}
                  cy={Math.round(d.y * 100) / 100}
                  r={Math.round(d.r * 100) / 100}
                  fill={lit(d) ? ACCENT : undefined}
                  style={{ "--d": `${delay}ms` } as CSSProperties}
                />
              );
            })}
          </g>
          <path mask="url(#oars-fm-m)" fillRule="evenodd" d={SOLID} />
        </g>
      </svg>
    </div>
  );
}
