"use client";

import { useParams } from "next/navigation";
import { McpConfigPage } from "@/components/mcp/McpConfigPage";

/**
 * `/mcp/[name]/edit` dynamic route — MCP server configuration. Client
 * component reading the segment via `useParams` (Next 16); no `Suspense`
 * boundary required — `next.config.ts` does not enable `cacheComponents`.
 */
export default function McpConfigRoute() {
  const params = useParams<{ name: string }>();
  return <McpConfigPage name={params.name} />;
}
