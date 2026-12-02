import type { ReactNode } from "react";
import { cn } from "@/lib/cn";

/**
 * Dense stat: strong mono value + a small tertiary label. Grouped via spacing,
 * never a card per metric (brief §06) — the number IS the material.
 */
export type MetricProps = {
  label: string;
  value: ReactNode;
  mono?: boolean;
  className?: string;
};

export function Metric({ label, value, mono = true, className }: MetricProps) {
  return (
    <div className={cn("flex flex-col gap-1", className)}>
      <span className="text-xs font-medium text-tertiary">{label}</span>
      <span className={cn("text-2xl leading-tight tracking-tight text-primary", mono && "font-mono")}>
        {value}
      </span>
    </div>
  );
}
