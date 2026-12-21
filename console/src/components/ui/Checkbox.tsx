import type { ReactNode } from "react";
import { cn } from "@/lib/cn";
import { Icon } from "@/components/ui/Icon";

/**
 * Precision checkbox: 12px/500 label + a token-accented box (white accent
 * when checked, subtle surface otherwise). Real `<input type="checkbox">` so
 * Space toggles and the global `:focus-visible` outline stays visible.
 */
export type CheckboxProps = {
  id?: string;
  label: ReactNode;
  checked: boolean;
  onChange: (checked: boolean) => void;
  disabled?: boolean;
  className?: string;
};

export function Checkbox({ id, label, checked, onChange, disabled, className }: CheckboxProps) {
  return (
    <label
      htmlFor={id}
      className={cn(
        "group inline-flex items-center gap-2",
        disabled ? "cursor-not-allowed opacity-40" : "cursor-pointer",
        className,
      )}
    >
      <input
        id={id}
        type="checkbox"
        checked={checked}
        disabled={disabled}
        onChange={(event) => onChange(event.target.checked)}
        className="peer sr-only"
      />
      <span
        aria-hidden="true"
        className={cn(
          "flex size-4 shrink-0 items-center justify-center rounded-sm border transition-[color,background-color,border-color] duration-100",
          "peer-focus-visible:ring-2 peer-focus-visible:ring-white/25",
          checked
            ? "border-white bg-white text-black"
            : "border-visible bg-surface-2 text-transparent group-hover:border-white/40",
        )}
      >
        <Icon name="check" size={11} strokeWidth={2.5} />
      </span>
      <span className="text-xs font-medium text-secondary">{label}</span>
    </label>
  );
}
