import { NextResponse, type NextRequest } from "next/server";

/**
 * Content-Security-Policy for every page. Scripts run only when they carry
 * this request's nonce (or are loaded by a script that does,
 * `'strict-dynamic'`): Next.js reads the nonce from the request's
 * Content-Security-Policy header and stamps it on its own scripts, which is
 * why the root layout renders per request. The browser only ever talks to
 * the console's own origin. Development adds `'unsafe-eval'`, which React
 * needs there for error stacks.
 */
function contentSecurityPolicy(nonce: string): string {
  const dev = process.env.NODE_ENV === "development";
  return [
    "default-src 'self'",
    `script-src 'self' 'nonce-${nonce}' 'strict-dynamic'${dev ? " 'unsafe-eval'" : ""}`,
    "style-src 'self' 'unsafe-inline'",
    "img-src 'self' data: blob:",
    "font-src 'self'",
    "connect-src 'self'",
    "object-src 'none'",
    "base-uri 'none'",
    "form-action 'self'",
    "frame-ancestors 'none'",
  ].join("; ");
}

export function proxy(request: NextRequest): NextResponse {
  const policy = contentSecurityPolicy(btoa(crypto.randomUUID()));
  const headers = new Headers(request.headers);
  headers.set("Content-Security-Policy", policy);
  const response = NextResponse.next({ request: { headers } });
  response.headers.set("Content-Security-Policy", policy);
  return response;
}

export const config = {
  // Pages only: route handlers (/api/*, /openapi.json) answer JSON and keep
  // their request bodies unbuffered; static assets need no policy. Prefetches
  // are not skipped, so a document the browser prefetched still carries it.
  matcher: ["/((?!api/|openapi\\.json|_next/static|_next/image|favicon\\.ico).*)"],
};
