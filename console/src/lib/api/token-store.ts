"use client";

/**
 * Browser-only persistence for the gateway session. Tokens live in
 * `localStorage` under the `kosmoy.auth` key (dev scope — a hardened build
 * would use httpOnly cookies; see AGENTS.md).
 *
 * Any change dispatches a `kosmoy:authchange` window event so the
 * AuthProvider can stay in sync (including refreshes performed by the client
 * middleware); other tabs observe the same change through the browser
 * `storage` event.
 */

export type StoredTokens = {
  access_token: string;
  refresh_token: string;
  expires_in: number;
  /** Convenience: username from the most recent login (not part of the API contract). */
  username?: string;
};

export const AUTH_STORAGE_KEY = "kosmoy.auth";

export const AUTH_CHANGE_EVENT = "kosmoy:authchange";

export function getStoredTokens(): StoredTokens | null {
  if (typeof window === "undefined") return null;
  try {
    const raw = window.localStorage.getItem(AUTH_STORAGE_KEY);
    if (!raw) return null;
    const parsed = JSON.parse(raw) as StoredTokens;
    if (!parsed.access_token || !parsed.refresh_token) return null;
    return parsed;
  } catch {
    return null;
  }
}

export function setStoredTokens(tokens: StoredTokens): void {
  if (typeof window === "undefined") return;
  window.localStorage.setItem(AUTH_STORAGE_KEY, JSON.stringify(tokens));
  window.dispatchEvent(new CustomEvent(AUTH_CHANGE_EVENT));
}

export function clearStoredTokens(): void {
  if (typeof window === "undefined") return;
  window.localStorage.removeItem(AUTH_STORAGE_KEY);
  window.dispatchEvent(new CustomEvent(AUTH_CHANGE_EVENT));
}
