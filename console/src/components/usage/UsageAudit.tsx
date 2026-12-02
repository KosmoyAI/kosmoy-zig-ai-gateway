import { AuditDetails } from "@/components/ui/AuditDetails";
import { Table } from "@/components/ui/Table";
import { formatChargeAmount, formatChargeRate, formatDecimal } from "@/lib/pricing";

export type UsageDimensionView = {
  id: string;
  dimension: string;
  quantity: string | number;
  unit: string;
  sourcePath?: string | null;
  attributes?: unknown;
};

export type ChargeLineView = {
  id: string;
  dimension: string;
  quantity: string | number;
  unit: string;
  rate: string | number;
  amount: string | number;
  currency: string;
  calculator?: string;
  sourceDimensionId: string;
  sourceDimensionNamespace: string;
};

export type UsageAuditProps = {
  usageStatus: string;
  calculationStatus: string;
  providerReportedCost?: { amount: string | number; currency: string } | null;
  calculatedCost?: { amount: string | number; currency: string } | null;
  dimensions: UsageDimensionView[];
  chargeLines: ChargeLineView[];
  providerReportedTotal?: string | null;
  rawUsage?: unknown;
};

export function UsageAudit({ usageStatus, calculationStatus, providerReportedCost, calculatedCost, dimensions, chargeLines, providerReportedTotal, rawUsage }: UsageAuditProps) {
  return (
    <div className="flex flex-col gap-8">
      <AuditDetails items={[
        { label: "usage status", value: usageStatus },
        { label: "calculation status", value: calculationStatus },
        { label: "provider-reported cost", value: providerReportedCost ? formatChargeAmount(providerReportedCost.amount, providerReportedCost.currency) : "not reported" },
        { label: "calculated cost", value: calculatedCost ? formatChargeAmount(calculatedCost.amount, calculatedCost.currency) : "not calculated" },
        { label: "provider-reported total", value: providerReportedTotal ?? "not reported" },
      ]} />
      <div className="flex flex-col gap-3">
        <h3 className="text-xs font-medium text-tertiary">Provider-native dimensions</h3>
        <Table columns={[
          { key: "dimension", header: "Dimension", render: (row: UsageDimensionView) => row.dimension, mono: true },
          { key: "source", header: "Source", render: (row: UsageDimensionView) => row.sourcePath ?? "—", mono: true },
          { key: "quantity", header: "Quantity", render: (row: UsageDimensionView) => formatDecimal(row.quantity), mono: true, align: "right" },
          { key: "unit", header: "Unit", render: (row: UsageDimensionView) => row.unit, mono: true },
          { key: "attributes", header: "Attributes", render: (row: UsageDimensionView) => row.attributes && JSON.stringify(row.attributes) !== "{}" ? JSON.stringify(row.attributes) : "—", mono: true },
        ]} rows={dimensions} rowKey={(row) => row.id} />
      </div>
      <div className="flex flex-col gap-3">
        <h3 className="text-xs font-medium text-tertiary">Charge lines</h3>
        <Table columns={[
          { key: "dimension", header: "Dimension", render: (row: ChargeLineView) => row.dimension, mono: true },
          { key: "source", header: "Source dimension", render: (row: ChargeLineView) => `${row.sourceDimensionNamespace} / ${row.sourceDimensionId}`, mono: true },
          { key: "quantity", header: "Quantity", render: (row: ChargeLineView) => `${formatDecimal(row.quantity)} ${row.unit}`, mono: true, align: "right" },
          { key: "rate", header: "Rate", render: (row: ChargeLineView) => formatChargeRate(row.rate, row.currency, row.unit), mono: true, align: "right" },
          { key: "calculator", header: "Calculator", render: (row: ChargeLineView) => row.calculator ?? "—", mono: true },
          { key: "amount", header: "Amount", render: (row: ChargeLineView) => formatChargeAmount(row.amount, row.currency), mono: true, align: "right" },
        ]} rows={chargeLines} rowKey={(row) => row.id} />
      </div>
      <div className="flex flex-col gap-3">
        <h3 className="text-xs font-medium text-tertiary">Raw provider usage</h3>
        {rawUsage === null || rawUsage === undefined ? <p className="font-mono text-xs text-tertiary">not observed</p> : <pre className="max-h-80 overflow-auto whitespace-pre-wrap break-all rounded-md border border-subtle bg-surface-1 p-3 font-mono text-xs leading-relaxed text-secondary">{JSON.stringify(rawUsage, null, 2)}</pre>}
      </div>
    </div>
  );
}
