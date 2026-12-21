"use client";

import { useParams } from "next/navigation";
import { ModelPricingPage } from "@/components/models/ModelPricingPage";

/**
 * `/models/[modelId]/pricing` dynamic route — the model's pricing page (current
 * price, history, add-price form). Client component reading the segment via
 * `useParams` (Next 16); no `Suspense` boundary required — `next.config.ts`
 * does not enable `cacheComponents`.
 */
export default function ModelPricingRoute() {
  const params = useParams<{ modelId: string }>();
  return <ModelPricingPage modelId={params.modelId} />;
}
