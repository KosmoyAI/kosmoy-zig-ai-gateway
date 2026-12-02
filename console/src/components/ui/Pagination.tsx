"use client";

import { cn } from "@/lib/cn";
import { Button } from "@/components/ui/Button";

export type PaginationProps = {
  /** Current 1-based page number. */
  page: number;
  /** Total page count (0 when there are no rows). */
  pages: number;
  /** Total row count across all pages. */
  items: number;
  /** Called with the new page when the user navigates. */
  onChange: (page: number) => void;
  /** Noun used in the "N items" summary, e.g. "models". Defaults to "items". */
  noun?: string;
  className?: string;
};

/**
 * Compact offset pagination bar shared by every list table: the total item
 * count and current page on the left, prev/next + up to 5 page buttons on the
 * right. Kept intentionally small — pagination is a quiet mechanical control,
 * never a decorated widget.
 */
export function Pagination({ page, pages, items, onChange, noun = "items", className }: PaginationProps) {
  return (
    <div className={cn("flex items-center justify-between gap-3 border-t border-subtle pt-3", className)}>
      <span className="font-mono text-[11px] text-tertiary">
        {items} {noun} · page {page} / {pages || 1}
      </span>
      <div className="flex items-center gap-1">
        <Button
          variant="ghost"
          size="sm"
          aria-label="Previous page"
          disabled={page <= 1}
          onClick={() => onChange(Math.max(1, page - 1))}
        >
          prev
        </Button>
        {pageNumbers(page, pages).map((n) => (
          <Button
            key={n}
            variant={n === page ? "secondary" : "ghost"}
            size="sm"
            className={n === page ? "font-medium" : ""}
            aria-label={`Page ${n}`}
            aria-current={n === page ? "page" : undefined}
            onClick={() => onChange(n)}
          >
            {n}
          </Button>
        ))}
        <Button
          variant="ghost"
          size="sm"
          aria-label="Next page"
          disabled={pages === 0 || page >= pages}
          onClick={() => onChange(Math.min(pages, page + 1))}
        >
          next
        </Button>
      </div>
    </div>
  );
}

/** Compact window of page numbers around the current page (max 5). */
function pageNumbers(current: number, pages: number): number[] {
  if (pages <= 0) return [];
  const size = Math.min(pages, 5);
  const start = Math.max(1, Math.min(current, pages - size + 1));
  return Array.from({ length: size }, (_, index) => start + index);
}
