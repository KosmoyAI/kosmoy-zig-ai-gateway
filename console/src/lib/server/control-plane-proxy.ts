/**
 * Forwarding from the console's own origin to the control plane, used by
 * the route handlers under `src/app/api/v1/[...path]` and
 * `src/app/openapi.json` through the server-only `./control-plane`. Browser
 * code never talks to the control plane directly, and nothing here lets the
 * control plane's origin, cookies or internal routes reach the browser.
 *
 * The module has no imports and no Next.js dependency, so
 * `tests/control-plane-proxy.test.mts` loads it under plain Node.
 */

/**
 * Largest request body the proxy forwards. The control plane's JSON payloads
 * are a few kilobytes; the bound keeps an unauthenticated caller from making
 * the console buffer arbitrary amounts of memory.
 */
export const MAX_REQUEST_BODY_BYTES = 1024 * 1024;

/** Upper bound for one control-plane exchange, response body included. */
export const UPSTREAM_TIMEOUT_MS = 30_000;

/**
 * Request headers forwarded upstream: what the generated SDK sends
 * (`Authorization`, `Content-Type`) plus content negotiation. Cookies,
 * forwarding and hop-by-hop headers stay at the console.
 */
const FORWARDED_REQUEST_HEADERS = ["accept", "accept-language", "authorization", "content-type"];

/**
 * Response headers never relayed: hop-by-hop headers, the framing of a body
 * fetch has already decoded, cookies the control plane would set on the
 * console's origin, and `Location`, which `relayResponse` rewrites.
 */
const DROPPED_RESPONSE_HEADERS = new Set([
  "connection",
  "content-encoding",
  "content-length",
  "keep-alive",
  "location",
  "proxy-authenticate",
  "proxy-authorization",
  "proxy-connection",
  "set-cookie",
  "te",
  "trailer",
  "transfer-encoding",
  "upgrade",
]);

/** A request the proxy refuses or cannot complete, answered as FastAPI-shaped JSON. */
export class ProxyError extends Error {
  readonly status: number;
  readonly detail: string;

  constructor(status: number, detail: string) {
    super(detail);
    this.status = status;
    this.detail = detail;
  }
}

/** Answer a `ProxyError` as `{"detail": ...}`; anything else is a bug and propagates. */
export function proxyErrorResponse(error: unknown): Response {
  if (error instanceof ProxyError) {
    return Response.json({ detail: error.detail }, { status: error.status });
  }
  throw error;
}

/**
 * The control-plane URL for a proxied `/api/v1/...` request. Next.js hands
 * the route percent-decoded segments, so `..%2f` arrives as `../`: dot
 * segments and segments carrying a path separator are refused, and each
 * segment is re-encoded, so the result can never leave `/api/v1/`.
 */
export function apiTargetUrl(origin: string, segments: readonly string[], search: string): URL {
  for (const segment of segments) {
    if (segment === "" || segment === "." || segment === ".." || /[/\\]/.test(segment)) {
      throw new ProxyError(400, "invalid path");
    }
  }
  const url = new URL(`/api/v1/${segments.map(encodeURIComponent).join("/")}`, origin);
  if (!url.pathname.startsWith("/api/v1/")) throw new ProxyError(400, "invalid path");
  url.search = search;
  return url;
}

/**
 * Read the request body into memory, refusing more than `limit` bytes: up
 * front from `Content-Length`, and while reading when the body is chunked.
 */
export async function readRequestBody(
  request: Request,
  limit = MAX_REQUEST_BODY_BYTES,
): Promise<Uint8Array<ArrayBuffer> | undefined> {
  if (request.method === "GET" || request.method === "HEAD" || !request.body) {
    return undefined;
  }
  const declared = request.headers.get("content-length");
  if (declared !== null) {
    if (!/^\d+$/.test(declared)) throw new ProxyError(400, "invalid content-length");
    if (Number(declared) > limit) throw new ProxyError(413, "request body too large");
  }

  const reader = request.body.getReader();
  const chunks: Uint8Array[] = [];
  let size = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    size += value.byteLength;
    if (size > limit) {
      void reader.cancel();
      throw new ProxyError(413, "request body too large");
    }
    chunks.push(value);
  }

  const body = new Uint8Array(size);
  let offset = 0;
  for (const chunk of chunks) {
    body.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return body;
}

/** The allowlisted subset of the browser's request headers. */
export function forwardedRequestHeaders(incoming: Headers): Headers {
  const headers = new Headers();
  for (const name of FORWARDED_REQUEST_HEADERS) {
    const value = incoming.get(name);
    if (value !== null) headers.set(name, value);
  }
  return headers;
}

/**
 * `fetch` against the control plane, bounded by `timeoutMs` and by
 * `init.signal` (the browser disconnecting). Redirects are relayed, not
 * followed. A transport failure is a 502 and a timeout a 504, never an
 * unhandled error.
 */
export async function fetchUpstream(
  url: URL,
  init: RequestInit = {},
  timeoutMs = UPSTREAM_TIMEOUT_MS,
): Promise<Response> {
  const timeout = AbortSignal.timeout(timeoutMs);
  try {
    return await fetch(url, {
      ...init,
      signal: init.signal ? AbortSignal.any([init.signal, timeout]) : timeout,
      cache: "no-store",
      redirect: "manual",
    });
  } catch (error) {
    if (timeout.aborted) throw new ProxyError(504, "control plane timed out");
    if (!init.signal?.aborted) {
      const cause = error instanceof Error && error.cause instanceof Error ? error.cause : error;
      console.error(
        `control plane request failed: ${init.method ?? "GET"} ${url.pathname}:`,
        cause instanceof Error ? cause.message : cause,
      );
    }
    throw new ProxyError(502, "control plane unavailable");
  }
}

/**
 * The browser-facing copy of a control-plane response: the dropped headers
 * removed and a `Location` into `/api/v1/` rewritten to the same path on the
 * console's origin. Any other `Location` is dropped, so the internal origin
 * never leaks.
 */
export function relayResponse(upstream: Response, origin: string): Response {
  const headers = new Headers();
  upstream.headers.forEach((value, name) => {
    if (!DROPPED_RESPONSE_HEADERS.has(name)) headers.append(name, value);
  });

  const location = upstream.headers.get("location");
  if (location !== null) {
    const base = new URL(origin);
    const target = URL.canParse(location, base) ? new URL(location, base) : null;
    if (target && target.origin === base.origin && target.pathname.startsWith("/api/v1/")) {
      headers.set("location", `${target.pathname}${target.search}`);
    }
  }

  return new Response(upstream.body, { status: upstream.status, headers });
}
