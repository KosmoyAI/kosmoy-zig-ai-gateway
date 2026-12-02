import {
  controlPlaneOrigin,
  fetchControlPlane,
  proxyErrorResponse,
  relayResponse,
} from "@/lib/server/control-plane";

export async function GET(request: Request): Promise<Response> {
  try {
    const origin = controlPlaneOrigin();
    const upstream = await fetchControlPlane(new URL("/openapi.json", origin), {
      signal: request.signal,
    });
    return relayResponse(upstream, origin);
  } catch (error) {
    return proxyErrorResponse(error);
  }
}
