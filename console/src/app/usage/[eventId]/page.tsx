"use client";

import { useParams } from "next/navigation";
import { UsageEventDetail } from "@/components/usage/UsageEvents";

export default function UsageEventRoute() {
  const params = useParams<{ eventId: string }>();

  return (
    <main className="mx-auto flex w-full max-w-5xl flex-col gap-8 px-6 py-10">
      <header className="flex flex-col gap-2">
        <p className="font-mono text-xs text-tertiary">USAGE EVENT</p>
        <h1 className="text-2xl font-semibold tracking-tight text-primary">Provider usage audit</h1>
        <p className="font-mono text-xs text-secondary">{params.eventId}</p>
      </header>
      <UsageEventDetail eventId={params.eventId} />
    </main>
  );
}
