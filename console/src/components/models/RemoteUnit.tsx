import type { ReactNode } from "react";
import { cn } from "@/lib/cn";
import { Button } from "@/components/ui/Button";
import { Checkbox } from "@/components/ui/Checkbox";
import { Icon } from "@/components/ui/Icon";

/**
 * Model-domain routing unit card. One coherent remote: a numbered mono header
 * (`01 · PRIMARY`), the provider/upstream controls passed as children, and a
 * footer row that carries the active checkbox plus the compact icon actions
 * (move up / move down / remove) and any caller-supplied footer actions
 * (config-page save/delete). The numbered/role labels are visual only — order
 * semantics stay in the caller's data. Shared by the create workbench and the
 * model config page so creation and editing read as one product.
 */
export type RemoteUnitProps = {
  /** 1-based position shown as `01`, `02`, … */
  number: number;
  /** Optional routing role label (`PRIMARY`, `FALLBACK`, …) — visual only. */
  role?: string;
  /** Whether this remote is active; emphasized via the border/foot. */
  active: boolean;
  onActiveChange: (active: boolean) => void;
  disabled?: boolean;
  id?: string;
  /** Provider + upstream model controls (or other remote fields). */
  children: ReactNode;
  /** Right side of the footer row (config-page save/delete, position). */
  footer?: ReactNode;
  onMoveUp?: () => void;
  onMoveDown?: () => void;
  onRemove?: () => void;
  canMoveUp?: boolean;
  canMoveDown?: boolean;
  canRemove?: boolean;
  activeLabel?: string;
  className?: string;
};

export function RemoteUnit({
  number,
  role,
  active,
  onActiveChange,
  disabled,
  id,
  children,
  footer,
  onMoveUp,
  onMoveDown,
  onRemove,
  canMoveUp = true,
  canMoveDown = true,
  canRemove = true,
  activeLabel = "active",
  className,
}: RemoteUnitProps) {
  return (
    <div
      className={cn(
        "flex flex-col gap-3 rounded-md border bg-surface-2 p-4 transition-[border-color,background-color] duration-150",
        active ? "border-visible" : "border-subtle",
        className,
      )}
    >
      <div className="flex items-center justify-between gap-3">
        <p className="font-mono text-xs text-tertiary">
          <span className="text-tertiary">{String(number).padStart(2, "0")}</span>
          {role ? (
            <>
              <span aria-hidden="true" className="mx-1.5 text-disabled">·</span>
              <span className="font-medium text-primary">{role}</span>
            </>
          ) : null}
        </p>
        <div className="flex items-center gap-0.5">
          {onMoveUp ? (
            <Button
              type="button"
              variant="ghost"
              size="sm"
              className="px-1.5"
              disabled={disabled || !canMoveUp}
              onClick={onMoveUp}
              aria-label="move up"
              title="move up"
            >
              <Icon name="arrow-up" size={13} className="text-tertiary" />
            </Button>
          ) : null}
          {onMoveDown ? (
            <Button
              type="button"
              variant="ghost"
              size="sm"
              className="px-1.5"
              disabled={disabled || !canMoveDown}
              onClick={onMoveDown}
              aria-label="move down"
              title="move down"
            >
              <Icon name="arrow-down" size={13} className="text-tertiary" />
            </Button>
          ) : null}
          {onRemove ? (
            <Button
              type="button"
              variant="ghost"
              size="sm"
              className="px-1.5"
              disabled={disabled || !canRemove}
              onClick={onRemove}
              aria-label="remove remote"
              title="remove remote"
            >
              <Icon name="trash" size={13} className="text-tertiary" />
            </Button>
          ) : null}
        </div>
      </div>

      <div className="grid gap-3 sm:grid-cols-2">{children}</div>

      <div className="flex flex-wrap items-center justify-between gap-3 border-t border-subtle/60 pt-3">
        <Checkbox
          id={id}
          label={activeLabel}
          checked={active}
          onChange={onActiveChange}
          disabled={disabled}
        />
        {footer ? <div className="flex items-end gap-2">{footer}</div> : null}
      </div>
    </div>
  );
}
