import { useEffect, useState } from "react";
import "./interactive-workspace.css";

interface DemoServer {
  id: string;
  name: string;
  host: string;
  group: string;
  cpu: number;
  mem: string;
  memPct: number;
  diskPct: number;
  uptime: string;
  spark: string;
  commands: {
    label: string;
    cmd: string;
    lines: string[];
  }[];
}

const DEMO_SERVERS: DemoServer[] = [
  {
    id: "prod-api-01",
    name: "prod-api-01",
    host: "root@10.0.14.22:22",
    group: "Production",
    cpu: 14,
    mem: "1.4 / 4.0 GiB",
    memPct: 35,
    diskPct: 39,
    uptime: "42d 6h",
    spark: "0,26 18,22 36,24 54,18 72,20 90,14 108,16 126,12 144,15 162,13",
    commands: [
      {
        label: "nginx reload",
        cmd: "nginx -t && systemctl reload nginx",
        lines: [
          "nginx: the configuration file /etc/nginx/nginx.conf syntax is ok",
          "nginx: configuration file /etc/nginx/nginx.conf test is successful",
          "✓ nginx reloaded cleanly (0 dropped connections)",
        ],
      },
      {
        label: "pm2 status",
        cmd: "pm2 status --mini",
        lines: [
          "┌────┬──────────────┬─────────┬───────┬──────────┐",
          "│ id │ name         │ status  │ cpu   │ memory   │",
          "├────┼──────────────┼─────────┼───────┼──────────┤",
          "│ 0  │ api-gateway  │ online  │ 2.4%  │ 68.2 MiB │",
          "│ 1  │ webhooks     │ online  │ 0.8%  │ 41.0 MiB │",
          "└────┴──────────────┴─────────┴───────┴──────────┘",
        ],
      },
      {
        label: "tail logs",
        cmd: "tail -n 3 /var/log/nginx/access.log",
        lines: [
          '10.0.14.22 "GET /api/v1/health HTTP/1.1" 200 42ms',
          '10.0.14.18 "POST /api/v1/deployments HTTP/1.1" 201 118ms',
          '10.0.14.31 "GET /api/v1/metrics/summary HTTP/1.1" 200 19ms',
        ],
      },
    ],
  },
  {
    id: "worker-01",
    name: "worker-01",
    host: "ops@10.0.14.35:22",
    group: "Production",
    cpu: 28,
    mem: "2.1 / 8.0 GiB",
    memPct: 26,
    diskPct: 44,
    uptime: "19d 14h",
    spark: "0,24 18,16 36,19 54,11 72,15 90,12 108,18 126,10 144,13 162,11",
    commands: [
      {
        label: "queue depth",
        cmd: "redis-cli llen jobs:default && uptime",
        lines: [
          "(integer) 4",
          " 09:42:11 up 19 days, 14:22,  1 user,  load average: 0.41, 0.38, 0.35",
        ],
      },
      {
        label: "disk & ram",
        cmd: "df -h / /srv && free -h",
        lines: [
          "/dev/vda1   80G   35G   45G  44% /",
          "Mem:        7.8Gi  2.1Gi  4.9Gi  780Mi",
        ],
      },
    ],
  },
  {
    id: "db-primary",
    name: "db-primary",
    host: "postgres@10.0.20.10:22",
    group: "Data",
    cpu: 9,
    mem: "4.6 / 16.0 GiB",
    memPct: 29,
    diskPct: 52,
    uptime: "91d 2h",
    spark: "0,25 18,24 36,23 54,24 72,22 90,23 108,21 126,22 144,21 162,22",
    commands: [
      {
        label: "pg replication",
        cmd: "psql -c 'SELECT client_addr, state, sync_state FROM pg_stat_replication;'",
        lines: [
          " client_addr |   state   | sync_state",
          "-------------+-----------+------------",
          " 10.0.20.11  | streaming | async",
          "(1 row)",
        ],
      },
      {
        label: "backup status",
        cmd: "rclone lsl remote:pg-backups/daily | tail -n 2",
        lines: [
          " 418294012 2026-12-30 03:00:14 prod-2026-12-30.sql.zst",
          " 421048832 2026-12-31 03:00:12 prod-2026-12-31.sql.zst",
        ],
      },
    ],
  },
];

export function InteractiveWorkspace() {
  const [serverIndex, setServerIndex] = useState(0);
  const [cmdIndex, setCmdIndex] = useState(0);
  const [typedChars, setTypedChars] = useState<number>(999);
  const [showOutput, setShowOutput] = useState(true);

  const server = DEMO_SERVERS[serverIndex];
  const command = server.commands[cmdIndex] ?? server.commands[0];

  useEffect(() => {
    const prefersReduced =
      typeof window !== "undefined" &&
      window.matchMedia?.("(prefers-reduced-motion: reduce)").matches;
    if (prefersReduced) {
      setTypedChars(command.cmd.length);
      setShowOutput(true);
      return;
    }

    setTypedChars(0);
    setShowOutput(false);
    let pos = 0;
    let outputTimer: number | undefined;
    const typeTimer = window.setInterval(() => {
      pos += 2;
      if (pos >= command.cmd.length) {
        setTypedChars(command.cmd.length);
        window.clearInterval(typeTimer);
        outputTimer = window.setTimeout(() => setShowOutput(true), 120);
      } else {
        setTypedChars(pos);
      }
    }, 24);
    return () => {
      window.clearInterval(typeTimer);
      if (outputTimer !== undefined) window.clearTimeout(outputTimer);
    };
  }, [serverIndex, cmdIndex, command.cmd]);

  const handleSelectServer = (idx: number) => {
    setServerIndex(idx);
    setCmdIndex(0);
  };

  return (
    <div className="live-window" aria-label="Interactive Oars Native workspace preview">
      <div className="live-window__chrome">
        <div className="live-window__lights" aria-hidden="true">
          <span /><span /><span />
        </div>
        <div className="live-window__breadcrumb">
          <span>Oars</span>
          <span className="live-window__sep">›</span>
          <strong>{server.name}</strong>
          <span className="live-window__sep">›</span>
          <span>Terminal</span>
        </div>
        <div className="live-window__status">
          <span className="live-dot" aria-hidden="true" />
          <span>Connected · 72 MiB RAM</span>
        </div>
      </div>

      <div className="live-window__body">
        <aside className="live-window__sidebar" aria-label="Demo fleet servers">
          <div className="live-window__section-label">FLEET · 3 ONLINE</div>
          {DEMO_SERVERS.map((srv, idx) => (
            <button
              key={srv.id}
              type="button"
              className={`live-server${idx === serverIndex ? " live-server--active" : ""}`}
              aria-pressed={idx === serverIndex}
              onClick={() => handleSelectServer(idx)}
            >
              <span className="live-dot" aria-hidden="true" />
              <span className="live-server__meta">
                <strong>{srv.name}</strong>
                <span>{srv.group} · CPU {srv.cpu}%</span>
              </span>
            </button>
          ))}
          <div className="live-window__spark-card">
            <div className="live-window__spark-head">
              <span>Live telemetry</span>
              <strong>{server.cpu}% CPU</strong>
            </div>
            <svg viewBox="0 0 162 32" className="live-spark" aria-hidden="true">
              <polyline fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round" points={server.spark} />
            </svg>
            <div className="live-window__spark-foot">
              <span>RAM {server.memPct}%</span>
              <span>Disk {server.diskPct}%</span>
              <span>Up {server.uptime}</span>
            </div>
          </div>
        </aside>

        <div className="live-window__pane">
          <div className="live-pane__header">
            <div>
              <strong>{server.name}</strong>
              <span>{server.host}</span>
            </div>
            <div className="live-pane__chips" role="group" aria-label="Try a demo command">
              {server.commands.map((c, idx) => (
                <button
                  key={c.label}
                  type="button"
                  className={idx === cmdIndex ? "active" : ""}
                  onClick={() => setCmdIndex(idx)}
                >
                  {c.label}
                </button>
              ))}
            </div>
          </div>

          <div className="live-terminal" role="region" aria-live="polite" aria-label="Simulated SSH terminal output">
            <div className="live-terminal__line live-terminal__muted">
              Last login: Thu Dec 31 09:41:08 from 10.0.0.5 · Ghostty VT · SSH-2.0
            </div>
            <div className="live-terminal__line">
              <span className="live-terminal__prompt">root@{server.name}:~#</span>{" "}
              <span className="live-terminal__cmd">{command.cmd.slice(0, typedChars)}</span>
              {!showOutput && <span className="live-terminal__cursor" aria-hidden="true" />}
            </div>
            {showOutput && (
              <div className="live-terminal__output">
                {command.lines.map((line, i) => (
                  <div key={i} className={line.startsWith("✓") ? "live-terminal__ok" : ""}>
                    {line}
                  </div>
                ))}
                <div className="live-terminal__line live-terminal__prompt-idle">
                  <span className="live-terminal__prompt">root@{server.name}:~#</span>{" "}
                  <span className="live-terminal__cursor" aria-hidden="true" />
                </div>
              </div>
            )}
          </div>

          <div className="live-pane__metrics">
            <div><span>Processor</span><strong>{server.cpu}%</strong></div>
            <div><span>Memory</span><strong>{server.mem}</strong></div>
            <div><span>Storage</span><strong>{server.diskPct}% used</strong></div>
            <div><span>Engine</span><strong>Native · 0 WebViews</strong></div>
          </div>
        </div>
      </div>
    </div>
  );
}
