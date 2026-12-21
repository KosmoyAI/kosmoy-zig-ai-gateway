import type { ReactNode } from "react";
import { cn } from "@/lib/cn";

/**
 * Shared collection/page header: a sentence-case title, an optional meta line,
 * and a right-aligned action slot (the local primary action). Typography and
 * spacing carry hierarchy — no card, no heavy border.
 */
export type PageHeaderProps = {
  title: string;
  /** One-line description or live context under the title. */
  description?: ReactNode;
  /** Right-aligned actions (create buttons, refresh, filters). */
  actions?: ReactNode;
  /** Optional trailing meta after the title (counts, windows). */
  meta?: ReactNode;
  className?: string;
};

export function PageHeader({ title, description, actions, meta, className }: PageHeaderProps) {
  return (
    <div className={cn("flex items-start justify-between gap-6", className)}>
      <div className="flex min-w-0 flex-col gap-1">
        <div className="flex flex-wrap items-baseline gap-x-3 gap-y-1">
          <h1 className="text-2xl font-semibold tracking-tight text-primary">{title}</h1>
          {meta ? <span className="font-mono text-xs text-tertiary">{meta}</span> : null}
        </div>
        {description ? (
          <p className="max-w-xl text-sm leading-relaxed text-tertiary">{description}</p>
        ) : null}
      </div>
      {actions ? <div className="flex shrink-0 items-center gap-2">{actions}</div> : null}
    </div>
  );
}
