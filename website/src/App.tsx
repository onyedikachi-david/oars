import { useEffect, useState } from "react";
import { Analytics, track } from "@vercel/analytics/react";
import { Header } from "./components/Header";
import { Hero } from "./components/Hero";
import { Speed, Proof } from "./components/Benchmarks";
import { WorkspaceRead, Approval, Filmstrip } from "./components/Showcase";
import { Lanes } from "./components/Lanes";
import { RoadmapSwell } from "./components/RoadmapSwell";
import { Footer } from "./components/Footer";
import { fetchDownloadStats, githubUrl, recordLocalDownload } from "./downloads";
import { mountCopy } from "./lib/copy-engine";
import "./styles/swell-home.css";

export default function App() {
  const [downloadCount, setDownloadCount] = useState<number | null>(null);

  useEffect(() => {
    const unmountCopy = mountCopy(document.body);
    const controller = new AbortController();
    fetchDownloadStats(controller.signal).then((stats) => {
      if (stats && stats.total > 0) setDownloadCount(stats.total);
    });
    return () => {
      unmountCopy();
      controller.abort();
    };
  }, []);

  const handleDownload = (platform: "macos" | "linux") => {
    track("download", { platform });
    recordLocalDownload(platform);
    setDownloadCount((current) => (current !== null ? current + 1 : current));
  };

  return (
    <>
      <a className="skip" href="#main">
        Skip to content
      </a>
      <Header />
      <main id="main">
        <div className="landing">
          <Hero downloadCount={downloadCount} onDownload={handleDownload} />
          <Speed />
          <Proof />
          <WorkspaceRead />
          <Approval />
          <Lanes />
          <Filmstrip />
          <RoadmapSwell />

          <section className="answers" id="faq" aria-label="Frequently asked questions">
            <details>
              <summary>Which operating systems are supported?</summary>
              <div>
                Oars runs on macOS (Apple Silicon and Intel) and Linux and manages Linux servers over SSH. The Linux download is for x86_64 and
                requires GTK4 and WebKitGTK 6.0. Windows support is planned — see the <a href="#roadmap">roadmap</a> for what’s next.
              </div>
            </details>
            <details>
              <summary>Do I need to install an agent on my servers?</summary>
              <div>
                No. Terminal access, SFTP files, logs, and monitoring run directly over SSH without installing a separate Oars agent. Optional
                workflows use standard remote tools when needed, such as rclone for backups or a VNC server for remote desktop access.
              </div>
            </details>
            <details>
              <summary>Is Oars free?</summary>
              <div>
                Yes. Oars is free and open source under the <a href={`${githubUrl}/blob/main/LICENSE`}>MIT license</a>. You can use it, inspect the
                code, and contribute. Sponsorship is optional.
              </div>
            </details>
            <details>
              <summary>More questions</summary>
              <details>
                <summary>Do I need an account to download it?</summary>
                <div>
                  No GitHub account is needed to download a public release. The download links point directly to release archives, or you can install
                  via Homebrew.
                </div>
              </details>
              <details>
                <summary>Where are credentials and history stored?</summary>
                <div>
                  Connection credentials use your OS credential store, and profiles and command history live locally on your device. AI assistance is
                  optional and always waits for your approval before running a proposed command.
                </div>
              </details>
              <details>
                <summary>Why does macOS show a security prompt?</summary>
                <div>
                  Oars is currently unsigned and not notarized. If you trust the download, follow{" "}
                  <a href="https://support.apple.com/guide/mac-help/mh40616/mac" target="_blank" rel="noopener noreferrer">
                    Apple’s instructions for opening an unidentified app
                  </a>
                  .
                </div>
              </details>
              <a href={`${githubUrl}/issues`}>Ask a question on GitHub</a>
            </details>
          </section>
        </div>
      </main>
      <Footer downloadCount={downloadCount} onDownload={handleDownload} />
      <Analytics />
    </>
  );
}
