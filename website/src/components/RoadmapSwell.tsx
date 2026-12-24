import { githubUrl } from "../downloads";

const alerts = [
  { title: "Crashes & restarts", description: "A monitored process exits unexpectedly or keeps restarting." },
  { title: "Resource pressure", description: "CPU or memory stays high, or disk space and inodes run low." },
  { title: "Connection changes", description: "A server stops responding, disconnects, or comes back online." },
  { title: "Jobs & transfers", description: "A deployment, script, backup, or file transfer fails or finishes." },
  { title: "Certificate expiry", description: "A server’s TLS certificate is getting close to its expiry date." },
  { title: "Security changes", description: "A host key or server access changes, or repeated login failures are detected." },
];

const planned = [
  { title: "SSH tunnels", description: "Saved local, remote, and SOCKS tunnels for databases and private services." },
  { title: "Security reports", description: "Hardening checks, suggested fixes, and exportable reports." },
  { title: "Process management", description: "Inspect, restart, reload, and stop PM2 processes and system services." },
  { title: "AI web search & MCP", description: "Current documentation and external tools in reviewed AI workflows." },
];

const exploring = [
  { title: "Team workspaces", description: "Encrypted sync, shared vaults, terminal collaboration, SSO, and two-factor controls." },
  { title: "More connections", description: "Local shells, serial connections, Telnet, and X11 forwarding." },
  { title: "Plugins", description: "Add tools and adapt Oars to the way you work." },
  { title: "Mobile & browser", description: "Reach your servers from a phone, tablet, or browser." },
];

export function RoadmapSwell() {
  return (
    <section className="roadmap-swell" id="roadmap" aria-labelledby="roadmap-title">
      <div className="split-head">
        <h2 id="roadmap-title" style={{ maxWidth: "11ch" }}>
          What’s next for Oars.
        </h2>
        <div>
          Upcoming features and ideas we’re exploring. Not available yet; no release dates set.
          <br />
          <a href={`${githubUrl}/issues`}>Suggest a feature on GitHub</a>
        </div>
      </div>

      <div className="roadmap-lanes">
        <div className="roadmap-stage">
          <div className="roadmap-stage-head">
            <h3>Coming next</h3>
            <p>02 · Our next priorities</p>
          </div>
          <ul className="roadmap-items">
            <li className="roadmap-item">
              <h4>Oars for Windows</h4>
              <div>
                <p>Your Linux servers, in one workspace on your Windows PC.</p>
                <p className="roadmap-note">macOS &amp; Linux are available today.</p>
              </div>
            </li>
            <li className="roadmap-item">
              <h4>Desktop notifications</h4>
              <div>
                <p>Know when a server or job needs your attention while Oars is connected. Thresholds, quiet hours, and grouped alerts.</p>
                <details className="roadmap-alerts">
                  <summary>6 types of alerts</summary>
                  <ul>
                    {alerts.map((alert) => (
                      <li key={alert.title}>
                        <strong>{alert.title}</strong>
                        <p>{alert.description}</p>
                      </li>
                    ))}
                  </ul>
                </details>
              </div>
            </li>
          </ul>
        </div>

        <div className="roadmap-stage">
          <div className="roadmap-stage-head">
            <h3>Planned</h3>
            <p>04 · More server control</p>
          </div>
          <ul className="roadmap-items">
            {planned.map((item) => (
              <li className="roadmap-item" key={item.title}>
                <h4>{item.title}</h4>
                <div>
                  <p>{item.description}</p>
                </div>
              </li>
            ))}
          </ul>
        </div>

        <div className="roadmap-stage roadmap-stage--exploring">
          <div className="roadmap-stage-head">
            <h3>Exploring</h3>
            <p>04 · Longer-term ideas</p>
          </div>
          <ul className="roadmap-items">
            {exploring.map((item) => (
              <li className="roadmap-item" key={item.title}>
                <h4>{item.title}</h4>
                <div>
                  <p>{item.description}</p>
                </div>
              </li>
            ))}
          </ul>
        </div>
      </div>
    </section>
  );
}
