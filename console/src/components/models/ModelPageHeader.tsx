import { ResourceHeader, type ResourceTab } from "@/components/ui/ResourceHeader";

export type ModelSubPage = "details" | "edit" | "pricing";

export type ModelPageHeaderProps = {
  modelId: string;
  /** Which of the three per-model pages is current (renders the active nav link). */
  active: ModelSubPage;
  /** Model display name (from the detail query); falls back to the id while loading. */
  name?: string;
};

/**
 * Shared header for the per-model pages (`/models/[modelId]`,
 * `/models/[modelId]/edit` and `/models/[modelId]/pricing`). Built on the
 * shared `ResourceHeader` grammar (`← Models / model name / Details|Edit|
 * Pricing tabs`) so model pages read like every other resource page.
 */
export function ModelPageHeader({ modelId, active, name }: ModelPageHeaderProps) {
  const encoded = encodeURIComponent(modelId);
  const tabs: ResourceTab[] = [
    { key: "details", label: "Details", href: `/models/${encoded}` },
    { key: "edit", label: "Edit", href: `/models/${encoded}/edit` },
    { key: "pricing", label: "Pricing", href: `/models/${encoded}/pricing` },
  ];
  return (
    <ResourceHeader
      collectionLabel="Models"
      collectionHref="/models"
      name={name ?? modelId}
      tabs={tabs}
      activeTab={active}
    />
  );
}
