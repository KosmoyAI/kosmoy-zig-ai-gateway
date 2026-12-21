"use client";

import { client } from "./generated/client.gen";
import { logoutApiV1AuthLogoutPost, refreshApiV1AuthRefreshPost } from "./generated";
import {
  createRefreshLock,
  refreshSession,
  type RefreshExchange,
  type RefreshLock,
  type TokenPair,
} from "./session-refresh";
import {
  clearStoredTokens,
  getStoredTokens,
  setStoredTokens,
  type StoredTokens,
} from "./token-store";

export const KOSMOY_API_URL = process.env.NEXT_PUBLIC_KOSMOY_API_URL ?? "";

client.setConfig({ baseUrl: KOSMOY_API_URL });

async function exchange(refreshToken: string): Promise<RefreshExchange> {
  try {
    const { data, response } = await refreshApiV1AuthRefreshPost({
      body: { refresh_token: refreshToken },
    });
    if (data) return { kind: "issued", tokens: data };
    const status = response?.status ?? 0;
    return status >= 400 && status < 500 ? { kind: "rejected" } : { kind: "unavailable" };
  } catch {
    return { kind: "unavailable" };
  }
}

/**
 * Revoke a refresh token server-side. The logout endpoint requires the
 * matching Bearer access token; when that one has expired, rotate once (the
 * rotation revokes the original refresh token) and revoke the successor with
 * the fresh access token. It never goes through `refresh`, so it can run
 * while the refresh lock is held.
 */
export async function revokeSession(tokens: TokenPair): Promise<void> {
  const { response } = await logoutApiV1AuthLogoutPost({
    body: { refresh_token: tokens.refresh_token },
    headers: { Authorization: `Bearer ${tokens.access_token}` },
  });
  if (response?.status !== 401) return;
  const { data } = await refreshApiV1AuthRefreshPost({
    body: { refresh_token: tokens.refresh_token },
  });
  if (!data) return;
  await logoutApiV1AuthLogoutPost({
    body: { refresh_token: data.refresh_token },
    headers: { Authorization: `Bearer ${data.access_token}` },
  });
}

const store = { read: getStoredTokens, write: setStoredTokens, clear: clearStoredTokens };
let lock: RefreshLock | undefined;

function sessionLock(): RefreshLock {
  lock ??= createRefreshLock(globalThis.navigator?.locks);
  return lock;
}

/** Run `task` under the lock that serializes session refreshes across tabs. */
export function withSessionLock<T>(task: () => Promise<T>): Promise<T> {
  return sessionLock().run(task);
}

/**
 * Renew the session after the control plane rejected `staleAccessToken`
 * (by default, the access token stored now). Serialized across tabs; see
 * `refreshSession`.
 */
export function refresh(
  staleAccessToken = getStoredTokens()?.access_token,
): Promise<StoredTokens | null> {
  return refreshSession(staleAccessToken, {
    store,
    exchange,
    revoke: revokeSession,
    lock: sessionLock(),
  });
}

const retried = new WeakSet<Request>();
const pristine = new WeakMap<Request, Request>();

/**
 * Session endpoints carry their own credentials and are never replayed:
 * login and refresh need none, and logout is sent with the tokens it revokes
 * (see `logout` in ./auth), which a refresh-and-retry would rotate away.
 */
const AUTH_PATHS = new Set(["/api/v1/auth/login", "/api/v1/auth/refresh", "/api/v1/auth/logout"]);

function isAuthRequest(request: Request): boolean {
  return AUTH_PATHS.has(new URL(request.url).pathname);
}

client.interceptors.request.use((request) => {
  pristine.set(request, request.clone());
  if (!isAuthRequest(request)) {
    const tokens = getStoredTokens();
    if (tokens) request.headers.set("Authorization", `Bearer ${tokens.access_token}`);
  }
  return request;
});

client.interceptors.response.use(async (response, request) => {
  if (response.status !== 401 || isAuthRequest(request) || retried.has(request)) {
    return response;
  }
  retried.add(request);
  // The rejected token; "" when the request carried none, so stored tokens are simply retried.
  const stale = request.headers.get("Authorization")?.replace(/^Bearer /, "") ?? "";
  const fresh = await refresh(stale);
  const retry = pristine.get(request);
  if (fresh && retry) {
    retry.headers.set("Authorization", `Bearer ${fresh.access_token}`);
    return fetch(retry);
  }
  return response;
});

export { client };
