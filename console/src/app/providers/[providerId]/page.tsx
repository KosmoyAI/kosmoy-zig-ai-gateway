"use client";

import { useParams } from "next/navigation";
import { ProviderDetailsPage } from "@/components/providers/ProviderDetailsPage";

/**
 * `/providers/[providerId]` dynamic route — read-only provider Details.
 * Client component reading the segment via `useParams` (Next 16); no
 * `Suspense` boundary required — `next.config.ts` does not enable
 * `cacheComponents`.
 */
export default function ProviderDetailsRoute() {
  const params = useParams<{ providerId: string }>();
  return <ProviderDetailsPage providerId={params.providerId} />;
}
