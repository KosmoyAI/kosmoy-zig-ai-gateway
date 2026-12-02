import { cn } from "@/lib/cn";
import { Icon, type IconName } from "@/components/ui/Icon";

export type EmptyStateProps = {
  title: string;
  hint?: string;
  /** Optional leading icon rendered above the title (entity-appropriate). */
  icon?: IconName;
  className?: string;
};

/**
 * Centered empty-state placeholder for tables and lists without rows: the
 * entity icon on top, a sentence-cased title, and a tertiary hint underneath.
 * Deliberately quiet — an empty table is a normal state, not an error.
 */
export function EmptyState({ title, hint, icon, className }: EmptyStateProps) {
  return (
    <div className={cn("flex flex-col items-center gap-2 py-8 text-center", className)}>
      {icon ? <Icon name={icon} size={28} className="text-tertiary" /> : null}
      <p className="text-sm text-secondary">{capitalizeFirst(title)}</p>
      {hint ? <p className="max-w-md text-xs text-tertiary">{hint}</p> : null}
    </div>
  );
}

function capitalizeFirst(value: string): string {
  return value.charAt(0).toUpperCase() + value.slice(1);
}
