"use client";

import type { KeyboardEvent, ReactNode } from "react";
import { cn } from "@/lib/cn";
import { KebabMenu, type KebabMenuItem } from "@/components/ui/KebabMenu";

export type TableColumn<T> = {
  key: string;
  header: string;
  render: (row: T) => ReactNode;
  /** Render the cell in monospace (IDs, model names, providers, status codes). */
  mono?: boolean;
  align?: "left" | "right";
  className?: string;
};

/** Row-actions kebab item; identical to KebabMenuItem. */
export type TableRowAction = KebabMenuItem;

export type TableProps<T> = {
  columns: TableColumn<T>[];
  rows: T[];
  /** Optional stable key per row (defaults to the row index). */
  rowKey?: (row: T, index: number) => string | number;
  /** Rows become keyboard-navigable (Enter activates) when set. */
  onRowClick?: (row: T) => void;
  /** Subtle row hover for scannable tables (no click behavior). */
  hoverable?: boolean;
  /** When set, Table renders ONE trailing right-aligned actions column with a
   *  per-row KebabMenu. The kebab toggle and its keydown never trigger
   *  onRowClick. */
  rowActions?: (row: T) => TableRowAction[];
  /** Per-row accessible name for the kebab toggle (default "row actions"). */
  rowActionsLabel?: (row: T) => string;
  /** Rendered inside the table when `rows` is empty. */
  empty?: ReactNode;
  /** Freezes the header row at the top of the table's scroll container. */
  stickyHeader?: boolean;
  className?: string;
};

/**
 * The signature collection primitive: a dense, scannable, keyboard-friendly
 * table integrated into the workspace. Hairline separators only, quiet
 * hover/selected states, sentence-case headers, precise mono cells where the
 * data is technical, and an optional sticky header for long instruments
 * (metrics). No heavy borders, no giant card wrapper.
 */
export function Table<T>({
  columns,
  rows,
  rowKey,
  onRowClick,
  hoverable,
  rowActions,
  rowActionsLabel,
  empty,
  stickyHeader,
  className,
}: TableProps<T>) {
  const columnCount = columns.length + (rowActions ? 1 : 0);
  return (
    <div className={cn("overflow-x-auto", stickyHeader && "max-h-[70vh] overflow-y-auto", className)}>
      <table className="w-full border-collapse text-sm">
        <thead className={cn(stickyHeader && "sticky top-0 z-10 bg-background")}>
          <tr className="border-b border-subtle">
            {columns.map((col) => (
              <th
                key={col.key}
                scope="col"
                className={cn(
                  "px-3 py-2 text-left text-xs font-medium text-tertiary",
                  col.align === "right" && "text-right",
                )}
              >
                {col.header}
              </th>
            ))}
            {rowActions ? (
              <th scope="col" aria-label="Row actions" className="px-3 py-2 text-right text-xs font-medium text-tertiary" />
            ) : null}
          </tr>
        </thead>
        <tbody>
          {rows.length === 0 ? (
            <tr>
              <td colSpan={columnCount} className="px-3">
                {empty ?? null}
              </td>
            </tr>
          ) : (
            rows.map((row, index) => {
              const key = rowKey ? rowKey(row, index) : index;
              return (
                <tr
                  key={key}
                  tabIndex={onRowClick ? 0 : undefined}
                  onClick={onRowClick ? () => onRowClick(row) : undefined}
                  onKeyDown={
                    onRowClick
                      ? (event: KeyboardEvent<HTMLTableRowElement>) => {
                          if (event.key === "Enter") onRowClick(row);
                        }
                      : undefined
                  }
                  className={cn(
                    "border-b border-hairline text-secondary",
                    "transition-colors duration-100",
                    onRowClick &&
                      "cursor-pointer focus-visible:bg-surface-hover focus-visible:outline-none",
                    (onRowClick ?? hoverable) && "hover:bg-surface-hover",
                  )}
                >
                  {columns.map((col) => (
                    <td
                      key={col.key}
                      className={cn(
                        "px-3 py-1.5 align-middle",
                        col.mono && "font-mono text-xs text-primary",
                        col.align === "right" && "text-right",
                        col.className,
                      )}
                    >
                      {col.render(row)}
                    </td>
                  ))}
                  {rowActions ? (
                    <td className="px-3 py-1.5 text-right">
                      {/* The wrapper's stopPropagation runs AFTER the KebabMenu
                          toggle's own handler (the toggle sits inside), so the
                          toggle opens its menu while the tr's onRowClick and
                          Enter-row-activation never fire. Menu items are
                          portaled to document.body and never bubble through the
                          row either. */}
                      <div
                        className="flex items-center justify-end"
                        onClick={(event) => event.stopPropagation()}
                        onKeyDown={(event) => event.stopPropagation()}
                      >
                        <KebabMenu
                          items={rowActions(row)}
                          label={rowActionsLabel ? rowActionsLabel(row) : "row actions"}
                        />
                      </div>
                    </td>
                  ) : null}
                </tr>
              );
            })
          )}
        </tbody>
      </table>
    </div>
  );
}
