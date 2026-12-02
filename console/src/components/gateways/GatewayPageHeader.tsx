import { ResourceHeader, type ResourceTab } from "@/components/ui/ResourceHeader";

export type GatewaySubPage = "details" | "edit" | "api-keys";

export type GatewayPageHeaderProps = {
  gatewayId: string;
  active: GatewaySubPage;
  /** Gateway display name (from the detail query); falls back to the id while loading. */
  name?: string;
};

/**
 * Shared header for the three per-gateway pages. Built on the shared
 * `ResourceHeader` grammar (`← Virtual Gateways / name / tabs`) so gateway
 * pages read exactly like every other resource page. The name prop comes from
 * each page's detail query — the header never fetches on its own.
 */
export function GatewayPageHeader({ gatewayId, active, name }: GatewayPageHeaderProps) {
  const encoded = encodeURIComponent(gatewayId);
  const tabs: ResourceTab[] = [
    { key: "details", label: "Details", href: `/gateways/${encoded}` },
    { key: "edit", label: "Edit", href: `/gateways/${encoded}/edit` },
    { key: "api-keys", label: "API Keys", href: `/gateways/${encoded}/api-keys` },
  ];
  return (
    <ResourceHeader
      collectionLabel="Virtual Gateways"
      collectionHref="/gateways"
      name={name ?? gatewayId}
      tabs={tabs}
      activeTab={active}
    />
  );
}
