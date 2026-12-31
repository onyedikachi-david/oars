import { useState } from "react";
import benchmark from "../data/memory-benchmark.json";
import "./memory-benchmark.css";

const axisMaximum = 420;
const percentage = (value: number) => `${Math.min(100, value / axisMaximum * 100)}%`;

const baselineById: Record<string, { value: number; badge: string }> = {
  startup: { value: benchmark.previousBaseline.startup, badge: "−54% RAM" },
  idle15: { value: benchmark.previousBaseline.idle15, badge: "4.0× lighter" },
  monitor15: { value: benchmark.previousBaseline.monitor15, badge: "5.4× lighter" },
};

export function MemoryBenchmark() {
  const [replay, setReplay] = useState(0);

  return <section className="section memory-section" id="memory" aria-labelledby="memory-title">
    <div className="feature-copy memory-copy">
      <span className="section-label">Native vs. WebView · Apple M1</span>
      <h2 id="memory-title">15 connections.<br />About 72 MiB.</h2>
      <p>Dropping the embedded WebView cut physical RAM by over 4× at 15 live SSH sessions — and 5.4× with live monitoring active — on the exact same 8 GiB Apple M1 MacBook Air.</p>
      <div className="memory-highlights">
        <div><strong>72.2 MiB</strong><span>15 SSH · Native v0.8.0</span></div>
        <div><strong>291.3 MiB</strong><span>15 SSH · WebView v0.4.0</span></div>
      </div>
      <a className="inline-link" href="/benchmarks/oars-memory-v0.8.0.png" download>Download the chart <svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.7" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true"><path d="M12 3v12m-5-5 5 5 5-5M5 16v4h14v-4" /></svg></a>
    </div>
    <figure className="memory-chart" aria-label="Oars Native versus WebView memory benchmark">
      <div className="memory-chart__heading">
        <div><h3>Memory in use</h3><p>Side-by-side: v{benchmark.version} Native vs. v{benchmark.previousBaseline.version} WebView</p></div>
        <div className="memory-chart__legend" aria-hidden="true">
          <span><i className="legend-dot legend-dot--native" />Native</span>
          <span><i className="legend-dot legend-dot--webview" />WebView</span>
        </div>
      </div>
      <ol className="memory-chart__rows" aria-label="Measured memory use">
        {benchmark.rows.map(row => {
          const prev = baselineById[row.id];
          return <li key={row.id} className={`memory-chart__row${row.id === "idle15" ? " memory-chart__row--highlight" : ""}`}>
            <div className="memory-chart__label">
              <strong>{row.label}</strong>
              <span>{row.detail}</span>
            </div>
            <div className="memory-chart__value-group">
              {prev && <span className="memory-chart__delta">{prev.badge}</span>}
              <div className="memory-chart__value">
                {row.median.toFixed(1)} <small>MiB</small>
                <span className="memory-chart__sr-only"> native median (observed range {row.min.toFixed(1)} to {row.max.toFixed(1)} MiB), down from {prev?.value.toFixed(1)} MiB on WebView.</span>
              </div>
            </div>
            <div className="memory-chart__bars" aria-hidden="true">
              {prev && (
                <div className="memory-chart__bar-row">
                  <div className="memory-chart__track memory-chart__track--webview">
                    <div key={`wv-${replay}`} className={`memory-chart__marks${replay ? " memory-chart__marks--replay" : ""}`}>
                      <div className="memory-chart__fill memory-chart__fill--webview" style={{ width: percentage(prev.value) }} />
                    </div>
                  </div>
                  <span className="memory-chart__bar-tag">{prev.value.toFixed(0)} MiB</span>
                </div>
              )}
              <div className="memory-chart__bar-row">
                <div className="memory-chart__track">
                  <div key={`nat-${replay}`} className={`memory-chart__marks${replay ? " memory-chart__marks--replay" : ""}`}>
                    <div className="memory-chart__fill" style={{ width: percentage(row.median) }} />
                    <span className="memory-chart__range" style={{ insetInlineStart: percentage(row.min), width: percentage(row.max - row.min) }} />
                  </div>
                </div>
                <span className="memory-chart__bar-tag memory-chart__bar-tag--native">{row.median.toFixed(0)} MiB</span>
              </div>
            </div>
          </li>;
        })}
      </ol>
      <div className="memory-chart__axis" aria-hidden="true">
        {[0, 100, 200, 300, 400].map(tick => <span key={tick} style={{ insetInlineStart: percentage(tick) }}>{tick}</span>)}
      </div>
      <figcaption className="memory-chart__caption">
        <p>Median physical footprint (MiB) · range whiskers shown on Native bars</p>
        <div className="memory-chart__actions">
          <details><summary>Test details</summary><p>{benchmark.hardware} MacBook Air · {benchmark.ramGiB} GiB RAM · {benchmark.os}<br />{benchmark.build} · {benchmark.date}<br />{benchmark.warmupSeconds} s warm-up, then 12 samples over {benchmark.sampleWindowSeconds} s (compared with v{benchmark.previousBaseline.version} WebView on the same machine).</p></details>
          <button type="button" className="memory-chart__replay" onClick={() => setReplay(value => value + 1)}>
            <svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.7" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true"><path d="M20 7v5h-5M20 12a8 8 0 1 0-2.3 5.7" /></svg>
            Replay
          </button>
        </div>
      </figcaption>
    </figure>
  </section>;
}
