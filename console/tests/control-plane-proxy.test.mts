import assert from "node:assert/strict";
import { createServer, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { test } from "node:test";

import {
  apiTargetUrl,
  fetchUpstream,
  forwardedRequestHeaders,
  MAX_REQUEST_BODY_BYTES,
  ProxyError,
  proxyErrorResponse,
  readRequestBody,
  relayResponse,
} from "../src/lib/server/control-plane-proxy.ts";

const ORIGIN = "http://control-plane:8081";

function rejectsWith(status: number, detail?: string) {
  return (error: unknown) => {
    assert.ok(error instanceof ProxyError, `expected a ProxyError, got ${String(error)}`);
    assert.equal(error.status, status);
    if (detail) assert.equal(error.detail, detail);
    return true;
  };
}

/** A request whose body arrives as a stream without Content-Length (chunked). */
function chunkedRequest(chunks: Uint8Array[]): Request {
  let index = 0;
  const body = new ReadableStream<Uint8Array>({
    pull(controller) {
      if (index < chunks.length) controller.enqueue(chunks[index++]);
      else controller.close();
    },
  });
  return new Request(`${ORIGIN}/api/v1/providers`, {
    method: "POST",
    body,
    duplex: "half",
  } as RequestInit);
}

async function listen(server: Server): Promise<number> {
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  return (server.address() as AddressInfo).port;
}

// Next.js hands the catch-all route percent-decoded segments, so
// `..%2f..%2finternal` arrives as the single segment "../../internal".
const hostileSegments: string[][] = [
  [".."],
  ["."],
  [""],
  ["a/b"],
  ["a\\b"],
  ["providers", ".."],
  ["..", "..", "internal", "v1", "runtime-snapshot"],
  ["../../internal/v1/runtime-snapshot"],
  ["..\\..\\internal"],
  ["providers/../../internal"],
];

test("dot segments and path separators are refused", () => {
  for (const segments of hostileSegments) {
    assert.throws(() => apiTargetUrl(ORIGIN, segments, ""), rejectsWith(400, "invalid path"), JSON.stringify(segments));
  }
});

test("segments that survive validation stay inside /api/v1", () => {
  // Segments Next.js could not decode arrive raw; they are re-encoded, never interpreted.
  for (const segments of [["%2e%2e", "%2e%2e", "internal"], ["%2F.."], ["...", "internal"], ["%5c..%5cinternal"]]) {
    const url = apiTargetUrl(ORIGIN, segments, "");
    assert.ok(url.pathname.startsWith("/api/v1/"), url.pathname);
    assert.ok(!url.pathname.startsWith("/internal"), url.pathname);
    assert.equal(url.origin, ORIGIN);
  }
});

test("ordinary segments are re-encoded and the query string is kept", () => {
  const url = apiTargetUrl(ORIGIN, ["mcp-servers", "café:tools", "a b"], "?page=1&x=%2F..");
  assert.equal(url.href, `${ORIGIN}/api/v1/mcp-servers/caf%C3%A9%3Atools/a%20b?page=1&x=%2F..`);
});

test("GET and HEAD carry no body", async () => {
  for (const method of ["GET", "HEAD"]) {
    assert.equal(await readRequestBody(new Request(`${ORIGIN}/api/v1/providers`, { method })), undefined);
  }
});

test("a small body is read in full", async () => {
  const request = new Request(`${ORIGIN}/api/v1/providers`, { method: "POST", body: '{"name":"x"}' });
  const body = await readRequestBody(request);
  assert.equal(new TextDecoder().decode(body), '{"name":"x"}');
});

test("a declared body over 1 MiB is refused before it is read", async () => {
  let pulled = false;
  const request = new Request(`${ORIGIN}/api/v1/providers`, {
    method: "POST",
    headers: { "content-length": String(MAX_REQUEST_BODY_BYTES + 1) },
    body: new ReadableStream(
      {
        pull() {
          pulled = true;
        },
      },
      { highWaterMark: 0 },
    ),
    duplex: "half",
  } as RequestInit);

  await assert.rejects(readRequestBody(request), rejectsWith(413, "request body too large"));
  assert.equal(pulled, false);
});

test("a chunked body over 1 MiB is refused while reading", async () => {
  const chunk = new Uint8Array(256 * 1024);
  const request = chunkedRequest([chunk, chunk, chunk, chunk, new Uint8Array(1)]);
  await assert.rejects(readRequestBody(request), rejectsWith(413, "request body too large"));
});

test("a chunked body of exactly 1 MiB is accepted", async () => {
  const chunk = new Uint8Array(256 * 1024).fill(7);
  const body = await readRequestBody(chunkedRequest([chunk, chunk, chunk, chunk]));
  assert.equal(body?.byteLength, MAX_REQUEST_BODY_BYTES);
  assert.equal(body?.[MAX_REQUEST_BODY_BYTES - 1], 7);
});

test("a malformed Content-Length is refused", async () => {
  for (const value of ["12abc", "-1", "1.5", " "]) {
    const request = new Request(`${ORIGIN}/api/v1/providers`, {
      method: "POST",
      headers: { "content-length": value },
      body: "{}",
    });
    await assert.rejects(readRequestBody(request), rejectsWith(400, "invalid content-length"), value);
  }
});

test("only allowlisted request headers are forwarded", () => {
  const incoming = new Headers({
    accept: "application/json",
    "accept-language": "it",
    authorization: "Bearer token",
    "content-type": "application/json",
    "accept-encoding": "gzip",
    connection: "keep-alive",
    cookie: "session=abc",
    host: "console.example",
    "keep-alive": "timeout=5",
    "transfer-encoding": "chunked",
    "x-forwarded-for": "203.0.113.7",
    "x-forwarded-host": "console.example",
  });
  assert.deepEqual([...forwardedRequestHeaders(incoming).entries()].sort(), [
    ["accept", "application/json"],
    ["accept-language", "it"],
    ["authorization", "Bearer token"],
    ["content-type", "application/json"],
  ]);
});

test("hop-by-hop, framing and cookie response headers are dropped", async () => {
  const upstream = new Response('{"detail":"Not authenticated"}', {
    status: 401,
    headers: {
      connection: "keep-alive",
      "content-encoding": "gzip",
      "content-length": "30",
      "content-type": "application/json",
      "keep-alive": "timeout=5",
      "set-cookie": "session=abc",
      trailer: "x-checksum",
      "transfer-encoding": "chunked",
      upgrade: "h2c",
      "www-authenticate": "Bearer",
    },
  });
  const relayed = relayResponse(upstream, ORIGIN);

  assert.equal(relayed.status, 401);
  assert.deepEqual([...relayed.headers.keys()].sort(), ["content-type", "www-authenticate"]);
  assert.equal(await relayed.text(), '{"detail":"Not authenticated"}');
});

test("a Location inside /api/v1 is rewritten relative, any other is dropped", () => {
  const location = (value: string) =>
    relayResponse(new Response(null, { status: 307, headers: { location: value } }), ORIGIN).headers.get(
      "location",
    );

  assert.equal(location(`${ORIGIN}/api/v1/providers?page=2`), "/api/v1/providers?page=2");
  assert.equal(location("/api/v1/providers"), "/api/v1/providers");
  assert.equal(location(`${ORIGIN}/internal/v1/runtime-snapshot`), null);
  assert.equal(location(`${ORIGIN}/openapi.json`), null);
  assert.equal(location("https://attacker.example/api/v1/providers"), null);
  assert.equal(location("http://[not a url"), null);
});

test("ProxyError answers FastAPI-shaped JSON and anything else propagates", async () => {
  const response = proxyErrorResponse(new ProxyError(413, "request body too large"));
  assert.equal(response.status, 413);
  assert.deepEqual(await response.json(), { detail: "request body too large" });
  assert.throws(() => proxyErrorResponse(new TypeError("bug")), TypeError);
});

test("an unreachable control plane is a 502", async (t) => {
  const logged = t.mock.method(console, "error", () => undefined);
  const server = createServer();
  const port = await listen(server);
  await new Promise((resolve) => server.close(resolve));

  await assert.rejects(
    fetchUpstream(new URL(`http://127.0.0.1:${port}/api/v1/providers`)),
    rejectsWith(502, "control plane unavailable"),
  );
  const failures = logged.mock.calls.filter((call) =>
    String(call.arguments[0]).startsWith("control plane request failed: GET /api/v1/providers"),
  );
  assert.equal(failures.length, 1, "the cause is logged once");
});

test("a control plane that never answers is a 504", async (t) => {
  const server = createServer(() => {
    // Never respond.
  });
  const port = await listen(server);
  t.after(() => server.closeAllConnections());
  t.after(() => server.close());

  const started = Date.now();
  await assert.rejects(
    fetchUpstream(new URL(`http://127.0.0.1:${port}/api/v1/providers`), {}, 100),
    rejectsWith(504, "control plane timed out"),
  );
  assert.ok(Date.now() - started < 5000);
});

test("redirects are relayed, not followed", async (t) => {
  const server = createServer((_request, response) => {
    response.writeHead(307, { location: "/api/v1/providers" }).end();
  });
  const port = await listen(server);
  t.after(() => server.close());

  const upstream = await fetchUpstream(new URL(`http://127.0.0.1:${port}/api/v1/providers/`));
  assert.equal(upstream.status, 307);
  assert.equal(relayResponse(upstream, `http://127.0.0.1:${port}`).headers.get("location"), "/api/v1/providers");
});
