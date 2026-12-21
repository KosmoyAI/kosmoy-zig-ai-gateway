"use client";

import { useState } from "react";
import { useQuery } from "@tanstack/react-query";
import type { UsageRead } from "@/lib/api/generated";
import { usageEventDetailApiV1UsageEventsEventIdGetOptions, usageEventsApiV1UsageEventsGetOptions } from "@/lib/api/generated/@tanstack/react-query.gen";
import { errorText } from "@/lib/api/errors";
import { AuditDetails } from "@/components/ui/AuditDetails";
import { Dialog } from "@/components/ui/Dialog";
import { EmptyState } from "@/components/ui/EmptyState";
import { Table } from "@/components/ui/Table";
import { UsageAudit } from "@/components/usage/UsageAudit";

export function UsageEventDetail({ eventId }: { eventId: string }) {
  const query = useQuery(usageEventDetailApiV1UsageEventsEventIdGetOptions({ path: { event_id: eventId } }));
  const usage = query.data;
  return <>
    {query.isPending ? <p className="font-mono text-sm text-tertiary">$ loading usage event...</p> : query.error ? <p className="font-mono text-sm text-status-error">$ {errorText(query.error, "load failed")}</p> : usage ? <div className="flex flex-col gap-8">
      <AuditDetails items={[
        { label: "event", value: usage.event_id }, { label: "requested", value: usage.requested_at },
        { label: "model", value: usage.model_name ?? "not recorded" }, { label: "outcome", value: usage.outcome },
        { label: "provider kind", value: usage.provider_kind ?? "not recorded" }, { label: "API surface", value: usage.api_surface ?? "not recorded" },
        { label: "usage dialect", value: usage.usage_dialect ?? "not recorded" }, { label: "calculator", value: usage.pricing_calculator ?? "not priced" },
      ]} />
      <UsageAudit usageStatus={usage.usage_status} calculationStatus={usage.calculation_status} providerReportedTotal={usage.provider_reported_total}
        providerReportedCost={usage.provider_reported_cost !== null && usage.provider_reported_currency ? { amount: usage.provider_reported_cost, currency: usage.provider_reported_currency } : null}
        calculatedCost={usage.calculated_cost !== null && usage.calculated_currency ? { amount: usage.calculated_cost, currency: usage.calculated_currency } : null}
        dimensions={usage.dimensions.map((dimension) => ({ id: String(dimension.ordinal), dimension: `${dimension.namespace}.${dimension.metric}`, quantity: dimension.quantity, unit: dimension.unit, sourcePath: dimension.source_path, attributes: dimension.attributes }))}
        chargeLines={usage.charge_lines.map((line) => ({ id: `${line.source_dimension_id}:${line.metric}:${line.calculator}`, dimension: line.metric, quantity: line.quantity, unit: line.unit, rate: line.rate, amount: line.amount, currency: line.currency, calculator: line.calculator, sourceDimensionId: line.source_dimension_id, sourceDimensionNamespace: line.source_dimension_namespace }))}
        rawUsage={usage.raw_usage} />
    </div> : null}
  </>;
}

function UsageEventDialog({ eventId, onClose }: { eventId: string; onClose: () => void }) {
  return <Dialog title="Usage event audit" onClose={onClose} widthClassName="w-[min(960px,96vw)]" className="max-h-[92vh] overflow-y-auto">
    <UsageEventDetail eventId={eventId} />
  </Dialog>;
}

export function UsageEvents() {
  const [selected, setSelected] = useState<string | null>(null);
  const query = useQuery(usageEventsApiV1UsageEventsGetOptions({ query: { limit: 50 } }));
  return <>
    {query.isPending ? <p className="font-mono text-sm text-tertiary">$ loading usage events...</p> : query.error ? <p className="font-mono text-sm text-status-error">$ {errorText(query.error, "load failed")}</p> : <Table<UsageRead> columns={[
      { key: "time", header: "Time", render: (row) => row.requested_at, mono: true }, { key: "model", header: "Model", render: (row) => row.model_name ?? "—", mono: true },
      { key: "dialect", header: "Usage dialect", render: (row) => row.usage_dialect ?? "—", mono: true }, { key: "usage", header: "Usage", render: (row) => row.usage_status, mono: true },
      { key: "calculation", header: "Calculation", render: (row) => row.calculation_status, mono: true }, { key: "outcome", header: "Outcome", render: (row) => row.outcome, mono: true },
    ]} rows={query.data ?? []} rowKey={(row) => row.event_id} onRowClick={(row) => setSelected(row.event_id)} empty={<EmptyState title="no usage events" hint="Drive traffic to inspect provider-native usage." icon="metrics" />} />}
    {selected ? <UsageEventDialog eventId={selected} onClose={() => setSelected(null)} /> : null}
  </>;
}
