# Config volume seed

Files here become the starting content of a **new** `agent-sandbox-config`
volume. The `Dockerfile` copies this folder to `/home/agent/.agent-config`, and
Docker fills an empty named volume with what the image has at its mount point.

| File | Becomes | Used by |
|------|---------|---------|
| `pi/settings.json` | `~/.agent-config/pi/settings.json` | pi (`PI_CODING_AGENT_DIR`) |
| `claude/settings.json` | `~/.agent-config/claude/settings.json` | Claude Code (`CLAUDE_CONFIG_DIR`) |

Start from the example and rebuild the image:

```bash
cp seed/pi/settings.example.json seed/pi/settings.json
docker build -t agent-sandbox:latest .
```

pi installs every package in `packages` on its first start. Pin versions
(`npm:name@1.2.3`) to always get the same ones.

- **Private pi extensions** (e.g. from a repo the sandbox cannot clone, because
  it has no SSH key): copy the extension's files into
  `seed/pi/extensions/<name>/`. pi loads every `extensions/*/` folder with an
  `index.ts` or a `package.json` with `pi.extensions` by itself, so it needs no
  `packages` entry. It is a snapshot: to update it, copy it again and rebuild
  (an existing volume needs the new copy via `./vm.sh config`).
- Your own files here are gitignored; only `*.example.*` and this README are tracked.
- Only a new, empty volume is seeded. An existing volume is never overwritten,
  so changes made inside the sandbox are kept. To apply a changed seed, edit the
  file in the volume (`./vm.sh config`) or start over with
  `docker volume rm agent-sandbox-config`.
- Do not put credentials here: the files are baked into the image.
