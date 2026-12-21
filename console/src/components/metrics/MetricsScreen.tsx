"use client";

import { useState } from "react";
import { useQuery } from "@tanstack/react-query";
import type * as Api from "@/lib/api/generated";
import { Button } from "@/components/ui/Button";
import { EmptyState } from "@/components/ui/EmptyState";
import { Field, Input } from "@/components/ui/Field";
import { FilterSelect } from "@/components/ui/FilterSelect";
import { Icon } from "@/components/ui/Icon";
import { PageHeader } from "@/components/ui/PageHeader";
import { Pagination } from "@/components/ui/Pagination";
import { Section } from "@/components/ui/Section";
import { Table } from "@/components/ui/Table";
import { TableSkeleton } from "@/components/ui/Skeleton";
import { isoToLocalInput, localInputToIso } from "@/lib/datetime";
import { errorText } from "@/lib/api/errors";
import { gatewaysListApiV1VirtualGatewaysGetOptions, providersListApiV1ProvidersGetOptions, usageMetricsApiV1UsageMetricsGetOptions } from "@/lib/api/generated/@tanstack/react-query.gen";
import { PROVIDER_KIND_ORDER, providerMetadata } from "@/components/providers/providerMetadata";
import { UsageEvents } from "@/components/usage/UsageEvents";

type MetricsRequestItem = Api.MetricsRequestItem;
type ProviderKind = Api.ProviderKind;

const PER_PAGE = 10;
/** Provider/gateway reference lists: name maps and filter options need the full catalog. */
const REFERENCE_PER_PAGE = 100;

const SUMMARY: { label: string; render: (s: Api.MetricsSummary) => string }[] = [
  { label: "requests", render: (s) => s.requests.toLocaleString("en-US") },
  { label: "error rate", render: (s) => s.error_rate.toFixed(4) },
  { label: "avg e2e", render: (s) => `${s.avg_end_to_end_ms.toFixed(4)} ms` },
  { label: "avg first byte", render: (s) => `${s.avg_first_byte_ms.toFixed(4)} ms` },
  { label: "tokens", render: (s) => s.total_tokens.toLocaleString("en-US") },
  { label: "spend", render: (s) => `$${s.total_cost_usd.toFixed(6)}` },
];

/**
 * `/metrics` — request telemetry from `GET /api/v1/usage/metrics`. An
 * instrumentation control-room: a dense instrument strip of strong mono
 * numbers, a precise request table with a sticky header, and a window
 * from/to + refresh. The table filters by provider, provider type and
 * gateway (server-side) and paginates 10 rows at a time. Renders only what
 * the API returns — never fabricated numbers.
 */
export function MetricsScreen() {
  const [fromIso, setFromIso] = useState(() => new Date(Date.now() - 3600_000).toISOString());
  const [toIso, setToIso] = useState(() => new Date().toISOString());
  const [fromDraft, setFromDraft] = useState(() => isoToLocalInput(new Date(Date.now() - 3600_000).toISOString()));
  const [toDraft, setToDraft] = useState(() => isoToLocalInput(new Date().toISOString()));
  const [page, setPage] = useState(1);
  const [gatewayFilter, setGatewayFilter] = useState<string | null>(null);
  const [providerFilter, setProviderFilter] = useState<string | null>(null);
  const [providerType, setProviderType] = useState<ProviderKind | null>(null);

  const [windowError, setWindowError] = useState<string | null>(null);
  // id → name maps for the request rows: request_metrics records the internal
  // ids (gateway uuid, provider uuid); the user-facing labels are the names.
  const metricsQuery = useQuery(
    usageMetricsApiV1UsageMetricsGetOptions({
      query: {
        from: fromIso,
        to: toIso,
        page,
        per_page: PER_PAGE,
        gateway_id: gatewayFilter ?? undefined,
        provider_id: providerFilter ?? undefined,
        provider_type: providerType ?? undefined,
      },
    }),
  );
  const providersQuery = useQuery(
    providersListApiV1ProvidersGetOptions({ query: { page: 1, per_page: REFERENCE_PER_PAGE } }),
  );
  const gatewaysQuery = useQuery(
    gatewaysListApiV1VirtualGatewaysGetOptions({ query: { page: 1, per_page: REFERENCE_PER_PAGE } }),
  );
  const data = metricsQuery.data;
  const error = windowError ?? (metricsQuery.error ? errorText(metricsQuery.error, "metrics request failed") : null);
  const loading = metricsQuery.isPending;
  const providerNames = new Map((providersQuery.data?.data ?? []).map((provider) => [provider.id, provider.name]));
  const gatewayNames = new Map((gatewaysQuery.data?.data ?? []).map((gateway) => [gateway.id, gateway.name]));

  function applyWindow() {
    try {
      setFromIso(localInputToIso(fromDraft));
      setToIso(localInputToIso(toDraft));
      setPage(1);
      setWindowError(null);
    } catch (err) {
      setWindowError(err instanceof Error ? err.message : "invalid window");
    }
  }

  function changeFilter(setter: (value: string | null) => void) {
    return (value: string | null) => {
      setter(value);
      setPage(1);
    };
  }

  function changeProviderType(value: ProviderKind | null) {
    setProviderType(value);
    setPage(1);
  }

  const pages = data?.page.pages ?? 0;

  return (
    <div className="mx-auto flex max-w-5xl flex-col gap-10">
      <PageHeader
        title="Metrics"
        description={
          data ? (
            <span className="font-mono text-xs text-tertiary">
              window {data.window.from.slice(0, 19)} → {data.window.to.slice(0, 19)} UTC
            </span>
          ) : (
            "Request telemetry from the usage event log."
          )
        }
        actions={
          <div className="flex items-end gap-2">
            <Field label="From" htmlFor="metrics-from">
              <Input
                id="metrics-from"
                type="datetime-local"
                value={fromDraft}
                onChange={(event) => setFromDraft(event.target.value)}
                className="w-40 font-mono text-xs"
              />
            </Field>
            <Field label="To" htmlFor="metrics-to">
              <Input
                id="metrics-to"
                type="datetime-local"
                value={toDraft}
                onChange={(event) => setToDraft(event.target.value)}
                className="w-40 font-mono text-xs"
              />
            </Field>
            <Button variant="secondary" onClick={applyWindow}>
              <Icon name="reload" size={13} className="text-tertiary" />
              refresh
            </Button>
          </div>
        }
      />

      {error && !data ? (
        <div className="flex flex-col gap-3">
          <p className="font-mono text-sm text-status-error">$ {error}</p>
          <div>
            <Button variant="secondary" onClick={() => void metricsQuery.refetch()}>
              retry
            </Button>
          </div>
        </div>
      ) : loading && !data ? (
        <TableSkeleton rows={6} cols={6} />
      ) : data ? (
        <>
          {error ? <p className="font-mono text-xs text-status-error">$ {error}</p> : null}

          <Section title="Summary">
            <div className="overflow-x-auto rounded-md border border-subtle bg-surface-1">
              <dl className="flex min-w-max divide-x divide-subtle">
                {SUMMARY.map((item) => (
                  <div key={item.label} className="flex min-w-36 flex-col gap-1 px-4 py-3">
                    <dt className="text-[10px] uppercase tracking-[0.18em] text-tertiary">{item.label}</dt>
                    <dd className="font-mono text-2xl leading-tight text-primary">
                      {item.render(data.summary)}
                    </dd>
                  </div>
                ))}
              </dl>
            </div>
          </Section>

          <Section title="Requests">
            <div className="flex flex-wrap gap-x-4 gap-y-2 pb-3">
              <FilterSelect
                id="metrics-provider-filter"
                label="Provider"
                value={providerFilter}
                onChange={changeFilter(setProviderFilter)}
                options={(providersQuery.data?.data ?? []).map((provider) => ({ value: provider.id, label: provider.name }))}
              />
              <FilterSelect
                id="metrics-type-filter"
                label="Provider type"
                value={providerType}
                onChange={(value) => changeProviderType(value as ProviderKind | null)}
                options={PROVIDER_KIND_ORDER.map((value) => ({ value, label: providerMetadata(value).label }))}
              />
              <FilterSelect
                id="metrics-gateway-filter"
                label="Gateway"
                value={gatewayFilter}
                onChange={changeFilter(setGatewayFilter)}
                options={(gatewaysQuery.data?.data ?? []).map((gateway) => ({ value: gateway.id, label: gateway.name }))}
              />
            </div>
            <Table
              columns={[
                {
                  key: "time",
                  header: "Time",
                  render: (row: MetricsRequestItem) => (
                    <span className="font-mono text-xs text-secondary">{row.requested_at.slice(11, 19)} UTC</span>
                  ),
                },
                { key: "model", header: "Model", render: (row: MetricsRequestItem) => row.model_name, mono: true },
                {
                  key: "gateway",
                  header: "Gateway",
                  render: (row: MetricsRequestItem) => (
                    <span className="font-medium text-primary">
                      {gatewayNames.get(row.gateway_id) ?? row.gateway_id}
                    </span>
                  ),
                },
                {
                  key: "provider",
                  header: "Provider",
                  render: (row: MetricsRequestItem) => (
                    <span className="font-medium text-primary">
                      {providerNames.get(row.provider_account_id) ?? row.provider_account_id}
                    </span>
                  ),
                },
                {
                  key: "status",
                  header: "Status",
                  align: "right",
                  render: (row: MetricsRequestItem) =>
                    row.downstream_status !== null ? (
                      <span className="font-mono text-xs text-primary">{row.downstream_status}</span>
                    ) : (
                      <span className="font-mono text-xs text-tertiary">–</span>
                    ),
                },
                {
                  key: "e2e",
                  header: "E2E ms",
                  align: "right",
                  render: (row: MetricsRequestItem) => row.end_to_end_ms.toFixed(4),
                  mono: true,
                },
                {
                  key: "upstream",
                  header: "Upstream ms",
                  align: "right",
                  render: (row: MetricsRequestItem) => row.upstream_ms.toFixed(4),
                  mono: true,
                },
                {
                  key: "delivery",
                  header: "Delivery ms",
                  align: "right",
                  render: (row: MetricsRequestItem) => row.delivery_ms.toFixed(4),
                  mono: true,
                },
                {
                  key: "overhead",
                  header: "Overhead ms",
                  align: "right",
                  render: (row: MetricsRequestItem) => row.gateway_overhead_ms.toFixed(4),
                  mono: true,
                },
                {
                  key: "tokens",
                  header: "Tokens",
                  align: "right",
                  render: (row: MetricsRequestItem) => row.total_tokens.toLocaleString("en-US"),
                  mono: true,
                },
                {
                  key: "cost",
                  header: "Cost",
                  align: "right",
                  render: (row: MetricsRequestItem) =>
                    row.cost_usd != null ? (
                      <span className="font-mono text-xs text-primary">${row.cost_usd.toFixed(6)}</span>
                    ) : (
                      <span className="font-mono text-xs text-tertiary">—</span>
                    ),
                },
                { key: "outcome", header: "Outcome", render: (row: MetricsRequestItem) => row.outcome, mono: true },
              ]}
              rows={data.requests}
              rowKey={(row) => row.request_id}
              hoverable
              stickyHeader
              empty={<EmptyState title="no requests in this window" hint="Drive traffic or widen the window." icon="metrics" />}
            />
            <Pagination page={page} pages={pages} items={data.page.items} noun="requests" onChange={setPage} />
          </Section>
          <Section title="Usage audit">
            <p className="text-sm leading-relaxed text-tertiary">Provider-native observations and snapshotted charge calculations. Select an event for details.</p>
            <UsageEvents />
          </Section>
        </>
      ) : null}
    </div>
  );
}
