"use client";

import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { createPortal } from "react-dom";
import Link from "next/link";
import { cn } from "@/lib/cn";
import { Button } from "@/components/ui/Button";
import { Icon, type IconName } from "@/components/ui/Icon";

export type KebabMenuItem = {
  label: string;
  icon?: IconName;
  href?: string;
  onClick?: () => void;
  disabled?: boolean;
  danger?: boolean;
};

export type KebabMenuProps = {
  items: readonly KebabMenuItem[];
  /** Accessible name for the toggle and the menu (default "row actions"). */
  label?: string;
};

/**
 * Row-actions kebab (⋮) dropdown. A ghost toggle with `aria-haspopup`/
 * `aria-expanded`/`aria-label` opens a `role="menu"` panel composed only from
 * design-system tokens (surface-2, border-subtle, text-* utilities, mono
 * labels). Closes on item click (action items restore focus to the toggle,
 * link items navigate away), Escape (focus returns to the toggle), outside
 * pointer-down, and any scroll/wheel while open (the fixed panel would
 * otherwise drift from its anchor). Arrow/Home/End move focus between enabled
 * items; the toggle and items remain fully Tab-reachable. The panel is portaled
 * to `document.body` with fixed coordinates so a scroll-container ancestor
 * (e.g. the table's `overflow-x-auto` wrapper) never clips it — visually
 * identical to "absolute below-right of the button".
 */
export function KebabMenu({ items, label = "row actions" }: KebabMenuProps) {
  const [open, setOpen] = useState(false);
  const [position, setPosition] = useState<{ top: number; right: number } | null>(null);
  const toggleRef = useRef<HTMLButtonElement>(null);
  const menuRef = useRef<HTMLDivElement>(null);
  const itemRefs = useRef<Array<HTMLElement | null>>([]);

  // Stable list of focusable (non-disabled) item indices.
  const enabledIndices = useMemo(
    () => items.map((item, index) => (item.disabled ? -1 : index)).filter((index) => index >= 0),
    [items],
  );

  const openMenu = useCallback(() => {
    const rect = toggleRef.current?.getBoundingClientRect();
    if (!rect) return;
    setPosition({ top: rect.bottom + 4, right: window.innerWidth - rect.right });
    setOpen(true);
  }, []);

  const close = useCallback((restoreFocus = false) => {
    setOpen(false);
    setPosition(null);
    if (restoreFocus) toggleRef.current?.focus();
  }, []);

  // Land focus on the first enabled item once the panel mounts.
  useEffect(() => {
    if (!open) return;
    if (enabledIndices.length > 0) itemRefs.current[enabledIndices[0]]?.focus();
  }, [open, enabledIndices]);

  useEffect(() => {
    if (!open) return;
    function onPointerDown(event: MouseEvent) {
      const target = event.target as Node;
      if (menuRef.current?.contains(target) || toggleRef.current?.contains(target)) return;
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
    // captured once at open and would otherwise drift from the toggle.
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

  function runItem(item: KebabMenuItem) {
    // Restore focus to the toggle for action (non-link) items: the menu
    // unmounting otherwise drops keyboard focus to document.body. Link items
    // navigate away, so focus is moot there.
    close(!item.href);
    if (!item.disabled && item.onClick) item.onClick();
  }

  return (
    <div className="relative inline-block">
      <Button
        ref={toggleRef}
        variant="ghost"
        size="sm"
        aria-haspopup="menu"
        aria-expanded={open}
        aria-label={label}
        onClick={() => (open ? close() : openMenu())}
        className="px-1.5"
      >
        <Icon name="more-vertical" size={15} className="text-tertiary" />
      </Button>
      {open && position
        ? createPortal(
            <div
              ref={menuRef}
              role="menu"
              aria-label={label}
              className="fixed z-50 flex w-44 flex-col overflow-hidden rounded-md border border-visible bg-surface-3 py-1 shadow-xl animate-[zz-pop_140ms_ease-out]"
              style={{ top: position.top, right: position.right }}
            >
              {items.map((item, index) => {
                const content = (
                  <>
                    {item.icon ? (
                      <Icon
                        name={item.icon}
                        size={13}
                        className={cn("shrink-0", item.danger ? "text-status-error" : "text-tertiary")}
                      />
                    ) : null}
                    <span>{item.label}</span>
                  </>
                );
                const itemClass = cn(
                  "flex items-center gap-2 px-3 py-1.5 text-sm transition-colors duration-75",
                  item.danger ? "text-status-error" : "text-secondary hover:text-primary",
                  "hover:bg-surface-hover focus-visible:bg-surface-hover focus-visible:outline-none",
                  item.disabled && "pointer-events-none opacity-40",
                );
                const registerRef = (node: HTMLElement | null) => {
                  itemRefs.current[index] = node;
                };
                if (item.href && !item.disabled) {
                  return (
                    <Link
                      key={item.label}
                      ref={registerRef}
                      href={item.href}
                      role="menuitem"
                      className={itemClass}
                      onClick={() => close()}
                    >
                      {content}
                    </Link>
                  );
                }
                return (
                  <button
                    key={item.label}
                    ref={registerRef}
                    type="button"
                    role="menuitem"
                    disabled={item.disabled}
                    tabIndex={item.disabled ? -1 : 0}
                    className={cn(itemClass, "text-left")}
                    onClick={() => runItem(item)}
                  >
                    {content}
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
