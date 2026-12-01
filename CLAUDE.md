# agent-sandbox — Claude-Specific Instructions

See [AGENTS.md](./AGENTS.md) for shared project context, architecture, and coding conventions.

## Claude Code Configuration

- Inside the sandbox, `CLAUDE_CONFIG_DIR=/home/agent/.agent-config/claude`: your
  settings, skills (`skills/`), sessions and `.claude.json` all live there.
- It is persisted via the `agent-sandbox-config` Docker volume, shared by all projects.

## When Modifying How Agents Are Launched

- `run`, `claude` and `pi` share one start path: `prepare_start()` in `vm.sh`.
  The agents additionally share `run_agent()`, driven by the `AGENTS` table at
  the top of the file. Change it once and everything stays in parity — do not
  reintroduce per-agent or per-command copies.
- `run_agent` uses `docker run -it --rm` so the agent stays attached to
  stdin/stdout; `run` uses `docker run -d -it --rm`. There is no Compose.
- Arguments after `--` are appended to the agent's own command line, so
  `./vm.sh claude <project> -- --model opus` works.
- Extra mounts (`-m`, `HOST_MOUNTS`) reach an agent through the 4th `AGENTS`
  column, its "allow this folder" flag, passed as `<flag>=<folder>`.
- Adding another harness = one line in `AGENTS` + an install in the
  `Dockerfile` + (if it has config) an `ENV` pointing its config directory into
  `/home/agent/.agent-config/<name>`, created by the `mkdir -p` next to it.
