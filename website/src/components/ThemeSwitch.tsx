const THEME_COLORS = {
  light: "#fffaed",
  dark: "#141412",
} as const;

function syncThemeColor(theme: "light" | "dark") {
  const color = THEME_COLORS[theme];
  document.querySelectorAll('meta[name="theme-color"]').forEach((meta) => {
    meta.setAttribute("content", color);
  });
}

export function ThemeSwitch() {
  function toggle() {
    const root = document.documentElement;
    const next = getComputedStyle(root).colorScheme === "dark" ? "light" : "dark";
    root.dataset.theme = next;
    syncThemeColor(next);
    try {
      localStorage.setItem("oars-theme", next);
    } catch {
      // Private browsing can disallow storage.
    }
  }
  return (
    <button className="theme-switch" type="button" onClick={toggle}>
      <span className="moon">
        <span className="vh">Switch to dark mode</span>
        <svg viewBox="0 0 24 24" aria-hidden="true">
          <path d="M20.5 14.6A9.1 9.1 0 0 1 9.4 3.5a9 9 0 1 0 11.1 11.1Z" />
        </svg>
      </span>
      <span className="sun">
        <span className="vh">Switch to light mode</span>
        <svg viewBox="0 0 24 24" aria-hidden="true">
          <circle cx="12" cy="12" r="4.3" />
          <path d="M12 2v2m0 16v2M2 12h2m16 0h2M5 5l1.4 1.4m11.2 11.2L19 19M5 19l1.4-1.4M17.6 6.4 19 5" />
        </svg>
      </span>
    </button>
  );
}
