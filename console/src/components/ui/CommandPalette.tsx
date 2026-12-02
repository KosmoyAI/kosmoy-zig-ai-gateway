"use client";

import { forwardRef, useCallback, useEffect, useImperativeHandle, useMemo, useRef, useState } from "react";
import { useRouter } from "next/navigation";
import { cn } from "@/lib/cn";
import { Icon } from "@/components/ui/Icon";

export type PaletteAction = {
  id: string;
  label: string;
  keywords?: string[];
  /** Grouping label — results are rendered as grouped sections. */
  group?: string;
  /** Right-aligned mono hint (path, shortcut). */
  hint?: string;
  onSelect?: () => void;
  href?: string;
};

export type CommandPaletteProps = {
  actions: PaletteAction[];
};

export type CommandPaletteHandle = {
  open: () => void;
  close: () => void;
};

const GROUPS = ["Navigation", "Create", "Operations"];

/**
 * ⌘K / Ctrl-K / `/` palette — the flagship. Keyboard-first: type to
 * fuzzy-filter, ↑/↓ to move (wrapping over grouped results), Enter to run,
 * Esc to close. Results render as quiet grouped sections with the active row
 * highlighted by surface + left rail; the empty state is a mono `$` line and
 * the trigger-originated pop entrance is a fast 140ms scale (cross-fade under
 * reduced motion). Focus lands on the input; Enter/click run an action,
 * which either navigates or calls `onSelect`.
 */
export const CommandPalette = forwardRef<CommandPaletteHandle, CommandPaletteProps>(function CommandPalette(
  { actions },
  ref,
) {
  const [open, setOpen] = useState(false);
  const [query, setQuery] = useState("");
  const [selected, setSelected] = useState(0);
  const inputRef = useRef<HTMLInputElement>(null);
  const router = useRouter();

  const openPalette = useCallback(() => {
    setOpen(true);
    setQuery("");
    setSelected(0);
  }, []);

  const closePalette = useCallback(() => {
    setOpen(false);
    setQuery("");
  }, []);

  useImperativeHandle(ref, () => ({ open: openPalette, close: closePalette }), [openPalette, closePalette]);

  useEffect(() => {
    function isTypingTarget(el: Element | null): boolean {
      if (!el) return false;
      const tag = el.tagName;
      return (
        tag === "INPUT" ||
        tag === "TEXTAREA" ||
        tag === "SELECT" ||
        (el as HTMLElement).isContentEditable
      );
    }

    function onKeyDown(event: KeyboardEvent) {
      if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === "k") {
        event.preventDefault();
        openPalette();
      } else if (event.key === "/" && !isTypingTarget(document.activeElement)) {
        event.preventDefault();
        openPalette();
      } else if (event.key === "Escape" && open) {
        closePalette();
      }
    }

    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [open, openPalette, closePalette]);

  useEffect(() => {
    if (!open) return;
    const frame = requestAnimationFrame(() => inputRef.current?.focus());
    return () => cancelAnimationFrame(frame);
  }, [open]);

  const results = useMemo(() => {
    const scored = actions
      .map((action) => {
        const score = fuzzyMatch(query, [action.label, ...(action.keywords ?? [])].join(" "));
        return score === null ? null : { action, score };
      })
      .filter((x): x is { action: PaletteAction; score: number } => x !== null)
      .sort((a, b) => rank(a.action.group) - rank(b.action.group) || a.score - b.score);
    return scored.map((s) => s.action);
  }, [actions, query]);

  const selectedIndex = Math.min(selected, Math.max(0, results.length - 1));

  function run(action: PaletteAction) {
    closePalette();
    if (action.onSelect) action.onSelect();
    else if (action.href) void router.push(action.href);
  }

  function onListKeyDown(event: React.KeyboardEvent<HTMLInputElement>) {
    if (event.key === "ArrowDown") {
      event.preventDefault();
      setSelected((s) => Math.min(s + 1, results.length - 1));
    } else if (event.key === "ArrowUp") {
      event.preventDefault();
      setSelected((s) => Math.max(s - 1, 0));
    } else if (event.key === "Enter") {
      event.preventDefault();
      const action = results[selectedIndex];
      if (action) run(action);
    }
  }

  if (!open) return null;

  return (
    <div className="fixed inset-0 z-50" role="dialog" aria-modal="true" aria-label="Command palette">
      <div className="absolute inset-0 animate-[zz-fade_140ms_ease-out] bg-overlay" onClick={closePalette} />
      <div className="absolute left-1/2 top-[15vh] w-[min(560px,90vw)] -translate-x-1/2">
        <div
          data-surface="translucent"
          className="overflow-hidden rounded-lg border border-visible bg-glass shadow-2xl backdrop-blur-[20px] animate-[zz-pop_140ms_ease-out]"
        >
          <div className="flex items-center gap-2.5 border-b border-subtle px-3">
            <Icon name="search" size={14} className="shrink-0 text-tertiary" />
            <input
              ref={inputRef}
              value={query}
              onChange={(event) => {
                setQuery(event.target.value);
                setSelected(0);
              }}
              onKeyDown={onListKeyDown}
              placeholder="Type a section, command or route…"
              aria-label="Search commands"
              className="h-11 w-full bg-transparent text-sm text-primary placeholder:text-tertiary focus:outline-none"
            />
            <kbd className="shrink-0 rounded-sm border border-subtle bg-surface-2 px-1.5 font-mono text-[10px] text-tertiary">
              esc
            </kbd>
          </div>
          <ul className="max-h-72 overflow-y-auto py-1.5" role="listbox" aria-label="Results">
            {results.length === 0 ? (
              <li className="flex flex-col gap-1 px-4 py-3">
                <p className="font-mono text-xs text-secondary">$ no matching command</p>
                <p className="text-xs text-tertiary">Try “gateways”, “create model” or “metrics”.</p>
              </li>
            ) : (
              results.map((action, index) => {
                const showHeader =
                  index === 0 || results[index - 1].group !== action.group;
                return (
                  <FragmentWithHeader
                    key={action.id}
                    showHeader={showHeader}
                    group={action.group}
                    index={index}
                    selectedIndex={selectedIndex}
                    action={action}
                    onRun={run}
                    onHover={setSelected}
                  />
                );
              })
            )}
          </ul>
        </div>
      </div>
    </div>
  );
});

function rank(group: string | undefined): number {
  const idx = GROUPS.indexOf(group ?? "");
  return idx === -1 ? GROUPS.length : idx;
}

function FragmentWithHeader({
  showHeader,
  group,
  index,
  selectedIndex,
  action,
  onRun,
  onHover,
}: {
  showHeader: boolean;
  group?: string;
  index: number;
  selectedIndex: number;
  action: PaletteAction;
  onRun: (action: PaletteAction) => void;
  onHover: (index: number) => void;
}) {
  const isSelected = index === selectedIndex;
  return (
    <li>
      {showHeader ? (
        <p className="px-4 pb-0.5 pt-2 font-mono text-[10px] uppercase tracking-[0.16em] text-tertiary first:pt-0">
          {group ?? "Commands"}
        </p>
      ) : null}
      <button
        type="button"
        role="option"
        aria-selected={isSelected}
        onClick={() => onRun(action)}
        onMouseEnter={() => onHover(index)}
        className={cn(
          "flex w-full items-center justify-between gap-4 px-4 py-2 text-left text-sm transition-colors duration-75",
          isSelected ? "bg-surface-3 text-primary" : "text-secondary",
        )}
      >
        <span className="truncate">{action.label}</span>
        {action.hint ? (
          <span className="shrink-0 font-mono text-[11px] text-tertiary">{action.hint}</span>
        ) : null}
      </button>
    </li>
  );
}

/**
 * Case-insensitive subsequence match. Returns a score (lower is better) or
 * null when there is no match. Prefers matches that start early and are tight.
 */
function fuzzyMatch(query: string, text: string): number | null {
  const q = query.toLowerCase().trim();
  const t = text.toLowerCase();
  if (!q) return 0;
  let qi = 0;
  let start = -1;
  let prev = -1;
  let gaps = 0;
  for (let i = 0; i < t.length && qi < q.length; i++) {
    if (t[i] === q[qi]) {
      if (start < 0) start = i;
      if (prev >= 0) gaps += i - prev - 1;
      prev = i;
      qi++;
    }
  }
  if (qi < q.length) return null;
  return start * 4 + gaps;
}
