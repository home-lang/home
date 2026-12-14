// Claude-Code-scale CLI/Agent synthetic multi-module workload generator & runner (#1073).
// Models a large TypeScript CLI tool: hundreds of modules, JSON-RPC/SSE parsing,
// RegExp scanning, crypto digests, filesystem metadata, and typed state updates.

import { createHash } from "node:crypto";
import { existsSync, mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";

export function generateCliAgentWorkspace(dir: string, moduleCount: number = 250): string {
  const modDir = join(dir, "modules");
  mkdirSync(modDir, { recursive: true });

  const imports: string[] = [];
  const calls: string[] = [];

  for (let i = 0; i < moduleCount; i++) {
    const modPath = join(modDir, `tool_${i}.ts`);
    if (!existsSync(modPath)) {
      writeFileSync(
        modPath,
        `// Generated synthetic CLI agent tool module #${i}
export interface ToolEvent_${i} {
  id: number;
  kind: string;
  tokens: number;
  payload: string;
}

const PATTERN_${i} = /\\b(tool_${i}|token|delta|patch|file)_([0-9]+)\\b/g;

export function processTool_${i}(input: string, seq: number): number {
  let score = (seq * 31 + ${i}) | 0;
  const ev: ToolEvent_${i} = {
    id: ${i},
    kind: "tool_${i}",
    tokens: input.length,
    payload: input,
  };
  let m: RegExpExecArray | null;
  PATTERN_${i}.lastIndex = 0;
  while ((m = PATTERN_${i}.exec(ev.payload)) !== null) {
    score = (score + m[0].length + ev.tokens) | 0;
  }
  return (score ^ (ev.id * 17)) | 0;
}
`,
      );
    }
    imports.push(`import { processTool_${i} } from "./modules/tool_${i}.ts";`);
    calls.push(`  acc = (acc + processTool_${i}(sample, i + ${i})) | 0;`);
  }

  const entryPath = join(dir, "cli_agent_entry.ts");
  writeFileSync(
    entryPath,
    `import { createHash } from "node:crypto";
${imports.join("\n")}

const frames = [
  JSON.stringify({ type: "delta", text: "patch_12 tool_0 token_42 file_7" }),
  JSON.stringify({ type: "delta", text: "delta_99 tool_128 token_100 file_3" }),
  JSON.stringify({ type: "done", usage: { input: 1024, output: 512 } }),
];

let acc = 0;
for (let i = 0; i < frames.length; i++) {
  const parsed = JSON.parse(frames[i]);
  const sample = typeof parsed.text === "string" ? parsed.text : JSON.stringify(parsed);
${calls.join("\n")}
}
const digest = createHash("sha256").update(String(acc)).digest("hex").slice(0, 12);
console.log(\`CLI_AGENT_OK modules=${moduleCount} acc=\${acc} sha=\${digest}\`);
`,
  );

  // Also emit a single self-contained bundle version for runtimes without multi-file TS bundling.
  const flatPath = join(dir, "cli_agent_flat.ts");
  const flatFuncs: string[] = [];
  const flatCalls: string[] = [];
  for (let i = 0; i < moduleCount; i++) {
    flatFuncs.push(`const PATTERN_${i} = /\\b(tool_${i}|token|delta|patch|file)_([0-9]+)\\b/g;
function processTool_${i}(input: string, seq: number): number {
  let score = (seq * 31 + ${i}) | 0;
  const ev = { id: ${i}, kind: "tool_${i}", tokens: input.length, payload: input };
  let m: RegExpExecArray | null;
  PATTERN_${i}.lastIndex = 0;
  while ((m = PATTERN_${i}.exec(ev.payload)) !== null) {
    score = (score + m[0].length + ev.tokens) | 0;
  }
  return (score ^ (ev.id * 17)) | 0;
}`);
    flatCalls.push(`  acc = (acc + processTool_${i}(sample, i + ${i})) | 0;`);
  }
  writeFileSync(
    flatPath,
    `const frames = [
  JSON.stringify({ type: "delta", text: "patch_12 tool_0 token_42 file_7" }),
  JSON.stringify({ type: "delta", text: "delta_99 tool_128 token_100 file_3" }),
  JSON.stringify({ type: "done", usage: { input: 1024, output: 512 } }),
];
${flatFuncs.join("\n")}
let acc = 0;
for (let i = 0; i < frames.length; i++) {
  const parsed = JSON.parse(frames[i]);
  const sample = typeof parsed.text === "string" ? parsed.text : JSON.stringify(parsed);
${flatCalls.join("\n")}
}
console.log(\`CLI_AGENT_OK modules=${moduleCount} acc=\${acc}\`);
`,
  );
  return flatPath;
}

if (import.meta.main) {
  const outDir = join(process.cwd(), "bench/aot/.generated/cli_agent");
  const flat = generateCliAgentWorkspace(outDir, Number(process.env.AOT_BENCH_MODULES || "250"));
  const hash = createHash("sha256").update(flat).digest("hex").slice(0, 8);
  console.log(`Generated CLI agent workload at ${flat} (${hash})`);
}
