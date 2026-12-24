import { useEffect, useLayoutEffect, useRef } from "react";

export const useIsomorphicLayoutEffect = typeof window !== "undefined" ? useLayoutEffect : useEffect;

export function useReveal<T extends HTMLElement = HTMLDivElement>(threshold = 0.25) {
  const stage = useRef<T>(null);
  useIsomorphicLayoutEffect(() => {
    const el = stage.current;
    if (!el || matchMedia("(prefers-reduced-motion:reduce)").matches) return;
    const observer = new IntersectionObserver(
      ([entry]) => {
        if (entry.intersectionRatio < threshold) return;
        el.dataset.shown = "";
        observer.disconnect();
      },
      { threshold },
    );
    el.dataset.wait = "";
    observer.observe(el);
    return () => observer.disconnect();
  }, [threshold]);
  return stage;
}
