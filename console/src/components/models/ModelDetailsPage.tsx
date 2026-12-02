"use client";

import { useQuery } from "@tanstack/react-query";
import Link from "next/link";
import { errorText } from "@/lib/api/errors";
import { modelsGetApiV1ModelsModelIdGetOptions, providersListApiV1ProvidersGetOptions } from "@/lib/api/generated/@tanstack/react-query.gen";
import { Button } from "@/components/ui/Button";
import { EmptyState } from "@/components/ui/EmptyState";
import { StageSection } from "@/components/ui/StageSection";
import { Status } from "@/components/ui/Status";
import { Table, type TableColumn } from "@/components/ui/Table";
import { ModelPageHeader } from "@/components/models/ModelPageHeader";

type ModelRemote = {
  id: string;
  position: number;
  provider_account_id: string;
  upstream_model: string;
  active: boolean;
};
export type ModelDetailsPageProps = {
  modelId: string;
};

/**
 * `/models/[modelId]` — read-only model Details: identity (name, activation
 * state, routing strategy) and the ordered remote table with the provider
 * resolved to its display name. Editing lives on `/models/[modelId]/edit`,
 * pricing on `/models/[modelId]/pricing` — both reachable from the
 * Details/Edit/Pricing tabs in the header.
 */
export function ModelDetailsPage({ modelId }: ModelDetailsPageProps) {
  const modelQuery = useQuery(modelsGetApiV1ModelsModelIdGetOptions({ path: { model_id: modelId } }));
  const providersQuery = useQuery(providersListApiV1ProvidersGetOptions({ query: { page: 1, per_page: 100 } }));
  const model = modelQuery.data;
  const error = modelQuery.error ? errorText(modelQuery.error, "load failed") : null;
  const loading = modelQuery.isPending;
  const providerNames = new Map((providersQuery.data?.data ?? []).map((provider) => [provider.id, provider.name]));

  const remotes: ModelRemote[] = model
    ? [...model.remotes]
        .sort((a, b) => a.position - b.position || a.id.localeCompare(b.id))
        .map((remote) => ({ ...remote, active: remote.active ?? true }))
    : [];

  const remoteColumns: TableColumn<ModelRemote>[] = [
    {
      key: "position",
      header: "#",
      align: "right",
      render: (remote) => String(remote.position),
      mono: true,
    },
    {
      key: "provider",
      header: "Provider",
      render: (remote) => providerNames.get(remote.provider_account_id) ?? remote.provider_account_id,
      mono: true,
    },
    { key: "upstream", header: "Upstream model", render: (remote) => remote.upstream_model, mono: true },
    {
      key: "status",
      header: "Status",
      align: "right",
      render: (remote) => (
        <Status variant={remote.active ? "healthy" : "disabled"} label={remote.active ? "active" : "disabled"} />
      ),
    },
  ];

  return (
    <div className="mx-auto flex max-w-5xl flex-col gap-10">
      <ModelPageHeader modelId={modelId} active="details" name={model?.name} />

      {loading && !model ? (
        <p className="font-mono text-sm text-tertiary">$ loading model…</p>
      ) : error && !model ? (
        <div className="flex flex-col gap-3">
          <p className="font-mono text-sm text-status-error">$ {error}</p>
          <div>
            <Link href="/models">
              <Button variant="secondary">back to models</Button>
            </Link>
          </div>
        </div>
      ) : model ? (
        <>
          {error ? <p className="font-mono text-xs text-status-error">$ {error}</p> : null}

          <StageSection
            number="01"
            title="Identity"
            description="The public route name, activation state and routing strategy."
          >
            <dl className="flex flex-col gap-1.5 text-sm">
              <div className="flex items-baseline gap-3">
                <dt className="text-xs text-tertiary">name</dt>
                <dd className="font-mono text-xs text-primary">{model.name}</dd>
              </div>
              <div className="flex items-baseline gap-3">
                <dt className="text-xs text-tertiary">status</dt>
                <dd>
                  <Status variant={model.active ? "healthy" : "disabled"} label={model.active ? "active" : "disabled"} />
                </dd>
              </div>
              <div className="flex items-baseline gap-3">
                <dt className="text-xs text-tertiary">evaluator</dt>
                <dd className="font-mono text-xs text-primary">{model.evaluator?.kind ?? "none"}</dd>
              </div>
            </dl>
          </StageSection>

          <StageSection
            number="02"
            title="Remotes"
            description="Ordered upstream routes. The first active remote is primary; requests fall through the active remotes in order."
          >
            {providersQuery.error ? (
              <p className="font-mono text-xs text-status-error">$ {errorText(providersQuery.error, "providers load failed")}</p>
            ) : null}
            <Table
              columns={remoteColumns}
              rows={remotes}
              rowKey={(remote) => remote.id}
              empty={<EmptyState title="no remotes configured" hint="Add a provider remote from the model Edit page." icon="provider" />}
            />
          </StageSection>
        </>
      ) : null}
    </div>
  );
}