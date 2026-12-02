"use client";

import { useParams } from "next/navigation";
import { GatewayApiKeysPage } from "@/components/gateways/GatewayApiKeysPage";

/**
 * `/gateways/[gatewayId]/api-keys` dynamic route — the gateway's credential
 * surface (existing keys, create, one-time reveal, revoke). Client component
 * reading the segment via `useParams` (Next 16); no `Suspense` boundary
 * required — `next.config.ts` does not enable `cacheComponents`.
 */
export default function GatewayApiKeysRoute() {
  const params = useParams<{ gatewayId: string }>();
  return <GatewayApiKeysPage gatewayId={params.gatewayId} />;
}
