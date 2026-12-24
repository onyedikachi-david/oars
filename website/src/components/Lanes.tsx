import { useEffect, useRef, useState } from "react";
import { Choices } from "./Choices";

interface WorkflowStep {
  t0: number;
  cmd: string;
  at: [number, number, number];
}

interface WorkspaceLane {
  id: string;
  name: string;
  host: string;
  shot: string;
  alt: string;
  steps: WorkflowStep[];
}

const WALL = 6000;
const LANES: WorkspaceLane[] = [
  {
    id: "files",
    name: "Files",
    host: "prod-api-01",
    shot: "/screenshots/files-960.webp",
    alt: "Oars dual-pane SFTP file manager",
    steps: [
      { t0: 300, cmd: "sftp open /srv/api/releases", at: [0.68, 0.44, 600] },
      { t0: 2100, cmd: "upload api-v2.8.tar.gz -> remote", at: [0.54, 0.56, 2500] },
      { t0: 4200, cmd: "chmod 0640 .env.production", at: [0.74, 0.68, 4600] },
    ],
  },
  {
    id: "logs",
    name: "Logs",
    host: "db-primary",
    shot: "/screenshots/logs-960.webp",
    alt: "Oars live log viewer with source list and search",
    steps: [
      { t0: 500, cmd: "select source postgresql@16", at: [0.22, 0.36, 900] },
      { t0: 2400, cmd: "filter level=WARN slow_query", at: [0.62, 0.24, 2900] },
      { t0: 4400, cmd: "follow live tail (0 drops)", at: [0.58, 0.72, 4800] },
    ],
  },
  {
    id: "desktop",
    name: "Desktop",
    host: "worker-eu",
    shot: "/screenshots/desktop-960.webp",
    alt: "Oars embedded XFCE remote desktop over SSH tunnel",
    steps: [
      { t0: 400, cmd: "ssh -L 5901:127.0.0.1:5901 worker-eu", at: [0.46, 0.48, 1100] },
      { t0: 2700, cmd: "connect VNC · adaptive scaling", at: [0.52, 0.52, 3200] },
      { t0: 4600, cmd: "sync clipboard & fullscreen ready", at: [0.78, 0.2, 5100] },
    ],
  },
  {
    id: "deploy",
    name: "Deploy",
    host: "staging-02",
    shot: "/screenshots/deploy-960.webp",
    alt: "Oars deployment workflow planner",
    steps: [
      { t0: 600, cmd: "inspect git ref origin/main", at: [0.35, 0.42, 1300] },
      { t0: 2500, cmd: "review build + restart plan", at: [0.56, 0.58, 3000] },
      { t0: 4500, cmd: "verify healthcheck 200 OK", at: [0.7, 0.64, 5200] },
    ],
  },
  {
    id: "history",
    name: "History",
    host: "edge-proxy",
    shot: "/screenshots/history-960.webp",
    alt: "Oars recorded command history and audit trail",
    steps: [
      { t0: 700, cmd: "search command nginx -t", at: [0.42, 0.3, 1500] },
      { t0: 2800, cmd: "inspect exit code 0 · 142 ms", at: [0.64, 0.5, 3400] },
      { t0: 4700, cmd: "export local audit record", at: [0.8, 0.32, 5400] },
    ],
  },
];

const xAt = (ms: number) => 304 + (ms / WALL) * 598;

export function Lanes() {
  const root = useRef<HTMLElement>(null);
  const [trace, setTrace] = useState(false);
  const [zoom, setZoom] = useState<number | null>(null);
  const [playing, setPlaying] = useState(false);
  const position = useRef(0);
  const clock = useRef<HTMLOutputElement>(null);
  const rail = useRef<HTMLInputElement>(null);
  const head = useRef<SVGLineElement>(null);
  const [visible, setVisible] = useState(false);
  const started = useRef(false);

  function paint(ms: number) {
    position.current = ms;
    if (rail.current) {
      rail.current.value = String(ms);
      rail.current.style.setProperty("--played", (ms / WALL) * 100 + "%");
    }
    if (clock.current) {
      clock.current.textContent = (ms / 1000).toFixed(2) + " s";
    }
    if (head.current) {
      const x = String(xAt(ms));
      head.current.setAttribute("x1", x);
      head.current.setAttribute("x2", x);
    }
    if (!root.current) return;

    const actions = root.current.querySelectorAll<HTMLElement>(".command-list li");
    if (zoom !== null) {
      const steps = LANES[zoom].steps;
      actions.forEach((el, i) => {
        const active = ms >= steps[i].t0 && ms < (steps[i + 1]?.t0 ?? Infinity);
        if (active !== el.hasAttribute("data-active")) el.toggleAttribute("data-active", active);
      });
    }

    root.current.querySelectorAll<HTMLButtonElement>(".recordings > button").forEach((btn, i) => {
      const lane = LANES[i];
      if (!lane) return;
      const p = lane.steps.find((s) => ms >= s.at[2] && ms - s.at[2] < 480)?.at;
      const ring = btn.querySelector<HTMLElement>("i.tap-dot");
      btn.toggleAttribute("data-live", !!p);
      if (ring) {
        ring.hidden = !p;
        if (p) {
          ring.style.left = p[0] * 100 + "%";
          ring.style.top = p[1] * 100 + "%";
        }
      }
    });
  }

  useEffect(() => {
    const el = root.current;
    if (!el) return;
    const watcher = new IntersectionObserver(
      ([e]) => {
        const ready = e.isIntersecting && e.intersectionRatio >= 0.2;
        setVisible(ready);
        if (ready && !started.current) {
          started.current = true;
          if (!matchMedia("(prefers-reduced-motion: reduce)").matches) setPlaying(true);
          else paint(WALL);
        }
      },
      { threshold: 0.2 },
    );
    watcher.observe(el);
    return () => watcher.disconnect();
  }, []);

  useEffect(() => {
    if (!playing || !visible) {
      if (visible) paint(position.current);
      return;
    }
    let id = 0;
    const startMs = position.current >= WALL ? 0 : position.current;
    const base = performance.now() - startMs;
    function tick(now: number) {
      const time = Math.min(WALL, Math.max(0, now - base));
      paint(time);
      if (time >= WALL) {
        setPlaying(false);
        return;
      }
      id = requestAnimationFrame(tick);
    }
    id = requestAnimationFrame(tick);
    return () => cancelAnimationFrame(id);
  }, [playing, visible, trace, zoom]);

  return (
    <section id="modes" className="parallel" ref={root} aria-label="Workspace modes and SSH fleet">
      <div className="split-head">
        <h2>
          Less switching.
          <br />
          More done<em>.</em>
        </h2>
        <div>Keep up to 16 server views open, four panes per scroll section, and move between tools without losing your place.</div>
      </div>
      <Choices className="views" label="Workspace inspection view" value={trace}>
        <button
          type="button"
          aria-pressed={!trace}
          onClick={() => {
            setTrace(false);
            setZoom(null);
          }}
        >
          Workspace views
        </button>
        <button
          type="button"
          aria-pressed={trace}
          onClick={() => {
            setTrace(true);
            setZoom(null);
          }}
        >
          SSH flow
        </button>
        <span className="views-note">macOS &amp; Linux · Plain SSH</span>
      </Choices>

      <div className={zoom === null ? "recordings" : "recordings enlarged"} hidden={trace}>
        {LANES.map((lane, i) => (
          <button
            type="button"
            key={lane.id}
            hidden={zoom !== null && zoom !== i}
            aria-label={zoom === null ? `Inspect ${lane.name} view` : "Show all workspace views"}
            onClick={() => setZoom(zoom === null ? i : null)}
          >
            <span>
              <img src={lane.shot} width={960} height={600} loading="lazy" decoding="async" alt={lane.alt} />
              <i className="tap-dot" hidden />
            </span>
            {lane.name}
          </button>
        ))}
        {zoom !== null && (
          <div className="command-list">
            <button type="button" onClick={() => setZoom(null)}>
              All workspace views
            </button>
            <ol>
              {LANES[zoom].steps.map((step) => (
                <li key={step.t0}>
                  <button
                    type="button"
                    onClick={() => {
                      setPlaying(false);
                      paint(step.at[2]);
                    }}
                  >
                    {step.cmd}
                  </button>
                </li>
              ))}
            </ol>
          </div>
        )}
      </div>

      <div className="paths" hidden={!trace}>
        <svg viewBox="0 0 1200 480" aria-label="Five parallel SSH sessions fanned out from one Oars workspace" role="img">
          {LANES.map((lane, i) => {
            const y = 80 * (i + 1);
            return (
              <g key={lane.id}>
                {Array.from({ length: 13 }, (_, j) => (
                  <path
                    key={j}
                    d={"M-4 " + (211 + j * 5) + " C 96 " + (130 + j * 8) + " 170 " + y + " 304 " + y + " H906"}
                    fill="none"
                    stroke="currentColor"
                    strokeWidth={j === 6 ? 4 : 1.8}
                    strokeDasharray=".1 5.5"
                    strokeLinecap="round"
                  />
                ))}
                {lane.steps.map((step) => (
                  <g key={step.t0} transform={"translate(" + xAt(step.at[2]) + " " + y + ")"}>
                    {[-2, -1, 0, 1, 2].map((n) => (
                      <path
                        key={n}
                        stroke="currentColor"
                        strokeWidth="3"
                        strokeDasharray="3 3"
                        d={"M" + n * 6 + " " + (-24 + 8 * Math.abs(n)) + "v" + (48 - 16 * Math.abs(n))}
                      />
                    ))}
                    <circle r="6" fill="var(--t1)" />
                  </g>
                ))}
                <text x="938" y={y + 10} fill="var(--t1)">
                  {lane.host}
                </text>
              </g>
            );
          })}
          <line x1="304" x2="304" y1="28" y2="452" stroke="var(--t1)" strokeWidth="2" ref={head} />
        </svg>
      </div>

      <div className="transport">
        <button type="button" className="watch" onClick={() => setPlaying(!playing)}>
          <i aria-hidden="true">{playing ? "Ⅱ" : "▶"}</i>
          {playing ? "Pause" : "Play"}
        </button>
        <input
          type="range"
          aria-label="Workspace timeline position in milliseconds"
          min="0"
          max={WALL}
          defaultValue={0}
          ref={rail}
          onChange={(e) => {
            setPlaying(false);
            paint(+e.target.value);
          }}
        />
        <output ref={clock}>0.00 s</output>
      </div>
    </section>
  );
}
