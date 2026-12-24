import { BEACON, halftone, METRICS, WIDTH, wordPath } from "../lib/brand";
import { Swell, Setup } from "./Swell";

export const INSTALL_COMMAND = "brew install --cask onyedikachi-david/tap/oars";

function print(pitch: number) {
  let mid = "";
  let tail = "";
  for (const { x, y, r } of halftone(pitch, (u) => {
    const t = Math.min(1, Math.max(0, (u * WIDTH - 184) / 152));
    return 0.72 + 0.78 * (1 - t) ** 2.25;
  })) {
    if (x < 182 || r < pitch * 0.24) continue;
    const a = Math.round(r * 100) / 100;
    const arc = `a${a} ${a} 0 1 0`;
    const dot = `M${x} ${(y - a).toFixed(2)}${arc} 0 ${2 * a}${arc} 0 -${2 * a}Z`;
    if (x < 248) mid += dot;
    else tail += dot;
  }

  return (
    <>
      <path d={mid} clipPath="url(#v)" />
      <path d={tail} />
    </>
  );
}

const desktop = print(3.2);
const mobile = print(5.4);
const letters = wordPath(false);
const VIEW = `0 ${METRICS.top} ${WIDTH} ${METRICS.height}`;

export function Hero({
  downloadCount,
  onDownload,
}: {
  downloadCount: number | null;
  onDownload: (platform: "macos" | "linux") => void;
}) {
  return (
    <section className="swell" aria-label="Oars">
      <h1>
        <span className="vh">Oars — Your servers. One calm workspace.</span>
        <svg viewBox={VIEW} aria-hidden="true">
          <defs>
            <clipPath id="v">
              <path d={letters} clipRule="evenodd" />
            </clipPath>
            <clipPath id="solid">
              <rect x="0" y={METRICS.top} width="182" height={METRICS.height} />
            </clipPath>
          </defs>
          <path d={letters} fill="currentColor" fillRule="evenodd" clipPath="url(#solid)" />
          <g className="print" fill="currentColor">
            <g>{desktop}</g>
            <g>{mobile}</g>
          </g>
          <circle className="tittle" cx={BEACON.x} cy={BEACON.y} r={BEACON.r} fill="var(--swell)" />
        </svg>
      </h1>
      <p>Your servers. One calm workspace over SSH.</p>
      <Setup command={INSTALL_COMMAND} downloadCount={downloadCount} onDownload={onDownload} />
      <Swell />
    </section>
  );
}
