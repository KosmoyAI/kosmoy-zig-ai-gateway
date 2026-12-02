import type { ReactNode } from "react";
import { cn } from "@/lib/cn";

/**
 * Spacing-based group: a 15px/600 section title with an optional right-aligned
 * slot (live counts, filters). No box unless the content itself needs one —
 * hierarchy comes from spacing and type first, borders second.
 */
export type SectionProps = {
  title: string;
  children: ReactNode;
  /** Right-aligned slot in the header row (counts, actions). */
  aside?: ReactNode;
  className?: string;
};

export function Section({ title, children, aside, className }: SectionProps) {
  return (
    <section className={cn("flex flex-col gap-3", className)}>
      <div className="flex items-baseline justify-between gap-4 border-b border-subtle pb-1.5">
        <h2 className="text-[15px] font-semibold tracking-tight text-primary">{title}</h2>
        {aside ? <div className="shrink-0">{aside}</div> : null}
      </div>
      {children}
    </section>
  );
}
