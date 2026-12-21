import { McpScreen } from "@/components/mcp/McpScreen";

/**
 * `/mcp` route. Server shell; the screen is a client component that talks to
 * the control plane (tokens live in the browser).
 */
export default function McpPage() {
  return <McpScreen />;
}
