"use client";

import Link from "next/link";
import { usePathname } from "next/navigation";
import { useRef, type ReactNode } from "react";
import { cn } from "@/lib/cn";
import { runtimeReloadApiV1RuntimeReloadPost } from "@/lib/api/generated";
import { useAuth } from "@/components/providers/AuthProvider";
import { Brand } from "@/components/ui/Brand";
import { Button } from "@/components/ui/Button";
import { CommandPalette, type CommandPaletteHandle, type PaletteAction } from "@/components/ui/CommandPalette";
import { Icon, type IconName } from "@/components/ui/Icon";

const NAV: { href: string; label: string; icon: IconName }[] = [
  { href: "/", label: "Overview", icon: "overview" },
  { href: "/gateways", label: "Virtual Gateways", icon: "gateway" },
  { href: "/providers", label: "Providers", icon: "provider" },
  { href: "/models", label: "Models", icon: "model" },
  { href: "/metrics", label: "Metrics", icon: "metrics" },
  { href: "/mcp", label: "MCP", icon: "mcp" },
] as const;

const SECTION_LABELS: Record<string, string> = Object.fromEntries(
  NAV.map((item) => [item.href === "/" ? "" : item.href.replace(/^\//, ""), item.label]),
);

// Resource ids in URLs are UUIDs (gateways, providers) — not user-facing
// names. They are filtered out of the breadcrumb so the top bar shows the
// section + sub-page only; the page header shows the resource name.
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

/** Top-bar breadcrumb from the URL: section label + non-UUID mono segments. */
function breadcrumb(pathname: string): { label: string; crumbs: string[] } {
  const segments = pathname.split("/").filter(Boolean);
  const section = SECTION_LABELS[segments[0] ?? ""] ?? segments[0] ?? "Overview";
  return { label: section, crumbs: segments.slice(1).filter((segment) => !UUID_RE.test(segment)) };
}

function buildPaletteActions(): PaletteAction[] {
  return [
    ...NAV.map((item) => ({
      id: `nav:${item.href}`,
      label: `Go to ${item.label}`,
      group: "Navigation" as const,
      keywords: [
        item.label.toLowerCase(),
        ...(item.href === "/gateways" ? ["gateway ls", "virtual gateway"] : []),
        ...(item.href === "/metrics" ? ["telemetry", "latency", "requests"] : []),
        ...(item.href === "/mcp" ? ["mcp servers", "mcps"] : []),
        ...(item.href === "/" ? ["dashboard"] : []),
      ],
      hint: item.href,
      href: item.href,
    })),
    // Creation commands land on the dedicated workflow routes.
    {
      id: "provider:add",
      label: "Create provider",
      group: "Create",
      keywords: ["provider:add", "add provider", "new provider", "provider"],
      hint: "/providers/new",
      href: "/providers/new",
    },
    {
      id: "model:add",
      label: "Create model",
      group: "Create",
      keywords: ["model:add", "add model", "new model", "model"],
      hint: "/models/new",
      href: "/models/new",
    },
    {
      id: "gateway:new",
      label: "New virtual gateway",
      group: "Create",
      keywords: ["gateway:new", "new gateway", "create gateway", "gateway ls", "gateway"],
      hint: "/gateways/new",
      href: "/gateways/new",
    },
    {
      id: "mcp:new",
      label: "Create MCP server",
      group: "Create",
      keywords: ["mcp:add", "new mcp server", "create mcp", "mcp"],
      hint: "/mcp/new",
      href: "/mcp/new",
    },
    {
      id: "runtime:reload",
      label: "Reload runtime",
      group: "Operations",
      keywords: ["runtime:reload", "reload runtime", "reload", "runtime --status"],
      hint: "runtime",
      onSelect: () => {
        void runtimeReloadApiV1RuntimeReloadPost().catch(() => undefined);
      },
    },
  ];
}

/** Prefix-based section match (exact only for the `/` root). */
function activeSection(pathname: string): (typeof NAV)[number] {
  for (let i = NAV.length - 1; i >= 0; i--) {
    const item = NAV[i];
    const active = item.href === "/" ? pathname === "/" : pathname.startsWith(item.href);
    if (active) return item;
  }
  return NAV[0];
}

/**
 * Persistent app shell: a quiet compact typography-first sidebar (brand,
 * section nav with an obvious selected state), a contextual top bar
 * (breadcrumb identity + the ⌘K search trigger), and the global command
 * palette. The `/login` route renders full-bleed — the platform entry has no
 * sidebar.
 */
export function AppShell({ children }: { children: ReactNode }) {
  const pathname = usePathname();
  const { status, user, logout } = useAuth();
  const paletteRef = useRef<CommandPaletteHandle>(null);

  if (pathname === "/login") {
    return <main className="min-h-screen bg-background">{children}</main>;
  }

  const section = activeSection(pathname);
  const { label, crumbs } = breadcrumb(pathname);

  return (
    <div className="flex min-h-screen w-full bg-background">
      <aside className="fixed inset-y-0 left-0 z-40 flex w-14 flex-col border-r border-subtle bg-surface-1 px-2 py-4 transition-[width] duration-150 lg:w-52 lg:px-2.5">
        <Brand variant="sidebar" className="mb-5 px-2" />

        <nav aria-label="Sections" className="flex flex-col gap-px">
          {NAV.map((item) => {
            const active = item === section;
            return (
              <Link
                key={item.href}
                href={item.href}
                aria-current={active ? "page" : undefined}
                title={item.label}
                className={cn(
                  "group relative flex items-center justify-center gap-2.5 rounded-md px-2 py-1.5 text-[13px] transition-colors duration-100 lg:justify-start",
                  active
                    ? "bg-surface-3 font-medium text-primary"
                    : "text-secondary hover:bg-surface-hover hover:text-primary",
                )}
              >
                <span
                  aria-hidden="true"
                  className={cn(
                    "absolute -left-2 top-1/2 h-4 w-[3px] -translate-y-1/2 rounded-full bg-white transition-opacity duration-100 lg:-left-2.5",
                    active ? "opacity-100" : "opacity-0 group-hover:opacity-40",
                  )}
                />
                <Icon
                  name={item.icon}
                  size={15}
                  className={cn("shrink-0", active ? "text-primary" : "text-tertiary group-hover:text-primary")}
                />
                <span className="hidden lg:inline">{item.label}</span>
              </Link>
            );
          })}
        </nav>

        <div className="mt-auto flex flex-col gap-3 px-2">
          {status === "authenticated" ? (
            <div className="flex items-center justify-between gap-2 border-t border-subtle pt-2.5">
              <span className="hidden truncate font-mono text-[11px] text-tertiary lg:inline">
                {user ? `operator · ${user}` : "operator"}
              </span>
              <Button variant="ghost" size="sm" onClick={logout} className="w-full lg:w-auto">
                logout
              </Button>
            </div>
          ) : null}
        </div>
      </aside>

      <div className="ml-14 flex min-h-screen flex-1 flex-col transition-[margin] duration-150 lg:ml-52">
        <header
          data-surface="translucent"
          className="sticky top-0 z-30 flex h-12 shrink-0 items-center justify-between gap-4 border-b border-subtle bg-background/80 px-4 backdrop-blur-sm lg:px-8"
        >
          <p className="flex min-w-0 items-baseline gap-1.5 text-sm">
            <span className="font-medium text-primary">{label}</span>
            {crumbs.map((crumb, index) => (
              <span key={`${crumb}-${index}`} className="flex min-w-0 items-baseline gap-1.5">
                <span aria-hidden="true" className="text-disabled">/</span>
                <span className="truncate font-mono text-xs text-tertiary">{crumb}</span>
              </span>
            ))}
          </p>

          <div className="flex shrink-0 items-center gap-3">
            <button
              type="button"
              onClick={() => paletteRef.current?.open()}
              aria-label="Open command palette"
              className="group flex items-center gap-2 rounded-md border border-subtle bg-surface-2 px-2.5 py-1.5 transition-colors duration-100 hover:border-visible"
            >
              <Icon name="search" size={13} className="text-tertiary" />
              <span className="hidden text-xs text-tertiary group-hover:text-secondary sm:inline">Search</span>
              <kbd className="hidden rounded-sm border border-subtle bg-surface-3 px-1 font-mono text-[10px] text-tertiary sm:block">
                ⌘K
              </kbd>
            </button>
          </div>
        </header>

        <main className="flex-1 px-4 py-6 sm:px-6 lg:px-8 lg:py-8">{children}</main>
      </div>

      <CommandPalette ref={paletteRef} actions={buildPaletteActions()} />
    </div>
  );
}
