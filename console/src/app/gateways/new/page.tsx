import { NewGatewayFlow } from "@/components/gateways/NewGatewayFlow";

/**
 * `/gateways/new` — dedicated creation workflow. Server shell; the flow is a
 * client component that talks to the control plane.
 */
export default function NewGatewayPage() {
  return <NewGatewayFlow />;
}
