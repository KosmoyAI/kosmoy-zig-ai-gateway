import {
  apiTargetUrl,
  controlPlaneOrigin,
  fetchControlPlane,
  forwardedRequestHeaders,
  proxyErrorResponse,
  readRequestBody,
  relayResponse,
} from "@/lib/server/control-plane";

type Context = { params: Promise<{ path: string[] }> };

async function proxy(request: Request, { params }: Context): Promise<Response> {
  try {
    const { path } = await params;
    const origin = controlPlaneOrigin();
    const target = apiTargetUrl(origin, path, new URL(request.url).search);
    const body = await readRequestBody(request);
    const upstream = await fetchControlPlane(target, {
      method: request.method,
      headers: forwardedRequestHeaders(request.headers),
      body,
      signal: request.signal,
    });
    return relayResponse(upstream, origin);
  } catch (error) {
    return proxyErrorResponse(error);
  }
}

export const GET = proxy;
export const POST = proxy;
export const PUT = proxy;
export const PATCH = proxy;
export const DELETE = proxy;
export const HEAD = proxy;
