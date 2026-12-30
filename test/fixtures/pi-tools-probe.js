// pi extension for tests: at session start, write every registered tool as "<name>\t<source path>"
// to $SILO_TOOLS_OUT, so a test can see which extensions loaded without a model call.
import { writeFileSync } from "node:fs";

export default function (pi) {
  pi.on("session_start", () => {
    const lines = pi.getAllTools().map((tool) => `${tool.name}\t${tool.sourceInfo?.path ?? ""}`);
    writeFileSync(process.env.SILO_TOOLS_OUT, `${lines.join("\n")}\n`);
  });
}
