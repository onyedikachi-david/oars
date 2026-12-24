import { useRef, useState, type ReactNode } from "react";
import { useIsomorphicLayoutEffect, useReveal } from "./useReveal";

function Watch({ label, children, end }: { label: string; children: ReactNode; end?: string }) {
  const modal = useRef<HTMLDialogElement>(null);
  const [show, setShow] = useState(false);
  return (
    <>
      <button
        type="button"
        className="watch"
        onClick={() => {
          setShow(true);
          modal.current?.showModal();
        }}
      >
        <i aria-hidden="true">▶</i>
        {label}
      </button>
      <dialog
        className="cinema"
        ref={modal}
        aria-label={label}
        onClose={() => setShow(false)}
        onClick={(e) => {
          if (e.target === modal.current) modal.current.close();
        }}
      >
        <div>
          <button type="button" className="finish-demo" onClick={() => modal.current?.close()}>
            Close
          </button>
          {show && children}
          {end && <p>{end}</p>}
        </div>
      </dialog>
    </>
  );
}

const SESSION_LINES = [
  { text: "# Oars SSH · direct transport (no remote agent)", tag: "" },
  { text: "host    prod-eu-01.internal (Ubuntu 24.04 · x86_64)", tag: "prod-eu-01.internal" },
  { text: "auth    ed25519 · OS keychain · host key verified", tag: "OS keychain" },
  { text: "jump    bastion-eu-01 -> 10.24.0.14:22", tag: "bastion-eu-01" },
  { text: "", tag: "" },
  { text: "[sftp]  local  ~/releases/api-v2.8.tar.gz", tag: "[sftp]" },
  { text: "[sftp]  remote /srv/api/api-v2.8.tar.gz (18.4 MiB)", tag: "[sftp]", selected: true },
  { text: "[logs]  journalctl -u api.service -f --lines=40", tag: "[logs]" },
  { text: "        14:22:08 api[4812] listening :8080 (w=4)", tag: "" },
  { text: "        14:22:09 api[4812] health ok (p99=4.2ms)", tag: "" },
  { text: "[stat]  cpu 14.2% · mem 1.8/8 GiB · disk 42%", tag: "[stat]" },
  { text: "[local] saved to ~/.local/share/oars/history.db", tag: "[local]" },
];

export function WorkspaceRead() {
  const [open, setOpen] = useState(false);
  const control = useReveal<HTMLSpanElement>(0.45);
  const toggle = useRef<HTMLButtonElement>(null);
  const text = useRef<HTMLPreElement>(null);

  useIsomorphicLayoutEffect(() => {
    if (!open || !text.current) return;
    const panel = text.current;
    const row = panel.querySelector<HTMLElement>(".selected");
    if (row) {
      panel.scrollTop = row.offsetTop + (row.offsetHeight - panel.clientHeight) / 2;
    }
  }, [open]);

  return (
    <section className="feature reading" id="workspace" aria-label="Workspace overview">
      <div className="feature-text">
        <h2>
          Every server in
          <br />
          <em>one window.</em>
        </h2>
        <p>Terminals, SFTP files, live logs, and system metrics over plain SSH. Connect once and keep the whole job in view.</p>
        <Watch label="Inspect full workspace" end="Oars file manager with local folders and a connected Linux server side by side.">
          <img
            src="/screenshots/files-2560.webp"
            width={1600}
            height={1000}
            alt="Oars file manager showing local folders alongside a remote Linux filesystem"
          />
        </Watch>
        <button
          ref={toggle}
          type="button"
          className="read-toggle"
          aria-controls="session-text"
          aria-expanded={open}
          onClick={() => setOpen(!open)}
        >
          {open ? "Show the workspace" : "Read the SSH session"}
        </button>
      </div>
      <div className="read-stage" data-text={open}>
        <pre ref={text} id="session-text" tabIndex={open ? 0 : -1} inert={!open ? true : undefined}>
          {SESSION_LINES.map((line, idx) => (
            <span key={idx} className={line.selected ? "selected" : undefined}>
              {line.tag && line.text.includes(line.tag) ? (
                <>
                  {line.text.slice(0, line.text.indexOf(line.tag))}
                  <b>{line.tag}</b>
                  {line.text.slice(line.text.indexOf(line.tag) + line.tag.length)}
                </>
              ) : (
                line.text || " "
              )}
              {"\n"}
            </span>
          ))}
        </pre>
        <button
          type="button"
          className="handset desktop-frame"
          aria-label="Inspect the SSH session transcript"
          inert={open ? true : undefined}
          onClick={() => {
            setOpen(true);
            toggle.current?.focus({ preventScroll: true });
          }}
        >
          <span className="display">
            <span className="glass">
              <img
                src="/screenshots/files-1600.webp"
                srcSet="/screenshots/files-960.webp 960w, /screenshots/files-1600.webp 1600w, /screenshots/files-2560.webp 2560w"
                sizes="(max-width: 760px) 92vw, 52vw"
                width={1600}
                height={1000}
                alt="Oars file manager showing local folders alongside a remote Linux filesystem"
                loading="eager"
                decoding="async"
              />
            </span>
            <span ref={control} className="e-ten" style={{ top: "48%", height: "13%" }}>
              <span className="ref">ssh://prod-eu-01</span>
            </span>
          </span>
        </button>
      </div>
    </section>
  );
}

function CrossedOarsMark() {
  return (
    <svg
      className="slice"
      viewBox="0 0 120 120"
      aria-hidden="true"
      fill="none"
      stroke="currentColor"
      strokeWidth="4.5"
      strokeLinecap="round"
      strokeLinejoin="round"
    >
      <circle cx="60" cy="60" r="46" strokeDasharray="3 5" strokeWidth="2.8" />
      <g transform="rotate(-42 60 60)">
        <line x1="60" y1="18" x2="60" y2="70" />
        <path d="M51 70h18l-3 28c-1 5-11 5-12 0z" fill="currentColor" />
      </g>
      <g transform="rotate(42 60 60)">
        <line x1="60" y1="18" x2="60" y2="70" />
        <path d="M51 70h18l-3 28c-1 5-11 5-12 0z" fill="#fffdf4" />
      </g>
      <circle cx="60" cy="60" r="8" fill="#fffdf4" />
    </svg>
  );
}

function CommandSlip() {
  const [choice, setChoice] = useState<"Approved" | "Declined" | null>(null);
  const reset = useRef<HTMLButtonElement>(null);
  const decline = useRef<HTMLButtonElement>(null);
  const stage = useReveal();

  function decide(next: typeof choice) {
    setChoice(next);
    requestAnimationFrame(() => (next ? reset : decline).current?.focus({ preventScroll: true }));
  }

  return (
    <div className="order" ref={stage}>
      <div className="printer">
        <div className="paper-feed">
          <div className="ticket">
            <div className="ticket-top">
              <CrossedOarsMark />
              <div>
                prod-eu-01
                <small>Ubuntu 24.04 · SSH</small>
              </div>
            </div>
            <div className="ticket-line">
              <span>systemctl reload nginx</span>
              <span>port 443</span>
            </div>
            <div className="ticket-total">
              <span>AI proposed</span>
              <b>Local review</b>
            </div>
            <div className="print-area">
              <div className="barcode" aria-hidden="true" />
              {choice && (
                <strong className="stamp" data-ok={choice === "Approved"}>
                  {choice}
                </strong>
              )}
            </div>
          </div>
        </div>
      </div>
      <div className="decision">
        <p aria-live="polite">
          {choice
            ? choice === "Approved"
              ? "Command approved. Nothing executed."
              : "Command blocked. Server untouched."
            : 'Run "systemctl reload nginx" on prod-eu-01?'}
        </p>
        {choice ? (
          <button type="button" ref={reset} onClick={() => decide(null)}>
            Try again
          </button>
        ) : (
          <>
            <button type="button" ref={decline} onClick={() => decide("Declined")}>
              Decline
            </button>
            <button type="button" onClick={() => decide("Approved")}>
              Approve
            </button>
          </>
        )}
        <small>Demo only · No server touched</small>
      </div>
    </div>
  );
}

export function Approval() {
  return (
    <section className="feature approval" id="ai-approval" aria-label="Reviewed AI commands">
      <div className="feature-text">
        <h2>
          You get the
          <br />
          last word<em>.</em>
        </h2>
        <p>AI assistance is optional. Bring your own provider, review the context you share, and approve proposed commands before they run.</p>
        <Watch label="See AI in Oars" end="Oars AI workspace with a chosen provider, reviewed command, and conversation together.">
          <img
            src="/screenshots/ai-2560.webp"
            width={1600}
            height={1000}
            alt="Oars AI workspace with a provider, reviewed command, and conversation"
          />
        </Watch>
        <a className="read-toggle" href="#faq">
          Local-first &amp; credentials
        </a>
      </div>
      <CommandSlip />
    </section>
  );
}

const FRAMES = [
  { id: "files", label: "Files", caption: "Local and remote files, side by side over SFTP." },
  { id: "logs", label: "Logs", caption: "Search sources, inspect output, and follow new lines." },
  { id: "desktop", label: "Remote desktop", caption: "An XFCE desktop connected through an SSH tunnel." },
  { id: "deploy", label: "Deployments", caption: "Start with a repository and review the plan before shipping." },
  { id: "history", label: "History", caption: "Return to recorded commands, exit codes, and audit events." },
] as const;

export function Filmstrip() {
  const film = useReveal(0.45);
  const modal = useRef<HTMLDialogElement>(null);
  const [active, setActive] = useState<number | null>(null);

  function openFrame(index: number) {
    setActive(index);
    modal.current?.showModal();
  }

  const current = active !== null ? FRAMES[active] : null;

  return (
    <section className="film" id="pictures" aria-label="Oars in pictures">
      <div className="split-head">
        <h2>
          The app,
          <br />
          at <em>work.</em>
        </h2>
        <div>
          <p>Take a look around before you connect your first server.</p>
          <button type="button" className="watch" onClick={() => openFrame(0)}>
            <i aria-hidden="true">▶</i>
            Inspect full gallery
          </button>
        </div>
      </div>
      <div ref={film} className="film-roll" aria-label="Oars workspace screenshots">
        {FRAMES.map((frame, i) => (
          <figure key={frame.id}>
            <figcaption>0{i + 1}</figcaption>
            <button type="button" aria-label={`Open ${frame.label} screenshot`} onClick={() => openFrame(i)}>
              <img
                loading="lazy"
                decoding="async"
                width={1600}
                height={1000}
                src={`/screenshots/${frame.id}-960.webp`}
                alt={`${frame.label}: ${frame.caption}`}
              />
            </button>
            {i === 3 && (
              <svg aria-hidden="true" viewBox="0 0 100 50">
                <path pathLength={1} d="M80 9C63 1 14 6 6 25S48 49 77 39S98 5 58 5" />
              </svg>
            )}
          </figure>
        ))}
      </div>
      <p className="film-note">01 Files · 02 Logs · 03 VNC · 04 Deploy · 05 History</p>

      <dialog
        className="cinema"
        ref={modal}
        aria-label={current ? `${current.label} screenshot` : "Screenshot preview"}
        onClose={() => setActive(null)}
        onClick={(e) => {
          if (e.target === modal.current) modal.current.close();
        }}
      >
        <div>
          <button type="button" className="finish-demo" onClick={() => modal.current?.close()}>
            Close
          </button>
          {current && (
            <>
              <img src={`/screenshots/${current.id}-2560.webp`} width={1600} height={1000} alt={`${current.label}: ${current.caption}`} />
              <p>
                0{(active ?? 0) + 1} · {current.label} — {current.caption}
              </p>
            </>
          )}
        </div>
      </dialog>
    </section>
  );
}
