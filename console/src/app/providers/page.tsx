import { ProvidersScreen } from "@/components/providers/ProvidersScreen";

/**
 * `/providers` route. Server shell; the screen is a client component that
 * talks to the control plane (tokens live in the browser).
 */
export default function ProvidersPage() {
  return <ProvidersScreen />;
}
