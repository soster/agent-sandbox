# agent-sandbox

Sandboxed Docker environment for running AI coding agents (Claude Code, pi) in isolation from your host system.

## Why

Coding agents run with full filesystem access on your machine — including SSH keys, dotfiles, passwords, and other projects. Agent Sandbox gives agents a complete dev environment while hiding everything else.

**What agents get:**
- Full shell with common tools (bash, git, curl, vim, jq, ripgrep, tmux, tree, ...)
- Python 3 with pip, venv and uv
- A C/C++ toolchain (`build-essential`) for native npm/pip modules
- GitHub CLI (`gh`)
- Browser automation: [`agent-browser`](https://github.com/vercel-labs/agent-browser) with Debian's Chromium (used by the pi extension `pi-agent-browser-native`)
- Node.js LTS with npm (pinned, from the official Node image)
- Claude Code and pi pre-installed, at pinned versions
- Full outbound internet access
- Your project directory, mounted at the same path as on your machine

**What agents don't get:**
- Your home directory, SSH keys, or system files
- Access to Docker (no Docker socket mounted)
- Any credentials unless you explicitly pass them via `-e`

## Prerequisites

- Docker (Docker Desktop on macOS, plain Docker daemon on Linux)
- On macOS without Docker Desktop: install Colima (`brew install colima && colima start`)

## Quick Start

```bash
# Clone and build
git clone https://github.com/soster/agent-sandbox.git
cd agent-sandbox
docker build -t agent-sandbox:latest .

# Run a project in a sandboxed container
./vm.sh run ~/git/my-project -p 8080:8080

# Run commands inside the container
./vm.sh exec ~/git/my-project node --version
./vm.sh exec ~/git/my-project python3 --version

# Stop and clean up
./vm.sh stop ~/git/my-project
./vm.sh rm ~/git/my-project
```

## Commands

| Command | Description |
|---------|-------------|
| `./vm.sh run <project>` | Start container with project mounted |
| `./vm.sh claude <project>` | Start container and run Claude Code |
| `./vm.sh pi <project>` | Start container and run pi |
| `./vm.sh exec <project> <cmd>` | Run command in running container |
| `./vm.sh stop <project>` | Stop container |
| `./vm.sh logs <project>` | View container logs |
| `./vm.sh rm <project>` | Stop and remove container, and the project's own `.venv` / `node_modules` volumes |
| `./vm.sh config` | Interactive shell into config volume |

### Options

| Option | Description |
|--------|-------------|
| `-p host:container` | Map port (repeatable) |
| `-e KEY=VALUE` | Set environment variable (repeatable) |
| `-e HOST_EXTRA_HOSTS="host:ip"` | Add static hostname entries (comma-separated) |
| `-- <args>` | Pass arguments to the agent, or override the command (`run`) |

`HOST_EXTRA_HOSTS` configures the sandbox itself and is never passed into the
container as an environment variable.

Everything after `--` goes to the agent verbatim, so any of its own flags work:

```bash
./vm.sh pi ~/git/my-project -- --provider anthropic --thinking high
./vm.sh claude ~/git/my-project -- --model opus
./vm.sh run ~/git/my-project -- npm test
```

## Examples

**Run a project with web server access:**
```bash
./vm.sh run ~/git/my-app -p 3000:3000 -p 8080:8080
```

**Run Claude Code with API key:**
```bash
./vm.sh claude ~/git/my-project \
  -e ANTHROPIC_API_KEY=sk-ant-...
```

**Run pi:**
```bash
./vm.sh pi ~/git/my-project
```

**Run pi with local network host:**
```bash
./vm.sh pi ~/git/my-project \
  -e HOST_EXTRA_HOSTS="example:192.168.178.2"
```

**Run a custom command:**
```bash
./vm.sh run ~/git/my-project -- npm test
```

**Manage agent skills and config:**
```bash
./vm.sh config
# You're in a shell with the config volume mounted at ~/.agent-config
# Edit skills, add configs, install plugins — they persist across containers
```

**Run multiple projects simultaneously:**
```bash
# Terminal 1
./vm.sh run ~/git/project-a -p 3000:3000

# Terminal 2
./vm.sh run ~/git/project-b -p 8080:8080
```

Each project gets its own container with a unique name derived from the project path. Starting a project whose container is already running is refused; use `vm.sh exec` to work inside it, or `vm.sh stop` first.

### Working with several repos

Mount more folders next to the project with `-m` (repeatable); add `:ro` to make one read-only:

```bash
./vm.sh claude ~/git/app -m ~/git/shared-lib -m ~/git/docs:ro
```

or keep the list in the project's `.env` (relative paths are relative to the project):

```
HOST_MOUNTS=../shared-lib,../docs:ro
```

- Each folder is mounted at **its own path**, like the project, so relative references between repos (`../shared-lib`, a `"file:../shared-lib"` dependency) work exactly as on your machine. Folders you don't list stay invisible.
- The project stays in charge: container name, session history and `.env` come from it.
- Claude Code only edits freely inside its working directory, so `vm.sh claude` passes `--add-dir=<folder>` for every extra folder. pi needs nothing.
- `-m` flags add to `HOST_MOUNTS`; `HOST_MOUNTS` follows the same precedence as `HOST_SKILLS` (`-e` beats `.env` beats an exported value). A folder that does not exist is an error.

## Typical Workflow

```bash
# 1. Start a container for your project
./vm.sh run ~/git/my-project -p 3000:3000

# 2. Run Claude Code or pi inside it
./vm.sh exec ~/git/my-project claude
./vm.sh exec ~/git/my-project pi

# 3. Or use the convenience commands (interactive TTY)
./vm.sh claude ~/git/my-project -e ANTHROPIC_API_KEY=sk-ant-...
./vm.sh pi ~/git/my-project

# 4. When done, stop or remove
./vm.sh stop ~/git/my-project   # stops the container (it is removed on stop)
./vm.sh rm ~/git/my-project     # removes it now, with its .venv / node_modules volumes
```

## Connecting to Local AI Providers

If you run AI inference servers locally (LM Studio, Ollama, llama.cpp, etc.), the container can reach them using `host.docker.internal` instead of `localhost`:

1. Open the config shell: `./vm.sh config`
2. Edit the agent's provider settings in the volume (pi: `~/.agent-config/pi/`, see [Running pi](#running-pi); Claude Code: `~/.agent-config/claude/settings.json`)
3. Replace `localhost` / `127.0.0.1` with `host.docker.internal`

For example, an LM Studio server at `http://localhost:1234/v1` becomes `http://host.docker.internal:1234/v1`.

This works on both Docker Desktop and Colima.

### Local Network Hosts

The container inherits your host's IPv4 DNS servers. For hosts on your local network that aren't resolvable through standard DNS (e.g., mDNS `.local` addresses), use `HOST_EXTRA_HOSTS` to add static hostname entries:

```bash
./vm.sh pi ~/git/my-project \
  -e HOST_EXTRA_HOSTS="mini:192.168.178.138"
```

This adds `mini` → `192.168.178.138` to the container's `/etc/hosts`, so your provider config can use `http://mini:8001/v1`. You can pass multiple entries separated by commas:

```bash
-e HOST_EXTRA_HOSTS="mini:192.168.178.138,ollama-server:192.168.1.50"
```

### Using `.env` Files

`vm.sh` loads `<project>/.env` automatically for the `run`, `claude` and `pi` commands. Surrounding quotes around values are stripped, and CLI flags (`-e`) override `.env` values. Each variable reaches the container once, with its winning value.

Keys starting with `HOST_` configure the sandbox and are never passed in. A key `SANDBOX_<NAME>` sets `<NAME>` **only inside the sandbox** and beats a plain `<NAME>` from `.env`. So one `.env` can serve the app on your machine and in the sandbox:

```
DATABASE_URL=postgres://app:secret@localhost:5433/app          # on your machine
SANDBOX_DATABASE_URL=postgres://app:secret@db:5432/app         # in the sandbox
```

Example `~/git/my-project/.env`:
```
HOST_EXTRA_HOSTS=mini:192.168.178.138
ANTHROPIC_API_KEY=sk-ant-...
```

Then just run:
```bash
./vm.sh pi ~/git/my-project
```

### Services from docker compose (databases, ...)

The sandbox has no Docker, on purpose. When a project's dev script starts a database or other services with `docker compose`, start them **on your machine** and let the sandbox join their network:

```
# <project>/.env
HOST_NETWORK=myapp_default                                      # <compose project>_default
SANDBOX_DATABASE_URL=postgres://app:secret@db:5432/app          # service name, inside port
```

The agent then reaches each service by its compose name and inside port (`db:5432`), not via `localhost` and the published port. `vm.sh` refuses to start when the network does not exist yet, and prints the services it found. Joining a network gives the sandbox access to everything on it — your dev database included.

### Private git repositories

The sandbox has no SSH keys. For dependencies or packages from private git hosts, give it a **read-only** access token per host:

```
# <project>/.env, or exported in ~/.zshrc for every project
HOST_GIT_TOKENS=git.example.com=~/.config/git-read-token,git.other.org=~/.config/other-token
```

Each token file is mounted read-only into the container, and git gets a credential helper for that host that reads it (token as user name, password `x-oauth-basic`, which Forgejo, Gitea and GitHub accept). git, uv, pip and npm then clone over HTTPS. The token never becomes an environment variable, so it stays out of `docker inspect`, but the agent can read the file — use a token that can only read. A configured token file that does not exist is an error.

## What the agent knows about the sandbox

The image tells both agents that they run in this container: `/AGENTS.md` (pi reads `AGENTS.md` from every parent folder of the project) and `/etc/claude-code/CLAUDE.md` (Claude Code's managed instructions) explain that there is no Docker, that the project folder is your real folder, that host paths like `/Library/...` don't exist in here without being broken, and that services and private git hosts need the setup above. Neither can be overridden by the config volume or a project.

For the details of the running container, the agent runs `sandbox-info`: project, extra folders, its own `.venv` / `node_modules`, Docker network and reachable services, git hosts with a token, published ports. `vm.sh` passes these as `AGENT_SANDBOX_*` variables.

## Running pi

[pi](https://www.npmjs.com/package/@earendil-works/pi-coding-agent) is installed in the image. `PI_CODING_AGENT_DIR` points it at `~/.agent-config/pi` in the config volume, where it keeps settings, credentials, installed packages, skills and sessions. It is **isolated from your host `~/.pi`** and persists across containers.

### Always the same provider and packages

Put your pi settings into `seed/pi/settings.json` in this repo and rebuild the image. Every **new** config volume then starts with them, and pi installs the listed packages on its first start:

```bash
cp seed/pi/settings.example.json seed/pi/settings.json   # then edit it
docker build -t agent-sandbox:latest .
```

```json
{
  "defaultProvider": "anthropic",
  "defaultModel": "claude-sonnet-5-5",
  "packages": [
    "npm:@tintinweb/pi-subagents@0.26.3"
  ]
}
```

- Pin versions (`npm:name@1.2.3`, or a git tag) to always get the same ones.
- `seed/pi/settings.json` is gitignored, so the list stays yours. Don't put keys in it; it is baked into the image.
- An existing volume is never overwritten: what you install or change inside the sandbox is kept. To apply a changed seed, edit `~/.agent-config/pi/settings.json` in `./vm.sh config`, or start over with `docker volume rm agent-sandbox-config`. See [`seed/README.md`](seed/README.md).

Without a seed, a fresh volume has no pi settings and pi defaults to the `google` provider. Pick one on the command line, or run `/login` inside pi to store a key in `~/.agent-config/pi/auth.json`:

```bash
./vm.sh pi ~/git/my-project -- --provider anthropic
```

API keys are picked up from the environment, so a project `.env` containing `ANTHROPIC_API_KEY=...` is enough to authenticate.

### Installing packages by hand

Packages you install inside the sandbox persist for all projects, because pi's settings and package folder live in the volume. pi reinstalls a listed package that is missing on its next start:

```bash
./vm.sh pi ~/git/my-project -- install npm:@tintinweb/pi-subagents@0.26.3
```

For packages only one project needs, install with `-l`: pi writes them to `<project>/.pi/settings.json`, which you can commit, and installs them once you trust the project.

To point pi at a local inference server, combine `HOST_EXTRA_HOSTS` with pi's `llamaServerUrl` / provider settings — see [Connecting to Local AI Providers](#connecting-to-local-ai-providers).

## Architecture

```
agent-sandbox/
├── Dockerfile              # Base image: Debian + tools + agents, all versions pinned
├── vm.sh                   # Wrapper script for all operations
├── seed/                   # Optional starting config for a new volume (see seed/README.md)
├── image/                  # Copied into the image: AGENTS.md (what the agent must know), sandbox-info
├── tests/vm-test.sh        # Unit tests for vm.sh (no Docker needed)
├── .dockerignore           # Build context = Dockerfile + seed/ + image/ only
└── .gitignore
```

### How It Works

1. Every command starts a fresh container with `docker run --rm` — no Compose, no generated files in your project
2. Two mounts:
   - Your project directory → **the same path** inside the container (read-write), which is also the working directory
   - `agent-sandbox-config` Docker volume → `/home/agent/.agent-config`
3. `CLAUDE_CONFIG_DIR` and `PI_CODING_AGENT_DIR` point Claude Code and pi at their folders in that volume
4. Host DNS servers are forwarded into the container, enabling mDNS resolution for local network hosts
5. The container runs as a non-root user (`agent`) with passwordless sudo

Mounting the project at its own path matters: Claude Code and pi file sessions and memory by working directory. With every project at the same path, one project's `--continue` would pick up another project's session.

### Own `.venv` and `node_modules`

The project folder is shared live between your machine and the container, but a `.venv` or `node_modules` holds binaries for one operating system: a `uv sync` or `npm install` in the container would replace your Mac's with a Linux one (and the other way round). So inside the container each of these folders is covered by a **volume of its own per project** (`agent-sandbox-<container>-venv`, `…-node_modules`):

- The container installs into its own copy; yours on the host is never touched, and vice versa.
- Used when the folder exists or the project has a marker file: `pyproject.toml`, `requirements.txt`, `setup.py` or `uv.lock` for `.venv`; `package.json` for `node_modules` (`PLATFORM_DIRS` in `vm.sh`).
- The volumes outlive the container, so dependencies are installed once. `vm.sh rm <project>` deletes them; the next start creates empty ones.
- Projects that keep their virtualenv elsewhere (e.g. `venv/`) are not covered.

### Config Volume

The `agent-sandbox-config` Docker volume persists agent configuration, logins, skills and sessions across containers:

| Folder | Variable | Used By |
|--------|----------|---------|
| `~/.agent-config/claude` | `CLAUDE_CONFIG_DIR` | Claude Code (incl. `.claude.json`) |
| `~/.agent-config/pi` | `PI_CODING_AGENT_DIR` | pi |
| `~/.agent-config/pi-home` | `~/.pi` is a link to it | pi extensions that write to `~/.pi` themselves, e.g. the browser profile with your logins (`~/.pi/agent-browser`) |

Use `./vm.sh config` to open a shell and manage these files. To start from scratch, remove the volume (`docker volume rm agent-sandbox-config`); the next container creates it again.

### Container Naming

Container names are derived from the project path by replacing `/` and non-alphanumeric characters with `_`, then stripping leading/trailing underscores. For example:

| Project Path | Container Name |
|--------------|----------------|
| `~/git/my-project` | `Users_oster_git_my_project` |
| `~/Documents/work/app` | `Users_oster_Documents_work_app` |

## Agent Skills

Skills live in each agent's folder in the config volume, so they persist across containers:

- **Claude Code:** `~/.agent-config/claude/skills/`
- **pi:** `~/.agent-config/pi/skills/` (pi also reads `~/.agents/skills/`)

Manage them from the config shell:

```bash
./vm.sh config
ls claude/skills/ pi/skills/
```

### Sharing your host's skills

Set `HOST_SKILLS` to one or more host folders (comma-separated) and every skill in them is mounted **read-only** into the container, where both Claude Code and pi find it:

```bash
# For one run
./vm.sh claude ~/git/my-project -e HOST_SKILLS=~/.agents/skills

# For one project: in <project>/.env
HOST_SKILLS=~/.agents/skills

# For every project: in ~/.zshrc
export HOST_SKILLS=~/.agents/skills
```

`-e` beats `.env`, which beats the exported value; `-e HOST_SKILLS=` turns sharing off for one run. `vm.sh` prints which skills it shares when the container starts.

- **Symlinks are followed.** A skill that is a link into another repo (e.g. `~/.agents/skills/x -> ~/git/some-repo/skills/x`) is mounted from its real folder, so it works in the container. Only the skill folders themselves become visible, not the repos around them.
- **Always current.** Edits on the host show up in the next container; nothing is copied.
- **Read-only.** Agents in the sandbox cannot change your skills, but they can still add their own next to them.
- Only folders containing a `SKILL.md` are shared. When two folders hold a skill of the same name, the first folder in the list wins.
- Docker leaves an empty placeholder folder in `~/.agent-config/claude/skills/` for each shared skill. It has no `SKILL.md` and is ignored.

## Testing

`tests/vm-test.sh` unit-tests the `vm.sh` helpers — `.env` parsing, CLI/`.env` precedence, DNS filtering, `HOST_EXTRA_HOSTS`, `HOST_SKILLS` and `HOST_MOUNTS`/`-m` handling, argument parsing and the exact `docker run` arguments of `run` and the agent commands. It sources `vm.sh` (which only dispatches when executed directly) and replaces `docker` with a stub, so it needs no Docker:

```bash
./tests/vm-test.sh
```

Smoke-test the image itself after a rebuild:

```bash
docker build -t agent-sandbox:latest .
docker run --rm agent-sandbox:latest bash -c 'claude --version && pi --version'
```

## Security

- **Host isolation:** Only the project directory and config volume are mounted (plus what you add: `-m`/`HOST_MOUNTS`, `HOST_SKILLS` read-only, `HOST_GIT_TOKENS` read-only). The container cannot see your home directory, SSH keys, or other projects' files.
- **Docker networks:** `HOST_NETWORK` connects the sandbox to that network's services (e.g. your dev database) — only to that network.
- **Shared config volume:** All projects share one config volume, so an agent can read the session history other projects left there (e.g. `~/.claude/projects/`, pi sessions).
- **No Docker access:** The Docker socket is not mounted, so the container cannot control Docker.
- **Non-root user:** All containers run as `agent` (UID 1000), not root.
- **Explicit credentials:** API keys and tokens must be passed explicitly via `-e` flags. Nothing is inherited from the host.

## Cross-Platform

Works on both macOS and Linux with identical commands:

| Platform | Docker Setup |
|----------|-------------|
| macOS | Docker Desktop or Colima (`brew install colima && colima start`) |
| Linux | Plain Docker daemon |

The Debian base image supports both `amd64` and `arm64` architectures.

## Customization

### Add more tools

Edit `Dockerfile` and rebuild:
```dockerfile
RUN apt-get update && apt-get install -y ruby go ...
```

### Update the pinned versions

The base image, Node.js, uv, gh, agent-browser and both agents are pinned with build arguments at
the top of the `Dockerfile` (`DEBIAN_TAG`, `NODE_VERSION`, `UV_VERSION`, `GH_VERSION`,
`CLAUDE_CODE_VERSION`, `PI_VERSION`, `AGENT_BROWSER_VERSION`). Other apt packages follow Debian trixie's
current updates at build time. Claude Code comes from Anthropic's native installer
(`~/.local/bin/claude` in the image), pi from npm. Self-updates are disabled
(`DISABLE_AUTOUPDATER=1`), because an update made inside a container would be
lost with it. To update, bump the values and rebuild, or override one for a
single build:

```bash
docker build --build-arg CLAUDE_CODE_VERSION=2.1.400 -t agent-sandbox:latest .
```

### Change the base image

Change `DEBIAN_TAG` (default `trixie-20261123-slim`), or replace the base with any Debian/Ubuntu-based image.

### Add code-server

code-server (VS Code in browser) can be installed manually inside the container or added to the Dockerfile. Note: it requires native compilation (`build-essential`) and may have compatibility issues with newer Node.js versions.

## Troubleshooting

**`container is not running`**

The container may have crashed. Check logs:
```bash
./vm.sh logs ~/git/my-project
```

**Permission denied on config volume**

A new volume takes its ownership from the image. A volume created by an older version of agent-sandbox may be owned by root: remove it (`docker volume rm agent-sandbox-config`) or fix it once with `./vm.sh config` and `sudo chown -R agent:agent ~/.agent-config`.

**Leftover `.vm/` folders in projects**

Older versions generated `<project>/.vm/docker-compose.yml`. Nothing uses it anymore; delete the folder.

**`/tmp` projects don't mount or aren't writable on macOS**

Colima doesn't share `/tmp` with the VM by default, and on Docker Desktop folders under `/private/tmp` can be read-only inside the container. Use projects in `~/` or another shared directory.

**pi starts with the wrong provider**

A fresh config volume has no `~/.agent-config/pi/settings.json`, so pi falls back to its `google` default. Pass `-- --provider <name>`, or set it once in `seed/pi/settings.json` — see [Running pi](#running-pi).

**pi / Claude Code exit immediately**

The agent likely has no AI provider configured. Either:
- Pass an API key: `./vm.sh claude ~/git/my-project -e ANTHROPIC_API_KEY=sk-ant-...`
- Configure a local provider using `host.docker.internal` (see "Connecting to Local AI Providers")
- Log in inside the agent (`/login` in Claude Code or pi)

**Cannot reach local AI server from container**

Use `host.docker.internal` instead of `localhost` in your provider configuration. Verify connectivity:
```bash
./vm.sh exec ~/git/my-project curl -s http://host.docker.internal:1234/v1/models
```

## License

MIT
