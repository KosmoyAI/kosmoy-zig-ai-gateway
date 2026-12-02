import type { StoredTokens } from "./token-store";

/**
 * Cross-tab coordination of the access-token refresh. The control plane
 * rotates refresh tokens: each one is accepted exactly once. Every tab
 * shares the same stored session, so two tabs that refresh at once would
 * both present the same refresh token and the loser would sign everyone
 * out. This module keeps that from happening; it has no browser or SDK
 * imports so it can be tested under plain Node.
 */

/** An access token and the refresh token issued with it. */
export type TokenPair = { access_token: string; refresh_token: string };

/** Outcome of presenting a refresh token to the control plane. */
export type RefreshExchange =
  | { kind: "issued"; tokens: TokenPair & { expires_in: number } }
  /** The control plane refused the refresh token. */
  | { kind: "rejected" }
  /** Transport failure or server error: the session may still be valid. */
  | { kind: "unavailable" };

export type SessionStore = {
  read(): StoredTokens | null;
  write(tokens: StoredTokens): void;
  clear(): void;
};

export type RefreshLock = {
  /** Runs `task` while holding the lock. */
  run<T>(task: () => Promise<T>): Promise<T>;
  /** True when the lock excludes every tab (Web Locks), false when only this one. */
  crossTab: boolean;
};

export const REFRESH_LOCK_NAME = "kosmoy.refresh";

/**
 * How long a tab whose refresh was rejected waits, without Web Locks, for
 * another tab to store the session it rotated before clearing anything.
 */
export const REJECTION_GRACE_MS = 1000;

const POLL_INTERVAL_MS = 50;

/**
 * Serialize refreshes across tabs with the Web Locks API. Where it is
 * unavailable (older browsers, non-secure origins such as a plain-HTTP LAN
 * address), serialize within this tab only; `refreshSession` then gives a
 * rejected tab a grace period to see another tab's rotation.
 */
export function createRefreshLock(locks: LockManager | undefined): RefreshLock {
  if (locks) {
    return { crossTab: true, run: async (task) => locks.request(REFRESH_LOCK_NAME, task) };
  }
  let tail: Promise<unknown> = Promise.resolve();
  return {
    crossTab: false,
    run: (task) => {
      const run = tail.then(task, task);
      tail = run.catch(() => undefined);
      return run;
    },
  };
}

/** Poll `store` until it no longer holds `refreshToken` or `ms` elapse; return what it holds. */
async function awaitReplacement(
  store: SessionStore,
  refreshToken: string,
  ms: number,
): Promise<StoredTokens | null> {
  const deadline = Date.now() + ms;
  for (;;) {
    const latest = store.read();
    if (latest?.refresh_token !== refreshToken || Date.now() >= deadline) return latest;
    await new Promise((resolve) => setTimeout(resolve, POLL_INTERVAL_MS));
  }
}

/**
 * Renew the session after the control plane rejected `staleAccessToken`.
 *
 * Storage is re-read inside the lock: when it already holds a different
 * access token, another tab (or an earlier call in this one) has refreshed,
 * and those tokens are returned without a network call.
 *
 * The exchange can outlive the session it renews: the user may sign out
 * (in this tab or another) or sign in again while it is pending. Issued
 * tokens are therefore stored only if the refresh token they replace is
 * still the stored one; otherwise they are revoked with `revoke` and the
 * stored state (a newer session, or none) is returned.
 *
 * The session is cleared only when the control plane rejects the refresh
 * token that is still stored, so a tab that lost a rotation race adopts the
 * winner's tokens instead of signing every tab out. With Web Locks no other
 * tab can be mid-rotation, so a rejection clears at once. Without them two
 * tabs can present the same refresh token and the loser's rejection can
 * arrive before the winner has stored its tokens, so the loser first waits
 * up to `rejectionGraceMs` for storage to change. Only a winner whose
 * response lands later than that still loses the session, and then cleanly:
 * it finds the session cleared and revokes what it was issued. A transport
 * failure keeps the session.
 */
export function refreshSession(
  staleAccessToken: string | undefined,
  deps: {
    store: SessionStore;
    exchange: (refreshToken: string) => Promise<RefreshExchange>;
    /** Best-effort server-side revocation of an issued pair nobody will use. */
    revoke: (tokens: TokenPair) => Promise<void>;
    lock: RefreshLock;
    rejectionGraceMs?: number;
  },
): Promise<StoredTokens | null> {
  const { store, exchange, revoke, lock, rejectionGraceMs = REJECTION_GRACE_MS } = deps;
  return lock.run(async () => {
    const current = store.read();
    if (!current) return null;
    if (current.access_token !== staleAccessToken) return current;

    const result = await exchange(current.refresh_token);
    if (result.kind === "issued") {
      const latest = store.read();
      if (latest?.refresh_token !== current.refresh_token) {
        await revoke(result.tokens).catch(() => undefined);
        return latest;
      }
      const renewed: StoredTokens = {
        access_token: result.tokens.access_token,
        refresh_token: result.tokens.refresh_token,
        expires_in: result.tokens.expires_in,
        username: current.username,
      };
      store.write(renewed);
      return renewed;
    }

    let latest = store.read();
    if (result.kind === "rejected" && !lock.crossTab && latest?.refresh_token === current.refresh_token) {
      latest = await awaitReplacement(store, current.refresh_token, rejectionGraceMs);
    }
    if (latest?.refresh_token !== current.refresh_token) return latest;
    if (result.kind === "rejected") store.clear();
    return null;
  });
}
