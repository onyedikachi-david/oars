export function mountCopy(root: HTMLElement): () => void {
  const timers = new Map<HTMLElement, number>();
  const copy = (btn: HTMLElement, text: string) =>
    Promise.resolve()
      .then(() => navigator.clipboard.writeText(text))
      .then(() => {
        const label = btn.querySelector<HTMLElement>("[data-label]") ?? btn;
        btn.dataset.was ??= label.textContent ?? "";
        btn.style.minWidth = `${btn.offsetWidth}px`;
        label.textContent = "Copied";
        btn.dataset.done = "";
        navigator.vibrate?.(8);
        clearTimeout(timers.get(btn));
        timers.set(
          btn,
          window.setTimeout(() => {
            label.textContent = btn.dataset.was!;
            delete btn.dataset.done;
            btn.style.minWidth = "";
          }, 2500),
        );
      })
      .catch(() => {
        const area = document.createElement("textarea");
        area.value = text;
        area.readOnly = true;
        area.setAttribute("aria-label", "Select and copy");
        area.style.cssText = "display:block;width:100%;height:7em;font:14px/1.4 monospace";
        btn.after(area);
        area.focus();
        area.select();
        area.addEventListener("blur", () => area.remove(), { once: true });
      });

  const onClick = (e: MouseEvent) => {
    const btn = (e.target as HTMLElement).closest<HTMLElement>("[data-copy]");
    if (!btn) return;
    copy(btn, btn.dataset.copy!);
  };
  const press = () => {};
  root.addEventListener("click", onClick);
  root.addEventListener("touchstart", press, { passive: true });
  return () => {
    root.removeEventListener("click", onClick);
    root.removeEventListener("touchstart", press);
    timers.forEach((t) => clearTimeout(t));
  };
}
