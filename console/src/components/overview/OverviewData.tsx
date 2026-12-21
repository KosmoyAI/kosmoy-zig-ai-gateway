"use client";

import { Fragment, useState } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { useRouter } from "next/navigation";
import { errorText } from "@/lib/api/errors";
import type * as Api from "@/lib/api/generated";
import { cn } from "@/lib/cn";
import { Button } from "@/components/ui/Button";
import { EmptyState } from "@/components/ui/EmptyState";
import { Icon } from "@/components/ui/Icon";
import { Metric } from "@/components/ui/Metric";
import { PageHeader } from "@/components/ui/PageHeader";
import { Section } from "@/components/ui/Section";
import { Status } from "@/components/ui/Status";
import { Table, type TableColumn } from "@/components/ui/Table";
import { TableSkeleton } from "@/components/ui/Skeleton";
import { remoteSummary, remoteSummaryResolved } from "@/components/models/remoteSummary";
import { gatewaysListApiV1VirtualGatewaysGetOptions, modelsListApiV1ModelsGetOptions, providersListApiV1ProvidersGetOptions, runtimeGetApiV1RuntimeGetOptions, runtimeReloadApiV1RuntimeReloadPostMutation, usageMetricsApiV1UsageMetricsGetOptions } from "@/lib/api/generated/@tanstack/react-query.gen";

type RuntimeInfo = Api.RuntimeRead;
type GatewayListItem = Api.GatewayRead;
type Provider = Api.ProviderRead;
type Model = Api.ModelRead;
type DashboardData = {
  runtime: RuntimeInfo;
  gateways: GatewayListItem[];
  providers: Provider[];
  models: Model[];
};

/** Recent-list page size on the overview (dashboard keeps a compact slice). */
const OVERVIEW_PER_PAGE = 10;

/** Architecture flow: client → gateway → model → provider → upstream. */
const FLOW: { label: string; key?: keyof RuntimeInfo; external?: boolean }[] = [
  { label: "client", external: true },
  { label: "virtual gateway", key: "gateways" },
  { label: "model", key: "models" },
  { label: "provider", key: "provider_accounts" },
  { label: "upstream", external: true },
];

/**
 * Authenticated Overview: the control-plane console. Information composition,
 * not metric cards — a routing diagram (client → gateway → model → provider →
 * upstream), the runtime identity and real counts, telemetry only when the API
 * returns it, and the recent gateways/providers/models. No fabricated data:
 * absent telemetry is a labeled `pending` placeholder.
 */
export function OverviewData() {
  const router = useRouter();
  const queryClient = useQueryClient();
  // Telemetry window: last 7 days by default, toggleable to last 24 hours.
  const [nowMs] = useState(() => Date.now());
  const [toIso] = useState(() => new Date(nowMs).toISOString());
  const [days, setDays] = useState<1 | 7>(7);
  const fromIso = new Date(nowMs - days * 24 * 3600_000).toISOString();
  const window = { from: fromIso, to: toIso };
  const runtimeQuery = useQuery(runtimeGetApiV1RuntimeGetOptions());
  const gatewaysQuery = useQuery(gatewaysListApiV1VirtualGatewaysGetOptions({ query: { page: 1, per_page: OVERVIEW_PER_PAGE } }));
  const providersQuery = useQuery(providersListApiV1ProvidersGetOptions({ query: { page: 1, per_page: OVERVIEW_PER_PAGE } }));
  const modelsQuery = useQuery(modelsListApiV1ModelsGetOptions({ query: { page: 1, per_page: OVERVIEW_PER_PAGE } }));
  const metricsQuery = useQuery(usageMetricsApiV1UsageMetricsGetOptions({ query: window }));
  const reloadMutation = useMutation(runtimeReloadApiV1RuntimeReloadPostMutation());
  const firstError = runtimeQuery.error ?? gatewaysQuery.error ?? providersQuery.error ?? modelsQuery.error;
  const error = firstError ? errorText(firstError, "request failed") : null;
  const loading = runtimeQuery.isPending || gatewaysQuery.isPending || providersQuery.isPending || modelsQuery.isPending;
  const data: DashboardData | null = runtimeQuery.data && gatewaysQuery.data && providersQuery.data && modelsQuery.data ? {
    runtime: runtimeQuery.data,
    gateways: gatewaysQuery.data.data,
    providers: providersQuery.data.data,
    models: modelsQuery.data.data,
  } : null;
  const metrics = metricsQuery.data;
  const metricsError = metricsQuery.error ? errorText(metricsQuery.error, "metrics unavailable") : null;
  const providerNames = new Map((providersQuery.data?.data ?? []).map((provider) => [provider.id, provider.name]));
  const [reloadingRuntime, setReloadingRuntime] = useState(false);
  const [runtimeReloadError, setRuntimeReloadError] = useState<string | null>(null);

  const reload = () => void queryClient.invalidateQueries();

  async function reloadRuntime() {
    setReloadingRuntime(true);
    setRuntimeReloadError(null);
    try {
      await reloadMutation.mutateAsync({});
      await queryClient.invalidateQueries();
    } catch (err) {
      setRuntimeReloadError(errorText(err, "runtime reload failed"));
    } finally {
      setReloadingRuntime(false);
    }
  }

  return (
    <div className="mx-auto flex max-w-5xl flex-col gap-10">
      <PageHeader
        title="Overview"
        description="Control-plane console · runtime identity, routing topology and operational state."
        actions={
          <div className="flex items-center gap-2">
            <Button variant="ghost" size="sm" onClick={reload}>
              <Icon name="reload" size={13} className="text-tertiary" />
              refresh data
            </Button>
            <Button
              variant="secondary"
              size="sm"
              disabled={reloadingRuntime}
              onClick={() => void reloadRuntime()}
            >
              <Icon
                name="reload"
                size={13}
                className={cn("text-tertiary", reloadingRuntime && "animate-spin motion-reduce:animate-none")}
              />
              Reload runtime
            </Button>
          </div>
        }
      />

      {runtimeReloadError ? (
        <p role="alert" className="font-mono text-xs text-status-error">$ {runtimeReloadError}</p>
      ) : null}

      {loading && !data ? (
        <div className="flex flex-col gap-10">
          <Section title="Routing">
            <div className="h-16 animate-pulse rounded-md bg-surface-1 motion-reduce:animate-none" aria-hidden="true" />
          </Section>
          <Section title="Runtime">
            <TableSkeleton rows={1} cols={5} />
          </Section>
        </div>
      ) : error && !data ? (
        <div className="flex flex-col gap-3">
          <p className="font-mono text-sm text-status-error">$ {error}</p>
          <div>
            <Button variant="secondary" onClick={reload}>
              retry
            </Button>
          </div>
        </div>
      ) : data ? (
        <>
          <Section
            title="Routing"
            aside={
              <span className="font-mono text-[11px] text-tertiary">
                client → gateway → model → provider → upstream
              </span>
            }
          >
            <div className="overflow-x-auto rounded-md border border-subtle bg-surface-1 px-4 py-3">
              <ol className="flex min-w-max items-center gap-x-0">
                {FLOW.map((hop, index) => (
                  <Fragment key={hop.label}>
                    {index > 0 ? (
                      <span aria-hidden="true" className="px-1 font-mono text-sm text-disabled">
                        ▸
                      </span>
                    ) : null}
                    <li className="flex flex-col items-center gap-0.5 px-3">
                      <span className="font-mono text-[10px] uppercase tracking-[0.18em] text-tertiary">
                        {hop.label}
                      </span>
                      <span className="font-mono text-xl leading-tight text-primary">
                        {hop.external ? "—" : (data.runtime[hop.key!] ?? 0).toLocaleString("en-US")}
                      </span>
                    </li>
                  </Fragment>
                ))}
              </ol>
            </div>
          </Section>

          <Section
            title="Runtime"
            aside={
              <span className="font-mono text-[11px] text-tertiary">
                {data.runtime.unpublished_events > 0 ? `${data.runtime.unpublished_events} unpublished events` : "published"}
              </span>
            }
          >
            <div className="grid grid-cols-2 gap-x-10 gap-y-6 sm:grid-cols-3 lg:grid-cols-5">
              <Metric label="Provider accounts" value={data.runtime.provider_accounts.toLocaleString("en-US")} />
              <Metric label="Models" value={data.runtime.models.toLocaleString("en-US")} />
              <Metric label="MCP servers" value={data.runtime.mcp_servers.toLocaleString("en-US")} />
              <Metric label="Virtual gateways" value={data.runtime.gateways.toLocaleString("en-US")} />
              <Metric label="Unpublished events" value={data.runtime.unpublished_events.toLocaleString("en-US")} />
            </div>
          </Section>

          <Section
            title="Telemetry"
            aside={
              metrics ? (
                <div className="flex items-center gap-0.5 rounded-sm border border-subtle p-0.5">
                  {([1, 7] as const).map((d) => (
                    <button
                      key={d}
                      type="button"
                      onClick={() => setDays(d)}
                      aria-pressed={days === d}
                      className={cn(
                        "rounded-sm px-2 py-0.5 font-mono text-[10px] transition-colors duration-100",
                        days === d ? "bg-surface-3 font-medium text-primary" : "text-tertiary hover:text-primary",
                      )}
                    >
                      {d}d
                    </button>
                  ))}
                  <span aria-hidden="true" className="px-1 font-mono text-[10px] text-disabled">·</span>
                  <span className="font-mono text-[10px] text-tertiary">last {days === 1 ? "24 hours" : "7 days"}</span>
                </div>
              ) : undefined
            }
          >
            {metrics ? (
              <div className="grid grid-cols-2 gap-x-10 gap-y-6 sm:grid-cols-3">
                <Metric label="Requests" value={metrics.summary.requests.toLocaleString("en-US")} />
                <Metric label="Error rate" value={metrics.summary.error_rate.toFixed(4)} />
                <Metric label="Avg e2e" value={`${metrics.summary.avg_end_to_end_ms.toFixed(4)} ms`} />
                <Metric label="Avg first byte" value={`${metrics.summary.avg_first_byte_ms.toFixed(4)} ms`} />
                <Metric label="Tokens" value={metrics.summary.total_tokens.toLocaleString("en-US")} />
                <Metric label="Spend" value={`$${metrics.summary.total_cost_usd.toFixed(6)}`} />
              </div>
            ) : (
              <>
                <p className="font-mono text-sm text-tertiary">$ pending</p>
                <p className="max-w-xl text-xs leading-relaxed text-tertiary">
                  {metricsError
                    ? `Request telemetry is not available from this gateway (${metricsError}). No numbers are invented here.`
                    : "Request volume, latency and error rate are not exposed by the control API. This section is fed by the metrics surface in a later milestone — no numbers are invented here."}
                </p>
              </>
            )}
          </Section>

          <Section title="Gateways" aside={<span className="font-mono text-[11px] text-tertiary">{data.runtime.gateways}</span>}>
            <Table
              columns={gatewayColumns}
              rows={data.gateways}
              rowKey={(gateway) => gateway.id}
              onRowClick={(gateway) => router.push(`/gateways/${encodeURIComponent(gateway.id)}`)}
              empty={<EmptyState title="no gateways configured" icon="gateway" />}
            />
          </Section>

          <Section title="Providers" aside={<span className="font-mono text-[11px] text-tertiary">{data.runtime.provider_accounts}</span>}>
            <Table
              columns={providerColumns}
              rows={data.providers}
              rowKey={(provider) => provider.id}
              empty={<EmptyState title="no providers configured" icon="provider" />}
            />
          </Section>

          <Section title="Models" aside={<span className="font-mono text-[11px] text-tertiary">{data.runtime.models}</span>}>
            <Table
              columns={modelColumns(providerNames)}
              rows={data.models}
              rowKey={(model) => model.name}
              empty={<EmptyState title="no models configured" icon="model" />}
            />
          </Section>
        </>
      ) : null}
    </div>
  );
}

const gatewayColumns: TableColumn<GatewayListItem>[] = [
  {
    key: "name",
    header: "Name",
    render: (gateway) => <span className="font-medium text-primary">{gateway.name}</span>,
  },
];

const providerColumns: TableColumn<Provider>[] = [
  { key: "name", header: "Name", render: (provider) => provider.name },
  { key: "type", header: "Type", render: (provider) => provider.kind, mono: true },
];

const modelColumns = (providerNames: Map<string, string>): TableColumn<Model>[] => [
  { key: "name", header: "Model", render: (model) => model.name, mono: true },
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
