# Installing this skill

The skill is a self-contained folder (`SKILL.md` plus `references/`). It ships with siloai under
`skills/silo-project-setup/` and in every siloai pack.

Copy the whole folder, keeping its name, into the skills directory of the agent that should use it:

| Agent | Directory |
|---|---|
| Any agent that reads the shared Agent Skills location | `~/.agents/skills/silo-project-setup/` |
| Claude Code (user scope) | `~/.claude/skills/silo-project-setup/` |
| Claude Code (one repository) | `<repo>/.claude/skills/silo-project-setup/` |
| Other agents | that agent's own skills directory |

```sh
siloai=/path/to/siloai                         # your siloai checkout or unpacked pack
mkdir -p ~/.agents/skills
cp -R "$siloai/skills/silo-project-setup" ~/.agents/skills/
```

If the user manages agent configuration with a generator (for example Rulesync) or dotfiles, add the
folder to that source instead of copying it into a generated directory.

The skill triggers by its description ("set up silo in this directory", "sandbox this repo",
"silo init", "build a silo image"). It runs on the host, where `silo` is installed; it is not meant to
run inside a silo container. Reinstall it after a siloai update so its commands match the installed
`silo`.
