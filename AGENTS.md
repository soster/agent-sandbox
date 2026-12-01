# Agent Sandbox — Agent Instructions

## What This Project Is

A Docker-based sandboxed environment for running AI coding agents (Claude Code, pi) in isolation. Agents get a full dev environment (shell, Python with uv, Node.js, a C toolchain, git, gh) without access to the host's home directory, SSH keys, or other projects.

## Architecture

```
agent-sandbox/
├── Dockerfile           # Debian base + tools + agents, non-root "agent" user
├── vm.sh                # Wrapper script — all container lifecycle operations
├── seed/                # Optional starting content of a new config volume
├── tests/vm-test.sh     # Unit tests for vm.sh (docker is stubbed, not needed)
├── .dockerignore        # Build context is only the Dockerfile and seed/
├── docs/                # Original design spec and implementation plan (historical)
└── .gitignore
```

There is no entrypoint and no Compose file: `vm.sh` starts every container with
a plain `docker run --rm`.

### Key Concepts

- **Project mount:** the project is bind-mounted at its own absolute host path,
  which is also the working directory. Agents key sessions and memory by working
  directory, so a shared path like `/workspace` would mix every project's history.
- **Config volume:** the `agent-sandbox-config` named volume is mounted at
  `/home/agent/.agent-config`. Each agent is pointed into it by its own variable,
  set in the `Dockerfile`: `CLAUDE_CONFIG_DIR=…/claude` (holds `.claude.json`
  too) and `PI_CODING_AGENT_DIR=…/pi`. No symlinks. Both directories exist in the
  image, owned by `agent`, so Docker seeds a new volume with them and that ownership.
- **Volume seed:** the `Dockerfile` copies `seed/` to `/home/agent/.agent-config`,
  and Docker fills a new, empty volume from the image. So `seed/pi/settings.json`
  (pi `packages`, default provider/model) becomes the start of every new volume;
  pi installs the listed packages on first start. Personal seed files are
  gitignored, only `*.example.*` and `seed/README.md` are tracked (and excluded
  from the image by `.dockerignore`). Existing volumes are never touched. Never
  put credentials in `seed/`: it is baked into the image.
- **One start path:** `prepare_start()` does everything `run` and the agent
  subcommands share — validate the project, refuse if its container is running,
  build the spec, assemble `CONTAINER_ARGS`. `cmd_run` adds `-d -it` and the
  optional command; `run_agent` adds `-it` and the agent binary.
- **Agent subcommands:** `claude` and `pi` both route through `run_agent()`. The
  `AGENTS` table at the top of `vm.sh` maps subcommand → binary → label → dir flag.
  The dir flag (`--add-dir` for Claude, empty for pi) is passed as
  `<flag>=<folder>` once per extra mount; always the `=` form, because Claude's
  `--add-dir` is variadic and would swallow a prompt passed after `--`.
- **Extra mounts (`-m`, `HOST_MOUNTS`):** other repos, mounted at their own host
  path (`add_extra_mount()` → `SPEC_MOUNTS`), read-write or `:ro`. `-m` paths are
  relative to the current directory, `.env` paths to the project. A missing
  folder is an error (`die`), unlike a missing `HOST_SKILLS` folder (warning).
- **Container spec:** `build_container_spec()` resolves host DNS, `HOST_EXTRA_HOSTS`
  and `.env`/`-e` variables into `SPEC_DNS`/`SPEC_HOSTS`/`SPEC_ENV`;
  `render_docker_args()` turns them into flags. Never duplicate that resolution
  logic — extend the spec instead.
- **Host skills (`HOST_SKILLS`):** opt-in, comma-separated host folders. Like
  `HOST_EXTRA_HOSTS` it configures the sandbox and is never passed in as a
  variable (all such keys are listed in `SANDBOX_KEYS`). `host_skill_dirs()` follows each
  entry's symlinks to the real folder (Docker would mount a link as a dangling
  link), keeps only folders with a `SKILL.md`, and each skill is bind-mounted
  read-only at every path in `SKILL_TARGETS`. Uses `--mount`, not `-v`, so a `:`
  in a host path cannot split the spec.
- **Container naming:** `container_name()` sanitizes the project path to a valid Docker name.

## Building and Testing

```bash
# Build the image
docker build -t agent-sandbox:latest .

# Quick smoke test
docker run --rm agent-sandbox:latest bash -c 'node --version && python3 --version && uv --version && gh --version'
docker run --rm agent-sandbox:latest bash -c 'claude --version && pi --version'

# Unit tests for vm.sh (no Docker required)
./tests/vm-test.sh

# Test vm.sh usage
./vm.sh
```

Run `./tests/vm-test.sh` after any change to `vm.sh`. It sources the script, so
`vm.sh` must keep dispatching only under `if [ "${BASH_SOURCE[0]}" = "${0}" ]`.
The tests replace `docker` with a shell function that records each call, and
assert on the exact `docker run` arguments.

## Coding Conventions

### vm.sh
- Bash strict mode: `set -euo pipefail`
- Must run under macOS's bash 3.2: no `declare -g`, no associative arrays, and
  expand possibly-empty arrays as `${arr[@]+"${arr[@]}"}` (plain `"${arr[@]}"`
  is an unbound-variable error under `set -u`)
- Functions use `local` for all variables
- Args parsed into `PARSED_*` globals by the single `parse_args`; everything
  after `--` lands in the `PARSED_CMD` array
- Container settings resolved into `SPEC_*` globals by `build_container_spec()`
- Docker arguments are always arrays, never strings, so paths with spaces survive
- Image name and config volume controlled by `IMAGE_NAME` / `CONFIG_VOLUME` at top of file

### Dockerfile
- Debian trixie-slim base; every version (base tag, Node, uv, gh, each agent) is
  a pinned `ARG` at the top — never install an unpinned `latest`
- Node and uv are copied from their official images (`node:<v>-trixie-slim`,
  `ghcr.io/astral-sh/uv:<v>`); Node needs `libatomic1` from apt
- gh comes from GitHub's apt repository, pinned with `gh=<version>`; Debian's
  own `gh` package is years behind
- All apt installs in single `RUN` with cleanup
- `.dockerignore` allows only `seed/` into the build context, so `.env` files
  never reach the build; a new `COPY` source must be allowed there too
- Claude Code via Anthropic's native installer as the `agent` user, pinned to
  `CLAUDE_CODE_VERSION`; the same `RUN` deletes the `~/.claude` it leaves behind
  (config belongs in the volume)
- pi via npm, root-owned; `DISABLE_AUTOUPDATER=1` — update by bumping the `ARG`
- Non-root user `agent` (UID 1000) with passwordless sudo
- Git identity for agent commits (`agent@agent-sandbox.local`) set with
  `git config --system`: a `--global` in a root `RUN` lands in `/root/.gitconfig`

### General
- Cross-platform: macOS (Docker Desktop or Colima) and Linux — no platform-specific code
- No Docker socket mounted — container cannot control Docker
- Port exposure is explicit via `-p` flags, never automatic
- Keep README.md as the single source of truth for end-user documentation

## Important Constraints

- Do not add `code-server` back to the Dockerfile — it was removed due to compatibility issues
- Config volume management uses `./vm.sh config` — agents should not assume direct volume access
- Containers run with `--rm` and hold no state: config is in the volume, code on the host
- `resolve_project()` normalises existing paths (`.`, `..`, slashes) but keeps symlinks, so container names stay stable
- `run` and the agent subcommands refuse to start while the project's container is running; they never `docker rm -f` a running container
- `container_name()` maps every non-alphanumeric character to `_`, so `my-project` becomes `my_project`. Changing this orphans existing containers
