import "server-only";

import { fetchUpstream } from "./control-plane-proxy";

/**
 * The server-only entry point for the console's control-plane routes: the
 * deployment's origin and the bounded fetch. The forwarding rules live in
 * `./control-plane-proxy`, which stays loadable under plain Node for tests.
 */
export {
  apiTargetUrl,
  forwardedRequestHeaders,
  proxyErrorResponse,
  readRequestBody,
  relayResponse,
} from "./control-plane-proxy";

/** The control-plane origin, read per request so one build serves any deployment. */
export function controlPlaneOrigin(): string {
  return process.env.KOSMOY_API_ORIGIN ?? "http://127.0.0.1:8081";
}

/** `fetchUpstream` with the default 30 s bound; see there. */
export function fetchControlPlane(url: URL, init?: RequestInit): Promise<Response> {
  return fetchUpstream(url, init);
}
