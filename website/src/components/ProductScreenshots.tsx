import { useState } from "react";

const screenshots = {
  monitor: { title: "Monitor", hasDark: true, caption: "Live CPU, memory, storage, sparklines, and top processes over SSH.", alt: "Oars Native system monitor displaying live processor, memory, and storage metrics, resource activity chart, and top processes table." },
  files: { title: "Files", hasDark: true, caption: "Local and remote files, side by side.", alt: "Oars Native file manager showing local folders alongside a remote Linux filesystem over SFTP." },
  logs: { title: "Logs", hasDark: true, caption: "Find a source, inspect its output, and follow new lines.", alt: "Oars Native log viewer with discovered Nginx log sources, search filters, and live log stream." },
  ai: { title: "AI assistance", hasDark: true, caption: "Keep reviewed context, web docs lookup, and commands together.", alt: "Oars Native AI workspace with reviewed server context, Exa docs lookup, and prompt suggestions." },
  deploy: { title: "Deployments", hasDark: true, caption: "Start with a repository. Review the plan before a deployment.", alt: "Oars Native deployment workspace ready to add and preflight an application." },
  history: { title: "History", hasDark: true, caption: "Return to recorded commands and their outcomes.", alt: "Oars Native command history with recorded times, exit codes, and replay controls." },
  desktop: { title: "Remote desktop", hasDark: true, caption: "An XFCE desktop, connected through an SSH tunnel.", alt: "Oars Native displaying a connected XFCE remote desktop in its server workspace." },
  fullscreen: { title: "Full screen", hasDark: true, caption: "Give the remote desktop room to work.", alt: "An XFCE desktop in Oars Native full-screen mode with connection and scaling controls." },
} as const;
export type ScreenshotName = keyof typeof screenshots;

export function ProductShot({
  name,
  theme = "light",
  priority = false,
  caption = true,
}: {
  name: ScreenshotName;
  theme?: "light" | "dark";
  priority?: boolean;
  caption?: boolean;
}) {
  const shot = screenshots[name];
  const suffix = theme === "dark" && shot.hasDark ? "-dark" : "";
  return <figure className="product-shot">
    <a className="product-shot__image" href={`/screenshots/${name}${suffix}-2560.webp`} target="_blank" rel="noopener noreferrer" aria-label={`Open ${shot.title.toLowerCase()} screenshot at full size`}>
      <img
        src={`/screenshots/${name}${suffix}-1600.webp`}
        srcSet={`/screenshots/${name}${suffix}-960.webp 960w, /screenshots/${name}${suffix}-1600.webp 1600w, /screenshots/${name}${suffix}-2560.webp 2560w`}
        sizes="(max-width: 820px) 92vw, 1200px"
        width="1600"
        height="1000"
        alt={shot.alt}
        loading={priority ? "eager" : "lazy"}
        decoding="async"
        fetchPriority={priority ? "high" : "auto"}
      />
    </a>
    {caption && <figcaption><span><strong>{shot.title}</strong>{shot.caption}</span><a href={`/screenshots/${name}${suffix}-2560.webp`} target="_blank" rel="noopener noreferrer">Full size <svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="1.7" aria-hidden="true"><path d="M7 17 17 7M7 7h10v10" /></svg></a></figcaption>}
  </figure>;
}

export function ScreenshotGallery({ theme = "light" }: { theme?: "light" | "dark" }) {
  const [selected, setSelected] = useState<ScreenshotName>("monitor");
  return <div className="product-gallery">
    <div className="product-gallery__bar"><span>Inside Oars</span><div className="product-gallery__choices" role="group" aria-label="Choose a product screenshot">{(Object.keys(screenshots) as ScreenshotName[]).map(name => <button key={name} type="button" aria-pressed={selected === name} aria-controls="product-gallery-image" onClick={() => setSelected(name)}>{screenshots[name].title}</button>)}</div></div>
    <div id="product-gallery-image" className="product-gallery__stage"><ProductShot key={`${selected}-${theme}`} name={selected} theme={theme} /></div>
  </div>;
}
