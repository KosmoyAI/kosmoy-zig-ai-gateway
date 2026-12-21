import assert from "node:assert/strict";
import { test } from "node:test";

import {
  createRefreshLock,
  refreshSession,
  type RefreshExchange,
  type RefreshLock,
  type SessionStore,
  type TokenPair,
} from "../src/lib/api/session-refresh.ts";
import type { StoredTokens } from "../src/lib/api/token-store.ts";

/** localStorage shared by every simulated tab. */
function sharedStore(initial: StoredTokens | null): SessionStore & { writes: number; clears: number } {
  let value = initial;
  return {
    writes: 0,
    clears: 0,
    read() {
      return value;
    },
    write(tokens) {
      this.writes++;
      value = tokens;
    },
    clear() {
      this.clears++;
      value = null;
    },
  };
}

/** A control plane that accepts each refresh token exactly once, like the real one. */
function rotatingServer(live: string[]) {
  const accepted = new Set(live);
  let issued = 1;
  const calls: string[] = [];
  const revoked: string[] = [];
  const exchange = async (refreshToken: string): Promise<RefreshExchange> => {
    calls.push(refreshToken);
    await new Promise((resolve) => setTimeout(resolve, 5));
    if (!accepted.delete(refreshToken)) return { kind: "rejected" };
    issued++;
    accepted.add(`R${issued}`);
    return {
      kind: "issued",
      tokens: { access_token: `A${issued}`, refresh_token: `R${issued}`, expires_in: 900 },
    };
  };
  const revoke = async (tokens: TokenPair) => {
    revoked.push(tokens.refresh_token);
    accepted.delete(tokens.refresh_token);
  };
  return { exchange, revoke, calls, revoked, accepted };
}

/** A Web Locks stand-in: one FIFO queue per lock name, shared by every tab. */
function fakeLockManager(): LockManager {
  const queues = new Map<string, Promise<unknown>>();
  const request = (name: string, callback: () => Promise<unknown>) => {
    const run = (queues.get(name) ?? Promise.resolve()).then(() => callback());
    queues.set(
      name,
      run.catch(() => undefined),
    );
    return run;
  };
  return { request } as unknown as LockManager;
}

/** An exchange that stays pending until the test releases it. */
function gatedExchange(result: RefreshExchange) {
  let release!: () => void;
  const gate = new Promise<void>((resolve) => {
    release = resolve;
  });
  let started!: () => void;
  const running = new Promise<void>((resolve) => {
    started = resolve;
  });
  const exchange = async (): Promise<RefreshExchange> => {
    started();
    await gate;
    return result;
  };
  return { exchange, release, running };
}

const session: StoredTokens = {
  access_token: "A1",
  refresh_token: "R1",
  expires_in: 900,
  username: "administrator",
};

const issuedA2: RefreshExchange = {
  kind: "issued",
  tokens: { access_token: "A2", refresh_token: "R2", expires_in: 900 },
};

test("two tabs sharing the lock rotate once and both keep the session", async () => {
  const store = sharedStore(session);
  const server = rotatingServer(["R1"]);
  const locks = fakeLockManager();
  const tab = (lock: RefreshLock) => refreshSession("A1", { store, ...server, lock });

  const [a, b] = await Promise.all([tab(createRefreshLock(locks)), tab(createRefreshLock(locks))]);

  assert.deepEqual(server.calls, ["R1"]);
  assert.equal(a?.access_token, "A2");
  assert.equal(b?.access_token, "A2");
  assert.equal(store.read()?.refresh_token, "R2");
  assert.equal(store.read()?.username, "administrator");
  assert.equal(store.clears, 0);
});

test("without Web Locks the tab that loses the rotation adopts the winner's tokens", async () => {
  const store = sharedStore(session);
  const server = rotatingServer(["R1"]);
  const tab = () => refreshSession("A1", { store, ...server, lock: createRefreshLock(undefined) });

  const [a, b] = await Promise.all([tab(), tab()]);

  assert.deepEqual(server.calls, ["R1", "R1"]);
  assert.equal(a?.access_token, "A2");
  assert.equal(b?.access_token, "A2");
  assert.equal(store.read()?.refresh_token, "R2");
  assert.equal(store.clears, 0);
});

test("without Web Locks a rejection that arrives before the winner stores its tokens waits for them", async () => {
  const store = sharedStore(session);
  const winner = gatedExchange(issuedA2);
  const loser = gatedExchange({ kind: "rejected" });
  const revoke = async () => undefined;

  const a = refreshSession("A1", { store, exchange: winner.exchange, revoke, lock: createRefreshLock(undefined) });
  const b = refreshSession("A1", { store, exchange: loser.exchange, revoke, lock: createRefreshLock(undefined) });
  await Promise.all([winner.running, loser.running]);
  loser.release();
  await new Promise((resolve) => setTimeout(resolve, 120));
  assert.equal(store.clears, 0, "the loser has not cleared the session while the winner is pending");
  assert.equal(store.read()?.refresh_token, "R1");
  winner.release();
  const [ra, rb] = await Promise.all([a, b]);

  assert.equal(ra?.access_token, "A2");
  assert.equal(rb?.access_token, "A2");
  assert.equal(store.read()?.refresh_token, "R2");
  assert.equal(store.clears, 0);
});

test("without Web Locks a winner slower than the grace period ends the session cleanly", async () => {
  const store = sharedStore(session);
  const winner = gatedExchange(issuedA2);
  const loser = gatedExchange({ kind: "rejected" });
  const revoked: string[] = [];
  const revoke = async (tokens: TokenPair) => {
    revoked.push(tokens.refresh_token);
  };
  const lock = () => createRefreshLock(undefined);

  const a = refreshSession("A1", { store, exchange: winner.exchange, revoke, lock: lock(), rejectionGraceMs: 100 });
  const b = refreshSession("A1", { store, exchange: loser.exchange, revoke, lock: lock(), rejectionGraceMs: 100 });
  await Promise.all([winner.running, loser.running]);
  loser.release();
  assert.equal(await b, null);
  assert.equal(store.read(), null);
  winner.release();

  assert.equal(await a, null);
  assert.equal(store.read(), null, "the late winner does not restore the cleared session");
  assert.deepEqual(revoked, ["R2"]);
});

test("concurrent refreshes in one tab exchange once", async () => {
  const store = sharedStore(session);
  const server = rotatingServer(["R1"]);
  const lock = createRefreshLock(undefined);
  const results = await Promise.all([1, 2, 3].map(() => refreshSession("A1", { store, ...server, lock })));

  assert.deepEqual(server.calls, ["R1"]);
  assert.deepEqual(
    results.map((tokens) => tokens?.access_token),
    ["A2", "A2", "A2"],
  );
});

test("a session another tab already renewed is used without a network call", async () => {
  const store = sharedStore({ ...session, access_token: "A2", refresh_token: "R2" });
  const server = rotatingServer(["R2"]);
  const tokens = await refreshSession("A1", { store, ...server, lock: createRefreshLock(undefined) });

  assert.equal(tokens?.access_token, "A2");
  assert.deepEqual(server.calls, []);
});

test("a sign-out in this tab while the exchange is pending is not undone", async () => {
  const store = sharedStore(session);
  const pending = gatedExchange(issuedA2);
  const revoked: string[] = [];
  const revoke = async (tokens: TokenPair) => {
    revoked.push(tokens.refresh_token);
  };
  const lock = createRefreshLock(undefined);

  const refreshing = refreshSession("A1", { store, exchange: pending.exchange, revoke, lock });
  await pending.running;
  // What logout() does: capture, clear, then revoke under the same lock.
  const captured = store.read()!;
  store.clear();
  const loggingOut = lock.run(() => revoke(captured));
  pending.release();
  const [tokens] = await Promise.all([refreshing, loggingOut]);

  assert.equal(tokens, null);
  assert.equal(store.read(), null);
  assert.equal(store.writes, 0);
  assert.deepEqual(revoked, ["R2", "R1"], "the issued pair is revoked before logout's revocation runs");
});

test("a sign-out in another tab while the exchange is pending is not undone", async () => {
  const store = sharedStore(session);
  const pending = gatedExchange(issuedA2);
  const revoked: string[] = [];
  const revoke = async (tokens: TokenPair) => {
    revoked.push(tokens.refresh_token);
  };

  const refreshing = refreshSession("A1", {
    store,
    exchange: pending.exchange,
    revoke,
    lock: createRefreshLock(undefined),
  });
  await pending.running;
  store.clear();
  pending.release();

  assert.equal(await refreshing, null);
  assert.equal(store.read(), null);
  assert.equal(store.writes, 0);
  assert.deepEqual(revoked, ["R2"]);
});

test("a sign-in elsewhere while the exchange is pending is kept", async () => {
  const store = sharedStore(session);
  const pending = gatedExchange(issuedA2);
  const revoked: string[] = [];
  const revoke = async (tokens: TokenPair) => {
    revoked.push(tokens.refresh_token);
  };

  const refreshing = refreshSession("A1", {
    store,
    exchange: pending.exchange,
    revoke,
    lock: createRefreshLock(undefined),
  });
  await pending.running;
  const fresh: StoredTokens = { access_token: "A9", refresh_token: "R9", expires_in: 900, username: "operator" };
  store.write(fresh);
  pending.release();

  assert.deepEqual(await refreshing, fresh);
  assert.deepEqual(store.read(), fresh);
  assert.deepEqual(revoked, ["R2"]);
});

test("a revocation failure does not restore a signed-out session", async () => {
  const store = sharedStore(session);
  const pending = gatedExchange(issuedA2);
  const refreshing = refreshSession("A1", {
    store,
    exchange: pending.exchange,
    revoke: async () => {
      throw new TypeError("fetch failed");
    },
    lock: createRefreshLock(undefined),
  });
  await pending.running;
  store.clear();
  pending.release();

  assert.equal(await refreshing, null);
  assert.equal(store.read(), null);
});

test("with Web Locks a rejected refresh token that is still stored ends the session at once", async () => {
  const store = sharedStore(session);
  const server = rotatingServer([]);
  const started = Date.now();
  const tokens = await refreshSession("A1", { store, ...server, lock: createRefreshLock(fakeLockManager()) });

  assert.equal(tokens, null);
  assert.equal(store.read(), null);
  assert.equal(store.clears, 1);
  assert.ok(Date.now() - started < 500);
});

test("without Web Locks a rejected refresh token nobody replaces ends the session after the grace period", async () => {
  const store = sharedStore(session);
  const server = rotatingServer([]);
  const started = Date.now();
  const tokens = await refreshSession("A1", {
    store,
    ...server,
    lock: createRefreshLock(undefined),
    rejectionGraceMs: 150,
  });

  assert.equal(tokens, null);
  assert.equal(store.read(), null);
  assert.equal(store.clears, 1);
  assert.ok(Date.now() - started >= 150);
});

test("without Web Locks a sign-out during the grace period is not cleared again", async () => {
  const store = sharedStore(session);
  const server = rotatingServer([]);
  const refreshing = refreshSession("A1", { store, ...server, lock: createRefreshLock(undefined) });
  await new Promise((resolve) => setTimeout(resolve, 60));
  store.clear();

  assert.equal(await refreshing, null);
  assert.equal(store.clears, 1);
});

test("a session signed out elsewhere is not refreshed", async () => {
  const store = sharedStore(null);
  const server = rotatingServer(["R1"]);
  const tokens = await refreshSession("A1", { store, ...server, lock: createRefreshLock(undefined) });

  assert.equal(tokens, null);
  assert.deepEqual(server.calls, []);
});

test("an unavailable control plane keeps the session", async () => {
  const store = sharedStore(session);
  const server = rotatingServer(["R1"]);
  const tokens = await refreshSession("A1", {
    store,
    ...server,
    exchange: async () => ({ kind: "unavailable" }),
    lock: createRefreshLock(undefined),
  });

  assert.equal(tokens, null);
  assert.deepEqual(store.read(), session);
  assert.equal(store.clears, 0);
});
