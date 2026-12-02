"use client";

import { useParams } from "next/navigation";
import { ProviderConfigPage } from "@/components/providers/ProviderConfigPage";

/**
 * `/providers/[providerId]/edit` dynamic route — provider configuration.
 * Client component reading the segment via `useParams` (Next 16); no
 * `Suspense` boundary required — `next.config.ts` does not enable
 * `cacheComponents`.
 */
export default function ProviderConfigRoute() {
  const params = useParams<{ providerId: string }>();
  return <ProviderConfigPage providerId={params.providerId} />;
}
