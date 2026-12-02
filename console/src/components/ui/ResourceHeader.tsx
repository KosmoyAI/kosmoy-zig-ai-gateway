import Link from "next/link";
import type { ReactNode } from "react";
import { cn } from "@/lib/cn";
import { Icon } from "@/components/ui/Icon";

export type ResourceTab = { key: string; label: string; href: string };

/**
 * The resource grammar for detail/config pages:
 *
 *   ← Collection /  name  ● status
 *   [ Details | Edit | API Keys ]
 *
 * Used by every single-resource screen (gateway details/edit/api-keys, model
 * config/pricing, provider, MCP) so one persistent operational application
 * reads the same way everywhere. The back link is a collection affordance,
 * the name is the resource identity, the status sits beside it, and an
 * optional underline-active tab row holds sub-pages.
 */
export type ResourceHeaderProps = {
  collectionLabel: string;
  collectionHref: string;
  /** Resource display name; falls back to the id while loading. */
  name: string;
  /** Live status (e.g. `<Status …/>`); rendered only when known. */
  status?: ReactNode;
  /** Sub-page tabs; the current one is marked with a visible underline. */
  tabs?: ResourceTab[];
  activeTab?: string;
  /** Optional description line under the tabs. */
  description?: ReactNode;
  className?: string;
};

export function ResourceHeader({
  collectionLabel,
  collectionHref,
  name,
  status,
  tabs,
  activeTab,
  description,
  className,
}: ResourceHeaderProps) {
  return (
    <div className={cn("flex flex-col gap-3", className)}>
      <Link
        href={collectionHref}
        className="group inline-flex w-fit items-center gap-1.5 font-mono text-xs text-tertiary transition-colors duration-100 hover:text-primary"
      >
        <Icon
          name="arrow-left"
          size={12}
          className="transition-transform duration-100 group-hover:-translate-x-0.5"
        />
        {collectionLabel}
      </Link>

      <div className="flex flex-wrap items-baseline gap-x-3 gap-y-1">
        <h1 className="text-2xl font-semibold tracking-tight text-primary">{name}</h1>
        {status ? <span className="translate-y-[3px]">{status}</span> : null}
      </div>

      {tabs && tabs.length > 0 ? (
        <nav className="flex items-center gap-5 text-sm" aria-label={`${name} pages`}>
          {tabs.map((tab) => {
            const isCurrent = tab.key === activeTab;
            return (
              <Link
                key={tab.key}
                href={tab.href}
                aria-current={isCurrent ? "page" : undefined}
                className={cn(
                  "border-b pb-1 transition-colors duration-100",
                  isCurrent
                    ? "border-white/70 font-medium text-primary"
                    : "border-transparent text-tertiary hover:text-primary",
                )}
              >
                {tab.label}
              </Link>
            );
          })}
        </nav>
      ) : null}

      {description ? <p className="max-w-xl text-sm leading-relaxed text-tertiary">{description}</p> : null}
    </div>
  );
}
