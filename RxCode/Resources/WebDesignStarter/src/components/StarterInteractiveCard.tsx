"use client";

import { useState } from "react";

export function StarterInteractiveCard() {
  const [count, setCount] = useState<number>(0);
  const [compact, setCompact] = useState<boolean>(false);

  return (
    <section
      data-rxcode-id="starter-interactive-card"
      className={`rxcode-starter-surface rounded-2xl transition-all ${
        compact ? "p-5" : "p-8"
      }`}
    >
      <div className="flex items-center justify-between gap-4">
        <div className="flex items-center gap-3">
          <span className="rxcode-status-dot" aria-hidden="true" />
          <h2
            data-rxcode-id="starter-card-heading"
            className="text-lg font-semibold text-slate-900"
          >
            Interactive Starter Surface
          </h2>
        </div>
        <span
          data-rxcode-id="starter-counter-badge"
          className="rxcode-accent-pill rounded-full px-3 py-1 text-xs font-semibold"
        >
          Clicks: {count}
        </span>
      </div>

      <p
        data-rxcode-id="starter-card-copy"
        className="mt-3 text-sm leading-6 text-slate-600"
      >
        This starter combines Tailwind utility classes with ordinary CSS rules in{" "}
        <code className="rounded bg-slate-200 px-1.5 py-0.5 text-xs text-slate-900">
          src/app/custom.css
        </code>
        . Describe what you want in Design Studio chat to evolve this canvas.
      </p>

      <div className="mt-6 flex flex-wrap items-center gap-3">
        <button
          type="button"
          data-rxcode-id="starter-increment-button"
          onClick={() => setCount((value) => value + 1)}
          className="rounded-lg bg-slate-900 px-4 py-2 text-sm font-medium text-white hover:bg-slate-800"
        >
          Increment Counter
        </button>
        <button
          type="button"
          data-rxcode-id="starter-density-button"
          onClick={() => setCompact((value) => !value)}
          className="rounded-lg border border-slate-300 bg-white px-4 py-2 text-sm font-medium text-slate-700 hover:bg-slate-50"
        >
          {compact ? "Use Comfortable Padding" : "Use Compact Padding"}
        </button>
      </div>
    </section>
  );
}
