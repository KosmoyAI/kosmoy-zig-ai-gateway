"use client";

import { useEffect, useState } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import Link from "next/link";
import { errorText } from "@/lib/api/errors";
import {
  modelRemotesCreateMutation,
  modelRemotesDeleteMutation,
  modelRemotesPatchMutation,
  modelsGetApiV1ModelsModelIdGetOptions,
  modelsGetApiV1ModelsModelIdGetQueryKey,
  modelsPatchApiV1ModelsModelIdPatchMutation,
  providersListApiV1ProvidersGetOptions,
} from "@/lib/api/generated/@tanstack/react-query.gen";
import type * as Api from "@/lib/api/generated";
import { Button } from "@/components/ui/Button";
import { ConfirmDialog } from "@/components/ui/ConfirmDialog";
import { EmptyState } from "@/components/ui/EmptyState";
import { Field, Input, Select } from "@/components/ui/Field";
import { StageSection, type StageEmphasis } from "@/components/ui/StageSection";
import { Status } from "@/components/ui/Status";
import { SummaryPanel, type SummaryItem } from "@/components/ui/SummaryPanel";
import { Switch } from "@/components/ui/Switch";
import { RemoteUnit } from "@/components/models/RemoteUnit";
import { ModelPageHeader } from "@/components/models/ModelPageHeader";
import { LIMITS } from "@/lib/api/limits";

type RemoteDraft = Omit<Api.ModelRemoteWrite, "active"> & { active: boolean };
type EvaluatorKind = NonNullable<Api.ModelPatch["evaluator"]>["kind"] | "none";

const EVALUATOR_LABELS: Record<string, string> = {
  none: "none",
  priority: "priority",
  quota_fallback: "quota fallback",
  latency: "latency",
};

export type ModelConfigPageProps = { modelId: string };

export function ModelConfigPage({ modelId }: ModelConfigPageProps) {
  const queryClient = useQueryClient();
  const modelQuery = useQuery(modelsGetApiV1ModelsModelIdGetOptions({ path: { model_id: modelId } }));
  const providersQuery = useQuery(providersListApiV1ProvidersGetOptions({ query: { page: 1, per_page: 100 } }));
  const patchModel = useMutation(modelsPatchApiV1ModelsModelIdPatchMutation());
  const createRemote = useMutation(modelRemotesCreateMutation());
  const patchRemote = useMutation(modelRemotesPatchMutation());
  const deleteRemote = useMutation(modelRemotesDeleteMutation());
  const model = modelQuery.data;
  const providers = providersQuery.data?.data ?? [];

  const [enabled, setEnabled] = useState(true);
  const [evaluator, setEvaluator] = useState<EvaluatorKind>("none");
  const [probeSeconds, setProbeSeconds] = useState("60");
  const [drafts, setDrafts] = useState<Record<string, RemoteDraft>>({});
  const [newRemote, setNewRemote] = useState<RemoteDraft>({ provider_account_id: "", upstream_model: "", position: 0, active: true, api_surface: "openai_chat", usage_dialect: "openai_chat.v1", pricing_calculator: "openai_chat.v1" });
  const [busy, setBusy] = useState(false);
  const [message, setMessage] = useState<string | null>(null);
  const [failure, setFailure] = useState<string | null>(null);
  const [deleteTarget, setDeleteTarget] = useState<Api.ModelRemoteRead | null>(null);

  useEffect(() => {
    if (!model) return;
    // Query data is the reset point after any child or model mutation.
    // eslint-disable-next-line react-hooks/set-state-in-effect
    setEnabled(model.active);
    setEvaluator(model.evaluator?.kind ?? "none");
    setProbeSeconds(model.evaluator?.kind === "quota_fallback" ? String(model.evaluator.probe_after_seconds ?? 60) : "60");
    setDrafts(Object.fromEntries(model.remotes.map((remote) => [remote.id, { ...remote, active: remote.active ?? true }])));
    setNewRemote((current) => ({ ...current, position: model.remotes.length === 0 ? 0 : Math.max(...model.remotes.map((remote) => remote.position)) + 1 }));
  }, [model]);

  const invalidate = () => queryClient.invalidateQueries({ queryKey: modelsGetApiV1ModelsModelIdGetQueryKey({ path: { model_id: modelId } }) });
  const activeCount = model?.remotes.filter((remote) => remote.active ?? true).length ?? 0;
  const draftActiveCount = Object.values(drafts).filter((draft) => draft.active).length;

  function evaluatorInput(): Api.ModelPatch["evaluator"] {
    if (evaluator === "none") return null;
    if (evaluator === "quota_fallback") return { kind: evaluator, probe_after_seconds: Number(probeSeconds) };
    return { kind: evaluator };
  }

  function validEvaluator(count: number) {
    if (count > 1 && evaluator === "none") return "Select an evaluator before keeping multiple remotes active.";
    if (evaluator === "quota_fallback" && (!Number.isInteger(Number(probeSeconds)) || Number(probeSeconds) < 1 || Number(probeSeconds) > 3600)) return "Probe seconds must be an integer from 1 to 3600.";
    return null;
  }

  async function persistRequiredEvaluator(count: number) {
    const next = evaluatorInput();
    if (count > 1 && JSON.stringify(next) !== JSON.stringify(model?.evaluator)) {
      await patchModel.mutateAsync({ path: { model_id: modelId }, body: { evaluator: next } });
    }
  }

  async function saveModel() {
    if (!model) return;
    const validation = validEvaluator(activeCount);
    if (enabled && activeCount === 0) return setFailure("An active model needs at least one active remote.");
    if (validation) return setFailure(validation);
    const nextEvaluator = evaluatorInput();
    const evaluatorChanged = JSON.stringify(nextEvaluator) !== JSON.stringify(model.evaluator);
    const payload: Api.ModelPatch = {};
    if (enabled !== model.active) payload.active = enabled;
    if (evaluatorChanged) payload.evaluator = nextEvaluator;
    if (Object.keys(payload).length === 0) return setMessage("saved");
    await runMutation(async () => {
      await patchModel.mutateAsync({ path: { model_id: modelId }, body: payload });
      await invalidate();
    }, "update failed");
  }

  async function saveRemote(remote: Api.ModelRemoteRead) {
    const draft = drafts[remote.id];
    if (!draft || !draft.provider_account_id || !draft.upstream_model.trim()) return;
    if (!Number.isInteger(draft.position) || draft.position < 0 || draft.position > 32767) return setFailure("Position must be an integer from 0 to 32767.");
    const nextActiveCount = activeCount - ((remote.active ?? true) ? 1 : 0) + (draft.active ? 1 : 0);
    if (model?.active && nextActiveCount === 0) return setFailure("Disable the model before disabling its last active remote.");
    const validation = validEvaluator(nextActiveCount);
    if (validation) return setFailure(validation);
    const body: Api.ModelRemotePatch = {};
    if (draft.provider_account_id !== remote.provider_account_id) body.provider_account_id = draft.provider_account_id;
    if (draft.upstream_model !== remote.upstream_model) body.upstream_model = draft.upstream_model;
    if (draft.position !== remote.position) body.position = draft.position;
    if (draft.active !== remote.active) body.active = draft.active;
    if (draft.api_surface !== remote.api_surface) body.api_surface = draft.api_surface;
    if (draft.usage_dialect !== remote.usage_dialect) body.usage_dialect = draft.usage_dialect;
    if (draft.pricing_calculator !== remote.pricing_calculator) body.pricing_calculator = draft.pricing_calculator;
    if (Object.keys(body).length === 0) return setMessage("saved");
    await runMutation(async () => {
      await persistRequiredEvaluator(nextActiveCount);
      await patchRemote.mutateAsync({ path: { model_id: modelId, remote_id: remote.id }, body });
      await invalidate();
    }, "remote update failed");
  }

  async function addRemote() {
    if (!newRemote.provider_account_id || !newRemote.upstream_model.trim()) return;
    if (!Number.isInteger(newRemote.position) || newRemote.position < 0 || newRemote.position > 32767) return setFailure("Position must be an integer from 0 to 32767.");
    const validation = validEvaluator(activeCount + (newRemote.active ? 1 : 0));
    if (validation) return setFailure(validation);
    await runMutation(async () => {
      await persistRequiredEvaluator(activeCount + (newRemote.active ? 1 : 0));
      await createRemote.mutateAsync({ path: { model_id: modelId }, body: newRemote });
      setNewRemote({ provider_account_id: "", upstream_model: "", position: newRemote.position + 1, active: true, api_surface: "openai_chat", usage_dialect: "openai_chat.v1", pricing_calculator: "openai_chat.v1" });
      await invalidate();
    }, "remote creation failed");
  }

  async function confirmDelete() {
    if (!deleteTarget) return;
    if (model?.active && (deleteTarget.active ?? true) && activeCount === 1) {
      setFailure("Disable the model before deleting its last active remote.");
      setDeleteTarget(null);
      return;
    }
    await runMutation(async () => {
      await deleteRemote.mutateAsync({ path: { model_id: modelId, remote_id: deleteTarget.id } });
      setDeleteTarget(null);
      await invalidate();
    }, "remote deletion failed");
  }

  async function runMutation(action: () => Promise<void>, fallback: string) {
    setBusy(true);
    setFailure(null);
    setMessage(null);
    try {
      await action();
      setMessage("saved");
    } catch (error) {
      setFailure(errorText(error, fallback));
    } finally {
      setBusy(false);
    }
  }

  const sortedRemotes = model
    ? [...model.remotes].sort((a, b) => a.position - b.position || a.id.localeCompare(b.id))
    : [];

  const routingEmphasis: StageEmphasis = draftActiveCount <= 1 ? "muted" : evaluator === "none" ? "important" : "default";

  function buildSummary() {
    if (!model) return null;
    const items: SummaryItem[] = [
      { label: "public model", value: model.name, mono: true },
      { label: "remotes", value: `${model.remotes.length} total · ${draftActiveCount} active`, mono: true },
      { label: "evaluator", value: EVALUATOR_LABELS[evaluator] ?? evaluator, mono: true },
      {
        label: "status",
        value: <Status variant={enabled ? "healthy" : "disabled"} label={enabled ? "enabled" : "disabled"} />,
      },
    ];
    const warnings: string[] = [];
    if (enabled && draftActiveCount === 0) warnings.push("needs at least one active remote");
    if (draftActiveCount > 1 && evaluator === "none") warnings.push("evaluator required for multiple active remotes");
    if (evaluator === "quota_fallback") {
      const seconds = Number(probeSeconds);
      if (!Number.isInteger(seconds) || seconds < 1 || seconds > 3600) warnings.push("probe after seconds out of range");
    }
    return (
      <SummaryPanel title="Model summary" items={items}>
        {warnings.length > 0
          ? warnings.map((warning) => (
              <p key={warning} className="font-mono text-[11px] leading-relaxed text-status-warn">
                ! {warning}
              </p>
            ))
          : null}
      </SummaryPanel>
    );
  }

  return (
    <div className="mx-auto flex max-w-6xl flex-col gap-8">
      <ModelPageHeader modelId={modelId} active="edit" />

      {modelQuery.isPending && !model ? (
        <p className="font-mono text-sm text-tertiary">$ loading model…</p>
      ) : modelQuery.error && !model ? (
        <div className="flex flex-col gap-3">
          <p className="font-mono text-sm text-status-error">$ {errorText(modelQuery.error, "load failed")}</p>
          <div>
            <Link href="/models">
              <Button variant="secondary">back to models</Button>
            </Link>
          </div>
        </div>
      ) : model ? (
        <div className="grid gap-8 lg:grid-cols-[minmax(0,1fr)_280px]">
          <div className="flex min-w-0 flex-col gap-10">
            <StageSection
              number="01"
              title="Identity"
              description="The public route name and current activation state."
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
              </dl>
            </StageSection>

            <StageSection
              number="02"
              title="Routing strategy"
              description="How requests pick among active remotes. Only matters with more than one active remote."
              emphasis={routingEmphasis}
            >
              <div className="flex max-w-md flex-col gap-3">
                <Field label="Evaluator" htmlFor="model-evaluator" hint="Required with multiple active remotes.">
                  <Select id="model-evaluator" value={evaluator} onChange={(event) => setEvaluator(event.target.value as EvaluatorKind)} disabled={busy} className="font-mono">
                    <option value="none">none</option><option value="priority">priority</option><option value="quota_fallback">quota fallback</option><option value="latency">latency</option>
                  </Select>
                </Field>
                {evaluator === "quota_fallback" ? <Field label="Probe after seconds" htmlFor="probe-seconds" hint="1–3600 seconds"><Input id="probe-seconds" type="number" min={1} max={3600} step={1} value={probeSeconds} onChange={(event) => setProbeSeconds(event.target.value)} disabled={busy} className="font-mono" /></Field> : null}
                <Switch id="model-enabled" label="Enabled" description="Expose the model on the public route." checked={enabled} onChange={setEnabled} disabled={busy} />
                <div><Button variant="secondary" size="sm" onClick={() => void saveModel()} disabled={busy}>Save routing</Button></div>
              </div>
            </StageSection>

            <StageSection
              number="03"
              title="Remotes"
              description="Ordered upstream routes. The first active remote is primary; requests fall through the active remotes in order."
            >
              {providersQuery.error ? <p className="font-mono text-xs text-status-error">$ {errorText(providersQuery.error, "providers load failed")}</p> : null}
              <div className="flex flex-col gap-3">
                {sortedRemotes.map((remote, index) => {
                  const draft = drafts[remote.id] ?? { ...remote, active: remote.active ?? true };
                  const isActive = draft.active;
                  const activeSeen = sortedRemotes.slice(0, index).filter((entry) => (drafts[entry.id]?.active ?? entry.active ?? true)).length;
                  const role = isActive ? (activeSeen === 0 ? "PRIMARY" : activeSeen === 1 ? "FALLBACK" : undefined) : undefined;
                  return (
                    <RemoteUnit
                      key={remote.id}
                      id={`remote-active-${remote.id}`}
                      number={draft.position}
                      role={role}
                      active={isActive}
                      disabled={busy}
                      onActiveChange={(active) => setDrafts((current) => ({ ...current, [remote.id]: { ...draft, active } }))}
                      footer={
                        <>
                          <Field label="Position" htmlFor={`remote-position-${remote.id}`} className="w-24">
                            <Input id={`remote-position-${remote.id}`} type="number" min={0} max={32767} step={1} value={draft.position} onChange={(event) => setDrafts((current) => ({ ...current, [remote.id]: { ...draft, position: Number(event.target.value) } }))} disabled={busy} className="font-mono" />
                          </Field>
                          <Button variant="secondary" size="sm" onClick={() => void saveRemote(remote)} disabled={busy || !draft.provider_account_id || !draft.upstream_model.trim()}>Save</Button>
                          <Button variant="ghost" size="sm" onClick={() => setDeleteTarget(remote)} disabled={busy}>Delete</Button>
                        </>
                      }
                    >
                      <Field label="Provider account" htmlFor={`remote-provider-${remote.id}`}><Select id={`remote-provider-${remote.id}`} value={draft.provider_account_id} onChange={(event) => setDrafts((current) => ({ ...current, [remote.id]: { ...draft, provider_account_id: event.target.value } }))} disabled={busy} className="font-mono"><option value="" disabled>select…</option>{providers.map((provider) => <option key={provider.id} value={provider.id}>{provider.name}</option>)}</Select></Field>
                      <Field label="Upstream model" htmlFor={`remote-upstream-${remote.id}`}><Input id={`remote-upstream-${remote.id}`} value={draft.upstream_model} maxLength={LIMITS.upstreamModel} onChange={(event) => setDrafts((current) => ({ ...current, [remote.id]: { ...draft, upstream_model: event.target.value } }))} disabled={busy} className="font-mono" /></Field>
                      <Field label="Usage dialect / calculator" htmlFor={`remote-calculator-${remote.id}`}><Select id={`remote-calculator-${remote.id}`} value={draft.pricing_calculator} onChange={(event) => { const calculator = event.target.value as Api.PricingCalculator; setDrafts((current) => ({ ...current, [remote.id]: { ...draft, pricing_calculator: calculator, usage_dialect: calculator, api_surface: calculator === "anthropic_messages.v1" ? "anthropic_messages" : "openai_chat" } })); }} disabled={busy} className="font-mono"><option value="openai_chat.v1">OpenAI chat v1</option><option value="deepseek_chat.v1">DeepSeek chat v1</option><option value="anthropic_messages.v1">Anthropic messages v1</option><option value="openrouter_chat.v1">OpenRouter chat v1</option></Select></Field>
                    </RemoteUnit>
                  );
                })}
                {sortedRemotes.length === 0 ? (
                  <div className="rounded-md border border-subtle px-3">
                    <EmptyState title="no remotes configured" hint="Add an upstream remote for this model." icon="provider" />
                  </div>
                ) : null}

                <RemoteUnit
                  id="remote-active-new"
                  number={newRemote.position}
                  role="new"
                  active={newRemote.active}
                  disabled={busy || model.remotes.length >= LIMITS.modelRemotes}
                  onActiveChange={(active) => setNewRemote({ ...newRemote, active })}
                  className="border-dashed"
                  footer={
                    <Button variant="secondary" size="sm" onClick={() => void addRemote()} disabled={busy || model.remotes.length >= LIMITS.modelRemotes || !newRemote.provider_account_id || !newRemote.upstream_model.trim()}>Add remote</Button>
                  }
                >
                  <Field label="Provider account" htmlFor="remote-provider-new"><Select id="remote-provider-new" value={newRemote.provider_account_id} onChange={(event) => setNewRemote({ ...newRemote, provider_account_id: event.target.value })} disabled={busy || model.remotes.length >= LIMITS.modelRemotes} className="font-mono"><option value="" disabled>select…</option>{providers.filter((provider) => provider.active).map((provider) => <option key={provider.id} value={provider.id}>{provider.name}</option>)}</Select></Field>
                  <Field label="Upstream model" htmlFor="remote-upstream-new"><Input id="remote-upstream-new" value={newRemote.upstream_model} maxLength={LIMITS.upstreamModel} onChange={(event) => setNewRemote({ ...newRemote, upstream_model: event.target.value })} disabled={busy || model.remotes.length >= LIMITS.modelRemotes} className="font-mono" /></Field>
                  <Field label="Usage dialect / calculator" htmlFor="remote-calculator-new"><Select id="remote-calculator-new" value={newRemote.pricing_calculator} onChange={(event) => { const calculator = event.target.value as Api.PricingCalculator; setNewRemote({ ...newRemote, pricing_calculator: calculator, usage_dialect: calculator, api_surface: calculator === "anthropic_messages.v1" ? "anthropic_messages" : "openai_chat" }); }} disabled={busy || model.remotes.length >= LIMITS.modelRemotes} className="font-mono"><option value="openai_chat.v1">OpenAI chat v1</option><option value="deepseek_chat.v1">DeepSeek chat v1</option><option value="anthropic_messages.v1">Anthropic messages v1</option><option value="openrouter_chat.v1">OpenRouter chat v1</option></Select></Field>
                </RemoteUnit>

                {model.remotes.length >= LIMITS.modelRemotes ? <p className="font-mono text-xs text-tertiary">$ maximum {LIMITS.modelRemotes} remotes</p> : null}
              </div>
            </StageSection>

            {failure ? <p role="alert" className="font-mono text-xs text-status-error">$ {failure}</p> : message ? <p className="font-mono text-xs text-tertiary">$ {message}</p> : null}
          </div>

          <aside className="lg:sticky lg:top-20 lg:self-start">{buildSummary()}</aside>
        </div>
      ) : null}

      {deleteTarget ? <ConfirmDialog title="Delete remote?" consequence="This provider route will no longer receive requests for this model." confirmLabel="Delete" busy={busy} onConfirm={() => void confirmDelete()} onCancel={() => setDeleteTarget(null)} /> : null}
    </div>
  );
}
