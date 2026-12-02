"use client";

import { useState } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import Link from "next/link";
import { useRouter } from "next/navigation";
import { errorText } from "@/lib/api/errors";
import type * as Api from "@/lib/api/generated";
import { gatewaysDeleteApiV1VirtualGatewaysGatewayIdDeleteMutation, gatewaysListApiV1VirtualGatewaysGetOptions, gatewaysListApiV1VirtualGatewaysGetQueryKey, providersListApiV1ProvidersGetOptions } from "@/lib/api/generated/@tanstack/react-query.gen";
import { Button } from "@/components/ui/Button";
import { ConfirmDialog } from "@/components/ui/ConfirmDialog";
import { EmptyState } from "@/components/ui/EmptyState";
import { FilterSelect } from "@/components/ui/FilterSelect";
import { Icon } from "@/components/ui/Icon";
import { PageHeader } from "@/components/ui/PageHeader";
import { Pagination } from "@/components/ui/Pagination";
import { Section } from "@/components/ui/Section";
import { TableSkeleton } from "@/components/ui/Skeleton";
import { Table, type TableColumn, type TableRowAction } from "@/components/ui/Table";
import { PROVIDER_KIND_ORDER, providerMetadata } from "@/components/providers/providerMetadata";

type GatewayListItem = Api.GatewayRead;
type GatewayRow = GatewayListItem;
type ProviderKind = Api.ProviderKind;

const PER_PAGE = 10;
/** Provider-name reference list: filter options need the full catalog. */
const REFERENCE_PER_PAGE = 100;

/**
 * `/gateways` management screen. List (name/status/model/credential counts);
 * filters by provider and provider type (via the gateway's bound models);
 * row click → `/gateways/[id]` Details page (row-click does NOT mean edit);
 * the name cell additionally links (a11y affordance). The row-actions kebab
 * exposes Details / Edit / API keys / Delete as separate actions — Edit and
 * API keys land on their dedicated pages. Delete goes through ConfirmDialog.
 * Creation goes through the `/gateways/new` workflow.
 */
export function GatewaysScreen() {
  const router = useRouter();
  const queryClient = useQueryClient();
  const [deleteTarget, setDeleteTarget] = useState<GatewayListItem | null>(null);
  const [deleting, setDeleting] = useState(false);
  const [deleteError, setDeleteError] = useState<string | null>(null);
  const [providerFilter, setProviderFilter] = useState<string | null>(null);
  const [providerType, setProviderType] = useState<ProviderKind | null>(null);
  const [page, setPage] = useState(1);

  const { data, error, isPending: loading, refetch: reload } = useQuery(
    gatewaysListApiV1VirtualGatewaysGetOptions({
      query: {
        provider_id: providerFilter ?? undefined,
        provider_type: providerType ?? undefined,
        page,
        per_page: PER_PAGE,
      },
    }),
  );
  const gateways = data?.data ?? [];
  const { data: providers } = useQuery(
    providersListApiV1ProvidersGetOptions({ query: { page: 1, per_page: REFERENCE_PER_PAGE } }),
  );
  const deleteGateway = useMutation(gatewaysDeleteApiV1VirtualGatewaysGatewayIdDeleteMutation());

  async function confirmDelete() {
    if (!deleteTarget) return;
    setDeleting(true);
    setDeleteError(null);
    try {
      await deleteGateway.mutateAsync({ path: { gateway_id: deleteTarget.id } });
      setDeleteTarget(null);
      await queryClient.invalidateQueries({ queryKey: gatewaysListApiV1VirtualGatewaysGetQueryKey() });
    } catch (err) {
      setDeleteError(errorText(err, "delete failed"));
    } finally {
      setDeleting(false);
    }
  }

  const columns: TableColumn<GatewayRow>[] = [
    {
      key: "name",
      header: "Name",
      render: (gateway) => (
        <Link
          href={`/gateways/${encodeURIComponent(gateway.id)}`}
          className="font-medium text-primary transition-colors duration-100 hover:text-secondary"
        >
          {gateway.name}
        </Link>
      ),
    },
    {
      key: "models",
      header: "Models",
      render: (gateway) => String(gateway.model_ids?.length ?? 0),
      mono: true,
    },
    {
      key: "credentials",
      header: "Credentials",
      render: (gateway) => String(gateway.credentials.length),
      mono: true,
    },
  ];

  function gatewayActions(gateway: GatewayRow): TableRowAction[] {
    const encoded = encodeURIComponent(gateway.id);
    return [
      { label: "Details", icon: "gateway", href: `/gateways/${encoded}` },
      { label: "Edit", icon: "edit", href: `/gateways/${encoded}/edit` },
      { label: "API keys", icon: "key", href: `/gateways/${encoded}/api-keys` },
      {
        label: "Delete",
        icon: "trash",
        danger: true,
        onClick: () => {
          setDeleteError(null);
          setDeleteTarget(gateway);
        },
      },
    ];
  }

  return (
    <div className="mx-auto flex max-w-5xl flex-col gap-10">
      <PageHeader
        title="Virtual gateways"
        description="Named sets of model and MCP assets; clients authenticate per gateway."
        meta={data ? `${data.items}` : undefined}
        actions={
          <Link href="/gateways/new">
            <Button variant="primary">
              <Icon name="plus" size={13} />
              Create gateway
            </Button>
          </Link>
        }
      />

      <Section title="Virtual gateways">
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
            {error ? <p className="font-mono text-xs text-status-error">$ {errorText(error, "load failed")}</p> : null}
            <div className="flex flex-wrap gap-x-4 gap-y-2">
              <FilterSelect
                id="gateways-provider-filter"
                label="Provider"
                value={providerFilter}
                onChange={(value) => {
                  setProviderFilter(value);
                  setPage(1);
                }}
                options={(providers?.data ?? []).map((provider) => ({ value: provider.id, label: provider.name }))}
              />
              <FilterSelect
                id="gateways-type-filter"
                label="Provider type"
                value={providerType}
                onChange={(value) => {
                  setProviderType(value as ProviderKind | null);
                  setPage(1);
                }}
                options={PROVIDER_KIND_ORDER.map((value) => ({ value, label: providerMetadata(value).label }))}
              />
            </div>
            <Table
              columns={columns}
              rows={gateways}
              rowKey={(gateway) => gateway.id}
              onRowClick={(gateway) => router.push(`/gateways/${encodeURIComponent(gateway.id)}`)}
              rowActions={gatewayActions}
              rowActionsLabel={(gateway) => `${gateway.name} actions`}
              empty={<EmptyState title="no gateways configured" hint="Create a virtual gateway to expose a set of model and MCP assets." icon="gateway" />}
            />
            <Pagination page={page} pages={data.pages} items={data.items} noun="gateways" onChange={setPage} />
          </div>
        ) : null}
      </Section>

      {deleteTarget ? (
        <ConfirmDialog
          title="Delete gateway?"
          consequence="Requests routed through this gateway will immediately fail, and its credentials are revoked."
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