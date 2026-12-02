"use client";

import { useState } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import type { ModelRemoteRead, PricingPolicyRead, PricingPolicyWrite } from "@/lib/api/generated";
import {
  modelsGetApiV1ModelsModelIdGetOptions,
  pricingPoliciesCreateApiV1ModelRemotesRemoteIdPricingPoliciesPostMutation,
  pricingPoliciesListApiV1ModelRemotesRemoteIdPricingPoliciesGetOptions,
  pricingPoliciesListApiV1ModelRemotesRemoteIdPricingPoliciesGetQueryKey,
} from "@/lib/api/generated/@tanstack/react-query.gen";
import { errorText } from "@/lib/api/errors";
import { isoToLocalInput } from "@/lib/datetime";
import { formatDecimal, parseDecimalRate } from "@/lib/pricing";
import { ModelPageHeader } from "@/components/models/ModelPageHeader";
import { AuditDetails } from "@/components/ui/AuditDetails";
import { Button } from "@/components/ui/Button";
import { Checkbox } from "@/components/ui/Checkbox";
import { Dialog } from "@/components/ui/Dialog";
import { EmptyState } from "@/components/ui/EmptyState";
import { Field, Input } from "@/components/ui/Field";
import { Section } from "@/components/ui/Section";

type RateField = { key: string; label: string; optional?: boolean };
const RATE_FIELDS = {
  "openai_chat.v1": [
    { key: "input_per_million", label: "Input / 1M" },
    { key: "cached_input_per_million", label: "Cached input / 1M" },
    { key: "output_per_million", label: "Output / 1M" },
  ],
  "deepseek_chat.v1": [
    { key: "cache_miss_input_per_million", label: "Cache miss input / 1M" },
    { key: "cache_hit_input_per_million", label: "Cache hit input / 1M" },
    { key: "output_per_million", label: "Output / 1M" },
  ],
  "anthropic_messages.v1": [
    { key: "input_per_million", label: "Input / 1M" },
    { key: "cache_creation_input_per_million", label: "Cache creation fallback / 1M" },
    { key: "cache_creation_5m_input_per_million", label: "Cache creation 5m / 1M" },
    { key: "cache_creation_1h_input_per_million", label: "Cache creation 1h / 1M" },
    { key: "cache_read_input_per_million", label: "Cache read / 1M" },
    { key: "output_per_million", label: "Output / 1M" },
  ],
  "openrouter_chat.v1": [
    { key: "input_per_million", label: "Fallback input / 1M", optional: true },
    { key: "cached_input_per_million", label: "Fallback cached input / 1M", optional: true },
    { key: "output_per_million", label: "Fallback output / 1M", optional: true },
  ],
} as const satisfies Record<ModelRemoteRead["pricing_calculator"], readonly RateField[]>;

function toIso(value: string): string | null {
  if (!value.trim()) return null;
  const date = new Date(value);
  return Number.isNaN(date.getTime()) ? null : date.toISOString();
}

function configRows(policy: PricingPolicyRead) {
  const fields = RATE_FIELDS[policy.config.calculator];
  return fields.map((field) => ({
    label: field.label,
    value: policy.config[field.key as keyof typeof policy.config] == null
      ? "not configured"
      : `${formatDecimal(String(policy.config[field.key as keyof typeof policy.config]))} ${policy.config.currency ?? "USD"}`,
  }));
}

function RemotePricing({ remote, providerName }: { remote: ModelRemoteRead; providerName: string }) {
  const queryClient = useQueryClient();
  const policiesQuery = useQuery(pricingPoliciesListApiV1ModelRemotesRemoteIdPricingPoliciesGetOptions({ path: { remote_id: remote.id } }));
  const createPolicy = useMutation(pricingPoliciesCreateApiV1ModelRemotesRemoteIdPricingPoliciesPostMutation());
  const [open, setOpen] = useState(false);
  const [rates, setRates] = useState<Record<string, string>>({});
  const [currency, setCurrency] = useState("USD");
  const [byok, setByok] = useState(false);
  const [validFrom, setValidFrom] = useState(() => isoToLocalInput(new Date().toISOString()));
  const [validTo, setValidTo] = useState("");
  const [formError, setFormError] = useState<string | null>(null);
  const fields: readonly RateField[] = RATE_FIELDS[remote.pricing_calculator];

  async function submit() {
    setFormError(null);
    const values: Record<string, string | null> = {};
    for (const field of fields) {
      const parsed = parseDecimalRate(rates[field.key] ?? "", field.label, { optional: field.optional });
      if (!parsed.ok) return setFormError(parsed.error);
      values[field.key] = parsed.value;
    }
    const from = toIso(validFrom);
    const to = validTo.trim() ? toIso(validTo) : null;
    if (!from) return setFormError("valid from is required");
    if (validTo.trim() && !to) return setFormError("valid to is invalid");
    if (to && to <= from) return setFormError("valid to must be after valid from");

    let config: PricingPolicyWrite["config"];
    switch (remote.pricing_calculator) {
      case "openai_chat.v1": config = { calculator: remote.pricing_calculator, currency, input_per_million: values.input_per_million!, cached_input_per_million: values.cached_input_per_million!, output_per_million: values.output_per_million! }; break;
      case "deepseek_chat.v1": config = { calculator: remote.pricing_calculator, currency, cache_miss_input_per_million: values.cache_miss_input_per_million!, cache_hit_input_per_million: values.cache_hit_input_per_million!, output_per_million: values.output_per_million! }; break;
      case "anthropic_messages.v1": config = { calculator: remote.pricing_calculator, currency, input_per_million: values.input_per_million!, cache_creation_input_per_million: values.cache_creation_input_per_million!, cache_creation_5m_input_per_million: values.cache_creation_5m_input_per_million!, cache_creation_1h_input_per_million: values.cache_creation_1h_input_per_million!, cache_read_input_per_million: values.cache_read_input_per_million!, output_per_million: values.output_per_million! }; break;
      case "openrouter_chat.v1": config = { calculator: remote.pricing_calculator, currency, byok, input_per_million: values.input_per_million, cached_input_per_million: values.cached_input_per_million, output_per_million: values.output_per_million }; break;
      default: remote.pricing_calculator satisfies never; return;
    }
    try {
      await createPolicy.mutateAsync({ path: { remote_id: remote.id }, body: { config, valid_from: from, valid_to: to } });
      setOpen(false);
      setRates({});
      await queryClient.invalidateQueries({ queryKey: pricingPoliciesListApiV1ModelRemotesRemoteIdPricingPoliciesGetQueryKey({ path: { remote_id: remote.id } }) });
    } catch (error) { setFormError(errorText(error, "policy creation failed")); }
  }

  return (
    <div className="flex flex-col gap-5 border-b border-subtle pb-8 last:border-0">
      <div className="flex flex-wrap items-start justify-between gap-3">
        <AuditDetails items={[
          { label: "provider", value: providerName },
          { label: "upstream", value: remote.upstream_model },
          { label: "calculator", value: remote.pricing_calculator },
          { label: "usage dialect", value: remote.usage_dialect },
        ]} />
        <Button variant="secondary" size="sm" onClick={() => setOpen(true)}>Add policy</Button>
      </div>
      {policiesQuery.isPending ? <p className="font-mono text-xs text-tertiary">$ loading policies...</p> : policiesQuery.error ? <p className="font-mono text-xs text-status-error">$ {errorText(policiesQuery.error, "load failed")}</p> : policiesQuery.data?.length ? (
        <div className="divide-y divide-subtle border-y border-subtle">
          {policiesQuery.data.map((policy) => <div key={policy.id} className="py-4"><AuditDetails items={[...configRows(policy), { label: "valid", value: `${policy.valid_from} → ${policy.valid_to ?? "open-ended"}` }]} /></div>)}
        </div>
      ) : <EmptyState title="no pricing policies" hint="Add an interval for this provider remote." icon="dollar" />}
      {open ? <Dialog title={`Add ${remote.pricing_calculator} policy`} onClose={() => !createPolicy.isPending && setOpen(false)} busy={createPolicy.isPending} widthClassName="w-[min(640px,94vw)]" className="max-h-[90vh] overflow-y-auto">
        <div className="flex flex-col gap-5">
          <fieldset className="grid gap-3 sm:grid-cols-2"><legend className="mb-2 text-xs font-medium text-secondary">Rates</legend>
            {fields.map((field) => <Field key={field.key} label={`${field.label}${field.optional ? " (optional)" : ""}`} htmlFor={`${remote.id}-${field.key}`}><Input id={`${remote.id}-${field.key}`} inputMode="decimal" value={rates[field.key] ?? ""} onChange={(event) => setRates({ ...rates, [field.key]: event.target.value })} className="font-mono" /></Field>)}
            <Field label="Currency" htmlFor={`${remote.id}-currency`}><Input id={`${remote.id}-currency`} value={currency} onChange={(event) => setCurrency(event.target.value)} className="font-mono uppercase" /></Field>
          </fieldset>
          {remote.pricing_calculator === "openrouter_chat.v1" ? <Checkbox id={`${remote.id}-byok`} label="BYOK / externally charged" checked={byok} onChange={setByok} /> : null}
          <fieldset className="grid gap-3 sm:grid-cols-2"><legend className="mb-2 text-xs font-medium text-secondary">Interval</legend>
            <Field label="Valid from" htmlFor={`${remote.id}-from`}><Input id={`${remote.id}-from`} type="datetime-local" value={validFrom} onChange={(event) => setValidFrom(event.target.value)} className="font-mono" /></Field>
            <Field label="Valid to (optional)" htmlFor={`${remote.id}-to`}><Input id={`${remote.id}-to`} type="datetime-local" value={validTo} onChange={(event) => setValidTo(event.target.value)} className="font-mono" /></Field>
          </fieldset>
          {formError ? <p role="alert" className="font-mono text-xs text-status-error">$ {formError}</p> : null}
          <div className="flex justify-end gap-2"><Button variant="ghost" size="sm" onClick={() => setOpen(false)} disabled={createPolicy.isPending}>Cancel</Button><Button size="sm" onClick={() => void submit()} disabled={createPolicy.isPending}>{createPolicy.isPending ? "applying..." : "Add policy"}</Button></div>
        </div>
      </Dialog> : null}
    </div>
  );
}

export function ModelPricingPage({ modelId }: { modelId: string }) {
  const modelQuery = useQuery(modelsGetApiV1ModelsModelIdGetOptions({ path: { model_id: modelId } }));
  return <div className="mx-auto flex max-w-5xl flex-col gap-12">
    <ModelPageHeader modelId={modelId} active="pricing" name={modelQuery.data?.name} />
    <Section title="Remote pricing">
      <p className="text-sm leading-relaxed text-tertiary">Versioned pricing policies apply to individual provider remotes and preserve historical charges.</p>
      {modelQuery.isPending ? <p className="font-mono text-sm text-tertiary">$ loading remotes...</p> : modelQuery.error ? <p className="font-mono text-sm text-status-error">$ {errorText(modelQuery.error, "load failed")}</p> : modelQuery.data?.remotes.length ? <div className="flex flex-col gap-8">{[...modelQuery.data.remotes].sort((a, b) => a.position - b.position).map((remote) => <RemotePricing key={remote.id} remote={remote} providerName={remote.provider_account_id} />)}</div> : <EmptyState title="no remotes configured" hint="Add a provider remote before configuring pricing." icon="provider" />}
    </Section>
  </div>;
}
