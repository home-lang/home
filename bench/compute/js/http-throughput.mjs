// Local loopback HTTP request/s throughput kernel (portable across Home, Bun, Node, Deno)
// Default requests = 1000 (pass argv[2] to override).

import http from "node:http";

const totalRequests = Number.parseInt(process.argv[2] ?? "1000", 10);
const concurrency = 16;
const payload = JSON.stringify({ ok: true, service: "home-bench", version: 1 });

const server = http.createServer((req, res) => {
  res.writeHead(200, {
    "connection": "keep-alive",
    "content-length": Buffer.byteLength(payload),
    "content-type": "application/json",
  });
  res.end(payload);
});

await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
const address = server.address();
const port = typeof address === "object" && address ? address.port : 0;

const agent = new http.Agent({ keepAlive: true, maxSockets: concurrency });
let issued = 0;
let completed = 0;
let bytesTotal = 0;

function sendOne() {
  return new Promise((resolve, reject) => {
    const req = http.request(
      { agent, host: "127.0.0.1", method: "GET", path: "/health", port },
      (res) => {
        res.on("data", (chunk) => {
          bytesTotal += chunk.length;
        });
        res.on("end", () => {
          completed++;
          resolve();
        });
      },
    );
    req.on("error", reject);
    req.end();
  });
}

async function worker() {
  while (issued < totalRequests) {
    issued++;
    await sendOne();
  }
}

await Promise.all(Array.from({ length: concurrency }, () => worker()));
agent.destroy();
await new Promise((resolve) => server.close(resolve));
console.log(`${completed} ${bytesTotal}`);
