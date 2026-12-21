"use client";

import { loginApiV1AuthLoginPost } from "./generated";
import { revokeSession, withSessionLock } from "./client";
import { errorText } from "./errors";
import type { TokenResponse } from "./generated";
import { clearStoredTokens, getStoredTokens, setStoredTokens } from "./token-store";

function persistTokens(tokens: TokenResponse, username?: string): void {
  setStoredTokens({
    access_token: tokens.access_token,
    refresh_token: tokens.refresh_token,
    expires_in: tokens.expires_in,
    username,
  });
}

/**
 * POST /api/v1/auth/login. Throws with the gateway's error message on failure
 * (e.g. bad credentials); persists the issued tokens on success.
 */
export async function login(username: string, password: string): Promise<TokenResponse> {
  const { data, error } = await loginApiV1AuthLoginPost({
    body: { username, password },
  });
  if (error || !data) {
    throw new Error(errorText(error, "authentication failed"));
  }
  persistTokens(data, username);
  return data;
}

/**
 * End the session. The stored tokens are captured, then cleared at once so
 * every tab signs out without waiting on the network, and the captured
 * tokens authenticate the server-side revocation. The revocation runs under
 * the refresh lock: a refresh already in flight finishes first and, finding
 * the session cleared, revokes the pair it was issued instead of storing it
 * (see `refreshSession`). The promise settles when the revocation has been
 * attempted; its outcome never keeps the local session alive.
 */
export async function logout(): Promise<void> {
  const stored = getStoredTokens();
  clearStoredTokens();
  if (!stored) return;
  try {
    await withSessionLock(() => revokeSession(stored));
  } catch {
    // Best effort: the local session is already gone.
  }
}

export { refresh } from "./client";
