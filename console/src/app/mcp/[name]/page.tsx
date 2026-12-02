"use client";

import { useParams } from "next/navigation";
import { McpDetailsPage } from "@/components/mcp/McpDetailsPage";

/**
 * `/mcp/[name]` dynamic route — read-only MCP server Details. Client
 * component reading the segment via `useParams` (Next 16); no `Suspense`
 * boundary required — `next.config.ts` does not enable `cacheComponents`.
 */
export default function McpDetailsRoute() {
  const params = useParams<{ name: string }>();
  return <McpDetailsPage name={params.name} />;
}
