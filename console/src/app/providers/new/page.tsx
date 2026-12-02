import { NewProviderFlow } from "@/components/providers/NewProviderFlow";

/**
 * `/providers/new` — dedicated creation workflow. Server shell; the flow is a
 * client component that talks to the control plane.
 */
export default function NewProviderPage() {
  return <NewProviderFlow />;
}
