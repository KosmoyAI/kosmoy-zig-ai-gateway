import { cn } from "@/lib/cn";

/**
 * Precision on/off switch for operational states (availability, activation).
 * A real `<button role="switch">` so Space/Enter toggle it and the global
 * `:focus-visible` outline stays visible. The "on" state is the white accent
 * (black knob); "off" reads as a quiet surface. Behavior is boolean only —
 * callers keep their own state and validation semantics.
 */
export type SwitchProps = {
  id?: string;
  label: string;
  checked: boolean;
  onChange: (checked: boolean) => void;
  disabled?: boolean;
  /** Optional supporting line under the label. */
  description?: string;
  className?: string;
};

export function Switch({ id, label, checked, onChange, disabled, description, className }: SwitchProps) {
  return (
    <div className={cn("flex items-center justify-between gap-4", className)}>
      <div className="flex min-w-0 flex-col gap-0.5">
        <label htmlFor={id} className="text-xs font-medium text-secondary">
          {label}
        </label>
        {description ? <p className="text-xs leading-relaxed text-tertiary">{description}</p> : null}
      </div>
      <button
        id={id}
        type="button"
        role="switch"
        aria-checked={checked}
        aria-label={label}
        disabled={disabled}
        onClick={() => onChange(!checked)}
        className={cn(
          "relative h-5 w-9 shrink-0 rounded-full border transition-colors duration-150",
          "active:scale-[0.98]",
          checked ? "border-white bg-white" : "border-visible bg-surface-3",
          "disabled:pointer-events-none disabled:opacity-50",
        )}
      >
        <span
          aria-hidden="true"
          className={cn(
            "absolute left-0.5 top-1/2 size-3.5 -translate-y-1/2 rounded-full transition-transform duration-150",
            checked ? "translate-x-[18px] bg-black" : "bg-disabled",
          )}
        />
      </button>
    </div>
  );
}
