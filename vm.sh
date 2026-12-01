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
SANDBOX_KEYS="HOST_EXTRA_HOSTS|HOST_SKILLS"

# Agents runnable as a subcommand: <subcommand>:<binary>:<label>
AGENTS="claude:claude:Claude Code
pi:pi:pi"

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
      Remove the container immediately
  config
      Interactive shell into config volume

The project is mounted at its own absolute path, which is also the working
directory, so agents keep each project's sessions and memory apart.

Options:
  -p host:container   Map port (can be repeated)
  -e KEY=VALUE        Set environment variable (can be repeated)
  -e HOST_SKILLS=dir  Share the skills in these host folders read-only
                      (comma-separated; also from .env or an exported variable)
  -- <args>           Arguments passed to the agent, or the command to run
                      instead of the default one (run)

Examples:
  vm.sh run ~/git/my-app -p 3000:3000
  vm.sh pi ~/git/my-app -- --provider anthropic
  vm.sh claude ~/git/my-app -e ANTHROPIC_API_KEY=sk-ant-...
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

# Resolve everything a container needs from the host, the project's .env file
# and CLI -e flags into three arrays.
#
#   SPEC_DNS[]    nameservers to forward
#   SPEC_HOSTS[]  host:ip entries for /etc/hosts
#   SPEC_ENV[]    KEY=VALUE variables for the container
#   SPEC_SKILLS[] "name<TAB>host path" of each host skill to mount read-only
#
# Precedence: .env values are emitted first and CLI -e values last, so the CLI
# wins (later -e flags override earlier ones). Extra hosts are ordered the other
# way round because the first matching /etc/hosts entry wins.
#
# HOST_SKILLS is a comma-separated list of host folders holding skills. It is
# taken from -e, else .env, else vm.sh's own environment (so an `export` in the
# shell enables it everywhere); an empty value turns it off. When two folders
# hold a skill of the same name, the first folder wins.
#
# Usage: build_container_spec <project> [KEY=VALUE...]
build_container_spec() {
    local project="$1"
    shift
    SPEC_DNS=()
    SPEC_HOSTS=()
    SPEC_ENV=()
    SPEC_SKILLS=()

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

    local skills="${HOST_SKILLS:-}"
    if env_has HOST_SKILLS "$cli_env"; then
        skills="$(env_get HOST_SKILLS "$cli_env")"
    elif env_has HOST_SKILLS "$file_env"; then
        skills="$(env_get HOST_SKILLS "$file_env")"
    fi
    local skill_dirs dir name real seen=$'\n'
    IFS=',' read -ra skill_dirs <<< "$skills"
    for dir in ${skill_dirs[@]+"${skill_dirs[@]}"}; do
        [ -n "$dir" ] || continue
        case "$dir" in
            "~")   dir="$HOME" ;;
            "~/"*) dir="$HOME/${dir#\~/}" ;;
        esac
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

    # The SANDBOX_KEYS configure the sandbox itself; they are consumed above
    # and never passed into the container as variables.
    for line in "$(env_without "$SANDBOX_KEYS" "$file_env")" \
                "$(env_without "$SANDBOX_KEYS" "$cli_env")"; do
        [ -z "$line" ] && continue
        while IFS= read -r entry; do
            [ -n "$entry" ] && SPEC_ENV+=("$entry")
        done <<< "$line"
    done
}

# Render the current spec as docker run flags into DOCKER_SPEC_ARGS[].
render_docker_args() {
    DOCKER_SPEC_ARGS=()
    local x
    for x in ${SPEC_DNS[@]+"${SPEC_DNS[@]}"};   do DOCKER_SPEC_ARGS+=(--dns "$x"); done
    for x in ${SPEC_HOSTS[@]+"${SPEC_HOSTS[@]}"}; do DOCKER_SPEC_ARGS+=(--add-host "$x"); done
    for x in ${SPEC_ENV[@]+"${SPEC_ENV[@]}"};   do DOCKER_SPEC_ARGS+=(-e "$x"); done

    # Each host skill read-only at every place an agent looks for skills.
    # --mount rather than -v, so a ':' in the host path cannot split it.
    local tab=$'\t' name src target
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
#   PARSED_CMD[]    everything after --
parse_args() {
    PARSED_PROJECT=""
    PARSED_PORTS=()
    PARSED_ENV=()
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

    CONTAINER_ARGS=(--rm --name "$START_NAME")
    CONTAINER_ARGS+=(-v "${START_PROJECT}:${START_PROJECT}" -w "$START_PROJECT")
    CONTAINER_ARGS+=(-v "${CONFIG_VOLUME}:/home/agent/.agent-config")
    CONTAINER_ARGS+=(${DOCKER_SPEC_ARGS[@]+"${DOCKER_SPEC_ARGS[@]}"})
    local port
    for port in ${PARSED_PORTS[@]+"${PARSED_PORTS[@]}"}; do
        CONTAINER_ARGS+=(-p "$port")
    done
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

    echo "Starting $(agent_label "$agent") in container '${START_NAME}' for project '${START_PROJECT}'"
    docker run -it "${CONTAINER_ARGS[@]}" "${IMAGE_NAME}:latest" \
        "$(agent_binary "$agent")" ${PARSED_CMD[@]+"${PARSED_CMD[@]}"}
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
