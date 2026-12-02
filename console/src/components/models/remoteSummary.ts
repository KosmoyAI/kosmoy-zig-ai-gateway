import type { ModelRemoteRead } from "@/lib/api/generated";

export function remoteSummary(remotes: ModelRemoteRead[], field: "provider_account_id" | "upstream_model") {
  const ordered = [...remotes].sort((a, b) => a.position - b.position || a.id.localeCompare(b.id));
  if (ordered.length === 0) return "none";
  const suffix = ordered.length > 1 ? ` +${ordered.length - 1}` : "";
  return `${ordered[0][field]}${suffix}`;
}

/**
 * First-remote summary with the provider account resolved to its display name
 * (the raw `provider_account_id` is a UUID — never user-facing). The resolver
 * should fall back to the id for an account that is no longer in the catalog.
 */
export function remoteSummaryResolved(
  remotes: ModelRemoteRead[],
  resolve: (providerAccountId: string) => string,
) {
  const ordered = [...remotes].sort((a, b) => a.position - b.position || a.id.localeCompare(b.id));
  if (ordered.length === 0) return "none";
  const suffix = ordered.length > 1 ? ` +${ordered.length - 1}` : "";
  return `${resolve(ordered[0].provider_account_id)}${suffix}`;
}
