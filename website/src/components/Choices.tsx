import { useRef, type ReactNode } from "react";
import { useIsomorphicLayoutEffect } from "./useReveal";

export function Choices({
  className,
  label,
  value,
  children,
}: {
  className: string;
  label: string;
  value: number | boolean;
  children: ReactNode;
}) {
  const marker = useRef<HTMLSpanElement>(null);
  useIsomorphicLayoutEffect(() => {
    const line = marker.current;
    if (!line) return;
    const group = line.parentElement!;
    const active = group.querySelector<HTMLButtonElement>('button[aria-pressed="true"]');
    if (!active) return;
    function position() {
      if (!line || !active) return;
      line.style.transform = `translate(${active.offsetLeft}px,${active.offsetTop + active.offsetHeight - 1}px) scaleX(${active.offsetWidth})`;
    }
    position();
    const resize = new ResizeObserver(position);
    resize.observe(group);
    group.querySelectorAll("button").forEach((b) => resize.observe(b));
    return () => resize.disconnect();
  }, [value]);
  return (
    <div className={className} role="group" aria-label={label}>
      <span aria-hidden="true" ref={marker} className="choice-marker" />
      {children}
    </div>
  );
}
