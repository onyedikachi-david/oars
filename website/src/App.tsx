import { useEffect, useState } from "react";
import { Analytics, track } from "@vercel/analytics/react";
import { InteractiveWorkspace } from "./components/InteractiveWorkspace";
import { ProductShot, ScreenshotGallery } from "./components/ProductScreenshots";
import { MemoryBenchmark } from "./components/MemoryBenchmark";
import { Roadmap } from "./components/Roadmap";
import {
  type DownloadPlatform,
  detectUserPlatform,
  downloads,
  fetchDownloadStats,
  formatDownloadCount,
  githubUrl,
  packageManagerCommands,
  recordLocalDownload,
  sponsorUrl,
} from "./downloads";
import "./landing.css";

type SiteTheme = "light" | "dark";
const THEME_STORAGE_KEY = "oars:site-theme";

function Icon({
  name,
}: {
  name: "download" | "star" | "heart" | "arrow" | "terminal" | "desktop" | "files" | "copy" | "check" | "sun" | "moon" | "shield" | "sparkles" | "cpu";
}) {
  const paths = {
    download: "M12 3v12m-5-5 5 5 5-5M5 16v4h14v-4",
    star: "m12 3 2.8 5.7 6.2.9-4.5 4.4 1.1 6.2-5.6-3-5.6 3 1.1-6.2L3 9.6l6.2-.9Z",
    heart: "M19 14c1.49-1.46 3-3.21 3-5.5A5.5 5.5 0 0 0 16.5 3c-1.76 0-3 .5-4.5 2-1.5-1.5-2.74-2-4.5-2A5.5 5.5 0 0 0 2 8.5c0 2.3 1.5 4.05 3 5.5l7 7Z",
    arrow: "M5 12h14m-6-6 6 6-6 6",
    terminal: "m5 6 5 6-5 6m8 0h6",
    desktop: "M3 4h18v13H3ZM12 17v4m-4 0h8",
    files: "M3 6h7l2 3h9v11H3Zm0 0V3h7l2 3h7v3",
    copy: "M9 9h11v11H9zM5 15H4a1 1 0 0 1-1-1V4a1 1 0 0 1 1-1h10a1 1 0 0 1 1 1v1",
    check: "m5 13 4 4L19 7",
    sun: "M12 4V2m0 20v-2M4.93 4.93 3.51 3.51m16.98 16.98-1.42-1.42M2 12h2m16 0h2M4.93 19.07l-1.42 1.42M20.49 3.51l-1.42 1.42M12 16a4 4 0 1 0 0-8 4 4 0 0 0 0 8Z",
    moon: "M21 12.79A9 9 0 1 1 11.21 3 7 7 0 0 0 21 12.79Z",
    shield: "m12 3 8 3v6c0 5-8 9-8 9s-8-4-8-9V6zM9 12l2 2 4-4",
    sparkles: "M12 3l1.6 4.4L18 9l-4.4 1.6L12 15l-1.6-4.4L6 9l4.4-1.6L12 3ZM19 15l.8 2.2L22 18l-2.2.8L19 21l-.8-2.2L16 18l2.2-.8L19 15Z",
    cpu: "M9 9h6v6H9zM5 9H3m2 6H3m18-6h-2m2 6h-2M9 5V3m6 2V3M9 21v-2m6 2v-2M7 5h10a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H7a2 2 0 0 1-2-2V7a2 2 0 0 1 2-2Z",
  };
  return (
    <svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.75" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true">
      <path d={paths[name]} />
    </svg>
  );
}

const PLATFORM_META: Record<
  DownloadPlatform,
  { label: string; button: string; href: string; badge: string }
> = {
  macos: { label: "macOS", button: "Download for macOS", href: downloads.macos, badge: "Apple Silicon & Intel" },
  windows: { label: "Windows", button: "Download for Windows", href: downloads.windows, badge: "x64 & ARM64 · .exe / .msi" },
  linux: { label: "Linux", button: "Download for Linux", href: downloads.linux, badge: "x86_64 & ARM64 · GTK4" },
};

function DownloadButtons({
  preferred,
  onDownload,
}: {
  preferred: DownloadPlatform;
  onDownload?: (platform: DownloadPlatform) => void;
}) {
  const ordered: DownloadPlatform[] = [
    preferred,
    ...((["macos", "windows", "linux"] as const).filter((p) => p !== preferred)),
  ];
  return (
    <div className="download-buttons">
      {ordered.map((platform, index) => {
        const meta = PLATFORM_META[platform];
        return (
          <a
            key={platform}
            className={`cta ${index === 0 ? "cta-primary" : "cta-secondary"}`}
            href={meta.href}
            onClick={() => onDownload?.(platform)}
          >
            <Icon name="download" />
            {meta.button}
          </a>
        );
      })}
    </div>
  );
}

function CopyCommand({ label, command }: { label: string; command: string }) {
  const [copied, setCopied] = useState(false);
  const handleCopy = () => {
    if (typeof navigator !== "undefined" && navigator.clipboard) {
      navigator.clipboard
        .writeText(command)
        .then(() => {
          setCopied(true);
          window.setTimeout(() => setCopied(false), 1800);
        })
        .catch(() => {});
    }
  };
  return (
    <div className="pkg-command">
      <span className="pkg-command__label">{label}</span>
      <code>{command}</code>
      <button type="button" className="pkg-command__copy" onClick={handleCopy} aria-label={`Copy ${label} command`}>
        <Icon name={copied ? "check" : "copy"} />
      </button>
    </div>
  );
}

const heroModes = [
  { id: "live", title: "Interactive demo", icon: "terminal" as const, caption: "Click any server or command below to preview Oars Native's fleet shell." },
  { id: "monitor", title: "Live monitor", icon: "cpu" as const, shot: "monitor" as const, caption: "CPU, memory, storage, sparklines, and top processes over SSH — no agent needed." },
  { id: "files", title: "Files & SFTP", icon: "files" as const, shot: "files" as const, caption: "Your files, both sides of the SSH connection." },
  { id: "logs", title: "Logs", icon: "terminal" as const, shot: "logs" as const, caption: "Discover services, filter log lines, and follow live output." },
  { id: "desktop", title: "Remote desktop", icon: "desktop" as const, shot: "desktop" as const, caption: "A full Linux desktop tunneled cleanly over your existing SSH session." },
] as const;

export default function App() {
  const [selectedMode, setSelectedMode] = useState(0);
  const [downloadCount, setDownloadCount] = useState<number | null>(null);
  const [userOs, setUserOs] = useState<DownloadPlatform>("macos");
  const [downloadTab, setDownloadTab] = useState<DownloadPlatform>("macos");
  const [theme, setTheme] = useState<SiteTheme>("light");

  const activeMode = heroModes[selectedMode];

  useEffect(() => {
    const detected = detectUserPlatform();
    setUserOs(detected);
    setDownloadTab(detected);

    try {
      const saved = window.localStorage.getItem(THEME_STORAGE_KEY);
      if (saved === "light" || saved === "dark") {
        setTheme(saved);
      } else if (window.matchMedia?.("(prefers-color-scheme: dark)").matches) {
        setTheme("dark");
      }
    } catch {
      // Ignore storage access restrictions.
    }

    const controller = new AbortController();
    fetchDownloadStats(controller.signal).then((stats) => {
      if (stats && stats.total > 0) setDownloadCount(stats.total);
    });
    return () => controller.abort();
  }, []);

  useEffect(() => {
    document.documentElement.dataset.theme = theme;
    const metaTheme = document.querySelector('meta[name="theme-color"]');
    if (metaTheme) {
      metaTheme.setAttribute("content", theme === "dark" ? "#0a0e14" : "#f7f9fc");
    }
  }, [theme]);

  const toggleTheme = () => {
    setTheme((prev) => {
      const next: SiteTheme = prev === "light" ? "dark" : "light";
      try {
        window.localStorage.setItem(THEME_STORAGE_KEY, next);
      } catch {
        // Ignore storage errors.
      }
      return next;
    });
  };

  const handleDownload = (platform: DownloadPlatform) => {
    track("download", { platform });
    recordLocalDownload(platform);
    setDownloadCount((current) => (current !== null ? current + 1 : current));
  };

  const downloadSuffix =
    downloadCount !== null && downloadCount > 0 ? ` · ${formatDownloadCount(downloadCount)}` : "";

  return (
    <div className="site-shell">
      <a className="skip-link" href="#main">Skip to content</a>

      <div className="nav-wrap">
        <header className="site-nav">
          <a href="#" className="site-brand" aria-label="Oars home">
            <img src="/brand/oars-symbol.svg" width="32" height="32" alt="" />
            <span>Oars</span>
          </a>
          <nav aria-label="Main navigation">
            <a href="#features">Product</a>
            <a href="#memory">Benchmarks</a>
            <a href="#pictures">In pictures</a>
            <a href="#roadmap">Roadmap</a>
            <a href="#faq">FAQ</a>
          </nav>
          <div className="nav-actions">
            <a className="sponsor-link" href={sponsorUrl} aria-label="Sponsor Oars on GitHub">
              <Icon name="heart" />
              <span>Sponsor</span>
            </a>
            <a className="star-link" href={githubUrl} aria-label="Star Oars on GitHub">
              <Icon name="star" />
              <span>Star</span>
            </a>
            <button
              type="button"
              className="theme-toggle"
              onClick={toggleTheme}
              aria-label={theme === "dark" ? "Switch to Light Porcelain theme" : "Switch to Dark Obsidian theme"}
              title={theme === "dark" ? "Light Porcelain" : "Dark Obsidian"}
            >
              <Icon name={theme === "dark" ? "sun" : "moon"} />
              <span>{theme === "dark" ? "Porcelain" : "Obsidian"}</span>
            </button>
            <a className="cta cta-small" href="#download">Download</a>
          </div>
        </header>
      </div>

      <main id="main">
        <section className="hero" aria-labelledby="hero-title">
          <div className="hero-inner">
            <div className="hero-eyebrow">
              <span className="eyebrow-dot" aria-hidden="true" />
              <span>Oars Native · macOS, Windows &amp; Linux</span>
            </div>
            <h1 id="hero-title">
              Your servers.<br />One calm workspace.
            </h1>
            <p className="hero-intro">
              Native GPU-rendered SSH fleet management with Ghostty terminals, dual-pane SFTP, live monitoring, logs, VNC desktops, and reviewed AI — with zero embedded browser.
            </p>
            <DownloadButtons preferred={userOs} onDownload={handleDownload} />
            <div className="hero-meta-row">
              <p className="hero-note">
                Free &amp; MIT open source · 72 MiB at 15 SSH sessions{downloadSuffix} ·{" "}
                <a href="#download">All formats &amp; legacy WebView</a>
              </p>
              <a className="hero-sponsor-pill" href={sponsorUrl}>
                <Icon name="heart" />
                <span>Sponsor Oars</span>
              </a>
            </div>

            <div className="hero-stage">
              <div className="mode-picker" role="group" aria-label="Choose a workspace preview">
                {heroModes.map((mode, i) => (
                  <button
                    key={mode.id}
                    type="button"
                    aria-pressed={selectedMode === i}
                    aria-controls="hero-preview-stage"
                    onClick={() => setSelectedMode(i)}
                  >
                    <Icon name={mode.icon} />
                    <span>{mode.title}</span>
                  </button>
                ))}
              </div>

              <div id="hero-preview-stage" className="hero-preview-frame">
                {activeMode.id === "live" ? (
                  <InteractiveWorkspace />
                ) : (
                  <ProductShot key={`${activeMode.shot}-${theme}`} name={activeMode.shot} theme={theme} caption={false} priority />
                )}
              </div>
              <p className="hero-stage-caption" aria-live="polite">{activeMode.caption}</p>
            </div>
          </div>
        </section>

        <section className="section bento-section" id="features" aria-labelledby="bento-title">
          <div className="section-heading">
            <div>
              <span className="section-label">Rebuilt from the ground up</span>
              <h2 id="bento-title">Less switching.<br />Zero browser weight.</h2>
            </div>
            <p>Connect once and keep the entire workflow in one fast, native window — from quick shell checks to full fleet operations.</p>
          </div>

          <div className="bento-grid">
            <article className="bento-card bento-card--wide">
              <div className="bento-icon"><Icon name="cpu" /></div>
              <h3>Native UI &amp; Ghostty-powered terminal</h3>
              <p>Metal on macOS, Direct2D on Windows, and GTK4 on Linux. Smooth scrolling, crisp fonts, system Light Porcelain &amp; Dark Obsidian themes, and no WebView memory tax.</p>
              <div className="bento-stats">
                <div><strong>72 MiB</strong><span>15 live SSH sessions</span></div>
                <div><strong>0</strong><span>Browser processes</span></div>
                <div><strong>3 OS</strong><span>macOS · Win · Linux</span></div>
              </div>
            </article>

            <article className="bento-card bento-card--wide">
              <div className="bento-icon"><Icon name="files" /></div>
              <h3>Every day-two tool in one tab bar</h3>
              <p>Move seamlessly from an interactive shell to dual-pane SFTP, live CPU/RAM/disk charts, service logs, repeatable scripts, app deployments, and encrypted backups.</p>
              <div className="bento-pills">
                <span>Monitor</span><span>Terminal</span><span>SFTP</span><span>Logs</span><span>Scripts</span><span>Deploy</span><span>Backups</span><span>VNC</span>
              </div>
            </article>

            <article className="bento-card">
              <div className="bento-icon"><Icon name="shield" /></div>
              <h3>SSH-native &amp; local first</h3>
              <p>Keys, passwords, SSH agents, and ProxyJump chains. Secrets stay in your OS credential store; no cloud account or remote agent required.</p>
            </article>

            <article className="bento-card">
              <div className="bento-icon"><Icon name="desktop" /></div>
              <h3>Remote desktop through SSH</h3>
              <p>Open a remote Linux XFCE/VNC desktop directly inside your workspace over an SSH tunnel with fit scaling, clipboard sync, and fullscreen focus.</p>
            </article>

            <article className="bento-card">
              <div className="bento-icon"><Icon name="sparkles" /></div>
              <h3>Reviewed AI &amp; Exa docs lookup</h3>
              <p>Bring your own OpenAI-compatible provider, pull official docs via Exa, inspect every byte of shared context, and approve commands before execution.</p>
            </article>
          </div>
        </section>

        <MemoryBenchmark />

        <section className="feature-section section">
          <div className="feature-copy">
            <span className="section-label">See what’s happening</span>
            <h2>Go from “what broke?”<br />to the useful details.</h2>
            <p>Track processor, memory, storage, and busiest processes with zero agents installed. Discover Nginx and system logs, filter output, and follow new lines in real time.</p>
            <ul>
              <li>Agentless SSH telemetry with sparklines</li>
              <li>Discoverable service logs and command history</li>
              <li>Saved scripts and preflighted deployments</li>
            </ul>
            <a className="inline-link" href="#pictures">Explore the workspace <Icon name="arrow" /></a>
          </div>
          <div className="feature-image feature-image-glass">
            <ProductShot name="logs" theme={theme} caption={false} />
          </div>
        </section>

        <section className="feature-section feature-section-reverse section">
          <div className="feature-copy">
            <span className="section-label">Beyond the terminal</span>
            <h2>A whole desktop.<br />Still one connection.</h2>
            <p>Open a remote Linux desktop through an SSH tunnel without exposing VNC ports to the internet. Fit it to your window, sync clipboard text, or go full screen.</p>
            <ul>
              <li>VNC carried through your SSH connection</li>
              <li>Window scaling and full-screen controls</li>
              <li>One-click desktop probe and start helpers</li>
            </ul>
            <a className="inline-link" href="#download">Get Oars Native <Icon name="arrow" /></a>
          </div>
          <div className="feature-image feature-image-glass">
            <ProductShot name="desktop" theme={theme} caption={false} />
          </div>
        </section>

        <section className="pictures-section" id="pictures">
          <div className="section">
            <div className="section-heading centered">
              <span className="section-label">The native app, at work</span>
              <h2>In pictures</h2>
              <p>Toggle Porcelain or Obsidian in the top bar — the screenshots switch live with the theme.</p>
            </div>
            <ScreenshotGallery theme={theme} />
          </div>
        </section>

        <Roadmap />

        <section className="section ownership">
          <div>
            <span className="section-label">Open source. Local first.</span>
            <h2>Your infrastructure.<br />Your way of working.</h2>
            <p>Oars connects directly to your servers over SSH. Connection credentials live in your OS keychain, and server profiles, scripts, and history stay on your device.</p>
            <p>AI assistance is strictly optional. Choose your provider, review the exact context snapshot before sending, and approve every proposed command.</p>
          </div>
          <div className="community-panel">
            <Icon name="star" />
            <h3>Built in the open.<br />Better with you.</h3>
            <p>Found Oars useful? Star the repository, share feedback, or help shape upcoming releases.</p>
            <div className="community-actions">
              <a className="cta cta-primary" href={githubUrl}><Icon name="star" />Star Oars on GitHub</a>
              <a className="cta cta-sponsor" href={sponsorUrl}><Icon name="heart" />Sponsor development</a>
            </div>
            <div className="launch-badges">
              <a className="product-hunt-badge" href="https://www.producthunt.com/products/oars?embed=true&amp;utm_source=badge-featured&amp;utm_medium=badge&amp;utm_campaign=badge-oars" target="_blank" rel="noopener noreferrer"><img alt="Oars - Your Linux servers, together in one local workspace | Product Hunt" width="250" height="54" src="https://api.producthunt.com/widgets/embed-image/v1/featured.svg?post_id=1244223&amp;theme=light&amp;t=1788819703482" loading="lazy" decoding="async" /></a>
              <a className="smol-launchpad-badge" href="https://smollaunchpad.com/projects/oars?utm_source=badge" target="_blank" rel="noopener noreferrer"><img src="https://smollaunchpad.com/smollaunchpad/images/badges/featured-on-light.svg" alt="Featured on Smol LaunchPad" width="150" height="44" loading="lazy" decoding="async" /></a>
              <a className="trymacapps-badge" href="https://www.trymacapps.com" target="_blank" rel="noopener"><img src="https://www.trymacapps.com/badge.png" alt="Featured on TryMacApps" width="200" height="67" loading="lazy" decoding="async" /></a>
            </div>
          </div>
        </section>

        <section className="section faq-section" id="faq">
          <div>
            <span className="section-label">Good to know</span>
            <h2>A few questions,<br />before you connect.</h2>
            <a className="inline-link" href={`${githubUrl}/issues`}>Ask on GitHub <Icon name="arrow" /></a>
          </div>
          <div className="faq-list">
            <details><summary>Is Oars free?</summary><p>Yes. Oars is open source under the MIT license. You can use it, inspect the code, and contribute. Sponsorship is optional.</p></details>
            <details><summary>Do I need an account to download it?</summary><p>No GitHub account is needed to download a public release. The download buttons link directly to the release files. GitHub Actions artifacts are separate and require a GitHub account.</p></details>
            <details><summary>Which operating systems are supported?</summary><p>Oars Native runs on macOS (Apple Silicon and Intel), Windows (x64 and ARM64 via setup .exe, .msi, portable .zip, Winget, and Scoop), and Linux (x86_64 and ARM64, GTK4 with no WebKitGTK needed). All versions manage Linux servers over SSH.</p></details>
            <details><summary>What happened to the WebView version of Oars?</summary><p>Oars has moved to a fully native desktop app for faster startup, over 4× lower memory use, and first-class Windows support. The legacy WebView edition (macOS and Linux) will remain available for download for a 6-month transition period before it is retired. Your local profiles and settings continue to work when you switch.</p></details>
            <details><summary>Do I need to install an agent on my servers?</summary><p>Terminal access, files, logs, and monitoring use SSH without a separate Oars agent. Some features need remote tools, such as rclone for backups and a VNC server with a desktop environment for remote desktop access.</p></details>
            <details><summary>Why do macOS or Windows show a security prompt?</summary><p>Oars releases are currently unsigned while Apple Developer ID notarization and Windows Authenticode signing are in progress. On macOS, follow <a href="https://support.apple.com/guide/mac-help/mh40616/mac">Apple’s instructions for opening an unidentified app</a>. On Windows, choose <strong>More info → Run anyway</strong> in SmartScreen if you trust the download, and verify SHA-256 checksums on the GitHub release page.</p></details>
          </div>
        </section>

        <section className="section download-wrap" id="download">
          <div className="download-section">
            <img src="/brand/oars-symbol.svg" width="56" height="56" alt="" />
            <h2>Bring your servers together.</h2>
            <p className="download-lead">Choose your platform to download Oars Native — free, local-first, and open source.</p>

            <div className="os-tabs" role="tablist" aria-label="Choose operating system">
              {(["macos", "windows", "linux"] as const).map((os, idx, all) => (
                <button
                  key={os}
                  id={`os-tab-${os}`}
                  type="button"
                  role="tab"
                  aria-selected={downloadTab === os}
                  aria-controls="os-download-panel"
                  tabIndex={downloadTab === os ? 0 : -1}
                  className={downloadTab === os ? "active" : ""}
                  onClick={() => setDownloadTab(os)}
                  onKeyDown={(e) => {
                    let nextIdx: number | null = null;
                    if (e.key === "ArrowRight") nextIdx = (idx + 1) % all.length;
                    else if (e.key === "ArrowLeft") nextIdx = (idx - 1 + all.length) % all.length;
                    else if (e.key === "Home") nextIdx = 0;
                    else if (e.key === "End") nextIdx = all.length - 1;
                    if (nextIdx !== null) {
                      e.preventDefault();
                      const nextOs = all[nextIdx];
                      setDownloadTab(nextOs);
                      document.getElementById(`os-tab-${nextOs}`)?.focus();
                    }
                  }}
                >
                  <span>{PLATFORM_META[os].label}</span>
                  {os === userOs && <em className="os-detected">Detected</em>}
                </button>
              ))}
            </div>

            <div className="download-panel" id="os-download-panel" role="tabpanel" aria-labelledby={`os-tab-${downloadTab}`}>
              {downloadTab === "macos" && (
                <div className="download-panel__inner">
                  <div className="download-panel__primary">
                    <div>
                      <h3>Oars Native for macOS</h3>
                      <p>Metal-rendered Liquid Glass UI with native keychain integration and Light/Dark system sync.</p>
                    </div>
                    <a className="cta cta-primary" href={downloads.macosArm64} onClick={() => handleDownload("macos")}>
                      <Icon name="download" />Download for Apple Silicon (.zip)
                    </a>
                  </div>
                  <div className="download-alt-row">
                    <span>Other builds:</span>
                    <a href={downloads.macosX64} onClick={() => handleDownload("macos")}>Intel Mac (x86_64 · .zip)</a>
                  </div>
                </div>
              )}

              {downloadTab === "windows" && (
                <div className="download-panel__inner">
                  <div className="download-panel__primary">
                    <div>
                      <h3>Oars Native for Windows</h3>
                      <p>Direct2D native app for Windows 10 &amp; 11 with Start Menu setup, MSI enterprise deployment, and package manager support.</p>
                    </div>
                    <a className="cta cta-primary" href={downloads.windowsExe} onClick={() => handleDownload("windows")}>
                      <Icon name="download" />Download Setup Installer (x64 · .exe)
                    </a>
                  </div>
                  <div className="download-alt-row">
                    <span>Other formats:</span>
                    <a href={downloads.windowsMsi} onClick={() => handleDownload("windows")}>Windows Installer (x64 · .msi)</a>
                    <a href={downloads.windowsZip} onClick={() => handleDownload("windows")}>Portable (x64 · .zip)</a>
                    <a href={downloads.windowsArm64Exe} onClick={() => handleDownload("windows")}>ARM64 (.exe)</a>
                    <a href={downloads.windowsArm64Msi} onClick={() => handleDownload("windows")}>ARM64 (.msi)</a>
                  </div>
                  <div className="pkg-commands">
                    <CopyCommand label="Winget" command={packageManagerCommands.winget} />
                    <CopyCommand label="Scoop" command={packageManagerCommands.scoop} />
                  </div>
                </div>
              )}

              {downloadTab === "linux" && (
                <div className="download-panel__inner">
                  <div className="download-panel__primary">
                    <div>
                      <h3>Oars Native for Linux</h3>
                      <p>Native GTK4 desktop binary — no WebKitGTK dependency required.</p>
                    </div>
                    <a className="cta cta-primary" href={downloads.linuxX64} onClick={() => handleDownload("linux")}>
                      <Icon name="download" />Download for Linux (x86_64 · .tar.gz)
                    </a>
                  </div>
                  <div className="download-alt-row">
                    <span>Other architectures:</span>
                    <a href={downloads.linuxArm64} onClick={() => handleDownload("linux")}>Linux ARM64 (.tar.gz)</a>
                  </div>
                </div>
              )}
            </div>

            <details className="legacy-notice">
              <summary>Legacy WebView edition (retiring in 6 months)</summary>
              <p>The previous WebView-based builds for macOS and Linux remain available for a 6-month transition period and will be dropped afterward. We recommend switching to Oars Native above for ongoing features and performance improvements.</p>
              <div className="legacy-links">
                <a href={downloads.legacyMacos} onClick={() => handleDownload("macos")}>Legacy macOS WebView (.zip)</a>
                <a href={downloads.legacyLinux} onClick={() => handleDownload("linux")}>Legacy Linux x86_64 WebView (.tar.gz)</a>
              </div>
            </details>

            <p className="download-meta">Latest release · Native macOS, Windows &amp; Linux{downloadSuffix}</p>
            <a className="inline-link" href={`${githubUrl}/releases`}>Release notes &amp; SHA-256 checksums <Icon name="arrow" /></a>
          </div>
        </section>
      </main>

      <footer className="site-footer">
        <div>
          <a className="site-brand" href="#">
            <img src="/brand/oars-symbol.svg" width="28" height="28" alt="" />
            <span>Oars</span>
          </a>
          <p>Your Linux servers, in one calm native window.</p>
        </div>
        <nav aria-label="Footer navigation">
          <a href="#download">Download</a>
          <a href="#memory">Benchmarks</a>
          <a href="#roadmap">Roadmap</a>
          <a href={githubUrl}>Star on GitHub</a>
          <a href={sponsorUrl}>Sponsor</a>
          <a href={`${githubUrl}/blob/main/LICENSE`}>MIT license</a>
        </nav>
      </footer>
      <Analytics />
    </div>
  );
}
