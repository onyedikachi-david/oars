import { useState, useRef, useEffect, type CSSProperties } from "react";
import benchmark from "../data/memory-benchmark.json";
import { useReveal } from "./useReveal";
import { Choices } from "./Choices";
import { speedArt } from "./speed-art";

const format = (n: number) => n.toLocaleString("en-US", { maximumFractionDigits: 1 });

interface BenchRow {
  label: string;
  headline: string;
  display: string;
  columns: string[];
  highlight?: string;
  race?: { label: string; median: number; min: number; max: number }[];
}

interface BenchGroup {
  name: string;
  headers: string[];
  hasHighlight?: boolean;
  note: string;
  href: string;
  hrefLabel: string;
  rows: BenchRow[];
}

const startup = benchmark.rows[0];
const idle15 = benchmark.rows[1];
const monitor15 = benchmark.rows[2];
const perConn = (idle15.median - startup.median) / 15;
const amortized15 = idle15.median / 15;
const amortizedMon = monitor15.median / 15;

const GROUPS: BenchGroup[] = [
  {
    name: `${benchmark.hardware} · ${benchmark.ramGiB} GB`,
    headers: ["Median", "Observed range"],
    hasHighlight: true,
    note: `Oars v${benchmark.version} (${benchmark.build}) on ${benchmark.hardware} MacBook Air · ${benchmark.ramGiB} GiB RAM · ${benchmark.os} · ${benchmark.warmupSeconds} s warmup, ${benchmark.sampleWindowSeconds} s window, 12 samples.`,
    href: "/benchmarks/oars-memory-v0.4.0.png",
    hrefLabel: "Download benchmark chart",
    rows: [
      {
        label: "15 SSH connections",
        headline: "for 15 idle SSH sessions and four visible panes.",
        display: `${Math.round(idle15.median)} MiB`,
        columns: [`${format(idle15.median)} MiB`, `${format(idle15.min)}–${format(idle15.max)} MiB`],
        highlight: `${format(perConn)} MiB/srv`,
        race: [
          { label: "No connections", median: startup.median, min: startup.min, max: startup.max },
          { label: "15 SSH sessions", median: idle15.median, min: idle15.min, max: idle15.max },
          { label: "With monitoring", median: monitor15.median, min: monitor15.min, max: monitor15.max },
        ],
      },
      {
        label: "No connections",
        headline: "at startup, including WebKit helpers.",
        display: `${Math.round(startup.median)} MiB`,
        columns: [`${format(startup.median)} MiB`, `${format(startup.min)}–${format(startup.max)} MiB`],
        highlight: "0.2 MiB spread",
        race: [
          { label: "No connections", median: startup.median, min: startup.min, max: startup.max },
          { label: "15 SSH sessions", median: idle15.median, min: idle15.min, max: idle15.max },
          { label: "With monitoring", median: monitor15.median, min: monitor15.min, max: monitor15.max },
        ],
      },
      {
        label: "With live monitoring",
        headline: "with 15 SSH connections and live telemetry.",
        display: `${Math.round(monitor15.median)} MiB`,
        columns: [`${format(monitor15.median)} MiB`, `${format(monitor15.min)}–${format(monitor15.max)} MiB`],
        highlight: `${format(amortizedMon)} MiB/srv`,
        race: [
          { label: "No connections", median: startup.median, min: startup.min, max: startup.max },
          { label: "15 SSH sessions", median: idle15.median, min: idle15.min, max: idle15.max },
          { label: "With monitoring", median: monitor15.median, min: monitor15.min, max: monitor15.max },
        ],
      },
      {
        label: "Incremental per server",
        headline: "added per additional SSH session above idle startup.",
        display: `${format(perConn)} MiB`,
        columns: [`${format(perConn)} MiB`, `15 sessions`],
        highlight: "Native SSH",
      },
    ],
  },
  {
    name: "Per-server cost",
    headers: ["Per server", "Fleet total"],
    hasHighlight: true,
    note: `Derived from the same 15-connection ${benchmark.hardware} test (v${benchmark.version}, ${benchmark.date}).`,
    href: "/benchmarks/oars-memory-v0.4.0.png",
    hrefLabel: "Download benchmark chart",
    rows: [
      {
        label: "Incremental per SSH server",
        headline: "added per connected Linux server above startup.",
        display: `${format(perConn)} MiB`,
        columns: [`${format(perConn)} MiB`, `+${format(idle15.median - startup.median)} MiB`],
        highlight: "15 servers",
      },
      {
        label: "Amortized across 15 servers",
        headline: "whole-app RAM divided across 15 open SSH servers.",
        display: `${format(amortized15)} MiB`,
        columns: [`${format(amortized15)} MiB`, `${format(idle15.median)} MiB`],
        highlight: "4 panes",
      },
      {
        label: "With live monitor active",
        headline: "per server with CPU, memory, and process streaming.",
        display: `${format(amortizedMon)} MiB`,
        columns: [`${format(amortizedMon)} MiB`, `${format(monitor15.median)} MiB`],
        highlight: "No agent",
      },
    ],
  },
  {
    name: "Workspace design",
    headers: ["Shipped", "How it works"],
    note: "Terminals, files, logs, and monitoring run directly over SSH without installing an Oars daemon on your servers.",
    href: "#workspace",
    hrefLabel: "Inspect the workspace",
    rows: [
      {
        label: "Simultaneous server views",
        headline: "kept open side by side in one local window.",
        display: "16 views",
        columns: ["16 views", "4 panes per scroll section"],
      },
      {
        label: "Remote server agents",
        headline: "required on your Linux hosts for SSH, SFTP, and logs.",
        display: "0 agents",
        columns: ["0 binaries", "Direct SSH + OS keychain"],
      },
      {
        label: "Startup stability",
        headline: "observed spread across 12 samples over 60 seconds.",
        display: "0.2 MiB",
        columns: ["0.2 MiB", `${format(startup.min)}–${format(startup.max)} MiB`],
      },
    ],
  },
];

const TOP = 3;

function SpeedFigure({ title }: { title: string }) {
  const ref = useRef<HTMLButtonElement>(null);
  useEffect(() => {
    const button = ref.current;
    if (!button) return;
    const canvas = button.querySelector("canvas")!;
    const motion = matchMedia("(prefers-reduced-motion: reduce)");
    const font = "700 460px " + getComputedStyle(canvas).fontFamily;
    let art: ReturnType<typeof speedArt> = null;
    let visible = false;
    let paused = false;
    let elapsed = 0;
    let last = 0;
    let frame = 0;

    function animate(now: number) {
      elapsed += Math.min(64, Math.max(0, now - last));
      last = now;
      art?.draw(elapsed);
      frame = requestAnimationFrame(animate);
    }

    function sync() {
      cancelAnimationFrame(frame);
      button!.disabled = motion.matches || !art;
      button!.setAttribute("aria-label", button!.disabled ? title : title + (paused ? ", resume animation" : ", pause animation"));
      if (motion.matches) {
        elapsed = 0;
        art?.draw(0);
      } else if (art && visible && !document.hidden && !paused) {
        last = performance.now();
        frame = requestAnimationFrame(animate);
      }
    }

    function toggle() {
      paused = !paused;
      sync();
    }

    function redraw() {
      art?.dispose();
      art = speedArt(canvas, title, font);
      art?.resize();
      art?.draw(elapsed);
      canvas.toggleAttribute("data-ready", !!art);
      sync();
    }

    function lost(event: Event) {
      event.preventDefault();
      art = null;
      canvas.removeAttribute("data-ready");
      sync();
    }

    const resize = new ResizeObserver(() => {
      const width = Math.min(2400, Math.round(canvas.clientWidth * Math.min(devicePixelRatio, 2)));
      if (!width || canvas.width === width) return;
      canvas.width = width;
      canvas.height = Math.round((width * 505) / 2100);
      art?.resize();
      art?.draw(elapsed);
    });
    const observer = new IntersectionObserver(([entry]) => {
      visible = entry.isIntersecting;
      sync();
    });
    resize.observe(canvas);
    canvas.addEventListener("webglcontextlost", lost);
    canvas.addEventListener("webglcontextrestored", redraw);
    observer.observe(canvas);
    document.addEventListener("visibilitychange", sync);
    motion.addEventListener("change", sync);
    button.addEventListener("click", toggle);

    let alive = true;
    if (document.fonts.check(font)) redraw();
    else {
      document.fonts.load(font).then(() => {
        if (alive) redraw();
      });
    }

    return () => {
      alive = false;
      canvas.removeAttribute("data-ready");
      observer.disconnect();
      resize.disconnect();
      canvas.removeEventListener("webglcontextlost", lost);
      canvas.removeEventListener("webglcontextrestored", redraw);
      art?.dispose();
      document.removeEventListener("visibilitychange", sync);
      motion.removeEventListener("change", sync);
      button.removeEventListener("click", toggle);
      cancelAnimationFrame(frame);
    };
  }, [title]);

  return (
    <button ref={ref} type="button" className="figure-time" aria-label={title}>
      <canvas width={2100} height={505} aria-hidden="true" />
      <strong className={title.length > 5 ? "long-time" : ""}>{title}</strong>
    </button>
  );
}

// Illustrative ticks interpolated across each row's recorded [min, max] range around its median.
function rangeTicks(min: number, median: number, max: number): number[] {
  const weights = [0, 0.14, 0.28, 0.39, 0.46, 0.5, 0.51, 0.57, 0.68, 0.79, 0.91, 1];
  return weights.map((w) => {
    if (w <= 0.5) return min + (median - min) * (w * 2);
    return median + (max - median) * ((w - 0.5) * 2);
  });
}

function Race({
  rows,
  activeLabel,
  run,
  play,
}: {
  rows: { label: string; median: number; min: number; max: number }[];
  activeLabel: string;
  run: number;
  play: () => void;
}) {
  const stage = useReveal(0.45);
  const end = 500;
  return (
    <div className="race-demo" ref={stage}>
      <div className="race-bar">
        <button type="button" className="watch" onClick={play}>
          <i aria-hidden="true">▶</i>Replay range
        </button>
        <span>Bars show median RAM. Illustrative ticks span the observed min–max range.</span>
      </div>
      <div key={activeLabel + run} className="race-plot">
        {rows.map((item) => {
          const ticks = rangeTicks(item.min, item.median, item.max);
          const duration = Math.round((item.median / end) * 1100);
          return (
            <div className="race-row" data-active={item.label === activeLabel ? "" : undefined} key={item.label}>
              <span>{item.label}</span>
              <div className="race-track" aria-hidden="true">
                <div className="race-fill" style={{ width: (item.median / end) * 100 + "%", animationDuration: duration + "ms" }} />
                {ticks.map((n, j) => (
                  <i key={j} style={{ left: (n / end) * 100 + "%", animationDelay: Math.round((n / end) * 1100) + "ms" }} />
                ))}
              </div>
              <span style={{ animationDelay: duration + "ms" }}>{format(item.median)} MiB</span>
            </div>
          );
        })}
        <div className="race-axis" aria-hidden="true">
          {[0, 125, 250, 375, 500].map((val, idx) => (
            <span key={val}>
              {val}
              {idx === 4 ? " MiB" : ""}
            </span>
          ))}
        </div>
      </div>
    </div>
  );
}

export function Speed() {
  const [run, setRun] = useState(0);
  const [tab, setTab] = useState(0);
  const [selected, select] = useState(0);
  const data = GROUPS[tab];
  const row = data.rows[selected] ?? data.rows[0];
  const rest = data.rows.slice(TOP);
  const cols = { "--cols": data.headers.length + (data.hasHighlight ? 1 : 0) } as CSSProperties;

  const timing = (r: BenchRow, i: number) => (
    <button
      type="button"
      className="time-row"
      aria-pressed={i === selected}
      key={r.label}
      onClick={(e) => {
        setRun(0);
        select(i);
        const section = e.currentTarget.closest("section")!;
        if (section.getBoundingClientRect().top < -80) section.scrollIntoView({ block: "start" });
      }}
    >
      <span>{r.label}</span>
      {r.columns.map((val, j) => (
        <span key={j}>
          <small>{data.headers[j]}</small>
          {val}
        </span>
      ))}
      {data.hasHighlight && <b>{r.highlight}</b>}
    </button>
  );

  return (
    <section className="velocity" id="speed" aria-label="Memory benchmarks">
      <Choices className="platforms" label="Benchmark view" value={tab}>
        {GROUPS.map((g, i) => (
          <button
            type="button"
            key={g.name}
            aria-pressed={tab === i}
            onClick={() => {
              setRun(0);
              select(0);
              setTab(i);
            }}
          >
            {g.name}
          </button>
        ))}
      </Choices>
      <div className="result" aria-live="polite">
        <SpeedFigure title={row.display} />
        <h2>{row.headline}</h2>
      </div>
      {row.race && (
        <Race
          key={"race-" + data.name}
          rows={row.race}
          activeLabel={row.label === "15 SSH connections" ? "15 SSH sessions" : row.label === "With live monitoring" ? "With monitoring" : row.label}
          run={run}
          play={() => setRun((n) => n + 1)}
        />
      )}
      <div className="times" style={cols}>
        <div className="time-row">
          <span>Workload</span>
          {data.headers.map((h) => (
            <span key={h}>{h}</span>
          ))}
          {data.hasHighlight && <span>Highlight</span>}
        </div>
        {data.rows.slice(0, TOP).map(timing)}
      </div>
      <details key={data.name} className="timings">
        <summary>
          {rest.length ? (
            <>
              <span>See {rest.length} more</span>
              <span>See less</span>
            </>
          ) : (
            "About this benchmark"
          )}
        </summary>
        {rest.length > 0 && (
          <div className="times" style={cols}>
            {rest.map((r, i) => timing(r, i + TOP))}
          </div>
        )}
        <div className="method">
          <span>{data.note}</span>
          <a href={data.href} download={data.href.endsWith(".png") ? true : undefined}>
            {data.hrefLabel}
          </a>
        </div>
        {tab === 0 && (
          <details>
            <summary>What is included in these numbers?</summary>
            Whole-app resident memory, including WebKit helper processes, measured on an {benchmark.hardware} MacBook Air ({benchmark.ramGiB} GiB RAM,{" "}
            {benchmark.os}) after a {benchmark.warmupSeconds}-second warmup across 12 samples over {benchmark.sampleWindowSeconds} seconds.
          </details>
        )}
      </details>
    </section>
  );
}

const proofMetrics = [
  {
    key: "total",
    label: "Total RAM",
    unit: 5,
    unitName: "MiB",
    heading: ["15 servers.", "291 MiB."],
    rows: [
      { name: "No connections", sub: "App open · 0 SSH", val: startup.median, fmt: `${format(startup.median)} MiB` },
      { name: "15 SSH sessions", sub: "Idle SSH · 4 panes", val: idle15.median, fmt: `${format(idle15.median)} MiB` },
      { name: "With monitoring", sub: "15 SSH · live monitor", val: monitor15.median, fmt: `${format(monitor15.median)} MiB` },
    ],
  },
  {
    key: "perServer",
    label: "Per server",
    unit: 0.5,
    unitName: "MiB",
    heading: ["10.5 MiB", "per server."],
    rows: [
      { name: "Incremental SSH", sub: "Above idle startup", val: perConn, fmt: `${format(perConn)} MiB` },
      { name: "Amortized (15)", sub: "Whole app ÷ 15", val: amortized15, fmt: `${format(amortized15)} MiB` },
      { name: "With monitoring", sub: "Whole app ÷ 15", val: amortizedMon, fmt: `${format(amortizedMon)} MiB` },
    ],
  },
  {
    key: "spread",
    label: "Observed spread",
    unit: 1,
    unitName: "MiB",
    heading: ["Steady over", "60 seconds."],
    rows: [
      { name: "No connections", sub: `${format(startup.min)}–${format(startup.max)} MiB`, val: Math.max(1, startup.max - startup.min), fmt: `${format(startup.max - startup.min)} MiB` },
      { name: "15 SSH sessions", sub: `${format(idle15.min)}–${format(idle15.max)} MiB`, val: idle15.max - idle15.min, fmt: `${format(idle15.max - idle15.min)} MiB` },
      { name: "With monitoring", sub: `${format(monitor15.min)}–${format(monitor15.max)} MiB`, val: monitor15.max - monitor15.min, fmt: `${format(monitor15.max - monitor15.min)} MiB` },
    ],
  },
] as const;

export function Proof() {
  const [metric, set] = useState(0);
  const [run, count] = useState(0);
  const current = proofMetrics[metric];
  const maxVal = Math.max(...current.rows.map((r) => r.val));
  const chart = useReveal(0.4);

  return (
    <section className="proof" id="footprint" aria-label="Memory footprint breakdown">
      <div className="split-head">
        <h2>
          {current.heading[0]}
          <br />
          {current.heading[1]}
        </h2>
        <div>
          Measured across 15 connected Linux servers with four terminal panes visible on an 8 GB Apple M1.
          <br />
          <a href="/benchmarks/oars-memory-v0.4.0.png" download>
            Download the benchmark PNG
          </a>
        </div>
      </div>
      <Choices className="metric-btns" label="Footprint metric" value={metric}>
        {proofMetrics.map((m, i) => (
          <button
            type="button"
            key={m.key}
            aria-pressed={metric === i}
            onClick={() => {
              set(i);
              count(run + 1);
            }}
          >
            {m.label}
          </button>
        ))}
        <button type="button" onClick={() => count(run + 1)}>
          ▶ Replay
        </button>
      </Choices>
      <div className="totals" ref={chart}>
        {current.rows.map((row, i) => (
          <div className="metric-row" key={`${metric}-${run}-${i}`}>
            <div>
              {row.name}
              <small>{row.sub}</small>
            </div>
            <div
              className="dot-field"
              aria-hidden="true"
              style={{ "--duration": Math.max(350, (1450 * row.val) / maxVal) + "ms" } as CSSProperties}
            >
              {Array.from({ length: Math.max(1, Math.round(row.val / current.unit)) }, (_, j) => (
                <i key={j} />
              ))}
            </div>
            <b>{row.fmt}</b>
          </div>
        ))}
      </div>
      <p>
        One dot ≈ {format(current.unit)} {current.unitName}
      </p>
      <p>
        Oars v{benchmark.version} · {benchmark.build} · {benchmark.hardware} ({benchmark.ramGiB} GiB) · {benchmark.os} · {benchmark.date}
      </p>
    </section>
  );
}
