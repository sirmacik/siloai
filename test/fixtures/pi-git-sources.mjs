// Regenerates pi-git-sources.tsv from pi's own parser:
//   node test/fixtures/pi-git-sources.mjs <pi-coding-agent>/dist/utils/git.js < sources.txt
// WHY: test/38 checks lib/pi_source.py against this table offline; pi itself is not on the test host.
// The dir column is pi's getGitInstallPath (resolve(installRoot, host, path)) relative to the install root.
import { readFileSync } from "node:fs";
import { relative, resolve } from "node:path";
import { pathToFileURL } from "node:url";

const { parseGitUrl } = await import(pathToFileURL(process.argv[2]).href);
const root = "/opt/pi-agent/git";
console.log('# source\tidentity\tdir\tref (pi 1.8.0 parseGitUrl output; "None" = not a git source; an unpinned source has no ref column; regenerate with test/fixtures/pi-git-sources.mjs)');
for (const source of readFileSync(0, "utf8").split("\n").filter(Boolean)) {
  const git = parseGitUrl(source);
  const row = git ? [source, `git:${git.host}/${git.path}`, relative(root, resolve(root, git.host, git.path))] : [source, "None"];
  if (git?.ref) row.push(git.ref);
  // WARN: a field with edge whitespace or a tab/newline cannot be written verbatim and still parse back,
  // so it is refused here; test/38 covers such sources inline.
  const bad = row.find((field) => /^\p{White_Space}|\p{White_Space}$|[\t\r\n]/u.test(field));
  if (bad !== undefined) {
    console.error(`pi-git-sources: ${JSON.stringify(source)} yields field ${JSON.stringify(bad)} with edge or control whitespace; test it inline instead`);
    process.exit(1);
  }
  console.log(row.join("\t"));
}
