"use client";

import { useQuery } from "@tanstack/react-query";
import { errorText } from "@/lib/api/errors";
import { mcpsGetApiV1McpServersMcpIdGetOptions } from "@/lib/api/generated/@tanstack/react-query.gen";
import { Button } from "@/components/ui/Button";
import { StageSection } from "@/components/ui/StageSection";
import { Status } from "@/components/ui/Status";
import { McpPageHeader } from "@/components/mcp/McpPageHeader";

export type McpDetailsPageProps = {
  name: string;
};

/**
 * `/mcp/[name]` — read-only MCP server Details: transport/configuration,
 * credential state (the header value is never returned — only `set`/`none`)
 * and enabled/disabled status. Editing lives on `/mcp/[name]/edit`,
 * reachable from the Details/Edit tabs in the header.
 */
export function McpDetailsPage({ name }: McpDetailsPageProps) {
  const query = useQuery(mcpsGetApiV1McpServersMcpIdGetOptions({ path: { mcp_id: name } }));
  const server = query.data;
  const error = query.error ? errorText(query.error, "load failed") : null;
  const loading = query.isPending;

  return (
    <div className="mx-auto flex max-w-5xl flex-col gap-10">
      <McpPageHeader
        name={name}
        active="details"
        status={
          server ? (
            <Status variant={server.active ? "healthy" : "disabled"} label={server.active ? "enabled" : "disabled"} />
          ) : undefined
        }
      />

      {loading && !server ? (
        <p className="font-mono text-sm text-tertiary">$ loading MCP server…</p>
      ) : error && !server ? (
        <div className="flex flex-col gap-3">
          <p className="font-mono text-sm text-status-error">$ {error}</p>
          <div>
            <Button variant="secondary" onClick={() => void query.refetch()}>
              retry
            </Button>
          </div>
        </div>
      ) : server ? (
        <StageSection
          number="01"
          title="Server"
          description="MCP transport/configuration and credential state. The auth header is write-only and never returned."
        >
          <dl className="flex flex-col gap-1.5 text-sm">
            <div className="flex items-baseline gap-3">
              <dt className="text-xs text-tertiary">upstream url</dt>
              <dd className="font-mono text-xs text-primary">{server.upstream_url}</dd>
            </div>
            <div className="flex items-baseline gap-3">
              <dt className="text-xs text-tertiary">updated at</dt>
              <dd className="font-mono text-xs text-primary">{server.updated_at}</dd>
            </div>
            <div className="flex items-baseline gap-3">
              <dt className="text-xs text-tertiary">auth header</dt>
              <dd className="font-mono text-xs text-primary">{server.credential.configured ? "set" : "none"}</dd>
            </div>
            <div className="flex items-baseline gap-3">
              <dt className="text-xs text-tertiary">status</dt>
              <dd>
                <Status variant={server.active ? "healthy" : "disabled"} label={server.active ? "enabled" : "disabled"} />
              </dd>
            </div>
          </dl>
        </StageSection>
      ) : null}
    </div>
  );
}
