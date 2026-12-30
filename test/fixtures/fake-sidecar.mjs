// Fake CDP and MCP endpoints on 127.0.0.1 for the readiness probe of lib/browser.py (ticket-136,
// test/40-browser-sidecar.sh). usage: node fake-sidecar.mjs <mode>; prints "<cdpPort> <mcpPort>" once both listen.
import http from "node:http";
const mode = process.argv[2];
const ok = {jsonrpc: "2.0", id: 1, result: {protocolVersion: "2025-06-18", serverInfo: {name: "fake", version: "1"}, capabilities: {}}};
const replies = {
  "ok-json": [200, "application/json", JSON.stringify(ok)],
  "ok-sse": [200, "text/event-stream", `event: message\ndata: ${JSON.stringify(ok)}\n\n`],
  "error-mentions-serverInfo": [200, "application/json", JSON.stringify({jsonrpc: "2.0", id: 1, error: {code: -32603, message: "no serverInfo available"}})],
  "error-and-result": [200, "application/json", JSON.stringify({...ok, error: {code: 1, message: "x"}})],
  "result-without-serverInfo": [200, "application/json", JSON.stringify({jsonrpc: "2.0", id: 1, result: {note: "serverInfo"}})],
  "wrong-id": [200, "application/json", JSON.stringify({...ok, id: 2})],
  "sse-two-data": [200, "text/event-stream", `data: ${JSON.stringify(ok)}\n\ndata: ${JSON.stringify(ok)}\n\n`],
  "not-json": [200, "application/json", "serverInfo"],
  "http-500": [500, "application/json", JSON.stringify(ok)],
  "no-session-id": [200, "application/json", JSON.stringify(ok)],
  "delete-500": [200, "application/json", JSON.stringify(ok)],
  "cdp-no-ws": [200, "application/json", JSON.stringify(ok)],
};
if (!replies[mode]) { console.error(`unknown mode ${mode}`); process.exit(2); }
const cdp = http.createServer((q, s) => {
  const v = mode === "cdp-no-ws" ? {Browser: "Chrome/1"} : {Browser: "Chrome/1", webSocketDebuggerUrl: "ws://127.0.0.1/x"};
  s.writeHead(200, {"content-type": "application/json"}); s.end(JSON.stringify(v));
});
const mcp = http.createServer((q, s) => {
  if (q.method === "DELETE") { s.writeHead(mode === "delete-500" ? 500 : 200); s.end(); return; }
  const [code, ct, body] = replies[mode];
  const h = {"content-type": ct};
  if (mode !== "no-session-id") h["mcp-session-id"] = "sid-1";
  q.resume(); q.on("end", () => { s.writeHead(code, h); s.end(body); });
});
await Promise.all([new Promise((r) => cdp.listen(0, "127.0.0.1", r)), new Promise((r) => mcp.listen(0, "127.0.0.1", r))]);
console.log(`${cdp.address().port} ${mcp.address().port}`);
