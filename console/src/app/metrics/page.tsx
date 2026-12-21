import { MetricsScreen } from "@/components/metrics/MetricsScreen";

/**
 * `/metrics` route. Server shell; the screen is a client component that talks
 * to the control plane (tokens live in the browser).
 */
export default function MetricsPage() {
  return <MetricsScreen />;
}
