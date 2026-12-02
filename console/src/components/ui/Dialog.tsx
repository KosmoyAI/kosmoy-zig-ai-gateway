"use client";

import { useEffect, useRef, type ReactNode } from "react";
import { cn } from "@/lib/cn";
import { Icon } from "@/components/ui/Icon";

/**
 * Generic modal panel (the non-destructive counterpart to ConfirmDialog):
 * translucent glass surface over a dim overlay, Escape / backdrop / close
 * button dismiss, focus lands on the panel on open and returns to the
 * previously focused element on close, and Tab is trapped inside the panel.
 * `busy` blocks Escape/backdrop dismissal while a mutation is in flight.
 */
export type DialogProps = {
  title: string;
  onClose: () => void;
  children: ReactNode;
  /** Blocks Escape/backdrop close while a mutation is in flight. */
  busy?: boolean;
  /** Panel width (default `w-[min(420px,90vw)]`). */
  widthClassName?: string;
  className?: string;
};

const FOCUSABLE =
  'a[href], button:not([disabled]), input:not([disabled]), select:not([disabled]), textarea:not([disabled]), [tabindex]:not([tabindex="-1"])';

export function Dialog({ title, onClose, children, busy, widthClassName, className }: DialogProps) {
  const panelRef = useRef<HTMLDivElement>(null);
  const previouslyFocused = useRef<HTMLElement | null>(null);

  useEffect(() => {
    previouslyFocused.current = document.activeElement as HTMLElement | null;
    panelRef.current?.focus();
    return () => previouslyFocused.current?.focus();
  }, []);

  useEffect(() => {
    function onKeyDown(event: globalThis.KeyboardEvent) {
      if (event.key === "Escape") {
        if (!busy) {
          event.preventDefault();
          onClose();
        }
        return;
      }
      if (event.key !== "Tab") return;
      const panel = panelRef.current;
      if (!panel) return;
      const focusables = panel.querySelectorAll<HTMLElement>(FOCUSABLE);
      if (focusables.length === 0) return;
      const first = focusables[0];
      const last = focusables[focusables.length - 1];
      const active = document.activeElement;
      if (event.shiftKey && (active === panel || active === first)) {
        event.preventDefault();
        last.focus();
      } else if (!event.shiftKey && active === last) {
        event.preventDefault();
        first.focus();
      }
    }
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [busy, onClose]);

  return (
    <div className="fixed inset-0 z-50 flex items-center justify-center p-4" role="dialog" aria-modal="true" aria-label={title}>
      <div className="absolute inset-0 bg-overlay" onClick={busy ? undefined : onClose} aria-hidden="true" />
      <div
        ref={panelRef}
        tabIndex={-1}
        className={cn(
          "relative flex w-full flex-col rounded-md border border-visible bg-glass p-4 shadow-2xl backdrop-blur-[20px] focus:outline-none",
          widthClassName ?? "w-[min(420px,90vw)]",
          className,
        )}
      >
        <div className="flex items-center justify-between gap-3">
          <h2 className="min-w-0 truncate text-[15px] font-semibold tracking-tight text-primary">{title}</h2>
          <button
            type="button"
            aria-label="Close dialog"
            disabled={busy}
            onClick={onClose}
            className="shrink-0 rounded-sm p-1 text-tertiary transition-colors hover:text-primary disabled:opacity-50"
          >
            <Icon name="close" size={14} />
          </button>
        </div>
        <div className="mt-4 flex flex-col">{children}</div>
      </div>
    </div>
  );
}
