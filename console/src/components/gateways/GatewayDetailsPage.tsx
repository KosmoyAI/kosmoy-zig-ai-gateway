"use client";

import { useQuery } from "@tanstack/react-query";
import Link from "next/link";
import { errorText } from "@/lib/api/errors";
import { gatewaysGetApiV1VirtualGatewaysGatewayIdGetOptions, mcpsListApiV1McpServersGetOptions, modelsListApiV1ModelsGetOptions } from "@/lib/api/generated/@tanstack/react-query.gen";
import { Button } from "@/components/ui/Button";
import { EmptyState } from "@/components/ui/EmptyState";
import { Metric } from "@/components/ui/Metric";
import { StageSection } from "@/components/ui/StageSection";
import { Status } from "@/components/ui/Status";
import { Table, type TableColumn } from "@/components/ui/Table";
import { GatewayPageHeader } from "@/components/gateways/GatewayPageHeader";
import { cn } from "@/lib/cn";

type AssetState = "enabled" | "disabled" | "missing";

type BoundAsset = {
  id: string;
  name: string;
  state: AssetState;
};

export type GatewayDetailsPageProps = {
  gatewayId: string;
};

/**
 * `/gateways/[gatewayId]` — read-only gateway Details: what models/MCP
 * servers are bound (both lists are filtered by this gateway on the server)
 * and how many API keys it has. There are no editable form controls on this
 * page and no duplicate actions card — the Details/Edit/API Keys sub-nav in
 * the header is the way to modify it. Bound assets are honest about the
 * catalog: a model/MCP that is no longer enabled (or missing entirely) is
 * visually muted and labeled, never presented as healthy.
 */
export function GatewayDetailsPage({ gatewayId }: GatewayDetailsPageProps) {
  const detailQuery = useQuery(gatewaysGetApiV1VirtualGatewaysGatewayIdGetOptions({ path: { gateway_id: gatewayId } }));
  const modelsQuery = useQuery(modelsListApiV1ModelsGetOptions({ query: { gateway_id: gatewayId, page: 1, per_page: 100 } }));
  const mcpsQuery = useQuery(mcpsListApiV1McpServersGetOptions({ query: { gateway_id: gatewayId, page: 1, per_page: 100 } }));
  const detail = detailQuery.data;
  const models = modelsQuery.data?.data ?? [];
  const mcps = mcpsQuery.data?.data ?? [];
  const error = detailQuery.error ? errorText(detailQuery.error, "load failed") : null;
  const modelsError = modelsQuery.error ? errorText(modelsQuery.error, "models load failed") : null;
  const mcpsError = mcpsQuery.error ? errorText(mcpsQuery.error, "mcp servers load failed") : null;
  const loading = detailQuery.isPending;

  function boundModels(): BoundAsset[] {
    return (detail?.model_ids ?? []).map((id) => {
      const model = models.find((candidate) => candidate.id === id);
      return {
        id,
        name: model?.name ?? id,
        state: model === undefined ? "missing" : model.active ? "enabled" : "disabled",
      };
    });
  }

  function boundMcps(): BoundAsset[] {
    return (detail?.mcp_server_ids ?? []).map((id) => {
      const server = mcps.find((candidate) => candidate.id === id);
      return {
        id,
        name: server?.name ?? id,
        state: server === undefined ? "missing" : server.active ? "enabled" : "disabled",
      };
    });
  }

  const modelColumns: TableColumn<BoundAsset>[] = [
    {
      key: "model",
      header: "Model",
      render: (asset) => (
        <span className={cn("font-mono text-xs", asset.state !== "enabled" ? "text-disabled" : "text-primary")}>
          {asset.name}
        </span>
      ),
    },
    {
      key: "status",
      header: "Status",
      align: "right",
      render: (asset) => <BoundAssetStatus asset={asset} />,
    },
  ];

  const mcpColumns: TableColumn<BoundAsset>[] = [
    {
      key: "server",
      header: "Server",
      render: (asset) => (
        <span className={cn("font-mono text-xs", asset.state !== "enabled" ? "text-disabled" : "text-primary")}>
          {asset.name}
        </span>
      ),
    },
    {
      key: "status",
      header: "Status",
      align: "right",
      render: (asset) => <BoundAssetStatus asset={asset} />,
    },
  ];

  return (
    <div className="mx-auto flex max-w-6xl flex-col gap-8">
      <GatewayPageHeader gatewayId={gatewayId} active="details" name={detail?.name} />

      {loading && !detail ? (
        <p className="font-mono text-sm text-tertiary">$ loading gateway…</p>
      ) : error && !detail ? (
        <div className="flex flex-col gap-3">
          <p className="font-mono text-sm text-status-error">$ {error}</p>
          <div>
            <Link href="/gateways">
              <Button variant="secondary">back to gateways</Button>
            </Link>
          </div>
        </div>
      ) : detail ? (
        <div className="flex min-w-0 flex-col gap-10">
          {error ? <p className="font-mono text-xs text-status-error">$ {error}</p> : null}

          <div className="flex flex-wrap gap-x-10 gap-y-4 border-b border-subtle pb-5">
            <Metric label="Models" value={detail.model_ids?.length ?? 0} />
            <Metric label="API keys" value={detail.credentials.length} />
          </div>

          <StageSection number="01" title="Model binding" description="Models bound to this gateway.">
            {modelsError ? <p className="font-mono text-xs text-status-error">$ {modelsError}</p> : null}
            <Table
              columns={modelColumns}
              rows={boundModels()}
              rowKey={(asset) => asset.id}
              empty={<EmptyState title="no models bound" hint="Bind a model from the gateway Edit page." icon="model" />}
            />
          </StageSection>

          <StageSection number="02" title="MCP binding" description="MCP servers bound to this gateway.">
            {mcpsError ? <p className="font-mono text-xs text-status-error">$ {mcpsError}</p> : null}
            <Table
              columns={mcpColumns}
              rows={boundMcps()}
              rowKey={(asset) => asset.id}
              empty={<EmptyState title="no mcp servers bound" hint="Bind an MCP server from the gateway Edit page." icon="mcp" />}
            />
          </StageSection>
        </div>
      ) : null}
    </div>
  );
}

/**
 * Bound-asset status. A bound asset that is disabled in the catalog is labeled
 * `○ disabled — not in the enabled catalog`; a bound id that no longer exists
 * in the catalog is `× not in the catalog` — disabled resources are never
 * presented as healthy.
 */
function BoundAssetStatus({ asset }: { asset: BoundAsset }) {
  if (asset.state === "enabled") {
    return <Status variant="healthy" label="enabled" />;
  }
  if (asset.state === "disabled") {
    return <Status variant="disabled" label="disabled — not in the enabled catalog" />;
  }
  return <Status variant="failed" label="not in the catalog" />;
}
