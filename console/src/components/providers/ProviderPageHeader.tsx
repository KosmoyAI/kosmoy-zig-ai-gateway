import { ResourceHeader, type ResourceTab } from "@/components/ui/ResourceHeader";

export type ProviderSubPage = "details" | "edit";

export type ProviderPageHeaderProps = {
  providerId: string;
  active: ProviderSubPage;
  /** Provider display name (from the detail query); falls back to the id while loading. */
  name?: string;
};

/**
 * Shared header for the two per-provider pages (`/providers/[providerId]` and
 * `/providers/[providerId]/edit`). Built on the `ResourceHeader` grammar
 * (`← Providers / name / Details|Edit tabs`) so provider pages read exactly
 * like the other resource pages.
 */
export function ProviderPageHeader({ providerId, active, name }: ProviderPageHeaderProps) {
  const encoded = encodeURIComponent(providerId);
  const tabs: ResourceTab[] = [
    { key: "details", label: "Details", href: `/providers/${encoded}` },
    { key: "edit", label: "Edit", href: `/providers/${encoded}/edit` },
  ];
  return (
    <ResourceHeader
      collectionLabel="Providers"
      collectionHref="/providers"
      name={name ?? providerId}
      tabs={tabs}
      activeTab={active}
    />
  );
}
