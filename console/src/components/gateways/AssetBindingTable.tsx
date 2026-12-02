"use client";

import type { ReactNode } from "react";
import { cn } from "@/lib/cn";
import { DropdownMenu } from "@/components/ui/DropdownMenu";
import { Icon } from "@/components/ui/Icon";

export type BindingAssetState = "enabled" | "disabled" | "missing";

export type BindingAsset = {
  id: string;
  name: string;
  state: BindingAssetState;
};

/**
 * Editable asset-binding table (gateway model/MCP binding): bound assets
 * render as rows (name + remove action) instead of a tag/chip pile, with an
 * "add…" dropdown above. Bound assets that are no longer in the enabled
 * catalog render muted and un-removable (they cannot be re-saved) — excluded
 * from the payload by the caller — and are never presented as healthy.
 */
export type AssetBindingTableProps = {
  heading: string;
  /** Accessible label for the add menu, e.g. "add model". */
  addLabel: string;
  /** Add-menu placeholder, e.g. "Add model…". */
  addPlaceholder: string;
  /** Enabled catalog entries not yet bound (what the add menu offers). */
  addOptions: { value: string; label: string }[];
  bound: BindingAsset[];
  onAdd: (value: string) => void;
  onRemove: (value: string) => void;
  disabled?: boolean;
  /** Empty-state content shown when nothing is bound. */
  emptyMessage: ReactNode;
  /** Shown when the catalog has no enabled entries (add menu unavailable). */
  emptyCatalogMessage: string;
};

export function AssetBindingTable({
  heading,
  addLabel,
  addPlaceholder,
  addOptions,
  bound,
  onAdd,
  onRemove,
  disabled,
  emptyMessage,
  emptyCatalogMessage,
}: AssetBindingTableProps) {
  const canAdd = addOptions.length > 0;
  return (
    <div className="flex flex-col gap-1.5">
      <div className="flex min-h-7 items-center justify-between gap-3">
        <h3 className="text-xs font-medium text-tertiary">{heading}</h3>
        {canAdd ? (
          <DropdownMenu
            label={addLabel}
            placeholder={addPlaceholder}
            options={addOptions}
            onChange={onAdd}
            disabled={disabled}
          />
        ) : (
          <span className="font-mono text-[10px] text-tertiary">{emptyCatalogMessage}</span>
        )}
      </div>

      {bound.length === 0 ? (
        <div className="rounded-md border border-subtle px-3">{emptyMessage}</div>
      ) : (
        <div className="overflow-hidden rounded-md border border-subtle">
          <table className="w-full border-collapse text-sm">
            <tbody>
              {bound.map((asset) => {
                const muted = asset.state !== "enabled";
                return (
                  <tr key={asset.id} className="border-t border-hairline first:border-t-0">
                    <td
                      className={cn(
                        "px-3 py-2 font-mono text-xs",
                        muted ? "text-disabled" : "text-primary",
                      )}
                    >
                      {asset.name}
                    </td>
                    <td className="px-3 py-2 text-right">
                      {asset.state === "disabled" ? (
                        <span className="font-mono text-[10px] text-tertiary">
                          ○ disabled — not in the enabled catalog
                        </span>
                      ) : asset.state === "missing" ? (
                        <span className="font-mono text-[10px] text-tertiary">× not in the catalog</span>
                      ) : (
                        <button
                          type="button"
                          aria-label={`remove ${asset.name}`}
                          disabled={disabled}
                          onClick={() => onRemove(asset.id)}
                          className="inline-flex items-center justify-center rounded-sm p-1 text-tertiary transition-colors duration-100 hover:text-primary disabled:opacity-50"
                        >
                          <Icon name="close" size={13} />
                        </button>
                      )}
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>
      )}
    </div>
  );
}
