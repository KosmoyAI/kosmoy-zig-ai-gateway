"use client";

import { useState } from "react";
import { useQuery } from "@tanstack/react-query";
import { useRouter } from "next/navigation";
import { errorText } from "@/lib/api/errors";
import { modelsListApiV1ModelsGetOptions, providersGetApiV1ProvidersProviderIdGetOptions } from "@/lib/api/generated/@tanstack/react-query.gen";
import { Button } from "@/components/ui/Button";
import { EmptyState } from "@/components/ui/EmptyState";
import { Pagination } from "@/components/ui/Pagination";
import { StageSection } from "@/components/ui/StageSection";
import { Status } from "@/components/ui/Status";
import { Table, type TableColumn } from "@/components/ui/Table";
import { ProviderPageHeader } from "@/components/providers/ProviderPageHeader";
import { providerBaseUrl } from "@/components/providers/providerConfig";

type Model = {
  id: string;
  name: string;
  active: boolean;
};

const PER_PAGE = 10;

export type ProviderDetailsPageProps = {
  providerId: string;
};

/**
 * `/providers/[providerId]` — read-only provider Details: identity, kind,
 * the derived base URL and the honest credential state (`set`/`none` — the
 * value is never shown), plus the models routed through this provider
 * (filtered by the provider server-side). Editing lives on
 * `/providers/[providerId]/edit`, reachable from the Details/Edit tabs in the
 * header.
 */
export function ProviderDetailsPage({ providerId }: ProviderDetailsPageProps) {
  const router = useRouter();
  const [page, setPage] = useState(1);
  const query = useQuery(providersGetApiV1ProvidersProviderIdGetOptions({ path: { provider_id: providerId } }));
  const modelsQuery = useQuery(
    modelsListApiV1ModelsGetOptions({ query: { provider_id: providerId, page, per_page: PER_PAGE } }),
  );
  const provider = query.data;
  const error = query.error ? errorText(query.error, "load failed") : null;
  const loading = query.isPending;

  const models: Model[] = (modelsQuery.data?.data ?? []).map((model) => ({
    id: model.id,
    name: model.name,
    active: model.active,
  }));

  const modelColumns: TableColumn<Model>[] = [
    {
      key: "name",
      header: "Model",
      render: (model) => <span className="font-mono text-xs text-primary">{model.name}</span>,
    },
    {
      key: "status",
      header: "Status",
      align: "right",
      render: (model) => (
        <Status variant={model.active ? "healthy" : "disabled"} label={model.active ? "active" : "disabled"} />
      ),
    },
  ];

  return (
    <div className="mx-auto flex max-w-5xl flex-col gap-10">
      <ProviderPageHeader providerId={providerId} active="details" name={provider?.name} />

      {loading && !provider ? (
        <p className="font-mono text-sm text-tertiary">$ loading provider…</p>
      ) : error && !provider ? (
        <div className="flex flex-col gap-3">
          <p className="font-mono text-sm text-status-error">$ {error}</p>
          <div>
            <Button variant="secondary" onClick={() => void query.refetch()}>
              retry
            </Button>
          </div>
        </div>
      ) : provider ? (
        <>
          <StageSection
            number="01"
            title="Configuration"
            description="Provider account identity, endpoint and credential state. The API key is write-only and never echoed."
          >
            <dl className="flex flex-col gap-1.5 text-sm">
              <div className="flex items-baseline gap-3">
                <dt className="text-xs text-tertiary">type</dt>
                <dd className="font-mono text-xs text-primary">{provider.kind}</dd>
              </div>
              <div className="flex items-baseline gap-3">
                <dt className="text-xs text-tertiary">base url</dt>
                <dd className="font-mono text-xs text-primary">{providerBaseUrl(provider)}</dd>
              </div>
              <div className="flex items-baseline gap-3">
                <dt className="text-xs text-tertiary">credential</dt>
                <dd className="font-mono text-xs text-primary">{provider.configured ? "set" : "none"}</dd>
              </div>
            </dl>
          </StageSection>

          <StageSection
            number="02"
            title="Models"
            description="Model routes that send traffic to this provider, filtered by provider server-side."
          >
            {modelsQuery.error ? (
              <p className="font-mono text-xs text-status-error">$ {errorText(modelsQuery.error, "models load failed")}</p>
            ) : null}
            <Table
              columns={modelColumns}
              rows={models}
              rowKey={(model) => model.id}
              onRowClick={(model) => router.push(`/models/${encodeURIComponent(model.id)}`)}
              hoverable
              empty={<EmptyState title="no models routed through this provider" hint="Create a model route with this provider as a remote." icon="model" />}
            />
            <Pagination page={page} pages={modelsQuery.data?.pages ?? 0} items={modelsQuery.data?.items ?? 0} noun="models" onChange={setPage} />
          </StageSection>
        </>
      ) : null}
    </div>
  );
}