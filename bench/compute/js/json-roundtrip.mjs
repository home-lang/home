// JSON parse/stringify roundtrip benchmark on deterministic structured records
// Default iterations = 200 (pass argv[2] to override).

const iterations = Number.parseInt(process.argv[2] ?? "200", 10);

function buildPayload(count) {
  const items = [];
  for (let i = 0; i < count; i++) {
    items.push({
      active: (i & 1) === 0,
      id: i,
      metrics: { cpu: (i % 97) / 100, mem: 1024 + (i % 512) * 16 },
      name: `service-${i}-prod`,
      tags: [`region-${i % 4}`, `tier-${i % 3}`, `shard-${i % 16}`],
    });
  }
  return { count, items, version: 1 };
}

const seed = JSON.stringify(buildPayload(250));
let checksum = 0;
for (let i = 0; i < iterations; i++) {
  const parsed = JSON.parse(seed);
  checksum += parsed.items[i % parsed.items.length].metrics.mem;
  const serialized = JSON.stringify(parsed);
  checksum += serialized.length;
}
console.log(`${iterations} ${checksum}`);
