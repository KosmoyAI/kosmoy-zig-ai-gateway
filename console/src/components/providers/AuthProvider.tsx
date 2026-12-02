"use client";

import {
  createContext,
  useCallback,
  useContext,
  useMemo,
  useState,
  useSyncExternalStore,
  type ReactNode,
} from "react";
import { QueryClient, QueryClientProvider } from "@tanstack/react-query";
import { login as apiLogin, logout as apiLogout } from "@/lib/api/auth";
import { AUTH_CHANGE_EVENT, AUTH_STORAGE_KEY, getStoredTokens } from "@/lib/api/token-store";

export type AuthStatus = "loading" | "unauthenticated" | "authenticated";

export type AuthContextValue = {
  status: AuthStatus;
  /** Username from the most recent login; null before any login this session. */
  user: string | null;
  login: (username: string, password: string) => Promise<void>;
  logout: () => void;
};

const AuthContext = createContext<AuthContextValue | null>(null);

/**
 * Subscribes to `kosmoy:authchange`, dispatched by the token store whenever
 * this tab writes or clears the session (login, logout, and the client
 * middleware's refresh/expiry), and to the browser `storage` event, which
 * reports the same changes made by other tabs.
 */
function subscribeAuthChange(onChange: () => void): () => void {
  const onStorage = (event: StorageEvent) => {
    if (event.key === AUTH_STORAGE_KEY || event.key === null) onChange();
  };
  window.addEventListener(AUTH_CHANGE_EVENT, onChange);
  window.addEventListener("storage", onStorage);
  return () => {
    window.removeEventListener(AUTH_CHANGE_EVENT, onChange);
    window.removeEventListener("storage", onStorage);
  };
}

/**
 * Single source of truth for the client-side session. The session is external
 * mutable state (localStorage, key `kosmoy.auth`), read via
 * useSyncExternalStore; the server snapshot is "loading" so the initial HTML
 * never flashes the login gate.
 */
export function AuthProvider({ children }: { children: ReactNode }) {
  const [queryClient] = useState(() => new QueryClient());
  const status = useSyncExternalStore(
    subscribeAuthChange,
    (): AuthStatus => (getStoredTokens() ? "authenticated" : "unauthenticated"),
    (): AuthStatus => "loading",
  );

  const user = useSyncExternalStore(
    subscribeAuthChange,
    () => getStoredTokens()?.username ?? null,
    () => null,
  );

  const login = useCallback(async (username: string, password: string) => {
    await apiLogin(username, password);
  }, []);

  const logout = useCallback(() => {
    void apiLogout();
  }, []);

  const value = useMemo(
    () => ({ status, user, login, logout }),
    [status, user, login, logout],
  );

  return (
    <QueryClientProvider client={queryClient}>
      <AuthContext.Provider value={value}>{children}</AuthContext.Provider>
    </QueryClientProvider>
  );
}

export function useAuth(): AuthContextValue {
  const ctx = useContext(AuthContext);
  if (!ctx) throw new Error("useAuth must be used within an AuthProvider");
  return ctx;
}
