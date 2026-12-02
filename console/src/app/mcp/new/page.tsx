import { NewMcpFlow } from "@/components/mcp/NewMcpFlow";

/**
 * `/mcp/new` — dedicated creation workflow. Server shell; the flow is a
 * client component that talks to the control plane.
 */
export default function NewMcpPage() {
  return <NewMcpFlow />;
}
