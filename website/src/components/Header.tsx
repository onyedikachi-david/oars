import { githubUrl, sponsorUrl } from "../downloads";

const NAV = [
  { href: "#speed", label: "Benchmarks" },
  { href: "#workspace", label: "Workspace" },
  { href: "#pictures", label: "In pictures" },
  { href: "#roadmap", label: "Roadmap" },
  { href: "#faq", label: "FAQ" },
];

export function Header() {
  return (
    <header className="top over">
      <div className="wrap bar">
        <a className="brand" href="#main" aria-label="Oars home">
          <span className="chauffeur">
            <img src="/brand/oars-symbol.svg" width={56} height={56} alt="" />
          </span>
        </a>
        <nav className="nav" aria-label="Main">
          {NAV.map((n) => (
            <a key={n.href} href={n.href}>
              {n.label}
            </a>
          ))}
          <a className="gh" href={githubUrl} aria-label="Star Oars on GitHub">
            <svg viewBox="0 0 24 24" aria-hidden="true">
              <path d="m12 2 3.03 6.36 6.97 1.02-5.05 4.97 1.2 7-6.15-3.3-6.15 3.3 1.2-7L2 9.38l6.97-1.02Z" />
            </svg>
            GitHub
          </a>
          <a className="sponsor" href={sponsorUrl} aria-label="Sponsor Oars on GitHub">
            <svg viewBox="0 0 24 24" aria-hidden="true">
              <path d="M12 21 3.7 13C-2.4 6.6 5.8-.9 12 5.7 18.2-.9 26.4 6.6 20.3 13Z" />
            </svg>
            <span>Sponsor</span>
          </a>
          <button type="button" className="menu-btn" popoverTarget="menu">
            Menu
          </button>
        </nav>
      </div>
      <div className="menu" id="menu" popover="auto">
        <p className="menu-top">
          <span>oars</span>
          <button type="button" popoverTarget="menu" popoverTargetAction="hide">
            Close
          </button>
        </p>
        <nav
          aria-label="All sections"
          onClick={(e) => {
            if ((e.target as HTMLElement).closest("a")) {
              const pop = document.getElementById("menu") as (HTMLElement & { hidePopover?: () => void }) | null;
              pop?.hidePopover?.();
            }
          }}
        >
          {NAV.map((n) => (
            <a key={n.href} href={n.href}>
              {n.label}
            </a>
          ))}
          <a href="#download">Download</a>
          <a href={githubUrl}>
            GitHub <span>Open source · MIT</span>
          </a>
          <a href={sponsorUrl}>Sponsor</a>
        </nav>
      </div>
    </header>
  );
}
