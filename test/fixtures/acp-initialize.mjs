// acp-initialize.mjs HARNESS_DIR AGENT... — for each agent, resolve the launch command through the
// pi-acp-harness registry (built-ins plus the cwd's .pi-dispatch/config.json, as pi's dispatch tools
// do), spawn it with the harness's environment, send one ACP initialize request and print one line:
//   acp <name> ok launch=<argv> proc=<cmdlines in its process group> protocol=<n> agent=<name>@<version>
//   acp <name> exit code=<n> stderr=<first line>      (it exited before answering)
//   acp <name> error <message>                        (also: a reply that is not a JSON-RPC 2.0 success)
// No session is created, so no login or model is involved.
import { spawn, spawnSync } from "node:child_process";
import { readFileSync, readdirSync } from "node:fs";
import { createInterface } from "node:readline";

const [harness, ...names] = process.argv.slice(2);
const { loadRegistry } = await import(`${harness}/src/core/registry.js`);
const registry = loadRegistry(process.cwd(), { trusted: true });

function groupCmdlines(pgid) {
  const found = [];
  for (const pid of readdirSync("/proc").filter((d) => /^\d+$/.test(d))) {
    try {
      const stat = readFileSync(`/proc/${pid}/stat`, "utf8");
      if (Number(stat.slice(stat.lastIndexOf(")") + 2).split(" ")[2]) !== pgid) continue;
      found.push(readFileSync(`/proc/${pid}/cmdline`, "utf8").split("\0").filter(Boolean).join(" "));
    } catch {}
  }
  return found;
}

function probe(name) {
  const spec = registry.get(name);
  const env = { ...process.env, ...spec.env };
  // WHY: the harness adds CODEX_PATH the same way before every launch.
  const codex = spawnSync("which", ["codex"], { encoding: "utf8" });
  if (codex.status === 0) env.CODEX_PATH ??= codex.stdout.trim();
  const launch = [spec.command, ...spec.args].join(" ");
  return new Promise((resolve) => {
    const child = spawn(spec.command, [...spec.args], { env, stdio: ["pipe", "pipe", "pipe"], detached: true });
    let stderr = "";
    let done = false;
    const finish = (line) => {
      if (done) return;
      done = true;
      clearTimeout(timer);
      try { process.kill(-child.pid, "SIGKILL"); } catch {}
      resolve(`acp ${name} ${line}`);
    };
    const timer = setTimeout(() => finish(`error no initialize response within 60s launch=${launch}`), 60_000);
    child.on("error", (err) => finish(`error ${err.message}`));
    child.on("exit", (code) => finish(`exit code=${code} stderr=${stderr.trim().split("\n")[0]}`));
    child.stderr.on("data", (d) => { stderr += d; });
    child.stdin.on("error", () => {});
    createInterface({ input: child.stdout }).on("line", (line) => {
      let msg;
      try { msg = JSON.parse(line); } catch { return; }
      if (msg?.id !== 1) return;
      const success = msg.jsonrpc === "2.0" && !Object.hasOwn(msg, "error") && msg.result
        && typeof msg.result === "object" && typeof msg.result.protocolVersion === "number";
      if (!success) return finish(`error bad response ${line.slice(0, 300)}`);
      const info = msg.result.agentInfo ?? {};
      const proc = groupCmdlines(child.pid).join(" | ");
      finish(`ok launch=${launch} proc=${proc} protocol=${msg.result.protocolVersion} agent=${info.name}@${info.version}`);
    });
    child.stdin.write(`${JSON.stringify({
      jsonrpc: "2.0", id: 1, method: "initialize",
      params: { protocolVersion: 1, clientCapabilities: {}, clientInfo: { name: "silo-test", version: "0" } },
    })}\n`);
  });
}

for (const name of names) console.log(await probe(name));
