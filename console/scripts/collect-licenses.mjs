// Next standalone tracing omits license files. Collect them before tracing,
// including nested/vendored notices; keep package metadata with exact versions.
import { mkdir, readdir, readFile, writeFile, copyFile } from "node:fs/promises";
import path from "node:path";

const [source, target] = process.argv.slice(2);
if (!source || !target) throw new Error("usage: collect-licenses.mjs node_modules output");
const packages = [];
async function walk(relative = "") {
  for (const entry of await readdir(path.join(source, relative), { withFileTypes: true })) {
    const name = path.join(relative, entry.name);
    if (entry.isDirectory()) {
      await walk(name);
    } else if (entry.isFile()) {
      if (entry.name === "package.json") {
        const metadata = JSON.parse(await readFile(path.join(source, name), "utf8"));
        if (metadata.name) packages.push({ path: relative, name: metadata.name, version: metadata.version,
          license: metadata.license, repository: metadata.repository });
      }
      if (/^(licen[sc]e|copying|notice|copyright)([.-]|$)/i.test(entry.name)) {
        await mkdir(path.dirname(path.join(target, name)), { recursive: true });
        await copyFile(path.join(source, name), path.join(target, name));
      }
    }
  }
}
await walk();
await mkdir(target, { recursive: true });
await writeFile(path.join(target, "packages.json"), JSON.stringify(packages, null, 2) + "\n");
