import { cn } from "@/lib/cn";

/**
 * Local loading placeholder — a quiet graphite bar the width/height of the
 * content it replaces. Keeps shells and headers stable while data loads and
 * never fabricates values. Reduced motion keeps it a static block.
 */
export type SkeletonProps = {
  className?: string;
};

export function Skeleton({ className }: SkeletonProps) {
  return (
    <div
      aria-hidden="true"
      className={cn(
        "animate-pulse rounded-sm bg-surface-2 motion-reduce:animate-none",
        className,
      )}
    />
  );
}

/** A few table-shaped skeleton rows for list loading states. */
export function TableSkeleton({ rows = 4, cols = 4 }: { rows?: number; cols?: number }) {
  return (
    <div className="flex flex-col" aria-hidden="true">
      <div className="flex items-center gap-4 border-b border-subtle px-3 py-2">
        {Array.from({ length: cols }).map((_, i) => (
          <Skeleton key={i} className="h-3 flex-1" />
        ))}
      </div>
      {Array.from({ length: rows }).map((_, r) => (
        <div key={r} className="flex items-center gap-4 border-b border-hairline px-3 py-2.5">
          {Array.from({ length: cols }).map((_, c) => (
            <Skeleton
              key={c}
              className={cn("h-3.5 flex-1", c === 0 ? "max-w-[40%]" : "max-w-[70%]")}
            />
          ))}
        </div>
      ))}
    </div>
  );
}
