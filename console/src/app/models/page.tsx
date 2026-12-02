import { ModelsScreen } from "@/components/models/ModelsScreen";

/**
 * `/models` route. Server shell; the screen is a client component that talks
 * to the control plane (tokens live in the browser).
 */
export default function ModelsPage() {
  return <ModelsScreen />;
}
