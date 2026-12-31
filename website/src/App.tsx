import { useEffect, useState } from "react";
import { Analytics, track } from "@vercel/analytics/react";
import { ProductShot, ScreenshotGallery } from "./components/ProductScreenshots";
import { MemoryBenchmark } from "./components/MemoryBenchmark";
import { Roadmap } from "./components/Roadmap";
import {
  type DownloadPlatform,
  downloads,
  fetchDownloadStats,
  formatDownloadCount,
  githubUrl,
  packageManagerCommands,
  recordLocalDownload,
  sponsorUrl,
} from "./downloads";
import "./landing.css";

function Icon({ name }: { name: "download" | "star" | "arrow" | "terminal" | "desktop" | "files" | "copy" | "check" }) {
  const paths = {
    download: "M12 3v12m-5-5 5 5 5-5M5 16v4h14v-4",
    star: "m12 3 2.8 5.7 6.2.9-4.5 4.4 1.1 6.2-5.6-3-5.6 3 1.1-6.2L3 9.6l6.2-.9Z",
    arrow: "M5 12h14m-6-6 6 6-6 6",
    terminal: "m5 6 5 6-5 6m8 0h6",
    desktop: "M3 4h18v13H3ZM12 17v4m-4 0h8",
    files: "M3 6h7l2 3h9v11H3Zm0 0V3h7l2 3h7v3",
    copy: "M9 9h11v11H9zM5 15H4a1 1 0 0 1-1-1V4a1 1 0 0 1 1-1h10a1 1 0 0 1 1 1v1",
    check: "m5 13 4 4L19 7",
  };
  return <svg width="20" height="20" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.7" strokeLinecap="round" strokeLinejoin="round" aria-hidden="true"><path d={paths[name]} /></svg>;
}
function DownloadButtons({ onDownload }: { onDownload?: (platform: DownloadPlatform) => void }) {
  return <div className="download-buttons">
    <a className="cta cta-primary" href={downloads.macos} onClick={() => onDownload?.("macos")}><Icon name="download" />Download for macOS</a>
    <a className="cta cta-secondary" href={downloads.windows} onClick={() => onDownload?.("windows")}><Icon name="download" />Download for Windows</a>
    <a className="cta cta-secondary" href={downloads.linux} onClick={() => onDownload?.("linux")}><Icon name="download" />Download for Linux</a>
  </div>;
}
function CopyCommand({ label, command }: { label: string; command: string }) {
  const [copied, setCopied] = useState(false);
  const handleCopy = () => {
    if (typeof navigator !== "undefined" && navigator.clipboard) {
      navigator.clipboard.writeText(command).then(() => {
        setCopied(true);
        window.setTimeout(() => setCopied(false), 1800);
      }).catch(() => {});
    }
  };
  return <div className="pkg-command">
    <span className="pkg-command__label">{label}</span>
    <code>{command}</code>
    <button type="button" className="pkg-command__copy" onClick={handleCopy} aria-label={`Copy ${label} command`}>
      <Icon name={copied ? "check" : "copy"} />
    </button>
  </div>;
}
const modes = [
  { id: "monitor", title: "Live monitor", icon: "terminal", shot: "monitor", caption: "CPU, memory, storage, and processes at a glance — no agent needed." },
  { id: "files", title: "Files & operations", icon: "files", shot: "files", caption: "Your files. Both sides of the connection." },
  { id: "logs", title: "Logs & history", icon: "terminal", shot: "logs", caption: "From a log line to the answer you need." },
  { id: "desktop", title: "Remote desktop", icon: "desktop", shot: "desktop", caption: "A Linux desktop, right inside your workspace." },
] as const;

export default function App() {
  const [selected, setSelected] = useState(0);
  const [downloadCount, setDownloadCount] = useState<number | null>(null);
  const active = modes[selected];

  useEffect(() => {
    const controller = new AbortController();
    fetchDownloadStats(controller.signal).then((stats) => {
      if (stats && stats.total > 0) setDownloadCount(stats.total);
    });
    return () => controller.abort();
  }, []);

  const handleDownload = (platform: DownloadPlatform) => {
    track("download", { platform });
    recordLocalDownload(platform);
    setDownloadCount((current) => (current !== null ? current + 1 : current));
  };
  const downloadSuffix = downloadCount !== null && downloadCount > 0 ? ` · ${formatDownloadCount(downloadCount)}` : "";

  return <>
    <a className="skip-link" href="#main">Skip to content</a>
    <header className="site-nav">
      <a href="#" className="site-brand" aria-label="Oars home"><img src="/brand/oars-symbol.svg" width="36" height="36" alt="" />Oars</a>
      <nav aria-label="Main navigation"><a href="#features">Product</a><a href="#pictures">In pictures</a><a href="#roadmap">Roadmap</a><a href="#faq">FAQ</a></nav>
      <div className="nav-actions"><a className="star-link" href={githubUrl} aria-label="Star Oars on GitHub"><Icon name="star" /><span>Star on GitHub</span></a><a className="cta cta-small" href="#download">Download</a></div>
    </header>
    <main id="main">
      <section className="hero" aria-labelledby="hero-title">
        <p className="hero-eyebrow">Now a native desktop app · macOS, Windows &amp; Linux</p>
        <h1 id="hero-title">Your servers.<br />One calm workspace.</h1>
        <p className="hero-intro">Everything you need to work with your Linux servers.<br className="desktop-break" /> Native terminals, files, logs, and remote desktops, together in one open source app.</p>
        <DownloadButtons onDownload={handleDownload} />
        <p className="hero-note">Free and open source · Native app for macOS, Windows &amp; Linux{downloadSuffix} · <a href="#download">All formats &amp; legacy WebView</a></p>
        <div id="hero-preview" className="hero-preview">
          <div className="mode-picker" role="group" aria-label="Choose a workspace preview">{modes.map((mode, i) => <button key={mode.id} type="button" aria-pressed={selected === i} aria-controls="hero-preview-image" onClick={() => setSelected(i)}><Icon name={mode.icon} />{mode.title}</button>)}</div>
          <div id="hero-preview-image"><ProductShot key={active.shot} name={active.shot} caption={false} priority /></div>
          <p aria-live="polite">{active.caption}</p>
        </div>
      </section>

      <section className="section intro-section" id="features">
        <div className="section-heading"><h2>Less switching.<br />More getting things done.</h2><p>Connect once and keep the whole job in view. Follow a log, move a file, run a command, or check on another server without losing your place.</p></div>
        <div className="feature-strip"><div><Icon name="terminal" /><h3>Native, without a browser</h3><p>GPU-rendered UI and a Ghostty-powered terminal with no embedded WebView, across macOS, Windows, and Linux.</p></div><div><Icon name="files" /><h3>Keep the tools together</h3><p>Interactive shells, SFTP, live metrics, logs, scripts, deployments, backups, and reviewed AI with web docs lookup.</p></div><div><Icon name="desktop" /><h3>Make room for your fleet</h3><p>Organize servers into groups, authenticate with keys, agents, or jump hosts, and arrange sessions in tabs or split panes.</p></div></div>
      </section>

      <MemoryBenchmark />

      <section className="feature-section section">
        <div className="feature-copy"><span className="section-label">See what’s happening</span><h2>Go from “what broke?”<br />to the useful details.</h2><p>Check CPU, memory, disks, and processes. Find the right log, search its output, and follow new lines as they arrive.</p><ul><li>Agentless server monitoring</li><li>Searchable logs and local command history</li><li>Saved scripts for repeatable operations</li></ul><a className="inline-link" href="#pictures">Explore the workspace <Icon name="arrow" /></a></div>
        <div className="feature-image feature-image-blue"><ProductShot name="logs" caption={false} /></div>
      </section>

      <section className="feature-section feature-section-reverse section">
        <div className="feature-copy"><span className="section-label">Beyond the terminal</span><h2>A whole desktop.<br />Still one connection.</h2><p>Open a remote Linux desktop through an SSH tunnel. Fit it to your window, share clipboard text, or go full screen when you need more room.</p><ul><li>VNC carried through your SSH connection</li><li>Window scaling and full-screen controls</li><li>Desktop setup and start controls</li></ul><a className="inline-link" href="#download">Get Oars <Icon name="arrow" /></a></div>
        <div className="feature-image feature-image-sand"><ProductShot name="desktop" caption={false} /></div>
      </section>

      <section className="pictures-section" id="pictures"><div className="section"><div className="section-heading centered"><span className="section-label">The app, at work</span><h2>In pictures</h2><p>Take a look around before you connect your first server.</p></div><ScreenshotGallery /></div></section>

      <Roadmap />

      <section className="section ownership"><div><span className="section-label">Open source. Local first.</span><h2>Your infrastructure.<br />Your way of working.</h2><p>Oars connects directly to your servers over SSH. Connection credentials use your OS credential store, and profiles and history live on your device.</p><p>AI assistance is optional. Choose your provider, review the context you share, and approve proposed commands before they run.</p></div><div className="community-panel"><Icon name="star" /><h3>Built in the open.<br />Better with you.</h3><p>Found Oars useful? Give it a star, report a bug, or help build what comes next.</p><a className="cta cta-primary" href={githubUrl}><Icon name="star" />Star Oars on GitHub</a><a className="inline-link" href={sponsorUrl}>Sponsor development <Icon name="arrow" /></a><div className="launch-badges"><a className="product-hunt-badge" href="https://www.producthunt.com/products/oars?embed=true&amp;utm_source=badge-featured&amp;utm_medium=badge&amp;utm_campaign=badge-oars" target="_blank" rel="noopener noreferrer"><img alt="Oars - Your Linux servers, together in one local workspace | Product Hunt" width="250" height="54" src="https://api.producthunt.com/widgets/embed-image/v1/featured.svg?post_id=1244223&amp;theme=light&amp;t=1788819703482" loading="lazy" decoding="async" /></a><a className="smol-launchpad-badge" href="https://smollaunchpad.com/projects/oars?utm_source=badge" target="_blank" rel="noopener noreferrer"><img src="https://smollaunchpad.com/smollaunchpad/images/badges/featured-on-light.svg" alt="Featured on Smol LaunchPad" width="150" height="44" loading="lazy" decoding="async" /></a><a className="trymacapps-badge" href="https://www.trymacapps.com" target="_blank" rel="noopener"><img src="https://www.trymacapps.com/badge.png" alt="Featured on TryMacApps" width="200" height="67" loading="lazy" decoding="async" /></a></div></div></section>

      <section className="section faq-section" id="faq"><div><span className="section-label">Good to know</span><h2>A few questions,<br />before you connect.</h2><a className="inline-link" href={`${githubUrl}/issues`}>Ask on GitHub <Icon name="arrow" /></a></div><div className="faq-list">
        <details><summary>Is Oars free?</summary><p>Yes. Oars is open source under the MIT license. You can use it, inspect the code, and contribute. Sponsorship is optional.</p></details>
        <details><summary>Do I need an account to download it?</summary><p>No GitHub account is needed to download a public release. The download buttons link directly to the release files. GitHub Actions artifacts are separate and require a GitHub account.</p></details>
        <details><summary>Which operating systems are supported?</summary><p>Oars Native runs on macOS (Apple Silicon and Intel), Windows (x64 and ARM64 via setup .exe, .msi, portable .zip, Winget, and Scoop), and Linux (x86_64 and ARM64, GTK4 with no WebKitGTK needed). All versions manage Linux servers over SSH.</p></details>
        <details><summary>What happened to the WebView version of Oars?</summary><p>Oars has moved to a fully native desktop app for faster startup, lower memory use, and first-class Windows support. The legacy WebView edition (macOS and Linux) will remain available for download for a 6-month transition period before it is retired. Your local profiles and settings continue to work when you switch.</p></details>
        <details><summary>Do I need to install an agent on my servers?</summary><p>Terminal access, files, logs, and monitoring use SSH without a separate Oars agent. Some features need remote tools, such as rclone for backups and a VNC server with a desktop environment for remote desktop access.</p></details>
        <details><summary>Why do macOS or Windows show a security prompt?</summary><p>Oars releases are currently unsigned while code signing and notarization are in progress. On macOS, follow <a href="https://support.apple.com/guide/mac-help/mh40616/mac">Apple’s instructions for opening an unidentified app</a>. On Windows, choose <strong>More info → Run anyway</strong> in SmartScreen if you trust the download, and verify checksums on the GitHub release page.</p></details>
      </div></section>

      <section className="download-section" id="download">
        <img src="/brand/oars-symbol.svg" width="64" height="64" alt="" />
        <h2>Bring your servers together.</h2>
        <p>Download Oars Native for macOS, Windows, or Linux.</p>
        <DownloadButtons onDownload={handleDownload} />

        <div className="download-grid" aria-label="Downloads by platform">
          <div className="download-card">
            <div className="download-card__head"><h3>macOS</h3><span>Native</span></div>
            <ul className="download-links">
              <li><a href={downloads.macosArm64} onClick={() => handleDownload("macos")}>Apple Silicon (arm64 · .zip)</a></li>
              <li><a href={downloads.macosX64} onClick={() => handleDownload("macos")}>Intel (x86_64 · .zip)</a></li>
            </ul>
          </div>
          <div className="download-card">
            <div className="download-card__head"><h3>Windows</h3><span>Native</span></div>
            <ul className="download-links">
              <li><a href={downloads.windowsExe} onClick={() => handleDownload("windows")}>Setup installer (x64 · .exe)</a></li>
              <li><a href={downloads.windowsMsi} onClick={() => handleDownload("windows")}>Windows Installer (x64 · .msi)</a></li>
              <li><a href={downloads.windowsZip} onClick={() => handleDownload("windows")}>Portable archive (x64 · .zip)</a></li>
              <li><a href={downloads.windowsArm64Exe} onClick={() => handleDownload("windows")}>ARM64 installer (.exe)</a> · <a href={downloads.windowsArm64Msi} onClick={() => handleDownload("windows")}>.msi</a></li>
            </ul>
            <div className="pkg-commands">
              <CopyCommand label="Winget" command={packageManagerCommands.winget} />
              <CopyCommand label="Scoop" command={packageManagerCommands.scoop} />
            </div>
          </div>
          <div className="download-card">
            <div className="download-card__head"><h3>Linux</h3><span>Native</span></div>
            <ul className="download-links">
              <li><a href={downloads.linuxX64} onClick={() => handleDownload("linux")}>x86_64 (.tar.gz)</a></li>
              <li><a href={downloads.linuxArm64} onClick={() => handleDownload("linux")}>ARM64 (.tar.gz)</a></li>
            </ul>
            <p className="download-card__note">Uses GTK4 directly — no WebKitGTK required.</p>
          </div>
        </div>

        <details className="legacy-notice">
          <summary>Legacy WebView edition (retiring in 6 months)</summary>
          <p>The previous WebView-based builds for macOS and Linux remain available for a 6-month transition period and will be dropped afterward. We recommend moving to Oars Native above for ongoing features and fixes.</p>
          <div className="legacy-links">
            <a href={downloads.legacyMacos} onClick={() => handleDownload("macos")}>Legacy macOS WebView (.zip)</a>
            <a href={downloads.legacyLinux} onClick={() => handleDownload("linux")}>Legacy Linux x86_64 WebView (.tar.gz)</a>
          </div>
        </details>

        <p className="download-meta">Latest release · Native macOS, Windows &amp; Linux{downloadSuffix}</p>
        <a className="inline-link" href={`${githubUrl}/releases`}>Release notes &amp; checksums <Icon name="arrow" /></a>
      </section>
    </main>
    <footer className="site-footer"><div><a className="site-brand" href="#"><img src="/brand/oars-symbol.svg" width="30" height="30" alt="" />Oars</a><p>Your Linux servers, in one local window.</p></div><nav aria-label="Footer navigation"><a href="#download">Download</a><a href="#roadmap">Roadmap</a><a href={githubUrl}>Star on GitHub</a><a href={sponsorUrl}>Sponsor</a><a href={`${githubUrl}/blob/main/LICENSE`}>MIT license</a></nav></footer>
    <Analytics />
  </>;
}
