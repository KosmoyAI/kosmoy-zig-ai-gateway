"use client";

import { useState } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import Link from "next/link";
import { useRouter } from "next/navigation";
import { errorText } from "@/lib/api/errors";
import type * as Api from "@/lib/api/generated";
import { gatewaysListApiV1VirtualGatewaysGetOptions, modelsDeleteApiV1ModelsModelIdDeleteMutation, modelsListApiV1ModelsGetOptions, modelsListApiV1ModelsGetQueryKey, modelsPatchApiV1ModelsModelIdPatchMutation, providersListApiV1ProvidersGetOptions } from "@/lib/api/generated/@tanstack/react-query.gen";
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
import { PROVIDER_KIND_ORDER, providerMetadata } from "@/components/providers/providerMetadata";
import { remoteSummary, remoteSummaryResolved } from "@/components/models/remoteSummary";

type Model = Api.ModelRead;
type ProviderKind = Api.ProviderKind;

const PER_PAGE = 10;
/** Name-resolution maps are fed with a large page so rows can resolve any id. */
const REFERENCE_PER_PAGE = 100;

/**
 * `/models` management screen: public names and ordered remote summaries;
 * row click → `/models/[name]` details page; row-actions kebab (details /
 * edit / pricing / disable-enable / delete); enable/disable via full-body
 * PATCH (the model update body carries no secrets); delete with confirmation.
 * The table filters by provider, provider type and gateway and paginates 10
 * rows at a time. Creation goes through the `/models/new` workflow.
 */
export function ModelsScreen() {
  const router = useRouter();
  const queryClient = useQueryClient();
  const [mutationError, setMutationError] = useState<string | null>(null);
  const [toggling, setToggling] = useState<string | null>(null);
  const [deleteTarget, setDeleteTarget] = useState<Model | null>(null);
  const [deleting, setDeleting] = useState(false);
  const [deleteError, setDeleteError] = useState<string | null>(null);
  const [providerFilter, setProviderFilter] = useState<string | null>(null);
  const [providerType, setProviderType] = useState<ProviderKind | null>(null);
  const [gatewayFilter, setGatewayFilter] = useState<string | null>(null);
  const [page, setPage] = useState(1);

  const { data, error, isPending: loading, refetch: reload } = useQuery(
    modelsListApiV1ModelsGetOptions({
      query: {
        provider_id: providerFilter ?? undefined,
        provider_type: providerType ?? undefined,
        gateway_id: gatewayFilter ?? undefined,
        page,
        per_page: PER_PAGE,
      },
    }),
  );
  const models = data?.data ?? [];
  const { data: providers } = useQuery(
    providersListApiV1ProvidersGetOptions({ query: { page: 1, per_page: REFERENCE_PER_PAGE } }),
  );
  const { data: gateways } = useQuery(
    gatewaysListApiV1VirtualGatewaysGetOptions({ query: { page: 1, per_page: REFERENCE_PER_PAGE } }),
  );
  const patchModel = useMutation(modelsPatchApiV1ModelsModelIdPatchMutation());
  const deleteModel = useMutation(modelsDeleteApiV1ModelsModelIdDeleteMutation());
  const providerNames = new Map((providers?.data ?? []).map((provider) => [provider.id, provider.name]));

  async function toggleModel(model: Model) {
    if (!model.active) {
      const activeRemotes = model.remotes.filter((remote) => remote.active ?? true).length;
      if (activeRemotes === 0) {
        setMutationError("enable failed: configure at least one active remote first");
        return;
      }
      if (activeRemotes > 1 && !model.evaluator) {
        setMutationError("enable failed: configure an evaluator for multiple active remotes first");
        return;
      }
    }
    setToggling(model.name);
    setMutationError(null);
    try {
      await patchModel.mutateAsync({
        path: { model_id: model.id },
        body: { active: !model.active },
      });
      await queryClient.invalidateQueries({ queryKey: modelsListApiV1ModelsGetQueryKey() });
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
      await deleteModel.mutateAsync({ path: { model_id: deleteTarget.id } });
      setDeleteTarget(null);
      await queryClient.invalidateQueries({ queryKey: modelsListApiV1ModelsGetQueryKey() });
    } catch (err) {
      setDeleteError(errorText(err, "delete failed"));
    } finally {
      setDeleting(false);
    }
  }

  const columns: TableColumn<Model>[] = [
    {
      key: "model",
      header: "Model",
      render: (model) => (
        <Link href={`/models/${encodeURIComponent(model.id)}`} className="font-medium text-primary transition-colors duration-100 hover:text-secondary">
          {model.name}
        </Link>
      ),
      mono: true,
    },
    { key: "provider", header: "Provider", render: (model) => remoteSummaryResolved(model.remotes, (id) => providerNames.get(id) ?? id), mono: true },
    { key: "upstream", header: "Upstream", render: (model) => remoteSummary(model.remotes, "upstream_model"), mono: true },
    {
      key: "status",
      header: "Status",
      align: "right",
      render: (model) => (
        <Status variant={model.active ? "healthy" : "disabled"} label={model.active ? "active" : "disabled"} />
      ),
    },
  ];

  function modelActions(model: Model): TableRowAction[] {
    const encoded = encodeURIComponent(model.id);
    return [
      { label: "Details", icon: "model", href: `/models/${encoded}` },
      { label: "Edit", icon: "edit", href: `/models/${encoded}/edit` },
      { label: "Pricing", icon: "dollar", href: `/models/${encoded}/pricing` },
      {
        label: model.active ? "Disable" : "Enable",
        icon: "power",
        onClick: () => void toggleModel(model),
        disabled: toggling === model.name,
      },
      {
        label: "Delete",
        icon: "trash",
        danger: true,
        onClick: () => {
          setDeleteError(null);
          setDeleteTarget(model);
        },
      },
    ];
  }

  return (
    <div className="mx-auto flex max-w-5xl flex-col gap-10">
      <PageHeader
        title="Models"
        description="Public model routes and their ordered provider remotes."
        meta={data ? `${data.items}` : undefined}
        actions={
          <Link href="/models/new">
            <Button variant="primary">
              <Icon name="plus" size={13} />
              Create model
            </Button>
          </Link>
        }
      />

      <Section title="Model routes">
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
                id="models-provider-filter"
                label="Provider"
                value={providerFilter}
                onChange={(value) => {
                  setProviderFilter(value);
                  setPage(1);
                }}
                options={(providers?.data ?? []).map((provider) => ({ value: provider.id, label: provider.name }))}
              />
              <FilterSelect
                id="models-type-filter"
                label="Provider type"
                value={providerType}
                onChange={(value) => {
                  setProviderType(value as ProviderKind | null);
                  setPage(1);
                }}
                options={PROVIDER_KIND_ORDER.map((value) => ({ value, label: providerMetadata(value).label }))}
              />
              <FilterSelect
                id="models-gateway-filter"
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
              rows={models}
              rowKey={(model) => model.name}
              onRowClick={(model) => router.push(`/models/${encodeURIComponent(model.id)}`)}
              rowActions={modelActions}
              rowActionsLabel={(model) => `${model.name} actions`}
              empty={<EmptyState title="no models configured" hint="Create a model route to expose an upstream provider." icon="model" />}
            />
            <Pagination page={page} pages={data.pages} items={data.items} noun="models" onChange={setPage} />
          </div>
        ) : null}
      </Section>

      {deleteTarget ? (
        <ConfirmDialog
          title="Delete model?"
          consequence="Requests routed through this model will immediately fail."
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