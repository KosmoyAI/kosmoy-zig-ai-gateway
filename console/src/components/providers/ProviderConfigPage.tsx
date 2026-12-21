"use client";

import { useState } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { useRouter } from "next/navigation";
import { errorText } from "@/lib/api/errors";
import { providersGetApiV1ProvidersProviderIdGetOptions, providersGetApiV1ProvidersProviderIdGetQueryKey, providersPatchApiV1ProvidersProviderIdPatchMutation } from "@/lib/api/generated/@tanstack/react-query.gen";
import { Button } from "@/components/ui/Button";
import { ProviderPageHeader } from "@/components/providers/ProviderPageHeader";
import { ProviderForm, type ProviderPayload } from "@/components/providers/ProviderForm";

export type ProviderConfigPageProps = {
  providerId: string;
};

/**
 * `/providers/[providerId]/edit` — the focused provider configuration surface
 * (true PATCH: the api_key is write-only and preserved when the field
 * is left empty; an explicit `{mode:"replace", value}` action replaces it).
 * The read-only identity/credential state lives on the Details page
 * (`/providers/[providerId]`), reachable from the Details/Edit tabs. The form
 * is remounted via `key` after a successful save so its mount-only useState
 * initializers re-prefill from the refetched provider.
 */
export function ProviderConfigPage({ providerId }: ProviderConfigPageProps) {
  const router = useRouter();
  const queryClient = useQueryClient();
  const providerQuery = useQuery(providersGetApiV1ProvidersProviderIdGetOptions({ path: { provider_id: providerId } }));
  const patchProvider = useMutation(providersPatchApiV1ProvidersProviderIdPatchMutation());
  const provider = providerQuery.data;
  const [mutationError, setMutationError] = useState<string | null>(null);
  const error = mutationError ?? (providerQuery.error ? errorText(providerQuery.error, "load failed") : null);
  const loading = providerQuery.isPending;

  const [busy, setBusy] = useState(false);
  const [saved, setSaved] = useState(false);
  const [savedNonce, setSavedNonce] = useState(0);

  async function submitProvider(payload: ProviderPayload) {
    if (!provider) return;
    setBusy(true);
    setMutationError(null);
    try {
      await patchProvider.mutateAsync({
        path: { provider_id: provider.id },
        body: payload,
      });
      await queryClient.invalidateQueries({ queryKey: providersGetApiV1ProvidersProviderIdGetQueryKey({ path: { provider_id: providerId } }) });
      // Remount the form against the fresh row: its useState initializers run
      // only on mount, so a new key re-prefills the non-secret fields.
      setSavedNonce((nonce) => nonce + 1);
      setSaved(true);
    } catch (err) {
      setMutationError(errorText(err, "provider operation failed"));
    } finally {
      setBusy(false);
    }
  }

  return (
    <div className="mx-auto flex max-w-5xl flex-col gap-10">
      <ProviderPageHeader providerId={providerId} active="edit" name={provider?.name} />

      {loading && !provider ? (
        <p className="font-mono text-sm text-tertiary">$ loading provider…</p>
      ) : error && !provider ? (
        <div className="flex flex-col gap-3">
          <p className="font-mono text-sm text-status-error">$ {error}</p>
          <div>
            <Button variant="secondary" onClick={() => void providerQuery.refetch()}>
              retry
            </Button>
          </div>
        </div>
      ) : provider ? (
        <>
          <ProviderForm
            key={`edit-${provider.id}-${savedNonce}`}
            initial={provider}
            busy={busy}
            error={error}
            onSubmit={(payload) => void submitProvider(payload)}
            onCancel={() => router.push(`/providers/${encodeURIComponent(providerId)}`)}
          />
          {saved ? <p className="font-mono text-xs text-tertiary">$ saved</p> : null}
        </>
      ) : null}
    </div>
  );
}
