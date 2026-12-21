"use client";

import { useParams } from "next/navigation";
import { ModelConfigPage } from "@/components/models/ModelConfigPage";

/**
 * `/models/[modelId]/edit` dynamic route — the model's configuration page
 * (info + edit form). Client component: the segment is read with `useParams`
 * (Next 16 client-component hook). No `Suspense` boundary is required —
 * `next.config.ts` does not enable `cacheComponents`.
 */
export default function ModelConfigRoute() {
  const params = useParams<{ modelId: string }>();
  return <ModelConfigPage modelId={params.modelId} />;
}
