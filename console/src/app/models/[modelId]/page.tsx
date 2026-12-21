"use client";

import { useParams } from "next/navigation";
import { ModelDetailsPage } from "@/components/models/ModelDetailsPage";

/**
 * `/models/[modelId]` dynamic route — the model's read-only Details page.
 * Client component: the segment is read with `useParams` (Next 16
 * client-component hook). No `Suspense` boundary is required —
 * `next.config.ts` does not enable `cacheComponents`.
 */
export default function ModelDetailsRoute() {
  const params = useParams<{ modelId: string }>();
  return <ModelDetailsPage modelId={params.modelId} />;
}
