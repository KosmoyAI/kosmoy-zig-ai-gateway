"use client";

import { useEffect, useState } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { errorText } from "@/lib/api/errors";
import type * as Api from "@/lib/api/generated";
import { mcpsGetApiV1McpServersMcpIdGetOptions, mcpsGetApiV1McpServersMcpIdGetQueryKey, mcpsPatchApiV1McpServersMcpIdPatchMutation } from "@/lib/api/generated/@tanstack/react-query.gen";
import { Button } from "@/components/ui/Button";
import { Checkbox } from "@/components/ui/Checkbox";
import { Field, Input } from "@/components/ui/Field";
import { LIMITS } from "@/lib/api/limits";
import { McpPageHeader } from "@/components/mcp/McpPageHeader";

export type McpConfigPageProps = {
  name: string;
};

/**
 * `/mcp/[name]/edit` — the focused MCP server configuration surface
 * (upstream URL, enabled state, and the write-only auth header). The
 * read-only transport/credential state lives on the Details page
 * (`/mcp/[name]`), reachable from the Details/Edit tabs. The generated
 * single-resource GET accepts a UUID or name; the configure form omits
 * `header` when untouched so an empty field can never clear the stored
 * header.
 */
export function McpConfigPage({ name }: McpConfigPageProps) {
  const queryClient = useQueryClient();
  const serverQuery = useQuery(mcpsGetApiV1McpServersMcpIdGetOptions({ path: { mcp_id: name } }));
  const patchServer = useMutation(mcpsPatchApiV1McpServersMcpIdPatchMutation());
  const server = serverQuery.data;
  const error = serverQuery.error ? errorText(serverQuery.error, "load failed") : null;
  const loading = serverQuery.isPending;

  const [upstreamUrl, setUpstreamUrl] = useState("");
  const [authHeader, setAuthHeader] = useState("");
  const [enabled, setEnabled] = useState(true);
  const [editing, setEditing] = useState(false);
  const [editError, setEditError] = useState<string | null>(null);
  const [editSaved, setEditSaved] = useState(false);

  useEffect(() => {
    if (!server) return;
    // Query data is the authoritative reset point after load and invalidation.
    // eslint-disable-next-line react-hooks/set-state-in-effect
    setUpstreamUrl(server.upstream_url);
    setAuthHeader("");
    setEnabled(server.active);
  }, [server]);

  async function saveServer() {
    setEditing(true);
    setEditError(null);
    setEditSaved(false);
    try {
      const body: Api.McpPatch = {
        upstream_url: upstreamUrl,
        active: enabled,
      };
      if (authHeader.trim() !== "") body.header = authHeader;
      await patchServer.mutateAsync({
        path: { mcp_id: server?.id ?? name },
        // Omission preserves the write-only credential; explicit null clears it.
        body,
      });
      setEditSaved(true);
      await queryClient.invalidateQueries({ queryKey: mcpsGetApiV1McpServersMcpIdGetQueryKey({ path: { mcp_id: name } }) });
    } catch (err) {
      setEditError(errorText(err, "save failed"));
    } finally {
      setEditing(false);
    }
  }

  return (
    <div className="mx-auto flex max-w-5xl flex-col gap-10">
      <McpPageHeader name={name} active="edit" />

      {loading && !server ? (
        <p className="font-mono text-sm text-tertiary">$ loading MCP server…</p>
      ) : error && !server ? (
        <div className="flex flex-col gap-3">
          <p className="font-mono text-sm text-status-error">$ {error}</p>
          <div>
            <Button variant="secondary" onClick={() => void serverQuery.refetch()}>
              retry
            </Button>
          </div>
        </div>
      ) : server ? (
        <div className="flex max-w-md flex-col gap-3">
          {error ? <p className="font-mono text-xs text-status-error">$ {error}</p> : null}
          <Field label="Upstream URL" htmlFor="mcp-upstream">
            <Input
              id="mcp-upstream"
              value={upstreamUrl}
              onChange={(event) => setUpstreamUrl(event.target.value)}
              maxLength={LIMITS.mcpUpstreamUrl}
              className="font-mono"
            />
          </Field>
          <Field
            label="Auth header (optional)"
            htmlFor="mcp-auth"
            hint={
              server.credential.configured
                ? "a header line is stored — re-enter to replace it"
                : "complete header line, e.g. authorization: Bearer <key>; stored, never returned"
            }
          >
            <Input
              id="mcp-auth"
              type="password"
              value={authHeader}
              onChange={(event) => setAuthHeader(event.target.value)}
              maxLength={LIMITS.mcpAuthHeader}
              placeholder={server.credential.configured ? "•••••••••••• (stored)" : ""}
              autoComplete="new-password"
              className="font-mono"
            />
          </Field>
          <Checkbox
            id="mcp-enabled"
            label="Enabled"
            checked={enabled}
            onChange={setEnabled}
            disabled={editing}
          />
          {editError ? <p className="font-mono text-xs text-status-error">$ {editError}</p> : null}
          {editSaved ? <p className="font-mono text-xs text-tertiary">$ saved</p> : null}
          <div className="flex items-center gap-3">
            <Button
              variant="secondary"
              size="sm"
              onClick={() => void saveServer()}
              disabled={editing || upstreamUrl.trim().length === 0}
            >
              {editing ? "saving…" : "Save changes"}
            </Button>
          </div>
        </div>
      ) : null}
    </div>
  );
}
