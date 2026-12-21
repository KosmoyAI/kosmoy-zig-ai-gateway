"use client";

import { useParams } from "next/navigation";
import { GatewayEditPage } from "@/components/gateways/GatewayEditPage";

/**
 * `/gateways/[gatewayId]/edit` dynamic route — the gateway's configuration
 * surface (name + model/MCP binding only; credentials live on `/api-keys`).
 * Client component reading the segment via `useParams` (Next 16); no
 * `Suspense` boundary required — `next.config.ts` does not enable
 * `cacheComponents`.
 */
export default function GatewayEditRoute() {
  const params = useParams<{ gatewayId: string }>();
  return <GatewayEditPage gatewayId={params.gatewayId} />;
}
