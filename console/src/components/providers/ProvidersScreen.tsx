"use client";

import { useState } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import Link from "next/link";
import { useRouter } from "next/navigation";
import { errorText } from "@/lib/api/errors";
import type * as Api from "@/lib/api/generated";
import { providersDeleteApiV1ProvidersProviderIdDeleteMutation, providersListApiV1ProvidersGetOptions, providersListApiV1ProvidersGetQueryKey } from "@/lib/api/generated/@tanstack/react-query.gen";
import { Button } from "@/components/ui/Button";
import { ConfirmDialog } from "@/components/ui/ConfirmDialog";
import { EmptyState } from "@/components/ui/EmptyState";
import { FilterSelect } from "@/components/ui/FilterSelect";
import { Icon } from "@/components/ui/Icon";
import { PageHeader } from "@/components/ui/PageHeader";
import { Pagination } from "@/components/ui/Pagination";
import { Section } from "@/components/ui/Section";
import { Table, type TableColumn, type TableRowAction } from "@/components/ui/Table";
import { TableSkeleton } from "@/components/ui/Skeleton";
import { PROVIDER_KIND_ORDER, providerMetadata } from "@/components/providers/providerMetadata";
import { providerBaseUrl } from "@/components/providers/providerConfig";

type Provider = Api.ProviderRead;
type ProviderKind = Api.ProviderKind;

const PER_PAGE = 10;

/**
 * `/providers` management screen. Infrastructure list (name, kind, derived
 * base URL, status); row click → `/providers/[id]` configure page and a
 * row-actions kebab (configure / delete). Configuration (true PATCH, which
 * doubles as enable/disable without re-entering the key) lives on the
 * configure page. Credentials are write-only: never shown as values, always
 * `••••` + a stored descriptor.
 */
export function ProvidersScreen() {
  const router = useRouter();
  const queryClient = useQueryClient();
  const [deleteTarget, setDeleteTarget] = useState<Provider | null>(null);
  const [deleting, setDeleting] = useState(false);
  const [deleteError, setDeleteError] = useState<string | null>(null);
  const [kind, setKind] = useState<ProviderKind | null>(null);
  const [page, setPage] = useState(1);

  const { data, error, isPending: loading, refetch: reload } = useQuery(
    providersListApiV1ProvidersGetOptions({
      query: { kind: kind ?? undefined, page, per_page: PER_PAGE },
    }),
  );
  const providers = data?.data ?? [];
  const deleteProvider = useMutation(providersDeleteApiV1ProvidersProviderIdDeleteMutation());

  async function confirmDelete() {
    if (!deleteTarget) return;
    setDeleting(true);
    setDeleteError(null);
    try {
      await deleteProvider.mutateAsync({ path: { provider_id: deleteTarget.id } });
      setDeleteTarget(null);
      await queryClient.invalidateQueries({ queryKey: providersListApiV1ProvidersGetQueryKey() });
    } catch (err) {
      setDeleteError(errorText(err, "delete failed"));
    } finally {
      setDeleting(false);
    }
  }

  const columns: TableColumn<Provider>[] = [
    {
      key: "name",
      header: "Name",
      render: (provider) => <span className="font-medium text-primary">{provider.name}</span>,
    },
    { key: "type", header: "Type", render: (provider) => provider.kind, mono: true },
    { key: "baseUrl", header: "Base URL", render: (provider) => providerBaseUrl(provider), mono: true },
  ];

  function providerActions(provider: Provider): TableRowAction[] {
    const encoded = encodeURIComponent(provider.id);
    return [
      { label: "Details", icon: "provider", href: `/providers/${encoded}` },
      { label: "Edit", icon: "edit", href: `/providers/${encoded}/edit` },
      {
        label: "Delete",
        icon: "trash",
        danger: true,
        onClick: () => {
          setDeleteError(null);
          setDeleteTarget(provider);
        },
      },
    ];
  }

  return (
    <div className="mx-auto flex max-w-5xl flex-col gap-10">
      <PageHeader
        title="Providers"
        description="Upstream LLM provider accounts and their write-only credentials."
        meta={data ? `${data.items}` : undefined}
        actions={
          <Link href="/providers/new">
            <Button variant="primary">
              <Icon name="plus" size={13} />
              Create provider
            </Button>
          </Link>
        }
      />

      <Section title="Provider accounts">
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
                id="providers-kind-filter"
                label="Type"
                value={kind}
                onChange={(value) => {
                  setKind(value as ProviderKind | null);
                  setPage(1);
                }}
                options={PROVIDER_KIND_ORDER.map((value) => ({
                  value,
                  label: providerMetadata(value).label,
                }))}
              />
            </div>
            <Table
              columns={columns}
              rows={providers}
              rowKey={(provider) => provider.id}
              onRowClick={(provider) => router.push(`/providers/${encodeURIComponent(provider.id)}`)}
              rowActions={providerActions}
              rowActionsLabel={(provider) => `${provider.name} actions`}
              empty={<EmptyState title="no providers configured" hint="Create a provider account to route model traffic upstream." icon="provider" />}
            />
            <Pagination page={page} pages={data.pages} items={data.items} noun="providers" onChange={setPage} />
          </div>
        ) : null}
      </Section>

      {deleteTarget ? (
        <ConfirmDialog
          title="Delete provider?"
          consequence="Requests routed to this provider will immediately fail."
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
