// mcp-browser-probe.mjs <mcp.json> <server> <url> <marker> — connect to one server from a seeded
// mcpServers file (url = Streamable HTTP, command = stdio), navigate to <url>, take a screenshot.
// Prints one JSON line: {server, transport, tools, navigated, image: {mime, bytes, png}}; exit 0 only
// when the page text contains <marker> and the screenshot is a decodable PNG/JPEG image.
import { spawn } from "node:child_process";
import { readFileSync } from "node:fs";

const [configPath, name, target, marker] = process.argv.slice(2);
const server = JSON.parse(readFileSync(configPath, "utf8")).mcpServers?.[name];
if (!server) { console.error(`probe: no server ${name} in ${configPath}`); process.exit(2); }
const home = process.env.HOME;
const expand = (v) => (typeof v === "string" && v.startsWith("~/") ? `${home}/${v.slice(2)}` : v);
const deadline = setTimeout(() => { console.error("probe: timed out"); process.exit(3); }, 240_000);

function httpClient(url) {
  let session = "";
  return {
    async request(message) {
      const headers = { "content-type": "application/json", accept: "application/json, text/event-stream" };
      if (session) headers["mcp-session-id"] = session;
      const response = await fetch(url, { method: "POST", headers, body: JSON.stringify(message) });
      session = response.headers.get("mcp-session-id") || session;
      if (message.id === undefined) return null;
      if (!response.ok) throw new Error(`HTTP ${response.status}: ${await response.text()}`);
      const body = await response.text();
      if ((response.headers.get("content-type") || "").includes("text/event-stream")) {
        for (const line of body.split("\n")) {
          if (!line.startsWith("data:")) continue;
          const parsed = JSON.parse(line.slice(5));
          if (parsed.id === message.id) return parsed;
        }
        throw new Error("no response in event stream");
      }
      return JSON.parse(body);
    },
    close() {},
  };
}

function stdioClient(command, args, env) {
  const child = spawn(expand(command), (args || []).map(expand), {
    env: { ...process.env, ...(env || {}) }, stdio: ["pipe", "pipe", "pipe"], detached: true,
  });
  let buffer = "";
  const waiting = new Map();
  let stderr = "";
  child.stderr.on("data", (d) => { stderr = (stderr + d).slice(-4000); });
  child.stdout.on("data", (chunk) => {
    buffer += chunk;
    let index;
    while ((index = buffer.indexOf("\n")) >= 0) {
      const line = buffer.slice(0, index).trim();
      buffer = buffer.slice(index + 1);
      if (!line) continue;
      const parsed = JSON.parse(line);
      if (parsed.id !== undefined && waiting.has(parsed.id)) { waiting.get(parsed.id)(parsed); waiting.delete(parsed.id); }
    }
  });
  child.on("exit", (code) => {
    for (const resolve of waiting.values()) resolve({ error: { message: `server exited ${code}: ${stderr}` } });
  });
  return {
    request(message) {
      child.stdin.write(JSON.stringify(message) + "\n");
      if (message.id === undefined) return Promise.resolve(null);
      return new Promise((resolve) => waiting.set(message.id, resolve));
    },
    close() { try { process.kill(-child.pid, "SIGTERM"); } catch {} },
  };
}

const client = server.url ? httpClient(server.url) : stdioClient(server.command, server.args, server.env);
let next = 1;
async function call(method, params) {
  const reply = await client.request({ jsonrpc: "2.0", id: next++, method, params });
  if (reply.error) throw new Error(`${method}: ${JSON.stringify(reply.error)}`);
  return reply.result;
}
const text = (result) => (result.content || []).filter((c) => c.type === "text").map((c) => c.text).join("\n");

try {
  await call("initialize", { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "silo-probe", version: "1" } });
  await client.request({ jsonrpc: "2.0", method: "notifications/initialized" });
  const tools = (await call("tools/list", {})).tools.map((t) => t.name);
  let navigated, shot;
  if (tools.includes("browser_navigate")) {
    await call("tools/call", { name: "browser_navigate", arguments: { url: target } });
    navigated = text(await call("tools/call", { name: "browser_snapshot", arguments: {} }));
    shot = await call("tools/call", { name: "browser_take_screenshot", arguments: {} });
  } else {
    // chrome-devtools-mcp 1.13 addresses every page tool by the numeric id list_pages prints ("1: about:blank").
    const pageId = Number((text(await call("tools/call", { name: "list_pages", arguments: {} })).match(/^(\d+):/m) || [])[1]);
    await call("tools/call", { name: "navigate_page", arguments: { pageId, type: "url", url: target } });
    navigated = text(await call("tools/call", { name: "take_snapshot", arguments: { pageId } }));
    shot = await call("tools/call", { name: "take_screenshot", arguments: { pageId } });
  }
  const image = (shot.content || []).find((c) => c.type === "image");
  const bytes = image ? Buffer.from(image.data, "base64") : Buffer.alloc(0);
  const png = bytes.subarray(0, 8).equals(Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]));
  const jpeg = bytes[0] === 0xff && bytes[1] === 0xd8;
  const report = { server: name, transport: server.url ? "http" : "stdio", tools: tools.length,
                   navigated: navigated.includes(marker), ...(navigated.includes(marker) ? {} : { text: navigated.slice(0, 600) }), image: { mime: image?.mimeType || "", bytes: bytes.length, png, jpeg } };
  console.log(JSON.stringify(report));
  client.close();
  clearTimeout(deadline);
  process.exit(report.navigated && (png || jpeg) && bytes.length > 100 ? 0 : 1);
} catch (error) {
  console.error(`probe: ${error.message}`);
  client.close();
  process.exit(1);
}
