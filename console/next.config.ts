import type { NextConfig } from "next";

/** Sent with every response; pages add their nonce-based policy in src/proxy.ts. */
const securityHeaders = [
  { key: "X-Frame-Options", value: "DENY" },
  { key: "X-Content-Type-Options", value: "nosniff" },
  { key: "Referrer-Policy", value: "no-referrer" },
];

/** JSON route handlers never render content, so their policy allows nothing. */
const routeHandlerPolicy = { key: "Content-Security-Policy", value: "default-src 'none'; frame-ancestors 'none'" };

const nextConfig: NextConfig = {
  // .next/standalone holds server.js and only the traced node_modules; the
  // Dockerfile runs it without installing dependencies.
  output: "standalone",
  // console/AGENTS.md is maintained by hand; keep `next dev` from rewriting it.
  agentRules: false,
  poweredByHeader: false,
  // The console serves no images that need resizing; this also turns
  // /_next/image into a 404 instead of a server-side image decoder.
  images: { unoptimized: true },
  async headers() {
    return [
      { source: "/:path*", headers: securityHeaders },
      { source: "/api/:path*", headers: [routeHandlerPolicy] },
      { source: "/openapi.json", headers: [routeHandlerPolicy] },
    ];
  },
};

export default nextConfig;
