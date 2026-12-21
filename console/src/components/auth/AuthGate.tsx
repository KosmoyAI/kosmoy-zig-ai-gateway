"use client";

import { useEffect } from "react";
import { usePathname, useRouter } from "next/navigation";
import { useAuth } from "@/components/providers/AuthProvider";

/**
 * Client-side route guard mounted inside the AuthProvider. While the session
 * is unknown ("loading", first paint) nothing renders. Once known:
 *   - unauthenticated anywhere but /login → replace("/login");
 *   - authenticated on /login → replace("/").
 * Tokens stay in localStorage (dev scope); this is the entire auth gate.
 */
export function AuthGate() {
  const { status } = useAuth();
  const pathname = usePathname();
  const router = useRouter();

  useEffect(() => {
    if (status === "loading") return;
    const onLogin = pathname === "/login";
    if (status === "unauthenticated" && !onLogin) {
      router.replace("/login");
    } else if (status === "authenticated" && onLogin) {
      router.replace("/");
    }
  }, [status, pathname, router]);

  return null;
}
