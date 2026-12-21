import type * as Api from "@/lib/api/generated";

type Provider = Api.ProviderRead;

/**
 * The provider dialect taxonomy, derived from the generated `ProviderRead`
 * kind union. A new provider kind in the control-plane OpenAPI changes this
 * literal union; every UI-only registry below is checked against it with
 * `satisfies Record<ProviderKind, ...>`, so a missing kind fails TypeScript.
 */
export type ProviderKind = Provider["kind"];

export type ProviderMetadata = {
  /** Human label shown in selects, tables and headers. */
  label: string;
  /** The config field group the kind's form shows. */
  fields: "endpoint" | "azure";
  /** Hint for the endpoint / azure group. */
  hint: string;
};

/**
 * UI-only provider metadata (labels/order/hints). Machine-enforced bounds and
 * wire types come from the generated SDK DTOs and `LIMITS`;
 * this registry owns only what the gateway does not: human presentation.
 */
export const PROVIDER_METADATA = {
  openai: {
    label: "OpenAI",
    fields: "endpoint",
    hint: "absolute HTTP(S) origin/path; the chat path is appended at build time",
  },
  openai_compatible: {
    label: "OpenAI Compatible",
    fields: "endpoint",
    hint: "absolute HTTP(S) origin/path; the chat path is appended at build time",
  },
  anthropic_compatible: {
    label: "Anthropic Compatible",
    fields: "endpoint",
    hint: "absolute HTTP(S) origin/path; the messages path is appended at build time",
  },
  azure_openai: {
    label: "Azure OpenAI",
    fields: "azure",
    hint: "the endpoint is derived from the resource name and deployment",
  },
} as const satisfies Record<ProviderKind, ProviderMetadata>;

/** Ordered provider kinds for selects (presentation order, not wire order). */
export const PROVIDER_KIND_ORDER = Object.keys(PROVIDER_METADATA) as ProviderKind[];

export function providerMetadata(kind: ProviderKind): ProviderMetadata {
  return PROVIDER_METADATA[kind];
}
