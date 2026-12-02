"use client";

import { useEffect, useState } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import Link from "next/link";
import { errorText } from "@/lib/api/errors";
import type * as Api from "@/lib/api/generated";
import { gatewaysGetApiV1VirtualGatewaysGatewayIdGetOptions, gatewaysGetApiV1VirtualGatewaysGatewayIdGetQueryKey, gatewaysPatchApiV1VirtualGatewaysGatewayIdPatchMutation, mcpsListApiV1McpServersGetOptions, modelsListApiV1ModelsGetOptions } from "@/lib/api/generated/@tanstack/react-query.gen";
import { Button } from "@/components/ui/Button";
import { EmptyState } from "@/components/ui/EmptyState";
import { Field, Input } from "@/components/ui/Field";
import { StageSection } from "@/components/ui/StageSection";
import { SummaryPanel, type SummaryItem } from "@/components/ui/SummaryPanel";
import { AssetBindingTable, type BindingAsset } from "@/components/gateways/AssetBindingTable";
import { GatewayPageHeader } from "@/components/gateways/GatewayPageHeader";
import { LIMITS } from "@/lib/api/limits";

type GatewayUpdateInput = Api.GatewayPatch;

export type GatewayEditPageProps = {
  gatewayId: string;
};

/**
 * `/gateways/[gatewayId]/edit` — the focused gateway configuration surface:
 * name + model/MCP binding, one true-PATCH `GatewayUpdateInput` (the
 * name is sent only when it changed and the asset arrays always carry the
 * current enabled binding, so an explicit empty array still replaces a set and
 * a name-only save preserves both bindings). Each binding renders as an
 * editable table (bound assets as rows with an add menu and a remove action,
 * not a chip pile). Bound assets that are no longer in the enabled catalog
 * render as muted un-removable rows (data honesty — they cannot be re-saved)
 * and are excluded from the payload. A sticky right-hand summary/actions panel
 * (desktop) shows the resulting configuration with Save changes / Cancel and
 * stacks naturally on narrow widths. Credentials/API-key management lives on
 * `/api-keys`, never here.
 */
export function GatewayEditPage({ gatewayId }: GatewayEditPageProps) {
  const queryClient = useQueryClient();
  const detailQuery = useQuery(gatewaysGetApiV1VirtualGatewaysGatewayIdGetOptions({ path: { gateway_id: gatewayId } }));
  const modelsQuery = useQuery(modelsListApiV1ModelsGetOptions({ query: { page: 1, per_page: 100 } }));
  const mcpsQuery = useQuery(mcpsListApiV1McpServersGetOptions({ query: { page: 1, per_page: 100 } }));
  const patchGateway = useMutation(gatewaysPatchApiV1VirtualGatewaysGatewayIdPatchMutation());
  const detail = detailQuery.data;
  const models = modelsQuery.data?.data ?? [];
  const mcps = mcpsQuery.data?.data ?? [];
  const error = detailQuery.error ? errorText(detailQuery.error, "load failed") : null;
  const modelsError = modelsQuery.error ? errorText(modelsQuery.error, "models load failed") : null;
  const mcpsError = mcpsQuery.error ? errorText(mcpsQuery.error, "mcp servers load failed") : null;
  const loading = detailQuery.isPending;

  const [name, setName] = useState("");
  const [checked, setChecked] = useState<Set<string>>(new Set());
  const [boundMcps, setBoundMcps] = useState<Set<string>>(new Set());
  const [editing, setEditing] = useState(false);
  const [editError, setEditError] = useState<string | null>(null);
  const [editSaved, setEditSaved] = useState(false);

  useEffect(() => {
    if (!detail) return;
    // Query data is the authoritative reset point after load and invalidation.
    // eslint-disable-next-line react-hooks/set-state-in-effect
    setName(detail.name);
    setChecked(new Set(detail.model_ids));
    setBoundMcps(new Set(detail.mcp_server_ids));
  }, [detail]);

  async function saveGateway() {
    const enabledCatalogNames = new Set((models ?? []).filter((model) => model.active).map((model) => model.id));
    const enabledMcpNames = new Set((mcps ?? []).filter((server) => server.active).map((server) => server.id));
    const payload: GatewayUpdateInput = {
      name: name || detail?.name || "gateway",
      active: detail?.active ?? true,
      model_ids: Array.from(checked).filter((id) => enabledCatalogNames.has(id)),
      mcp_server_ids: Array.from(boundMcps).filter((id) => enabledMcpNames.has(id)),
    };
    // True PATCH: the name is sent only when it changed; the asset
    // arrays always carry the current enabled binding (explicit arrays
    // replace the stored sets, so a name-only save preserves both).
    setEditing(true);
    setEditError(null);
    setEditSaved(false);
    try {
      await patchGateway.mutateAsync({
        path: { gateway_id: gatewayId },
        body: payload,
      });
      setEditSaved(true);
      await queryClient.invalidateQueries({ queryKey: gatewaysGetApiV1VirtualGatewaysGatewayIdGetQueryKey({ path: { gateway_id: gatewayId } }) });
    } catch (err) {
      setEditError(errorText(err, "save failed"));
    } finally {
      setEditing(false);
    }
  }

  const enabledCatalog = (models ?? []).filter((model) => model.active);
  const enabledMcpServers = (mcps ?? []).filter((server) => server.active);

  function boundModelAssets(): BindingAsset[] {
    return Array.from(checked).map((id) => {
      const model = models?.find((candidate) => candidate.id === id);
      return {
        id,
        name: model?.name ?? id,
        state: model === undefined ? "missing" : model.active ? "enabled" : "disabled",
      };
    });
  }

  function boundMcpAssets(): BindingAsset[] {
    return Array.from(boundMcps).map((id) => {
      const server = mcps?.find((candidate) => candidate.id === id);
      return {
        id,
        name: server?.name ?? id,
        state: server === undefined ? "missing" : server.active ? "enabled" : "disabled",
      };
    });
  }

  function buildSummary() {
    if (!detail) return null;
    const dirty =
      name !== detail.name ||
      checked.size !== (detail.model_ids?.length ?? 0) ||
      boundMcps.size !== (detail.mcp_server_ids?.length ?? 0) ||
      (detail.model_ids ?? []).some((id) => !checked.has(id)) ||
      (detail.mcp_server_ids ?? []).some((id) => !boundMcps.has(id));
    const items: SummaryItem[] = [
      { label: "name", value: name || "—" },
      { label: "models", value: String(checked.size), mono: true },
      { label: "mcp servers", value: String(boundMcps.size), mono: true },
    ];
    return (
      <SummaryPanel title="Configuration" items={items}>
        {dirty ? <p className="font-mono text-[11px] leading-relaxed text-status-warn">! unsaved changes</p> : null}
        <div className="flex flex-col gap-2">
          <Button
            variant="primary"
            size="sm"
            onClick={() => void saveGateway()}
            disabled={editing || name.trim().length === 0}
            className="w-full"
          >
            {editing ? "saving…" : "Save changes"}
          </Button>
          <Link href={`/gateways/${encodeURIComponent(gatewayId)}`} className="w-full">
            <Button variant="ghost" size="sm" className="w-full">
              Cancel
            </Button>
          </Link>
        </div>
      </SummaryPanel>
    );
  }

  return (
    <div className="mx-auto flex max-w-6xl flex-col gap-8">
      <GatewayPageHeader gatewayId={gatewayId} active="edit" name={detail?.name} />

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
        <div className="grid gap-8 lg:grid-cols-[minmax(0,1fr)_280px]">
          <div className="flex min-w-0 flex-col gap-10">
            {error ? <p className="font-mono text-xs text-status-error">$ {error}</p> : null}

            <StageSection
              number="01"
              title="Configuration"
              description="Name and the model/MCP assets bound to this gateway. Saved together in a single update."
            >
              {modelsError ? <p className="font-mono text-xs text-status-error">$ {modelsError}</p> : null}
              {mcpsError ? <p className="font-mono text-xs text-status-error">$ {mcpsError}</p> : null}
              <div className="flex max-w-lg flex-col gap-3">
                <Field label="Name" htmlFor="gateway-name">
                  <Input
                    id="gateway-name"
                    value={name}
                    onChange={(event) => setName(event.target.value)}
                    maxLength={LIMITS.gatewayName}
                  />
                </Field>

                <div className="flex flex-col gap-3">
                  <AssetBindingTable
                    heading="Model binding"
                    addLabel="add model"
                    addPlaceholder="Add model…"
                    addOptions={enabledCatalog
                      .filter((model) => !checked.has(model.id))
                      .map((model) => ({ value: model.id, label: model.name }))}
                    bound={boundModelAssets()}
                    onAdd={(modelId) =>
                      setChecked((previous) => {
                        const next = new Set(previous);
                        next.add(modelId);
                        return next;
                      })
                    }
                    onRemove={(modelId) =>
                      setChecked((previous) => {
                        const next = new Set(previous);
                        next.delete(modelId);
                        return next;
                      })
                    }
                    disabled={editing}
                    emptyMessage={<EmptyState title="no models bound" icon="model" />}
                    emptyCatalogMessage={
                      enabledCatalog.length === 0 ? "no enabled models in the catalog" : "all enabled models bound"
                    }
                  />

                  <AssetBindingTable
                    heading="MCP binding"
                    addLabel="add mcp"
                    addPlaceholder="Add MCP…"
                    addOptions={enabledMcpServers
                      .filter((server) => !boundMcps.has(server.id))
                      .map((server) => ({ value: server.id, label: server.name }))}
                    bound={boundMcpAssets()}
                    onAdd={(mcpId) =>
                      setBoundMcps((previous) => {
                        const next = new Set(previous);
                        next.add(mcpId);
                        return next;
                      })
                    }
                    onRemove={(mcpId) =>
                      setBoundMcps((previous) => {
                        const next = new Set(previous);
                        next.delete(mcpId);
                        return next;
                      })
                    }
                    disabled={editing}
                    emptyMessage={<EmptyState title="no mcp servers bound" icon="mcp" />}
                    emptyCatalogMessage={
                      enabledMcpServers.length === 0 ? "no enabled mcp servers in the catalog" : "all enabled mcp servers bound"
                    }
                  />
                </div>

                {editError ? <p className="font-mono text-xs text-status-error">$ {editError}</p> : null}
                {editSaved ? <p className="font-mono text-xs text-tertiary">$ saved</p> : null}
              </div>
            </StageSection>
          </div>

          <aside className="lg:sticky lg:top-20 lg:self-start">{buildSummary()}</aside>
        </div>
      ) : null}
    </div>
  );
}
