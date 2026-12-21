"use client";

import { useRouter } from "next/navigation";
import { useMutation, useQuery } from "@tanstack/react-query";
import { errorText } from "@/lib/api/errors";
import { modelsCreateApiV1ModelsPostMutation, providersListApiV1ProvidersGetOptions } from "@/lib/api/generated/@tanstack/react-query.gen";
import { CreateFlow, type CompositeValues, type CreateValues, type FieldSpec, type RepeatableRowContext } from "@/components/ui/CreateFlow";
import { Status } from "@/components/ui/Status";
import { SummaryPanel, type SummaryItem } from "@/components/ui/SummaryPanel";
import { RemoteUnit } from "@/components/models/RemoteUnit";
import { LIMITS } from "@/lib/api/limits";
import type * as Api from "@/lib/api/generated";

type ModelCreateInput = Api.ModelWrite;

const EVALUATOR_LABELS: Record<string, string> = {
  none: "none",
  priority: "priority",
  quota_fallback: "quota fallback",
  latency: "latency",
};

/** Shared stage objects — reference identity drives stage grouping in CreateFlow. */
const IDENTITY_STAGE = {
  number: "01",
  title: "Identity",
  description: "The public route name clients call.",
};

const REMOTES_STAGE = {
  number: "02",
  title: "Remotes",
  description: "Ordered upstream routes. The first active remote is primary; requests fall through the active remotes in order.",
};

const ROUTING_STAGE = {
  number: "03",
  title: "Routing strategy",
  description: "How requests pick among active remotes. Only matters with more than one active remote.",
  emphasis: (values: CreateValues) => {
    const count = activeCount(values);
    if (count <= 1) return "muted";
    return (values.evaluator as string) === "none" ? "important" : "default";
  },
};

const AVAILABILITY_STAGE = {
  number: "04",
  title: "Availability",
  description: "Activation state. An enabled model needs at least one active remote.",
};

function activeCount(values: CreateValues): number {
  return ((values.remotes as CompositeValues[] | undefined) ?? []).filter((remote) => remote.active).length;
}

/**
 * `/models/new` configuration workbench. The provider list comes from the
 * control plane (only enabled providers are offered — models require an
 * enabled provider account). The layout groups the flow into four stages
 * (Identity → Remotes → Routing strategy → Availability) with a live sticky
 * summary; validation and payload semantics are unchanged.
 */
export function NewModelFlow() {
  const router = useRouter();
  const back = () => router.replace("/models");

  const { data: providers } = useQuery(providersListApiV1ProvidersGetOptions({ query: { page: 1, per_page: 100 } }));
  const createModel = useMutation(modelsCreateApiV1ModelsPostMutation());
  const enabledProviders = (providers?.data ?? []).filter((provider) => provider.active);

  const fields: FieldSpec[] = [
    {
      kind: "text",
      key: "name",
      label: "Name",
      hint: "public name · 1–1024 bytes, URL path segment",
      maxLength: LIMITS.modelName,
      required: true,
      mono: true,
      stage: IDENTITY_STAGE,
    },
    {
      kind: "repeatable",
      key: "remotes",
      label: "Remotes",
      defaultRows: 1,
      minItems: 1,
      maxItems: LIMITS.modelRemotes,
      addLabel: "Add remote",
      stage: REMOTES_STAGE,
      fields: [
        {
          kind: "select",
          key: "provider",
          label: "Provider",
          hint: enabledProviders.length === 0
            ? "create and enable a provider first"
            : "only enabled providers are offered",
          options: enabledProviders.map((provider) => ({ value: provider.id, label: provider.name })),
          required: true,
          mono: true,
        },
        {
          kind: "select", key: "calculator", label: "Usage dialect / calculator", defaultValue: "openai_chat.v1", required: true, mono: true,
          options: [
            { value: "openai_chat.v1", label: "OpenAI chat v1" },
            { value: "deepseek_chat.v1", label: "DeepSeek chat v1" },
            { value: "anthropic_messages.v1", label: "Anthropic messages v1" },
            { value: "openrouter_chat.v1", label: "OpenRouter chat v1" },
          ],
        },
        {
          kind: "text",
          key: "upstreamModel",
          label: "Upstream model",
          hint: "the model id at the provider",
          maxLength: LIMITS.upstreamModel,
          required: true,
          mono: true,
        },
        { kind: "checkbox", key: "active", label: "active", defaultValue: true },
      ],
    },
    {
      kind: "select",
      key: "evaluator",
      label: "Evaluator",
      hint: "required when more than one remote is active",
      defaultValue: "none",
      options: [
        { value: "none", label: "none" },
        { value: "priority", label: "priority" },
        { value: "quota_fallback", label: "quota fallback" },
        { value: "latency", label: "latency" },
      ],
      mono: true,
      stage: ROUTING_STAGE,
    },
    {
      kind: "group",
      key: "quotaOptions",
      label: "Quota fallback",
      when: (values) => values.evaluator === "quota_fallback",
      stage: ROUTING_STAGE,
      fields: [{
        kind: "text",
        key: "probeSeconds",
        label: "Probe after seconds",
        hint: "1–3600 seconds",
        defaultValue: "60",
        required: true,
        mono: true,
      }],
    },
    {
      kind: "toggle",
      key: "enabled",
      label: "Enabled",
      description: "Expose the model on the public route immediately.",
      defaultValue: true,
      stage: AVAILABILITY_STAGE,
    },
  ];

  function buildInput(values: CreateValues): ModelCreateInput {
    const remotes = values.remotes as CompositeValues[];
    const evaluator = values.evaluator as string;
    return {
      name: values.name as string,
      remotes: remotes.map((remote, position) => ({
        provider_account_id: remote.provider as string,
        upstream_model: remote.upstreamModel as string,
        active: remote.active === true,
        position,
        api_surface: remote.calculator === "anthropic_messages.v1" ? "anthropic_messages" : "openai_chat",
        usage_dialect: remote.calculator as Api.UsageDialect,
        pricing_calculator: remote.calculator as Api.PricingCalculator,
      })),
      evaluator: evaluator === "none"
        ? null
        : evaluator === "quota_fallback"
          ? { kind: "quota_fallback", probe_after_seconds: Number(values.probeSeconds) }
          : { kind: evaluator as "priority" | "latency" },
      active: values.enabled === true,
    };
  }

  function validate(values: CreateValues) {
    const activeCountFor = activeCount(values);
    if (values.enabled === true && activeCountFor === 0) return "an enabled model needs at least one active remote";
    if (activeCountFor > 1 && values.evaluator === "none") return "select an evaluator for multiple active remotes";
    if (values.evaluator === "quota_fallback") {
      const seconds = Number(values.probeSeconds);
      if (!Number.isInteger(seconds) || seconds < 1 || seconds > 3600) return "probe after seconds must be an integer from 1 to 3600";
    }
    return null;
  }

  async function submit(input: ModelCreateInput) {
    try {
      await createModel.mutateAsync({ body: input });
      return { ok: true as const };
    } catch (error) {
      return { ok: false as const, error: errorText(error, "create failed") };
    }
  }

  function renderRemote(ctx: RepeatableRowContext) {
    const isActive = ctx.row.active === true;
    const activeBefore = ctx.rows.slice(0, ctx.index).filter((row) => row.active).length;
    const role = isActive ? (activeBefore === 0 ? "PRIMARY" : activeBefore === 1 ? "FALLBACK" : undefined) : undefined;
    return (
      <RemoteUnit
        id={`${ctx.idPrefix}-active`}
        number={ctx.index}
        role={role}
        active={isActive}
        disabled={ctx.disabled}
        onActiveChange={(next) => ctx.onChange({ ...ctx.row, active: next })}
        onMoveUp={ctx.onMoveUp}
        onMoveDown={ctx.onMoveDown}
        onRemove={ctx.onRemove}
        canMoveUp={ctx.canMoveUp}
        canMoveDown={ctx.canMoveDown}
        canRemove={ctx.canRemove}
      >
        {ctx.renderFields(ctx.spec.fields.filter((field) => field.key !== "active"))}
      </RemoteUnit>
    );
  }

  function buildSummary(values: CreateValues) {
    const name = (values.name as string).trim();
    const remotes = (values.remotes as CompositeValues[] | undefined) ?? [];
    const active = remotes.filter((remote) => remote.active).length;
    const evaluator = values.evaluator as string;
    const enabled = values.enabled === true;
    const items: SummaryItem[] = [
      { label: "public model", value: name || "—", mono: true },
      { label: "remotes", value: `${remotes.length} total · ${active} active`, mono: true },
      { label: "evaluator", value: EVALUATOR_LABELS[evaluator] ?? evaluator, mono: true },
      {
        label: "status",
        value: <Status variant={enabled ? "healthy" : "disabled"} label={enabled ? "enabled" : "disabled"} />,
      },
    ];
    const warnings: string[] = [];
    if (enabled && active === 0) warnings.push("needs at least one active remote");
    if (active > 1 && evaluator === "none") warnings.push("evaluator required for multiple active remotes");
    if (evaluator === "quota_fallback") {
      const seconds = Number(values.probeSeconds);
      if (!Number.isInteger(seconds) || seconds < 1 || seconds > 3600) warnings.push("probe after seconds out of range");
    }
    return (
      <div className="flex flex-col gap-2">
        <SummaryPanel title="Model summary" items={items}>
          {warnings.length > 0
            ? warnings.map((warning) => (
                <p key={warning} className="font-mono text-[11px] leading-relaxed text-status-warn">
                  ! {warning}
                </p>
              ))
            : null}
        </SummaryPanel>
      </div>
    );
  }

  return (
    <CreateFlow
      title="New model"
      description="A model route sends requests to one or more ordered provider remotes."
      fields={fields}
      submitLabel="Create model"
      buildInput={buildInput}
      validate={validate}
      submit={submit}
      onDone={back}
      onCancel={back}
      variant="workbench"
      parent={{ label: "Models", href: "/models" }}
      summary={buildSummary}
      renderRow={renderRemote}
    />
  );
}
