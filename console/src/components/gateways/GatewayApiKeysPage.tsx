"use client";

import { useState } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { errorText } from "@/lib/api/errors";
import type * as Api from "@/lib/api/generated";
import { credentialsCreateApiV1VirtualGatewaysGatewayIdCredentialsPostMutation, credentialsRevokeApiV1VirtualGatewaysGatewayIdCredentialsCredentialIdDeleteMutation, gatewaysGetApiV1VirtualGatewaysGatewayIdGetOptions, gatewaysGetApiV1VirtualGatewaysGatewayIdGetQueryKey } from "@/lib/api/generated/@tanstack/react-query.gen";
import { Button } from "@/components/ui/Button";
import { EmptyState } from "@/components/ui/EmptyState";
import { ConfirmDialog } from "@/components/ui/ConfirmDialog";
import { CopyButton } from "@/components/ui/CopyButton";
import { Dialog } from "@/components/ui/Dialog";
import { Field, Input } from "@/components/ui/Field";
import { StageSection } from "@/components/ui/StageSection";
import { SummaryPanel, type SummaryItem } from "@/components/ui/SummaryPanel";
import { GatewayPageHeader } from "@/components/gateways/GatewayPageHeader";
import { LIMITS } from "@/lib/api/limits";

type CredentialListItem = Api.CredentialRead;

export type GatewayApiKeysPageProps = {
  gatewayId: string;
};

/**
 * `/gateways/[gatewayId]/api-keys` — the credentials surface for a gateway:
 * existing API keys (label, revoke via ConfirmDialog) and a "Create API key"
 * action that opens a focused dialog. The minted `api_key` is shown exactly
 * once inside that dialog in a prominent copy-now block, held only in local
 * component state (the create mutation is reset and never cached), never
 * persisted, never re-fetched or fabricated, and discarded when the dialog
 * closes. The gateway's name/model/MCP configuration lives on the Edit page —
 * nothing here changes binding or name.
 */
export function GatewayApiKeysPage({ gatewayId }: GatewayApiKeysPageProps) {
  const queryClient = useQueryClient();
  const detailQuery = useQuery(gatewaysGetApiV1VirtualGatewaysGatewayIdGetOptions({ path: { gateway_id: gatewayId } }));
  // The minted secret must not outlive the dialog: with gcTime 0 the mutation
  // leaves the MutationCache as soon as it is reset (on close) or unmounted.
  const createCredentialMutation = useMutation({
    ...credentialsCreateApiV1VirtualGatewaysGatewayIdCredentialsPostMutation(),
    gcTime: 0,
  });
  const revokeCredential = useMutation(credentialsRevokeApiV1VirtualGatewaysGatewayIdCredentialsCredentialIdDeleteMutation());
  const detail = detailQuery.data;
  const error = detailQuery.error ? errorText(detailQuery.error, "load failed") : null;
  const loading = detailQuery.isPending;

  // Create-key dialog.
  const [createOpen, setCreateOpen] = useState(false);
  const [credName, setCredName] = useState("");
  const [creatingCred, setCreatingCred] = useState(false);
  const [credError, setCredError] = useState<string | null>(null);
  const [issuedKey, setIssuedKey] = useState<{ name: string; api_key: string } | null>(null);

  // Revoke confirmation.
  const [revokeTarget, setRevokeTarget] = useState<CredentialListItem | null>(null);
  const [revoking, setRevoking] = useState(false);
  const [revokeError, setRevokeError] = useState<string | null>(null);

  async function createCredential() {
    const credentialName = credName.trim();
    if (!credentialName) return;
    setCreatingCred(true);
    setCredError(null);
    try {
      const result = await createCredentialMutation.mutateAsync({
        path: { gateway_id: gatewayId },
        body: { label: credentialName },
      });
      if (result) setIssuedKey({ name: result.label, api_key: result.token });
      setCredName("");
      await queryClient.invalidateQueries({ queryKey: gatewaysGetApiV1VirtualGatewaysGatewayIdGetQueryKey({ path: { gateway_id: gatewayId } }) });
    } catch (err) {
      setCredError(errorText(err, "credential creation failed"));
    } finally {
      setCreatingCred(false);
    }
  }

  function openCreate() {
    setCredName("");
    setCredError(null);
    setIssuedKey(null);
    setCreateOpen(true);
  }

  function closeCreate() {
    if (creatingCred) return;
    setCreateOpen(false);
    setIssuedKey(null);
    setCredError(null);
    createCredentialMutation.reset();
  }

  async function confirmRevoke() {
    if (!revokeTarget) return;
    setRevoking(true);
    setRevokeError(null);
    try {
      await revokeCredential.mutateAsync({ path: { gateway_id: gatewayId, credential_id: revokeTarget.id } });
      setRevokeTarget(null);
      await queryClient.invalidateQueries({ queryKey: gatewaysGetApiV1VirtualGatewaysGatewayIdGetQueryKey({ path: { gateway_id: gatewayId } }) });
    } catch (err) {
      setRevokeError(errorText(err, "revoke failed"));
    } finally {
      setRevoking(false);
    }
  }

  function buildSummary() {
    if (!detail) return null;
    const items: SummaryItem[] = [
      { label: "credentials", value: String(detail.credentials.length), mono: true },
    ];
    return (
      <SummaryPanel title="API keys" items={items}>
        <p className="font-mono text-[11px] leading-relaxed text-tertiary">
          a new key is shown exactly once — copy it before closing the dialog
        </p>
      </SummaryPanel>
    );
  }

  return (
    <div className="mx-auto flex max-w-6xl flex-col gap-8">
      <GatewayPageHeader gatewayId={gatewayId} active="api-keys" name={detail?.name} />

      {loading && !detail ? (
        <p className="font-mono text-sm text-tertiary">$ loading gateway…</p>
      ) : error && !detail ? (
        <div className="flex flex-col gap-3">
          <p className="font-mono text-sm text-status-error">$ {error}</p>
          <div>
            <Button variant="secondary" onClick={() => void detailQuery.refetch()}>
              retry
            </Button>
          </div>
        </div>
      ) : detail ? (
        <div className="grid gap-8 lg:grid-cols-[minmax(0,1fr)_280px]">
          <div className="flex min-w-0 flex-col gap-10">
            {error ? <p className="font-mono text-xs text-status-error">$ {error}</p> : null}

            <StageSection
              number="01"
              title="API keys"
              description="Credentialed keys minted for this gateway. The secret value is never stored by the control plane after creation."
            >
              {detail.credentials.length === 0 ? (
                <EmptyState title="no credentials" hint="Mint an API key from this page; the secret value is shown exactly once." icon="key" />
              ) : (
                <ul className="flex max-w-md flex-col divide-y divide-subtle/60">
                  {detail.credentials.map((credential) => (
                    <li key={credential.id} className="flex items-center justify-between gap-2 py-1.5">
                      <span className="truncate font-mono text-xs text-primary">{credential.label}</span>
                      <Button
                        variant="ghost"
                        size="sm"
                        onClick={() => {
                          setRevokeError(null);
                          setRevokeTarget(credential);
                        }}
                        disabled={revoking}
                      >
                        revoke
                      </Button>
                    </li>
                  ))}
                </ul>
              )}
            </StageSection>

            <StageSection
              number="02"
              title="Create API key"
              description="Mint a new key for this gateway. The secret is returned exactly once, inside the dialog."
            >
              <div>
                <Button variant="primary" size="sm" onClick={openCreate}>
                  Create API key
                </Button>
              </div>
            </StageSection>
          </div>

          <aside className="lg:sticky lg:top-20 lg:self-start">{buildSummary()}</aside>
        </div>
      ) : null}

      {createOpen ? (
        <Dialog
          title={issuedKey ? "API key created" : "Create API key"}
          onClose={closeCreate}
          busy={creatingCred}
          widthClassName="w-[min(480px,90vw)]"
        >
          {issuedKey ? (
            <div className="flex flex-col gap-4">
              <div className="flex flex-col gap-3 rounded-md border border-visible bg-surface-2 p-3">
                <p className="text-sm font-semibold tracking-tight text-primary">Copy this API key now</p>
                <p className="break-all rounded-sm border border-subtle bg-background p-2.5 font-mono text-sm text-primary">
                  {issuedKey.api_key}
                </p>
                <p className="font-mono text-[11px] leading-relaxed text-status-warn">! shown once — cannot be recovered</p>
              </div>
              <div className="flex flex-wrap items-center gap-2">
                <CopyButton value={issuedKey.api_key} label="Copy" copiedLabel="✓ copied" />
                <Button variant="secondary" size="sm" onClick={closeCreate}>
                  I copied it
                </Button>
              </div>
            </div>
          ) : (
            <div className="flex flex-col gap-3">
              <Field label="Credential name" htmlFor="credential-name">
                <Input
                  id="credential-name"
                  value={credName}
                  onChange={(event) => setCredName(event.target.value)}
                  placeholder="e.g. production-client"
                  maxLength={LIMITS.gatewayCredentialName}
                  className="font-mono"
                />
              </Field>
              {credError ? <p className="font-mono text-xs text-status-error">$ {credError}</p> : null}
              <div className="flex items-center justify-end gap-2">
                <Button variant="ghost" size="sm" onClick={closeCreate} disabled={creatingCred}>
                  Cancel
                </Button>
                <Button
                  variant="primary"
                  size="sm"
                  onClick={() => void createCredential()}
                  disabled={creatingCred || credName.trim().length === 0}
                >
                  {creatingCred ? "issuing…" : "Create API key"}
                </Button>
              </div>
            </div>
          )}
        </Dialog>
      ) : null}

      {revokeTarget ? (
        <ConfirmDialog
          title="Revoke credential?"
          consequence="Requests using this credential will immediately fail authentication."
          confirmLabel="Revoke"
          busy={revoking}
          error={revokeError}
          onConfirm={() => void confirmRevoke()}
          onCancel={() => {
            setRevokeTarget(null);
            setRevokeError(null);
          }}
        />
      ) : null}
    </div>
  );
}
