import http from "node:http";

const port = Number.parseInt(process.env.PORT ?? "0", 10);
const body = '{"ok":true}';
const bodyLen = Buffer.byteLength(body);

const server = http.createServer((req, res) => {
  res.writeHead(200, {
    "connection": "keep-alive",
    "content-length": bodyLen,
    "content-type": "application/json",
  });
  res.end(body);
});

server.listen(port, "127.0.0.1", () => {
  const addr = server.address();
  const actualPort = typeof addr === "object" && addr ? addr.port : port;
  console.log(`READY ${actualPort}`);
});
