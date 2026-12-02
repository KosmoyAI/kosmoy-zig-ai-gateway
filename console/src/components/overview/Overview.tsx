"use client";

import { useAuth } from "@/components/providers/AuthProvider";
import { OverviewData } from "@/components/overview/OverviewData";

/**
 * Overview screen shell (client). The route is protected by AuthGate, so this
 * only ever renders for an authenticated session; the `loading` snapshot
 * (first paint) renders nothing. All API calls live in OverviewData.
 */
export function Overview() {
  const { status } = useAuth();

  if (status === "loading") return null;
  return <OverviewData />;
}
