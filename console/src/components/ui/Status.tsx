import { cn } from "@/lib/cn";

/**
 * Semantic state badge. Mono glyph + label; color is used sparingly and the
 * state stays readable without it (shape + word).
 */
export type StatusVariant = "healthy" | "disabled" | "degraded" | "failed";

const GLYPHS: Record<StatusVariant, string> = {
  healthy: "\u25CF", // ●
  disabled: "\u25CB", // ○
  degraded: "!",
  failed: "\u00D7", // ×
};

const LABELS: Record<StatusVariant, string> = {
  healthy: "healthy",
  disabled: "disabled",
  degraded: "degraded",
  failed: "failed",
};

const GLYPH_COLORS: Record<StatusVariant, string> = {
  healthy: "text-status-ok",
  disabled: "text-status-off",
  degraded: "text-status-warn",
  failed: "text-status-error",
};

export type StatusProps = {
  variant: StatusVariant;
  label?: string;
  className?: string;
};

export function Status({ variant, label, className }: StatusProps) {
  return (
    <span className={cn("inline-flex items-center gap-1.5 font-mono text-xs", className)}>
      <span aria-hidden="true" className={cn("shrink-0", GLYPH_COLORS[variant])}>
        {GLYPHS[variant]}
      </span>
      <span className="text-secondary">{label ?? LABELS[variant]}</span>
    </span>
  );
}
