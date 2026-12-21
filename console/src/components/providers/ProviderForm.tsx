"use client";

import { useState } from "react";
import type * as Api from "@/lib/api/generated";
import { Field, Input, Select } from "@/components/ui/Field";
import { FormPanel } from "@/components/ui/FormPanel";
import { LIMITS } from "@/lib/api/limits";
import { providerConfigShape } from "@/components/providers/providerConfig";
import { PROVIDER_METADATA, PROVIDER_KIND_ORDER, type ProviderKind } from "@/components/providers/providerMetadata";

type Provider = Api.ProviderRead;
type ProviderUpdateInput = Api.ProviderPatch;

export type ProviderPayload = ProviderUpdateInput;

export type ProviderFormProps = {
  /** The row being configured; pre-fills the non-secret fields. */
  initial: Provider;
  busy: boolean;
  error: string | null;
  onSubmit: (payload: ProviderPayload) => void;
  onCancel: () => void;
};

/**
 * Configure form for a provider account (true PATCH). Every field is
 * sent explicitly except the api_key: the key is write-only with no
 * preservation sentinel on the server, so the form OMITS it when untouched
 * (stored key preserved) and sends an explicit `{mode:"replace", value}`
 * action when the user enters a new one. Providers are always active — the
 * field is not user-toggleable, so the payload always sends `active: true`.
 * Creation lives in the `/providers/new` workflow.
 */
export function ProviderForm({ initial, busy, error, onSubmit, onCancel }: ProviderFormProps) {
  const prefill = providerConfigShape(initial);
  const [type, setType] = useState<ProviderKind>(initial.kind);
  const [name, setName] = useState(initial.name);
  const [apiKey, setApiKey] = useState("");
  const [baseUrl, setBaseUrl] = useState(prefill.baseUrl);
  const [resourceName, setResourceName] = useState(prefill.resourceName);
  const [deployment, setDeployment] = useState(prefill.deployment);
  const [apiVersion, setApiVersion] = useState(prefill.apiVersion);

  function buildPayload(): ProviderPayload {
    const keyAction = apiKey.trim() !== "" ? { api_key: apiKey } : {};
    switch (type) {
      case "azure_openai":
        return {
          kind: type,
          name,
          active: true,
          config: { resource_name: resourceName, deployment, api_version: apiVersion, ...keyAction },
        };
      case "openai":
      case "openai_compatible":
      case "anthropic_compatible":
        return { kind: type, name, active: true, config: { base_url: baseUrl, ...keyAction } };
    }
  }

  const meta = PROVIDER_METADATA[type];

  return (
    <FormPanel
      title="Configure provider"
      description="The API key is write-only and never echoed by the control plane. Leave it empty to keep the stored key — enter a new one to replace it."
      submitLabel="Save changes"
      onSubmit={() => onSubmit(buildPayload())}
      busy={busy}
      error={error}
      onCancel={onCancel}
    >
      <div className="grid gap-4 sm:grid-cols-2">
        <Field label="Type" htmlFor="provider-type">
          <Select
            id="provider-type"
            value={type}
            onChange={(event) => setType(event.target.value as ProviderKind)}
            disabled={busy}
          >
            {PROVIDER_KIND_ORDER.map((kind) => (
              <option key={kind} value={kind}>
                {PROVIDER_METADATA[kind].label}
              </option>
            ))}
          </Select>
        </Field>
        <Field label="Name" htmlFor="provider-name">
          <Input
            id="provider-name"
            value={name}
            onChange={(event) => setName(event.target.value)}
            maxLength={LIMITS.providerName}
            required
          />
        </Field>
      </div>
      {meta.fields === "azure" ? (
        <div className="grid gap-4 sm:grid-cols-3">
          <Field label="Resource name" htmlFor="provider-resource" hint="azure resource name">
            <Input
              id="provider-resource"
              value={resourceName}
              onChange={(event) => setResourceName(event.target.value)}
              maxLength={LIMITS.azureResourceName}
              required
              className="font-mono"
            />
          </Field>
          <Field label="Deployment" htmlFor="provider-deployment" hint="deployment name">
            <Input
              id="provider-deployment"
              value={deployment}
              onChange={(event) => setDeployment(event.target.value)}
              maxLength={LIMITS.azureDeployment}
              required
              className="font-mono"
            />
          </Field>
          <Field label="API version" htmlFor="provider-api-version" hint="e.g. 2024-02-15-preview">
            <Input
              id="provider-api-version"
              value={apiVersion}
              onChange={(event) => setApiVersion(event.target.value)}
              maxLength={LIMITS.azureApiVersion}
              required
              className="font-mono"
            />
          </Field>
        </div>
      ) : (
        <Field label="Base URL" htmlFor="provider-base-url" hint={meta.hint}>
          <Input
            id="provider-base-url"
            value={baseUrl}
            onChange={(event) => setBaseUrl(event.target.value)}
            required
            className="font-mono"
          />
        </Field>
      )}
      <Field
        label="API key"
        htmlFor="provider-api-key"
        hint="•••••••••••••••• redacted · a key is stored, never shown · leave empty to keep it, enter a new one to replace"
      >
        <Input
          id="provider-api-key"
          type="password"
          value={apiKey}
          onChange={(event) => setApiKey(event.target.value)}
          autoComplete="new-password"
          className="font-mono"
        />
      </Field>
    </FormPanel>
  );
}
