"use client";

import { useEffect, useRef } from "react";
import { Button } from "@/components/ui/Button";

/**
 * Minimal destructive-action confirmation (brief §24): translucent glass
 * overlay, title, one one-line consequence, Cancel (secondary) / Confirm
 * (danger). Escape and backdrop click cancel; Tab is trapped between the two
 * actions; focus returns to the previously focused element on close. The
 * panel pops in from the trigger side (140ms); reduced motion cross-fades.
 */
export type ConfirmDialogProps = {
  title: string;
  /** One-line consequence of confirming, e.g. "Requests using this credential will immediately fail authentication." */
  consequence: string;
  confirmLabel: string;
  busy?: boolean;
  /** Inline mono error (e.g. a 409 "in use" rejection from the destructive call). */
  error?: string | null;
  onConfirm: () => void;
  onCancel: () => void;
};

export function ConfirmDialog({ title, consequence, confirmLabel, busy = false, error, onConfirm, onCancel }: ConfirmDialogProps) {
  const confirmRef = useRef<HTMLButtonElement>(null);
  const cancelRef = useRef<HTMLButtonElement>(null);
  const previouslyFocused = useRef<HTMLElement | null>(null);

  useEffect(() => {
    previouslyFocused.current = document.activeElement as HTMLElement | null;
    // Land on Cancel first: Enter/Escape are both safe defaults, and the
    // destructive Confirm is never activated accidentally.
    cancelRef.current?.focus();

    function onKeyDown(event: KeyboardEvent) {
      if (busy) return;
      if (event.key === "Escape") {
        event.preventDefault();
        onCancel();
        return;
      }
      if (event.key !== "Tab") return;
      const cancel = cancelRef.current;
      const confirm = confirmRef.current;
      if (!cancel || !confirm) return;
      if (event.shiftKey && document.activeElement === cancel) {
        event.preventDefault();
        confirm.focus();
      } else if (!event.shiftKey && document.activeElement === confirm) {
        event.preventDefault();
        cancel.focus();
      }
    }

    window.addEventListener("keydown", onKeyDown);
    return () => {
      window.removeEventListener("keydown", onKeyDown);
      previouslyFocused.current?.focus();
    };
  }, [busy, onCancel]);

  return (
    <div className="fixed inset-0 z-50 flex items-center justify-center p-4" role="dialog" aria-modal="true" aria-label={title}>
      <div className="absolute inset-0 animate-[zz-fade_140ms_ease-out] bg-overlay" onClick={busy ? undefined : onCancel} aria-hidden="true" />
      <div
        data-surface="translucent"
        className="relative w-[min(420px,90vw)] animate-[zz-scale_140ms_ease-out] rounded-lg border border-visible bg-glass p-4 shadow-2xl backdrop-blur-[20px]"
      >
        <h2 className="text-[15px] font-semibold tracking-tight text-primary">{title}</h2>
        <p className="mt-1.5 max-w-sm text-sm leading-relaxed text-secondary">{consequence}</p>
        {error ? (
          <p role="alert" className="mt-2 font-mono text-xs text-status-error">
            $ {error}
          </p>
        ) : null}
        <div className="mt-5 flex items-center justify-end gap-3">
          <Button ref={cancelRef} variant="secondary" onClick={onCancel} disabled={busy}>
            Cancel
          </Button>
          <Button ref={confirmRef} variant="danger" onClick={onConfirm} disabled={busy}>
            {busy ? `${confirmLabel}…` : confirmLabel}
          </Button>
        </div>
      </div>
    </div>
  );
}
