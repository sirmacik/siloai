# Contributing to siloai

This guide covers local setup, required checks, and commit rules.

## Setup

You need Bash 4 or later (macOS: `brew install bash`), Git, `jq`, `curl`, `sqlite3`, Go (matching `core/go.mod`), and rootless Podman or Docker.

```bash
git clone https://github.com/sirmacik/siloai.git
cd siloai
```

Build the local `silo-core` binary and run the Go unit tests:

```bash
cd core && go test ./...
```

Run the shellcheck gate and syntax checks:

```bash
bash test/shellcheck-gate.sh --exclude core/vendor . test/fixtures/shellcheck-baseline.tsv
```

## Make a change

1. Open an issue before adding a feature or changing security boundaries.
2. Keep each pull request focused on one concern.
3. Add or update tests for every behavior change. Start bug fixes with a failing test.
4. Keep secrets off command-line arguments (`argv`), logs, and container images; pass them by environment variable name (`-e VAR`) to containers and via `0600` files over `scp` to VMs.
5. Sign off every commit with `git commit -s`, and disclose LLM help with `Assisted-by: LLM`. Read [Sign-off and AI assistance](#sign-off-and-ai-assistance).
6. Update `docs/` and `README.md` when CLI syntax, `silo.yaml`, `config.toml`, or security guarantees change.

## Commit messages

Use [Conventional Commits](https://www.conventionalcommits.org): `type(scope): summary`, such as `fix(auth): validate target home before refresh`. Use the imperative mood in the summary and keep it to 72 characters or fewer. Explain why in the body.

End the message with trailers in this order:

```text
Assisted-by: LLM
Signed-off-by: Your Name <you@example.com>
```

Add `Assisted-by: LLM` only when an LLM helped with the change. `Signed-off-by:` is always the last line.

## Sign-off and AI assistance

This project follows the human-accountability rules of the Linux kernel and GCC.

- A human is responsible for every commit. You must understand each line you submit, run the checks yourself, and answer review questions about the change.
- `Signed-off-by:` certifies the [Developer Certificate of Origin](https://developercertificate.org/). Use your real name and an email address you control. Only a human adds it, or explicitly directs an agent in the session to apply it after reviewing the exact change.
- If an LLM generated or materially changed code, tests, docs, or diagrams, add `Assisted-by: LLM` above `Signed-off-by:`. Do not add a vendor, product, or model name.
- In the commit body or pull request, state plainly what you designed, changed, and verified versus what the LLM drafted. Name only checks you actually ran on that change.
- Never use `Co-authored-by:` for an AI tool, agent, or model. Use `Co-authored-by:` only for human co-authors.
- Never include host paths, personal usernames, session IDs, transcript filenames, or private repository names in commits, tests, or documentation.

## License

Contributions fall under the Apache License, Version 2.0 (`Apache-2.0`), the project license. See [LICENSE](LICENSE).
