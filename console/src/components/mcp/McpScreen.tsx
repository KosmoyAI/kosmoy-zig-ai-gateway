"use client";

import { useState } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import Link from "next/link";
import { useRouter } from "next/navigation";
import { errorText } from "@/lib/api/errors";
import type * as Api from "@/lib/api/generated";
import { gatewaysListApiV1VirtualGatewaysGetOptions, mcpsDeleteApiV1McpServersMcpIdDeleteMutation, mcpsListApiV1McpServersGetOptions, mcpsListApiV1McpServersGetQueryKey, mcpsPatchApiV1McpServersMcpIdPatchMutation } from "@/lib/api/generated/@tanstack/react-query.gen";
import { Button } from "@/components/ui/Button";
import { ConfirmDialog } from "@/components/ui/ConfirmDialog";
import { EmptyState } from "@/components/ui/EmptyState";
import { FilterSelect } from "@/components/ui/FilterSelect";
import { Icon } from "@/components/ui/Icon";
import { PageHeader } from "@/components/ui/PageHeader";
import { Pagination } from "@/components/ui/Pagination";
import { Section } from "@/components/ui/Section";
import { Status } from "@/components/ui/Status";
import { Table, type TableColumn, type TableRowAction } from "@/components/ui/Table";
import { TableSkeleton } from "@/components/ui/Skeleton";

type McpServerListItem = Api.McpRead;

const PER_PAGE = 10;
/** Gateway reference list: filter options need the full catalog. */
const REFERENCE_PER_PAGE = 100;

/**
 * `/mcp` — MCP server registry. List (name, upstream, auth-header flag,
 * enabled status), filterable by gateway binding, row click → `/mcp/[name]`
 * configure page, row-actions kebab (configure / enable-disable / delete),
 * create via the `/mcp/new` workflow. The credential value is never returned
 * by the control plane — each row carries only a { kind, configured }
 * descriptor.
 */
export function McpScreen() {
  const router = useRouter();
  const queryClient = useQueryClient();
  const [mutationError, setMutationError] = useState<string | null>(null);
  const [toggling, setToggling] = useState<string | null>(null);
  const [deleteTarget, setDeleteTarget] = useState<McpServerListItem | null>(null);
  const [deleting, setDeleting] = useState(false);
  const [deleteError, setDeleteError] = useState<string | null>(null);
  const [gatewayFilter, setGatewayFilter] = useState<string | null>(null);
  const [page, setPage] = useState(1);

  const { data, error, isPending: loading, refetch: reload } = useQuery(
    mcpsListApiV1McpServersGetOptions({
      query: { gateway_id: gatewayFilter ?? undefined, page, per_page: PER_PAGE },
    }),
  );
  const servers = data?.data ?? [];
  const { data: gateways } = useQuery(
    gatewaysListApiV1VirtualGatewaysGetOptions({ query: { page: 1, per_page: REFERENCE_PER_PAGE } }),
  );
  const patchServer = useMutation(mcpsPatchApiV1McpServersMcpIdPatchMutation());
  const deleteServer = useMutation(mcpsDeleteApiV1McpServersMcpIdDeleteMutation());

  async function toggleServer(server: McpServerListItem) {
    setToggling(server.name);
    setMutationError(null);
    try {
      await patchServer.mutateAsync({
        path: { mcp_id: server.id },
        body: { active: !server.active },
      });
      await queryClient.invalidateQueries({ queryKey: mcpsListApiV1McpServersGetQueryKey() });
    } catch (err) {
      setMutationError(errorText(err, "update failed"));
    } finally {
      setToggling(null);
    }
  }

  async function confirmDelete() {
    if (!deleteTarget) return;
    setDeleting(true);
    setDeleteError(null);
    try {
      await deleteServer.mutateAsync({ path: { mcp_id: deleteTarget.id } });
      setDeleteTarget(null);
      await queryClient.invalidateQueries({ queryKey: mcpsListApiV1McpServersGetQueryKey() });
    } catch (err) {
      setDeleteError(errorText(err, "delete failed"));
    } finally {
      setDeleting(false);
    }
  }

  const columns: TableColumn<McpServerListItem>[] = [
    {
      key: "name",
      header: "Name",
      render: (server) => <span className="font-medium text-primary">{server.name}</span>,
      mono: true,
    },
    { key: "upstream", header: "Upstream URL", render: (server) => server.upstream_url, mono: true },
    {
      key: "auth",
      header: "Auth",
      render: (server) => (
        <span className="font-mono text-xs">{server.credential.configured ? "set" : "none"}</span>
      ),
    },
    {
      key: "status",
      header: "Status",
      align: "right",
      render: (server) => (
        <Status variant={server.active ? "healthy" : "disabled"} label={server.active ? "enabled" : "disabled"} />
      ),
    },
  ];

  function serverActions(server: McpServerListItem): TableRowAction[] {
    const encoded = encodeURIComponent(server.name);
    return [
      { label: "Details", icon: "mcp", href: `/mcp/${encoded}` },
      { label: "Edit", icon: "edit", href: `/mcp/${encoded}/edit` },
      {
        label: server.active ? "Disable" : "Enable",
        icon: "power",
        onClick: () => void toggleServer(server),
        disabled: toggling === server.name,
      },
      {
        label: "Delete",
        icon: "trash",
        danger: true,
        onClick: () => {
          setDeleteError(null);
          setDeleteTarget(server);
        },
      },
    ];
  }

  return (
    <div className="mx-auto flex max-w-5xl flex-col gap-10">
      <PageHeader
        title="MCP"
        description="Model Context Protocol servers forwarded by the runtime."
        meta={data ? `${data.items}` : undefined}
        actions={
          <Link href="/mcp/new">
            <Button variant="primary">
              <Icon name="plus" size={13} />
              Create MCP server
            </Button>
          </Link>
        }
      />

      <Section title="MCP servers">
        {loading && !data ? (
          <TableSkeleton rows={4} cols={4} />
        ) : error && !data ? (
          <div className="flex flex-col gap-3">
            <p className="font-mono text-sm text-status-error">$ {errorText(error, "load failed")}</p>
            <div>
              <Button variant="secondary" onClick={() => void reload()}>
                retry
              </Button>
            </div>
          </div>
        ) : data ? (
          <div className="flex flex-col gap-3">
            {error || mutationError ? (
              <p className="font-mono text-xs text-status-error">$ {mutationError ?? errorText(error, "load failed")}</p>
            ) : null}
            <div className="flex flex-wrap gap-x-4 gap-y-2">
              <FilterSelect
                id="mcp-gateway-filter"
                label="Gateway"
                value={gatewayFilter}
                onChange={(value) => {
                  setGatewayFilter(value);
                  setPage(1);
                }}
                options={(gateways?.data ?? []).map((gateway) => ({ value: gateway.id, label: gateway.name }))}
              />
            </div>
            <Table
              columns={columns}
              rows={servers}
              rowKey={(server) => server.name}
              onRowClick={(server) => router.push(`/mcp/${encodeURIComponent(server.name)}`)}
              rowActions={serverActions}
              rowActionsLabel={(server) => `${server.name} actions`}
              empty={<EmptyState title="no MCP servers configured" hint="Create an MCP server to expose tools to the runtime." icon="mcp" />}
            />
            <Pagination page={page} pages={data.pages} items={data.items} noun="servers" onChange={setPage} />
          </div>
        ) : null}
      </Section>

      {deleteTarget ? (
        <ConfirmDialog
          title="Delete MCP server?"
          consequence="Requests forwarded to this server will immediately fail."
          confirmLabel="Delete"
          busy={deleting}
          error={deleteError}
          onConfirm={() => void confirmDelete()}
          onCancel={() => {
            setDeleteTarget(null);
            setDeleteError(null);
          }}
        />
      ) : null}
    </div>
  );
}