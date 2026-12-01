#!/bin/bash
set -euo pipefail

IMAGE_NAME="agent-sandbox"
CONFIG_VOLUME="agent-sandbox-config"
# Overridable so tests can supply a fixture instead of the host's resolver config.
RESOLV_CONF="${RESOLV_CONF:-/etc/resolv.conf}"
# Where shared host skills appear in the container: pi reads ~/.agents/skills,
# Claude Code reads $CLAUDE_CONFIG_DIR/skills.
SKILL_TARGETS="/home/agent/.agents/skills /home/agent/.agent-config/claude/skills"
# Keys that configure the sandbox itself; never passed into the container.
SANDBOX_KEYS="HOST_EXTRA_HOSTS|HOST_SKILLS|HOST_MOUNTS|HOST_NETWORK|HOST_GIT_TOKENS"
# Folders holding binaries for one operating system: <folder>:<marker files>.
# Inside the container each one is covered by a volume of its own per project,
# so the Linux .venv / node_modules never overwrite the host's (and the other
# way round). Used when the folder or one of the marker files exists.
PLATFORM_DIRS=".venv:pyproject.toml,requirements.txt,setup.py,uv.lock
node_modules:package.json"
# Where HOST_GIT_TOKENS files appear in the container, one file per git host.
GIT_TOKEN_DIR="/run/agent-sandbox/git-tokens"

# Agents runnable as a subcommand: <subcommand>:<binary>:<label>:<dir flag>
# <dir flag> is the agent's option for allowing work in another folder; vm.sh
# passes it once per extra mount (-m / HOST_MOUNTS). Empty: no such option.
AGENTS="claude:claude:Claude Code:--add-dir
pi:pi:pi:"

usage() {
    cat <<EOF
Usage:
  vm.sh <command> [options]

Commands:
  run <project> [options] [-- <cmd>]
      Start a background container for the project (default: bash)
  claude <project> [options] [-- <args>]
      Start container and run Claude Code
  pi <project> [options] [-- <args>]
      Start container and run pi
  exec <project> <command>
      Execute command in running container
  stop <project>
      Stop the container (it is removed when it stops)
  logs <project>
      View container logs
  rm <project>
      Remove the container immediately, and the project's own .venv /
      node_modules volumes
  config
      Interactive shell into config volume

The project is mounted at its own absolute path, which is also the working
directory, so agents keep each project's sessions and memory apart.

Options:
  -p host:container   Map port (can be repeated)
  -e KEY=VALUE        Set environment variable (can be repeated)
  -m folder[:ro]      Also mount another folder (e.g. a second repo) at its own
                      path; :ro for read-only. Can be repeated. Claude Code gets
                      --add-dir for it. Also HOST_MOUNTS=a,b:ro in .env
  -e HOST_SKILLS=dir  Share the skills in these host folders read-only
                      (comma-separated; also from .env or an exported variable)
  -e HOST_NETWORK=net Join this Docker network, e.g. a compose project's
                      <name>_default, to reach its services by name (db:5432)
  -e HOST_GIT_TOKENS=host=file[,...]
                      Let git (and uv, npm, ...) clone from these private hosts
                      with the read token in <file>, mounted read-only
  -e SANDBOX_X=value  Set X to value only inside the sandbox (beats X from .env)
  -- <args>           Arguments passed to the agent, or the command to run
                      instead of the default one (run)

Examples:
  vm.sh run ~/git/my-app -p 3000:3000
  vm.sh pi ~/git/my-app -- --provider anthropic
  vm.sh claude ~/git/my-app -e ANTHROPIC_API_KEY=sk-ant-...
  vm.sh claude ~/git/my-app -m ~/git/shared-lib -m ~/git/docs:ro
EOF
    exit 1
}

die() {
    echo "Error: $*" >&2
    exit 1
}

agent_binary() {
    echo "$AGENTS" | awk -F: -v a="$1" '$1 == a {print $2}'
}

agent_label() {
    echo "$AGENTS" | awk -F: -v a="$1" '$1 == a {print $3}'
}

agent_dir_flag() {
    echo "$AGENTS" | awk -F: -v a="$1" '$1 == a {print $4}'
}

# The path with a leading ~ replaced by $HOME (for values from .env and -e,
# which no shell has expanded).
expand_home() {
    case "$1" in
        "~")   echo "$HOME" ;;
        "~/"*) echo "$HOME/${1#\~/}" ;;
        *)     echo "$1" ;;
    esac
}

container_name() {
    echo "$1" | sed 's|/|_|g; s|[^a-zA-Z0-9_]|_|g; s|__*|_|g; s|^_||; s|_$||'
}

# Absolute path of a project. An existing directory is normalised ('.', '..',
# trailing and doubled slashes), so every spelling of a project maps to the
# same container name. Symlinks are kept as given (logical path), so existing
# container names do not change.
resolve_project() {
    local path="$1"
    [[ "$path" = /* ]] || path="$(pwd)/$path"
    if [ -d "$path" ]; then
        (CDPATH='' cd -- "$path" && pwd)
    else
        echo "$path"
    fi
}

# True if a container with this name exists and is running.
container_running() {
    [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" = "true" ]
}

# Print the host's routable IPv4 nameservers, one per line.
# Loopback addresses (127.x) are dropped: they point at a resolver on the host,
# which inside the container resolves to the container itself.
host_dns() {
    local conf="${1:-$RESOLV_CONF}"
    [ -f "$conf" ] || return 0
    grep '^nameserver' "$conf" 2>/dev/null | awk '{print $2}' \
        | grep -E '^[0-9]+\.' | grep -vE '^127\.' || true
}

# Read KEY=VALUE pairs from <project>/.env, one per line.
# Comments, blank lines and malformed lines are skipped; a single pair of
# surrounding quotes is stripped from each value.
load_env_file() {
    local env_file="$1/.env"
    [ -f "$env_file" ] || return 0
    local line key value
    while IFS= read -r line || [ -n "$line" ]; do
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        [[ -z "${line// }" ]] && continue
        if [[ "$line" =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)=(.*) ]]; then
            key="${BASH_REMATCH[1]}"
            value="${BASH_REMATCH[2]}"
            if [[ "$value" =~ ^\"(.*)\"$ ]]; then
                value="${BASH_REMATCH[1]}"
            elif [[ "$value" =~ ^\'(.*)\'$ ]]; then
                value="${BASH_REMATCH[1]}"
            fi
            echo "${key}=${value}"
        fi
    done < "$env_file"
}

# Value of the first <key>=... line in a newline-separated KEY=VALUE list.
# A missing key is not an error.
env_get() {
    printf '%s\n' "$2" | grep "^${1}=" | head -1 | cut -d= -f2- || true
}

# True if the list has a <key>=... line, even with an empty value.
env_has() {
    printf '%s\n' "$2" | grep -q "^${1}="
}

# The same list with every <key>=... line removed (<key> may be an a|b pattern).
env_without() {
    printf '%s\n' "$2" | grep -vE "^(${1})=" || true
}

# Skill folders directly inside <dir>, one "name<TAB>real path" line each.
# Symlinks are followed to the real folder: Docker mounts a link as a link, and
# one pointing outside the mount would dangle in the container. Entries without
# a SKILL.md (files, .DS_Store, dangling links) are skipped.
host_skill_dirs() {
    local entry real
    for entry in "$1"/*; do
        [ -d "$entry" ] || continue
        real="$(CDPATH='' cd -P -- "$entry" && pwd -P)" || continue
        [ -f "$real/SKILL.md" ] || continue
        printf '%s\t%s\n' "$(basename "$entry")" "$real"
    done
}

# A sandbox setting: -e beats .env beats vm.sh's own environment (an `export`
# in the shell sets it for every project). Sets SETTING to the value and
# SETTING_BASE to the folder a relative path in it is relative to: the project
# for .env, else the current directory. Reads cli_env, file_env and project
# from build_container_spec (bash locals are visible to called functions).
sandbox_setting() {
    local key="$1"
    SETTING="${!key:-}"
    SETTING_BASE="$(pwd)"
    if env_has "$key" "$cli_env"; then
        SETTING="$(env_get "$key" "$cli_env")"
    elif env_has "$key" "$file_env"; then
        SETTING="$(env_get "$key" "$file_env")"
        SETTING_BASE="$project"
    fi
}

# Append one extra folder to SPEC_MOUNTS[] as "path<TAB>ro|rw". The folder is
# mounted at its own path, like the project, so relative paths between repos
# (../shared-lib) work as on the host. Duplicates and the project itself are
# skipped; a missing folder is an error, since it was asked for explicitly.
# Usage: add_extra_mount <path[:ro|:rw]> <base for a relative path> <project>
add_extra_mount() {
    local spec="$1" base="$2" project="$3" mode=rw path x tab=$'\t'
    case "$spec" in
        *:ro) mode=ro; spec="${spec%:ro}" ;;
        *:rw) spec="${spec%:rw}" ;;
    esac
    spec="$(expand_home "$spec")"
    [[ "$spec" = /* ]] || spec="$base/$spec"
    [ -d "$spec" ] || die "extra mount is not a directory: $spec"
    path="$(CDPATH='' cd -- "$spec" && pwd)"
    case "$path" in *,*) die "extra mount path contains a comma: $path" ;; esac
    [ "$path" != "$project" ] || return 0
    for x in ${SPEC_MOUNTS[@]+"${SPEC_MOUNTS[@]}"}; do
        [ "${x%%$tab*}" != "$path" ] || return 0
    done
    SPEC_MOUNTS+=("${path}${tab}${mode}")
}

# Resolve everything a container needs from the host, the project's .env file
# and CLI -e flags into three arrays.
#
#   SPEC_DNS[]    nameservers to forward
#   SPEC_HOSTS[]  host:ip entries for /etc/hosts
#   SPEC_ENV[]    KEY=VALUE variables for the container
#   SPEC_SKILLS[] "name<TAB>host path" of each host skill to mount read-only
#   SPEC_MOUNTS[] "path<TAB>ro|rw" of each extra folder (other repos)
#   SPEC_NETWORK  Docker network to join (HOST_NETWORK), or empty
#   SPEC_GIT_TOKENS[] "host<TAB>token file" (HOST_GIT_TOKENS)
#
# Container variables: -e beats .env. A SANDBOX_<NAME> key sets <NAME> only in
# the sandbox and beats a plain <NAME> from the same source (and from .env when
# given with -e), so a project's .env can serve the host and the sandbox. Each
# variable is passed once, with its winning value. Extra hosts are ordered
# CLI first because the first matching /etc/hosts entry wins.
#
# The HOST_* settings follow sandbox_setting's precedence; an empty value turns
# one off. HOST_SKILLS: comma-separated host folders holding skills; when two
# hold a skill of the same name, the first folder wins. Extra folders come from
# every -m flag (PARSED_MOUNTS[], relative to the current directory) plus
# HOST_MOUNTS. HOST_GIT_TOKENS: comma-separated host=token-file pairs.
#
# Usage: build_container_spec <project> [KEY=VALUE...]
build_container_spec() {
    local project="$1"
    shift
    SPEC_DNS=()
    SPEC_HOSTS=()
    SPEC_ENV=()
    SPEC_SKILLS=()
    SPEC_MOUNTS=()
    SPEC_NETWORK=""
    SPEC_GIT_TOKENS=()

    local line
    while IFS= read -r line; do
        [ -n "$line" ] && SPEC_DNS+=("$line")
    done <<< "$(host_dns)"

    local cli_env=""
    if [ $# -gt 0 ]; then
        cli_env="$(printf '%s\n' "$@")"
    fi
    local file_env
    file_env="$(load_env_file "$project")"

    local host_list entry
    for host_list in "$(env_get HOST_EXTRA_HOSTS "$cli_env")" \
                     "$(env_get HOST_EXTRA_HOSTS "$file_env")"; do
        [ -z "$host_list" ] && continue
        local parts
        IFS=',' read -ra parts <<< "$host_list"
        for entry in ${parts[@]+"${parts[@]}"}; do
            [ -n "$entry" ] && SPEC_HOSTS+=("$entry")
        done
    done

    sandbox_setting HOST_SKILLS
    local skill_dirs dir name real seen=$'\n'
    IFS=',' read -ra skill_dirs <<< "$SETTING"
    for dir in ${skill_dirs[@]+"${skill_dirs[@]}"}; do
        [ -n "$dir" ] || continue
        dir="$(expand_home "$dir")"
        if [ ! -d "$dir" ]; then
            echo "Warning: HOST_SKILLS folder not found, skipped: $dir" >&2
            continue
        fi
        while IFS=$'\t' read -r name real; do
            [ -n "$name" ] || continue
            case "$seen" in *$'\n'"$name"$'\n'*) continue ;; esac
            case "$real" in
                *,*) echo "Warning: skill path contains a comma, skipped: $real" >&2
                     continue ;;
            esac
            seen="${seen}${name}"$'\n'
            SPEC_SKILLS+=("${name}"$'\t'"${real}")
        done <<< "$(host_skill_dirs "$dir")"
    done

    for entry in ${PARSED_MOUNTS[@]+"${PARSED_MOUNTS[@]}"}; do
        add_extra_mount "$entry" "$(pwd)" "$project"
    done
    sandbox_setting HOST_MOUNTS
    local mount_list
    IFS=',' read -ra mount_list <<< "$SETTING"
    for entry in ${mount_list[@]+"${mount_list[@]}"}; do
        [ -n "$entry" ] || continue
        add_extra_mount "$entry" "$SETTING_BASE" "$project"
    done

    sandbox_setting HOST_NETWORK
    SPEC_NETWORK="$SETTING"

    sandbox_setting HOST_GIT_TOKENS
    local token_list host file
    IFS=',' read -ra token_list <<< "$SETTING"
    for entry in ${token_list[@]+"${token_list[@]}"}; do
        [ -n "$entry" ] || continue
        host="${entry%%=*}"
        file="${entry#*=}"
        [ "$host" != "$entry" ] && [ -n "$file" ] \
            || die "HOST_GIT_TOKENS entry must be host=token-file: $entry"
        [[ "$host" =~ ^[A-Za-z0-9.-]+(:[0-9]+)?$ ]] \
            || die "HOST_GIT_TOKENS: not a host name: $host"
        file="$(expand_home "$file")"
        [[ "$file" = /* ]] || file="$SETTING_BASE/$file"
        [ -f "$file" ] || die "git token file for $host not found: $file"
        case "$file" in *,*) die "git token file path contains a comma: $file" ;; esac
        SPEC_GIT_TOKENS+=("${host}"$'\t'"${file}")
    done

    # Container variables. The SANDBOX_KEYS configure the sandbox itself and
    # are never passed in. Order: .env, .env's SANDBOX_*, -e, -e's SANDBOX_*;
    # later wins, and only the winning value of each variable is kept.
    local ordered=() source_env
    for source_env in "$file_env" "$cli_env"; do
        source_env="$(env_without "$SANDBOX_KEYS" "$source_env")"
        while IFS= read -r entry; do
            case "$entry" in ""|SANDBOX_*) continue ;; esac
            ordered+=("$entry")
        done <<< "$source_env"
        while IFS= read -r entry; do
            case "$entry" in SANDBOX_?*=*) ordered+=("${entry#SANDBOX_}") ;; esac
        done <<< "$source_env"
    done
    local i key seen_keys=$'\n' kept=()
    for (( i = ${#ordered[@]} - 1; i >= 0; i-- )); do
        key="${ordered[$i]%%=*}"
        case "$seen_keys" in *$'\n'"$key"$'\n'*) continue ;; esac
        seen_keys="${seen_keys}${key}"$'\n'
        kept=("${ordered[$i]}" ${kept[@]+"${kept[@]}"})
    done
    SPEC_ENV=(${kept[@]+"${kept[@]}"})
}

# Render the current spec as docker run flags into DOCKER_SPEC_ARGS[].
render_docker_args() {
    DOCKER_SPEC_ARGS=()
    local x
    for x in ${SPEC_DNS[@]+"${SPEC_DNS[@]}"};   do DOCKER_SPEC_ARGS+=(--dns "$x"); done
    for x in ${SPEC_HOSTS[@]+"${SPEC_HOSTS[@]}"}; do DOCKER_SPEC_ARGS+=(--add-host "$x"); done
    for x in ${SPEC_ENV[@]+"${SPEC_ENV[@]}"};   do DOCKER_SPEC_ARGS+=(-e "$x"); done
    local tab=$'\t'

    local path mode arg
    for x in ${SPEC_MOUNTS[@]+"${SPEC_MOUNTS[@]}"}; do
        path="${x%%$tab*}"
        mode="${x#*$tab}"
        arg="type=bind,source=${path},target=${path}"
        if [ "$mode" = ro ]; then arg="${arg},readonly"; fi
        DOCKER_SPEC_ARGS+=(--mount "$arg")
    done

    # Git credentials: each token file read-only at GIT_TOKEN_DIR/<host>, and a
    # credential helper for that host reading it, configured through git's
    # GIT_CONFIG_* variables. The token itself never becomes a variable, so it
    # stays out of `docker inspect`. Token as user name, password
    # "x-oauth-basic": what Forgejo, Gitea and GitHub accept for a token.
    local host file helper count=0
    for x in ${SPEC_GIT_TOKENS[@]+"${SPEC_GIT_TOKENS[@]}"}; do
        host="${x%%$tab*}"
        file="${x#*$tab}"
        DOCKER_SPEC_ARGS+=(--mount "type=bind,source=${file},target=${GIT_TOKEN_DIR}/${host},readonly")
        helper="!f() { test \"\$1\" = get || exit 0; echo \"username=\$(tr -d '[:space:]' < ${GIT_TOKEN_DIR}/${host})\"; echo password=x-oauth-basic; }; f"
        DOCKER_SPEC_ARGS+=(-e "GIT_CONFIG_KEY_${count}=credential.https://${host}.helper")
        DOCKER_SPEC_ARGS+=(-e "GIT_CONFIG_VALUE_${count}=${helper}")
        count=$((count + 1))
    done
    if [ "$count" -gt 0 ]; then DOCKER_SPEC_ARGS+=(-e "GIT_CONFIG_COUNT=${count}"); fi

    if [ -n "$SPEC_NETWORK" ]; then DOCKER_SPEC_ARGS+=(--network "$SPEC_NETWORK"); fi

    # Each host skill read-only at every place an agent looks for skills.
    # --mount rather than -v, so a ':' in the host path cannot split it.
    local name src target
    for x in ${SPEC_SKILLS[@]+"${SPEC_SKILLS[@]}"}; do
        name="${x%%$tab*}"
        src="${x#*$tab}"
        for target in $SKILL_TARGETS; do
            DOCKER_SPEC_ARGS+=(--mount "type=bind,source=${src},target=${target}/${name},readonly")
        done
    done
}

# Parse subcommand arguments into:
#   PARSED_PROJECT  project path
#   PARSED_PORTS[]  -p values
#   PARSED_ENV[]    -e values
#   PARSED_MOUNTS[] -m values
#   PARSED_CMD[]    everything after --
parse_args() {
    PARSED_PROJECT=""
    PARSED_PORTS=()
    PARSED_ENV=()
    PARSED_MOUNTS=()
    PARSED_CMD=()
    local saw_double_dash=false

    while [ $# -gt 0 ]; do
        if [ "$saw_double_dash" = true ]; then
            PARSED_CMD+=("$1")
            shift
            continue
        fi
        case "$1" in
            -p)
                shift
                [ $# -gt 0 ] || die "-p requires a host:container argument"
                PARSED_PORTS+=("$1")
                ;;
            -e)
                shift
                [ $# -gt 0 ] || die "-e requires a KEY=VALUE argument"
                PARSED_ENV+=("$1")
                ;;
            -m)
                shift
                [ $# -gt 0 ] || die "-m requires a folder argument"
                PARSED_MOUNTS+=("$1")
                ;;
            --)
                saw_double_dash=true
                ;;
            *)
                [ -z "$PARSED_PROJECT" ] || die "unexpected argument: $1"
                PARSED_PROJECT="$1"
                ;;
        esac
        shift
    done
}

# Resolve and validate PARSED_PROJECT, then echo the absolute path.
require_project() {
    [ -n "$PARSED_PROJECT" ] || die "project path required"
    local project
    project="$(resolve_project "$PARSED_PROJECT")"
    [ -d "$project" ] || die "project directory does not exist: $project"
    echo "$project"
}

# Name of the volume that covers <folder> (a PLATFORM_DIRS entry) for the
# container <name>.
platform_volume() {
    echo "agent-sandbox-${1}-${2#.}"
}

# Create the named volume if it does not exist yet, owned by the agent user (a
# new volume belongs to root, and nothing in the image is copied into a volume
# mounted inside the project).
ensure_agent_volume() {
    docker volume inspect "$1" >/dev/null 2>&1 && return 0
    docker volume create "$1" >/dev/null
    docker run --rm --user root -v "$1:/v" --entrypoint chown \
        "${IMAGE_NAME}:latest" agent:agent /v
}

# The services on a Docker network as "name:port ..." (compose service name, or
# the container name; the ports the service listens on inside the network).
network_services() {
    local line name cname ports out="" p
    while IFS='|' read -r name cname ports; do
        [ -n "$cname" ] || continue
        [ -n "$name" ] || name="$cname"
        ports="$(printf '%s' "$ports" | tr ',' '\n' | sed -E 's/.*->//; s#/(tcp|udp)##; s/ //g' | sort -u | tr '\n' ' ')"
        if [ -n "${ports// }" ]; then
            for p in $ports; do out="${out:+$out }${name}:${p}"; done
        else
            out="${out:+$out }${name}"
        fi
    done <<< "$(docker ps --filter "network=$1" \
        --format '{{.Label "com.docker.compose.service"}}|{{.Names}}|{{.Ports}}' 2>/dev/null)"
    echo "$out"
}

# Everything both start paths share, from the parsed arguments. Refuses when
# the project's container is already running, then sets:
#   START_PROJECT     absolute project path
#   START_NAME        container name
#   CONTAINER_ARGS[]  docker run flags (without -d/-it, image and command)
#
# The project is mounted at its own path and used as the working directory:
# agents key sessions and memory by working directory, so a shared path such
# as /workspace would mix every project's history together.
prepare_start() {
    START_PROJECT="$(require_project)"
    START_NAME="$(container_name "$START_PROJECT")"

    if container_running "$START_NAME"; then
        die "container '${START_NAME}' is already running.
Stop it first:     vm.sh stop ${START_PROJECT}
or work inside it: vm.sh exec ${START_PROJECT} <command>"
    fi
    # Containers run with --rm, but one left over by an older vm.sh would block
    # --name. It holds no state: config lives in the volume, code on the host.
    docker rm -f "$START_NAME" >/dev/null 2>&1 || true

    build_container_spec "$START_PROJECT" ${PARSED_ENV[@]+"${PARSED_ENV[@]}"}
    render_docker_args
    if [ ${#SPEC_SKILLS[@]} -gt 0 ]; then
        local names="" x tab=$'\t'
        for x in "${SPEC_SKILLS[@]}"; do names="${names:+$names, }${x%%$tab*}"; done
        echo "Sharing ${#SPEC_SKILLS[@]} host skills (read-only): ${names}"
    fi
    local m mtab=$'\t'
    for m in ${SPEC_MOUNTS[@]+"${SPEC_MOUNTS[@]}"}; do
        if [ "${m#*$mtab}" = ro ]; then
            echo "Also mounting ${m%%$mtab*} (read-only)"
        else
            echo "Also mounting ${m%%$mtab*}"
        fi
    done

    CONTAINER_ARGS=(--rm --name "$START_NAME")
    CONTAINER_ARGS+=(-v "${START_PROJECT}:${START_PROJECT}" -w "$START_PROJECT")
    CONTAINER_ARGS+=(-v "${CONFIG_VOLUME}:/home/agent/.agent-config")
    # Chromium (agent-browser) crashes on big pages with Docker's 64 MB /dev/shm.
    CONTAINER_ARGS+=(--shm-size 1g)
    CONTAINER_ARGS+=(${DOCKER_SPEC_ARGS[@]+"${DOCKER_SPEC_ARGS[@]}"})
    local port
    for port in ${PARSED_PORTS[@]+"${PARSED_PORTS[@]}"}; do
        CONTAINER_ARGS+=(-p "$port")
    done

    local dir markers marker volume platform=""
    while IFS=: read -r dir markers; do
        [ -n "$dir" ] || continue
        if [ ! -e "$START_PROJECT/$dir" ]; then
            local found=false list
            IFS=',' read -ra list <<< "$markers"
            for marker in ${list[@]+"${list[@]}"}; do
                if [ -e "$START_PROJECT/$marker" ]; then found=true; fi
            done
            [ "$found" = true ] || continue
        fi
        volume="$(platform_volume "$START_NAME" "$dir")"
        ensure_agent_volume "$volume"
        CONTAINER_ARGS+=(--mount "type=volume,source=${volume},target=${START_PROJECT}/${dir}")
        platform="${platform:+$platform }$dir"
    done <<< "$PLATFORM_DIRS"

    local services=""
    if [ -n "$SPEC_NETWORK" ]; then
        docker network inspect "$SPEC_NETWORK" >/dev/null 2>&1 \
            || die "Docker network '${SPEC_NETWORK}' (HOST_NETWORK) does not exist.
Start the services it belongs to first, e.g. docker compose up -d"
        services="$(network_services "$SPEC_NETWORK")"
        echo "Joining Docker network ${SPEC_NETWORK}${services:+: $services}"
    fi

    # What the agent should know about its surroundings; `sandbox-info` in the
    # image prints it, and the image's AGENTS.md / CLAUDE.md point there.
    local mounts="" tokens="" x
    for x in ${SPEC_MOUNTS[@]+"${SPEC_MOUNTS[@]}"}; do
        mounts="${mounts:+$mounts; }${x%%$mtab*}$([ "${x#*$mtab}" = ro ] && echo ' (read-only)')"
    done
    for x in ${SPEC_GIT_TOKENS[@]+"${SPEC_GIT_TOKENS[@]}"}; do
        tokens="${tokens:+$tokens }${x%%$mtab*}"
    done
    local ports=""
    for port in ${PARSED_PORTS[@]+"${PARSED_PORTS[@]}"}; do ports="${ports:+$ports }$port"; done
    CONTAINER_ARGS+=(-e AGENT_SANDBOX=1 -e "AGENT_SANDBOX_PROJECT=${START_PROJECT}")
    CONTAINER_ARGS+=(-e "AGENT_SANDBOX_MOUNTS=${mounts}" -e "AGENT_SANDBOX_PLATFORM_DIRS=${platform}")
    CONTAINER_ARGS+=(-e "AGENT_SANDBOX_NETWORK=${SPEC_NETWORK}" -e "AGENT_SANDBOX_SERVICES=${services}")
    CONTAINER_ARGS+=(-e "AGENT_SANDBOX_GIT_TOKENS=${tokens}" -e "AGENT_SANDBOX_PORTS=${ports}")
}

# Start a background container (bash, or the command after --).
cmd_run() {
    parse_args "$@"
    prepare_start

    echo "Starting container '${START_NAME}' for project '${START_PROJECT}'"
    docker run -d -it "${CONTAINER_ARGS[@]}" "${IMAGE_NAME}:latest" \
        ${PARSED_CMD[@]+"${PARSED_CMD[@]}"} >/dev/null

    local port
    for port in ${PARSED_PORTS[@]+"${PARSED_PORTS[@]}"}; do
        echo "  http://localhost:${port%%:*}"
    done
}

# Start a container running one agent, attached to the terminal.
# Usage: run_agent <agent> <parse_args arguments...>
run_agent() {
    local agent="$1"
    shift
    parse_args "$@"
    prepare_start

    # Let the agent work in the extra folders, if it restricts that.
    local dir_flag agent_args=() m tab=$'\t'
    dir_flag="$(agent_dir_flag "$agent")"
    if [ -n "$dir_flag" ]; then
        for m in ${SPEC_MOUNTS[@]+"${SPEC_MOUNTS[@]}"}; do
            # --flag=value: Claude's --add-dir takes several values, so a
            # separate value would also swallow a prompt passed after --.
            agent_args+=("${dir_flag}=${m%%$tab*}")
        done
    fi

    echo "Starting $(agent_label "$agent") in container '${START_NAME}' for project '${START_PROJECT}'"
    docker run -it "${CONTAINER_ARGS[@]}" "${IMAGE_NAME}:latest" \
        "$(agent_binary "$agent")" ${agent_args[@]+"${agent_args[@]}"} \
        ${PARSED_CMD[@]+"${PARSED_CMD[@]}"}
}

cmd_exec() {
    [ $# -ge 2 ] || die "usage: vm.sh exec <project> <command>"
    local project name
    project="$(resolve_project "$1")"
    shift
    name="$(container_name "$project")"
    if [ -t 0 ]; then
        docker exec -it "$name" "$@"
    else
        docker exec "$name" "$@"
    fi
}

cmd_stop() {
    [ $# -ge 1 ] || die "usage: vm.sh stop <project>"
    local name
    name="$(container_name "$(resolve_project "$1")")"
    echo "Stopping container '${name}'"
    docker stop "$name" 2>/dev/null || true
}

cmd_logs() {
    [ $# -ge 1 ] || die "usage: vm.sh logs <project>"
    local name
    name="$(container_name "$(resolve_project "$1")")"
    docker logs -f "$name"
}

cmd_rm() {
    [ $# -ge 1 ] || die "usage: vm.sh rm <project>"
    local project name
    project="$(resolve_project "$1")"
    name="$(container_name "$project")"
    echo "Removing container '${name}'"
    docker rm -f "$name" 2>/dev/null || true
    # The project's own .venv / node_modules volumes: rebuildable, so they go too.
    local dir markers
    while IFS=: read -r dir markers; do
        [ -n "$dir" ] || continue
        docker volume rm "$(platform_volume "$name" "$dir")" >/dev/null 2>&1 || true
    done <<< "$PLATFORM_DIRS"
}

cmd_config() {
    echo "Starting config management shell..."
    echo "Config volume mounted at /home/agent/.agent-config"
    docker run --rm -it \
        -v "${CONFIG_VOLUME}:/home/agent/.agent-config" \
        -w /home/agent/.agent-config \
        "${IMAGE_NAME}:latest" \
        bash
}

main() {
    [ $# -ge 1 ] || usage

    local command="$1"
    shift

    case "$command" in
        run)      cmd_run "$@" ;;
        exec)     cmd_exec "$@" ;;
        stop)     cmd_stop "$@" ;;
        logs)     cmd_logs "$@" ;;
        rm)       cmd_rm "$@" ;;
        config)   cmd_config ;;
        *)
            if [ -n "$(agent_binary "$command")" ]; then
                run_agent "$command" "$@"
            else
                echo "Unknown command: $command" >&2
                usage
            fi
            ;;
    esac
}

# Only dispatch when executed; sourcing exposes the functions for tests.
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
    main "$@"
fi
