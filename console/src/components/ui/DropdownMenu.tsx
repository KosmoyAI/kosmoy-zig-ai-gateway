"use client";

import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { createPortal } from "react-dom";
import { cn } from "@/lib/cn";
import { Button } from "@/components/ui/Button";
import { Icon } from "@/components/ui/Icon";

export type DropdownOption = { value: string; label: string; disabled?: boolean };

export type DropdownMenuProps = {
  /** Accessible name for trigger + menu, e.g. "add mcp". */
  label: string;
  options: readonly DropdownOption[];
  /** Value of the currently selected option (rendered on the trigger). */
  selected?: string | null;
  /** Trigger text when `selected` is null, e.g. "Add MCP…". */
  placeholder?: string;
  /** Fires on selecting a menu item (selection closes the menu first). */
  onChange: (value: string) => void;
  disabled?: boolean;
  /** Stable id forwarded to the trigger button (for label `htmlFor`). */
  id?: string;
  className?: string;
};

/**
 * Single-select dropdown (selection counterpart of `KebabMenu`): a secondary
 * trigger showing the selected option's label (or a placeholder) plus a chevron
 * opens a portaled `role="menu"` panel composed only from design-system tokens.
 * Keyboard contract mirrors KebabMenu exactly — focus lands on the first
 * enabled item, Arrow/Home/End move focus among enabled items, Escape and any
 * outside pointer-down / scroll / wheel close the panel, and selection closes
 * and restores focus to the trigger before `onChange` fires. The component is
 * presentation-only: an empty option list leaves the trigger disabled and the
 * consumer renders its own mono empty-state line (data honesty).
 */
export function DropdownMenu({
  label,
  options,
  selected,
  placeholder = "select…",
  onChange,
  disabled,
  id,
  className,
}: DropdownMenuProps) {
  const [open, setOpen] = useState(false);
  const [position, setPosition] = useState<{ top: number; right: number } | null>(null);
  const triggerRef = useRef<HTMLButtonElement>(null);
  const menuRef = useRef<HTMLDivElement>(null);
  const itemRefs = useRef<Array<HTMLElement | null>>([]);

  // Stable list of focusable (non-disabled) option indices.
  const enabledIndices = useMemo(
    () => options.map((option, index) => (option.disabled ? -1 : index)).filter((index) => index >= 0),
    [options],
  );

  const openMenu = useCallback(() => {
    const rect = triggerRef.current?.getBoundingClientRect();
    if (!rect) return;
    setPosition({ top: rect.bottom + 4, right: window.innerWidth - rect.right });
    setOpen(true);
  }, []);

  const close = useCallback(
    (restoreFocus = false) => {
      setOpen(false);
      setPosition(null);
      if (restoreFocus) triggerRef.current?.focus();
    },
    [],
  );

  // Land focus on the first enabled item once the panel mounts.
  useEffect(() => {
    if (!open) return;
    if (enabledIndices.length > 0) itemRefs.current[enabledIndices[0]]?.focus();
  }, [open, enabledIndices]);

  useEffect(() => {
    if (!open) return;
    function onPointerDown(event: MouseEvent) {
      const target = event.target as Node;
      if (menuRef.current?.contains(target) || triggerRef.current?.contains(target)) return;
      close();
    }
    function onKeyDown(event: KeyboardEvent) {
      if (event.key === "Escape") {
        event.preventDefault();
        close(true);
        return;
      }
      if (event.key !== "ArrowDown" && event.key !== "ArrowUp" && event.key !== "Home" && event.key !== "End") return;
      event.preventDefault();
      if (enabledIndices.length === 0) return;
      const activeIndex = enabledIndices.findIndex((index) => itemRefs.current[index] === document.activeElement);
      let next = 0;
      if (event.key === "ArrowDown") {
        next = activeIndex === -1 ? 0 : (activeIndex + 1) % enabledIndices.length;
      } else if (event.key === "ArrowUp") {
        next = activeIndex <= 0 ? enabledIndices.length - 1 : activeIndex - 1;
      } else if (event.key === "Home") {
        next = 0;
      } else if (event.key === "End") {
        next = enabledIndices.length - 1;
      }
      itemRefs.current[enabledIndices[next]]?.focus();
    }
    // Wheel gestures and any scroll (capture phase, so nested scroll
    // containers count too) close the fixed panel — its coordinates are
    // captured once at open and would otherwise drift from the trigger.
    function onScroll() {
      close();
    }
    document.addEventListener("mousedown", onPointerDown);
    window.addEventListener("keydown", onKeyDown);
    window.addEventListener("wheel", onScroll, true);
    window.addEventListener("scroll", onScroll, true);
    return () => {
      document.removeEventListener("mousedown", onPointerDown);
      window.removeEventListener("keydown", onKeyDown);
      window.removeEventListener("wheel", onScroll, true);
      window.removeEventListener("scroll", onScroll, true);
    };
  }, [open, close, enabledIndices]);

  function runOption(option: DropdownOption) {
    // Restore focus to the trigger: the menu unmounting otherwise drops
    // keyboard focus to document.body.
    close(true);
    if (!option.disabled) onChange(option.value);
  }

  const selectedOption = options.find((option) => option.value === selected);
  const triggerDisabled = disabled || options.length === 0;

  return (
    <div className={cn("relative inline-block", className)}>
      <Button
        ref={triggerRef}
        id={id}
        variant="secondary"
        size="sm"
        aria-haspopup="menu"
        aria-expanded={open}
        aria-label={label}
        disabled={triggerDisabled}
        onClick={() => (open ? close() : openMenu())}
        className="gap-1.5"
      >
        <span className="max-w-48 truncate">{selectedOption ? selectedOption.label : placeholder}</span>
        <Icon
          name="chevron-down"
          size={13}
          className={cn("shrink-0 text-tertiary transition-transform duration-150", open && "rotate-180")}
        />
      </Button>
      {open && position
        ? createPortal(
            <div
              ref={menuRef}
              role="menu"
              aria-label={label}
              className="fixed z-50 flex min-w-44 flex-col overflow-hidden rounded-md border border-visible bg-surface-3 py-1 shadow-xl animate-[zz-pop_140ms_ease-out]"
              style={{ top: position.top, right: position.right }}
            >
              {options.map((option, index) => {
                const registerRef = (node: HTMLElement | null) => {
                  itemRefs.current[index] = node;
                };
                const isSelected = option.value === selected;
                return (
                  <button
                    key={option.value}
                    ref={registerRef}
                    type="button"
                    role="menuitemradio"
                    aria-checked={isSelected}
                    disabled={option.disabled}
                    tabIndex={option.disabled ? -1 : 0}
                    className={cn(
                      "flex items-center gap-2 px-3 py-1.5 text-left font-mono text-xs transition-colors duration-75",
                      "text-secondary hover:bg-surface-hover hover:text-primary",
                      "focus-visible:bg-surface-hover focus-visible:outline-none",
                      option.disabled && "pointer-events-none opacity-40",
                      isSelected && "bg-surface-hover text-primary",
                    )}
                    onClick={() => runOption(option)}
                  >
                    <span className="truncate">{option.label}</span>
                    {isSelected ? (
                      <Icon name="check" size={12} className="ml-auto shrink-0 text-primary" />
                    ) : (
                      <span className="ml-auto w-3 shrink-0" aria-hidden="true" />
                    )}
                  </button>
                );
              })}
            </div>,
            document.body,
          )
        : null}
    </div>
  );
}
