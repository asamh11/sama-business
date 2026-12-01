import { readdir, readFile } from "node:fs/promises";
import path from "node:path";

const root = process.cwd();
const frontendRoot = path.join(root, "web", "src");
const migrationsRoot = path.join(root, "supabase", "migrations");

async function collectFiles(dir, predicate) {
  const found = [];
  async function walk(current) {
    for (const entry of await readdir(current, { withFileTypes: true })) {
      const full = path.join(current, entry.name);
      if (entry.isDirectory()) await walk(full);
      else if (predicate(full)) found.push(full);
    }
  }
  await walk(dir);
  return found;
}

const frontendFiles = await collectFiles(
  frontendRoot,
  (file) => /\.(?:ts|tsx|js|jsx)$/.test(file),
);
const migrationFiles = await collectFiles(
  migrationsRoot,
  (file) => file.endsWith(".sql"),
);

const calls = new Map();
for (const file of frontendFiles) {
  const source = await readFile(file, "utf8");
  const pattern = /\.rpc\s*\(\s*["']([a-zA-Z_][a-zA-Z0-9_]*)["']/g;
  for (const match of source.matchAll(pattern)) {
    const name = match[1];
    const locations = calls.get(name) ?? [];
    locations.push(path.relative(root, file));
    calls.set(name, locations);
  }
}

const definitions = new Set();
for (const file of migrationFiles) {
  const sql = await readFile(file, "utf8");
  const pattern = /\bcreate\s+(?:or\s+replace\s+)?function\s+(?:(?:public|app)\s*\.\s*)?([a-zA-Z_][a-zA-Z0-9_]*)\s*\(/gi;
  for (const match of sql.matchAll(pattern)) definitions.add(match[1].toLowerCase());
}

const missing = [...calls.entries()]
  .filter(([name]) => !definitions.has(name.toLowerCase()))
  .sort(([a], [b]) => a.localeCompare(b));

console.log(
  `RPC contract: ${calls.size} frontend RPC names checked against ${migrationFiles.length} SQL migrations.`,
);
if (missing.length) {
  console.error("Missing SQL RPC definitions:");
  for (const [name, files] of missing) {
    console.error(`- ${name}: ${[...new Set(files)].join(", ")}`);
  }
  process.exitCode = 1;
} else {
  console.log("RPC contract passed: every literal frontend RPC call has a SQL function definition.");
}
