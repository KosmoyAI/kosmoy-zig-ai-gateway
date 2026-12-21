import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";

const root = path.resolve(import.meta.dirname, "..");
const data = JSON.parse(fs.readFileSync(path.join(root, "docs/registry.json"), "utf8"));
data.provider_kinds.push("stale-provider");
const fixture = path.join(fs.mkdtempSync(path.join(os.tmpdir(), "console-registry-")), "registry.json");
fs.writeFileSync(fixture, JSON.stringify(data));
const result = spawnSync(process.execPath, [path.join(root, "scripts/check-registry.mjs"), "--fixture", fixture]);
if (result.status === 0) process.exit(1);
