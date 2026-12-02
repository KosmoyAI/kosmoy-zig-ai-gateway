import type * as Api from "@/lib/api/generated";

type Provider = Api.ProviderRead;

/**
 * Normalized view of a provider's non-secret config fields. The generated
 * `Provider` type is a discriminated union on `kind`, so this module narrows
 * it without any cast: for `azure_openai` the config carries the azure
 * fields, for every other kind it carries `base_url`. The credential value
 * is never exposed — responses carry only `credential: { configured }`.
 */
export type ProviderConfigShape = {
  baseUrl: string;
  resourceName: string;
  deployment: string;
  apiVersion: string;
};

const EMPTY: ProviderConfigShape = { baseUrl: "", resourceName: "", deployment: "", apiVersion: "" };

export function providerConfigShape(p: Provider): ProviderConfigShape {
  if (p.kind === "azure_openai") {
    return {
      ...EMPTY,
      resourceName: p.config.resource_name ?? "",
      deployment: p.config.deployment ?? "",
      apiVersion: p.config.api_version ?? "",
    };
  }
  return { ...EMPTY, baseUrl: p.config.base_url ?? "" };
}

/**
 * BASE URL shown in the providers table. Azure derives the endpoint from the
 * resource name + deployment; the other kinds carry base_url in config.
 */
export function providerBaseUrl(p: Provider): string {
  const shape = providerConfigShape(p);
  if (p.kind === "azure_openai") {
    return `https://${shape.resourceName}.openai.azure.com/openai/deployments/${shape.deployment}`;
  }
  return shape.baseUrl;
}
