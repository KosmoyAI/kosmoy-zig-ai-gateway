import type { ReactNode } from "react";
import { cn } from "@/lib/cn";

/**
 * Dense key/value inspector panel (the workbench summary). Mono values for
 * technical data, tertiary labels, strong baseline alignment. Used by the
 * model create workbench and the model config page to keep the resulting
 * configuration legible at a glance; it derives exclusively from the values
 * the caller renders — never fabricated data.
 */
export type SummaryItem = {
  label: string;
  value: ReactNode;
  mono?: boolean;
};

export type SummaryPanelProps = {
  title?: string;
  items?: SummaryItem[];
  /** Optional content rendered below the key/value list (e.g. status notes). */
  children?: ReactNode;
  className?: string;
};

export function SummaryPanel({ title, items = [], children, className }: SummaryPanelProps) {
  return (
    <div className={cn("flex flex-col gap-3 rounded-md border border-subtle bg-surface-1 p-4", className)}>
      {title ? (
        <h2 className="text-[15px] font-semibold tracking-tight text-primary">{title}</h2>
      ) : null}
      <dl className="flex flex-col gap-1.5">
        {items.map((item) => (
          <div key={item.label} className="flex items-baseline justify-between gap-4">
            <dt className="shrink-0 text-xs text-tertiary">{item.label}</dt>
            <dd
              className={cn(
                "min-w-0 break-words text-right text-xs text-primary",
                item.mono && "font-mono",
              )}
            >
              {item.value}
            </dd>
          </div>
        ))}
      </dl>
      {children ? <div className="flex flex-col gap-1.5 border-t border-hairline pt-2.5">{children}</div> : null}
    </div>
  );
}
