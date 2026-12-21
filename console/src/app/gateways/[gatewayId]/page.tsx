"use client";

import { useParams } from "next/navigation";
import { GatewayDetailsPage } from "@/components/gateways/GatewayDetailsPage";

/**
 * `/gateways/[gatewayId]` dynamic route — read-only gateway Details (identity,
 * status, model/MCP binding, API-key count). Client component reading the
 * segment via `useParams` (Next 16); no `Suspense` boundary required —
 * `next.config.ts` does not enable `cacheComponents`.
 */
export default function GatewayDetailsRoute() {
  const params = useParams<{ gatewayId: string }>();
  return <GatewayDetailsPage gatewayId={params.gatewayId} />;
}
