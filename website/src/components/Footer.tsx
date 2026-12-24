import { downloads, formatDownloadCount, githubUrl, sponsorUrl } from "../downloads";
import { INSTALL_COMMAND } from "./Hero";
import { FootMark } from "./FootMark";
import { ThemeSwitch } from "./ThemeSwitch";

export function Footer({
  downloadCount,
  onDownload,
}: {
  downloadCount: number | null;
  onDownload: (platform: "macos" | "linux") => void;
}) {
  return (
    <footer className="foot">
      <div className="wrap">
        <div className="fgrid">
          <div>
            <p className="footer-cta">
              Bring your servers
              <br />
              together.
            </p>
            <button type="button" className="get-command" data-copy={INSTALL_COMMAND} aria-label="Copy Homebrew install command">
              ${" "}
              <span data-label="" role="status">
                {INSTALL_COMMAND}
              </span>
              <svg viewBox="0 0 24 24" aria-hidden="true" fill="none" stroke="currentColor" strokeWidth="1.8">
                <rect x="8" y="8" width="13" height="13" rx="3" />
                <path d="M15 5a2 2 0 0 0-2-2H5a2 2 0 0 0-2 2v8a2 2 0 0 0 2 2" />
              </svg>
            </button>
            <div className="footer-downloads">
              <a href={downloads.macos} onClick={() => onDownload("macos")}>
                Download for macOS
              </a>
              <span aria-hidden="true">·</span>
              <a href={downloads.linux} onClick={() => onDownload("linux")}>
                Download for Linux
              </a>
              {downloadCount !== null && downloadCount > 0 && (
                <span className="count-pill">{formatDownloadCount(downloadCount)}</span>
              )}
            </div>
          </div>

          <nav aria-label="Explore">
            <p className="lab">Workspace</p>
            <a href="#speed">Benchmarks</a>
            <a href="#workspace">SSH &amp; Files</a>
            <a href="#ai-approval">AI review</a>
            <a href="#pictures">In pictures</a>
            <a href="#roadmap">Roadmap</a>
            <a href="#faq">FAQ</a>
          </nav>

          <nav aria-label="Project">
            <p className="lab">Project</p>
            <a href={githubUrl}>GitHub</a>
            <a href={`${githubUrl}/releases`}>Releases</a>
            <a href={sponsorUrl}>Sponsor</a>
            <a href={`${githubUrl}/issues`}>Issues</a>
            <a href={`${githubUrl}/blob/main/CHANGELOG.md`}>Changelog</a>
            <a href={`${githubUrl}/blob/main/LICENSE`}>MIT license</a>
          </nav>
        </div>

        <div className="footer-badges" aria-label="Featured directories">
          <a
            href="https://www.producthunt.com/products/oars?embed=true&utm_source=badge-featured&utm_medium=badge&utm_campaign=badge-oars"
            target="_blank"
            rel="noopener noreferrer"
          >
            <img
              alt="Oars - Your Linux servers, together in one local workspace | Product Hunt"
              width={250}
              height={54}
              src="https://api.producthunt.com/widgets/embed-image/v1/featured.svg?post_id=1244223&theme=light&t=1788819703482"
              loading="lazy"
              decoding="async"
            />
          </a>
          <a href="https://smollaunchpad.com/projects/oars?utm_source=badge" target="_blank" rel="noopener noreferrer">
            <img
              src="https://smollaunchpad.com/smollaunchpad/images/badges/featured-on-light.svg"
              alt="Featured on Smol LaunchPad"
              width={150}
              height={44}
              loading="lazy"
              decoding="async"
            />
          </a>
          <a className="badge-light-surface" href="https://www.trymacapps.com" target="_blank" rel="noopener noreferrer">
            <img
              src="https://www.trymacapps.com/badge.png"
              alt="Featured on TryMacApps"
              width={200}
              height={67}
              loading="lazy"
              decoding="async"
            />
          </a>
        </div>

        <div className="signature">
          <span>
            <img src="/brand/oars-symbol.svg" width={160} height={160} alt="" />
          </span>
          <FootMark />
        </div>

        <div className="legal">
          <a href={`${githubUrl}/blob/main/LICENSE`}>Open source · MIT</a>
          <a href={`${githubUrl}/releases`}>Release notes &amp; checksums</a>
          <a href={`${githubUrl}/issues`}>Report an issue</a>
          <a href={sponsorUrl}>Sponsor development</a>
          <div className="footer-tools">
            <a href="#main">Back to top</a>
            <ThemeSwitch />
          </div>
        </div>
      </div>
    </footer>
  );
}
