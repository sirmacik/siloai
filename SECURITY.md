# Security policy

## Supported versions

Only the latest commit on `main` and the latest tagged release receive security fixes.

## Report a vulnerability

Report security issues privately through GitHub private vulnerability reporting: open the **Security** tab of this repository and choose **Report a vulnerability**. Do not open a public issue.

Include:

- the affected version or commit
- steps or a minimal project that reproduces the problem
- what an attacker can do and what they must control

After a fix is released, the advisory credits you unless you ask to stay anonymous.

## What is in scope

Reports that break the isolation siloai promises are in scope:

- **Container and VM boundary.** An agent escaping the rootless container or the throwaway VM, or reaching host files that were not mounted.
- **Secret handling.** Secrets reaching an argv, an image layer, a log or a path outside the intended container or VM.
- **Workspace confinement.** Writes that leave the project workspace through symlinks or crafted configuration.
- **Network policy.** Traffic that bypasses a configured network restriction.

## What is out of scope

- Actions an agent takes inside its own sandbox with the permissions you granted.
- Prompt injection from project files, task text or agent output.
- Vulnerabilities in a container runtime, QEMU or an agent CLI. Report those to their maintainers.
- Account actions a provider takes for how you use its CLI or subscription.
