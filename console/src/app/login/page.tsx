"use client";

import { LoginForm } from "@/components/auth/LoginForm";
import { Brand } from "@/components/ui/Brand";

/**
 * `/login` — the platform entry. Identity block + sign-in form rendered
 * full-bleed (no sidebar). A quiet system line keeps the terminal character
 * without terminal cosplay.
 */
export default function LoginPage() {
  return (
    <div className="mx-auto flex min-h-screen w-full max-w-md flex-col justify-center px-6 py-16">
      <div className="flex flex-col gap-1.5">
        <p className="font-mono text-[11px] text-tertiary">$ kosmoy zig ai gateway</p>
        <h1>
          <Brand variant="entry" />
        </h1>
        <p className="text-sm text-tertiary">Management console · authentication required</p>
      </div>
      <div className="my-8 h-px w-full bg-border-subtle" aria-hidden="true" />
      <LoginForm />
    </div>
  );
}
