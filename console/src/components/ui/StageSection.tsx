import type { ReactNode } from "react";
import { cn } from "@/lib/cn";

export type StageEmphasis = "default" | "muted" | "important";

/**
 * Numbered workbench stage header (`01 Title`) used to divide complex
 * configuration flows into conceptual stages. Emphasis is dynamic and derived
 * by the caller: `muted` for stages that are secondary in the current state,
 * `important` when the stage demands attention (a mono `required` tag appears).
 */
export type StageSectionProps = {
  number: string;
  title: string;
  description?: string;
  emphasis?: StageEmphasis;
  className?: string;
  children: ReactNode;
};

export function StageSection({
  number,
  title,
  description,
  emphasis = "default",
  className,
  children,
}: StageSectionProps) {
  return (
    <section className={cn("flex flex-col gap-3", className)}>
      <div className="flex items-baseline gap-2.5 border-b border-subtle pb-2">
        <span className="font-mono text-xs text-tertiary">{number}</span>
        <h2
          className={cn(
            "text-[15px] font-semibold tracking-tight",
            emphasis === "muted" ? "text-tertiary" : "text-primary",
          )}
        >
          {title}
        </h2>
        {emphasis === "important" ? (
          <span className="ml-auto font-mono text-[10px] font-medium uppercase tracking-[0.18em] text-status-warn">
            required
          </span>
        ) : null}
      </div>
      {description ? (
        <p className="text-xs leading-relaxed text-tertiary">{description}</p>
      ) : null}
      <div className="flex flex-col gap-4">{children}</div>
    </section>
  );
}
