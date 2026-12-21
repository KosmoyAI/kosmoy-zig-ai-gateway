import fs from "node:fs";
import path from "node:path";

const root = path.resolve(import.meta.dirname, "..");
const snapshot = path.join(root, "docs/registry.json");
const spec = JSON.parse(fs.readFileSync(path.join(root, "openapi/control-plane.json"), "utf8"));
function current() {
  const providerKind = spec.components.schemas.ProviderKind;
  const kinds = [...(providerKind.enum ?? [])].sort();
  if (kinds.length === 0) throw new Error("OpenAPI ProviderKind must define an enum");
  return {
    schema: "console-registry-v1",
    openapi_paths: Object.keys(spec.paths).sort(),
    provider_kinds: kinds,
    health: { status: "implemented", readiness: "GET /health/ready", liveness: "GET /health/live" },
  };
}

const fixture = process.argv.includes("--fixture")
  ? process.argv[process.argv.indexOf("--fixture") + 1]
  : snapshot;
const actual = current();
if (process.argv.includes("--write")) {
  fs.mkdirSync(path.dirname(fixture), { recursive: true });
  fs.writeFileSync(fixture, `${JSON.stringify(actual, null, 2)}\n`);
} else if (!fs.existsSync(fixture) || JSON.stringify(JSON.parse(fs.readFileSync(fixture, "utf8"))) !== JSON.stringify(actual)) {
  console.error(`registry drift detected: ${fixture}`);
  process.exit(1);
} else if (actual.openapi_paths.includes("/health") || actual.openapi_paths.includes("/ready")) {
  console.error("generic health/readiness must remain absent");
  process.exit(1);
} else {
  console.log("frontend registry check passed");
}
