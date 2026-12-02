import type { FormEvent, ReactNode } from "react";
import { cn } from "@/lib/cn";
import { Button } from "@/components/ui/Button";

/**
 * Form group for the management screens: Section-style title, `Field` rows,
 * a primary submit button, and an inline mono error area (`$`-prefixed per
 * the design brief §24). Busy disables the actions; optional `onCancel` adds
 * a ghost cancel next to submit (used by the provider edit flow).
 */
export type FormPanelProps = {
  title: string;
  description?: string;
  children: ReactNode;
  submitLabel: string;
  onSubmit: () => void;
  busy?: boolean;
  error?: string | null;
  onCancel?: () => void;
  cancelLabel?: string;
  className?: string;
};

export function FormPanel({
  title,
  description,
  children,
  submitLabel,
  onSubmit,
  busy = false,
  error,
  onCancel,
  cancelLabel = "cancel",
  className,
}: FormPanelProps) {
  function handleSubmit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (!busy) onSubmit();
  }

  return (
    <section className={cn("flex flex-col gap-3", className)}>
      <div className="flex flex-col gap-1">
        <h2 className="text-[15px] font-semibold tracking-tight text-primary">{title}</h2>
        {description ? <p className="max-w-xl text-xs leading-relaxed text-tertiary">{description}</p> : null}
      </div>
      <form onSubmit={handleSubmit} className="flex flex-col gap-4">
        {children}
        {error ? (
          <p role="alert" className="font-mono text-xs text-status-error">
            $ {error}
          </p>
        ) : null}
        <div className="flex items-center gap-3">
          <Button type="submit" variant="primary" disabled={busy}>
            {busy ? `${submitLabel}…` : submitLabel}
          </Button>
          {onCancel ? (
            <Button type="button" variant="ghost" onClick={onCancel} disabled={busy}>
              {cancelLabel}
            </Button>
          ) : null}
        </div>
      </form>
    </section>
  );
}
