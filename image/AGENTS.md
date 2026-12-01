# You are running inside agent-sandbox

You work in a Docker container (Debian, user `agent` with passwordless sudo)
that agent-sandbox started on the user's machine, usually a Mac. Run
`sandbox-info` once before you install dependencies, start services or work
with the network: it shows this container's project, extra folders, Docker
network, reachable services, git access and published ports.

- **No Docker in here.** There is no Docker CLI or socket: you cannot start,
  stop or inspect containers, and must not try to install Docker. When a
  project's scripts start services with `docker` / `docker compose` (databases,
  validators, ...), those services run on the host. If `sandbox-info` lists
  them, reach them by service name and inside port (e.g. `db:5432`), not via
  `localhost` and the host's published port. If a service you need is not
  listed, ask the user to start it on the host; do not work around it.
- **The project folder is the user's real folder.** It is shared live with the
  host: every file you change or delete changes on their machine.
- **Except `.venv` and `node_modules`.** When `sandbox-info` lists them, they
  are this container's own (a volume per project), separate from the host's.
  Install dependencies there freely; the host's copies are not affected.
- **Host paths do not exist here.** Paths such as `/Library/...`,
  `/opt/homebrew/...` or `/Applications/...` in config files, lockfiles or
  virtualenvs belong to the host. Missing here does not mean stale or broken:
  never delete or "repair" something because a host path is missing.
- **No SSH keys, no host credentials.** Private git hosts work only where
  `sandbox-info` lists a git token (git, uv and npm then use it over HTTPS).
  Otherwise ask the user instead of trying other ways in.
- **Servers you start** (e.g. on `127.0.0.1:8000`) are reachable from inside
  the container: use `curl` or `agent-browser` against them. The user reaches
  them only through the published ports `sandbox-info` lists.
- **Variables may hold secrets.** Never print the values of tokens, keys or
  passwords, and never copy them into files.
