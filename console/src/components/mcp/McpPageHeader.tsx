import { ResourceHeader, type ResourceTab } from "@/components/ui/ResourceHeader";
import type { ReactNode } from "react";

export type McpSubPage = "details" | "edit";

export type McpPageHeaderProps = {
  name: string;
  active: McpSubPage;
  /** Live status (e.g. `<Status …/>`); rendered only when known. */
  status?: ReactNode;
};

/**
 * Shared header for the two per-MCP pages (`/mcp/[name]` and
 * `/mcp/[name]/edit`). Built on the `ResourceHeader` grammar
 * (`← MCP / name / Details|Edit tabs`) so MCP pages read exactly like the
 * other resource pages. MCP names are the id, so no technical id is shown.
 */
export function McpPageHeader({ name, active, status }: McpPageHeaderProps) {
  const encoded = encodeURIComponent(name);
  const tabs: ResourceTab[] = [
    { key: "details", label: "Details", href: `/mcp/${encoded}` },
    { key: "edit", label: "Edit", href: `/mcp/${encoded}/edit` },
  ];
  return (
    <ResourceHeader
      collectionLabel="MCP"
      collectionHref="/mcp"
      name={name}
      status={status}
      tabs={tabs}
      activeTab={active}
    />
  );
}
