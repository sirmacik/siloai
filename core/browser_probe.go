package main

const browserProbe = `
const ms = 3000, bad = [];
try {
  const v = await (await fetch("http://127.0.0.1:9222/json/version", {signal: AbortSignal.timeout(ms)})).json();
  if (typeof v.webSocketDebuggerUrl !== "string" || !v.Browser) bad.push("cdp");
} catch { bad.push("cdp"); }
try {
  const url = "http://127.0.0.1:8931/mcp";
  const r = await fetch(url, {method: "POST", signal: AbortSignal.timeout(ms),
    headers: {"content-type": "application/json", accept: "application/json, text/event-stream"},
    body: JSON.stringify({jsonrpc: "2.0", id: 1, method: "initialize", params: {protocolVersion: "2025-06-18",
      capabilities: {}, clientInfo: {name: "silo-browser-probe", version: "1"}}})});
  const body = await r.text();
  const lines = body.split("\n").filter((l) => l.startsWith("data:"));
  if (lines.length > 1) throw new Error("more than one SSE data line");
  const reply = JSON.parse(lines.length ? lines[0].slice(5) : body);
  if (!r.ok || reply.jsonrpc !== "2.0" || reply.id !== 1 || "error" in reply
      || typeof reply.result?.serverInfo?.name !== "string") bad.push("playwright-mcp");
  const sid = r.headers.get("mcp-session-id");
  if (sid) await fetch(url, {method: "DELETE", headers: {"mcp-session-id": sid}, signal: AbortSignal.timeout(ms)}).catch(() => {});
} catch { bad.push("playwright-mcp"); }
console.log(bad.join(" "));
`
