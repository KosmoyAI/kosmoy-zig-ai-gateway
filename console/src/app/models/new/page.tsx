import { NewModelFlow } from "@/components/models/NewModelFlow";

/**
 * `/models/new` — dedicated creation workflow. Server shell; the flow is a
 * client component that talks to the control plane.
 */
export default function NewModelPage() {
  return <NewModelFlow />;
}
