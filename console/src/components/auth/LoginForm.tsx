"use client";

import { useState, type FormEvent } from "react";
import { useRouter } from "next/navigation";
import { useAuth } from "@/components/providers/AuthProvider";
import { Button } from "@/components/ui/Button";
import { Field, Input } from "@/components/ui/Field";

/**
 * Sign-in form (extracted from the old Overview gate). On success the session
 * is written to the token store, the auth provider flips to authenticated, and
 * we land on the platform root. Errors render inline as a mono `$` line.
 */
export function LoginForm() {
  const { login } = useAuth();
  const router = useRouter();
  const [username, setUsername] = useState("");
  const [password, setPassword] = useState("");
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);

  async function onSubmit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    setBusy(true);
    setError(null);
    try {
      await login(username, password);
      router.replace("/");
    } catch (err) {
      setError(err instanceof Error ? err.message : "authentication failed");
    } finally {
      setBusy(false);
    }
  }

  return (
    <div className="flex flex-col gap-3">
      <form onSubmit={onSubmit} className="flex max-w-xs flex-col gap-4">
        <Field label="Username" htmlFor="login-username">
          <Input
            id="login-username"
            value={username}
            onChange={(event) => setUsername(event.target.value)}
            autoComplete="username"
            required
            autoFocus
          />
        </Field>
        <Field label="Password" htmlFor="login-password">
          <Input
            id="login-password"
            type="password"
            value={password}
            onChange={(event) => setPassword(event.target.value)}
            autoComplete="current-password"
            required
          />
        </Field>
        {error ? (
          <p role="alert" className="font-mono text-xs text-status-error">
            $ {error}
          </p>
        ) : null}
        <div className="flex items-center gap-3">
          <Button type="submit" variant="primary" disabled={busy}>
            {busy ? "signing in…" : "Sign in"}
          </Button>
        </div>
      </form>
      <p className="max-w-xs text-xs leading-relaxed text-tertiary">
        Credentials are configured on the control plane; no defaults are shown
        here. In the local stack the initial administrator password is in{" "}
        <span className="font-mono">.env</span>;{" "}
        <span className="font-mono">make info</span> prints it.
      </p>
    </div>
  );
}
