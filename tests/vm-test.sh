#!/bin/bash
# Unit tests for vm.sh helpers. No Docker required.
#
# vm.sh only dispatches when executed directly, so it can be sourced here to
# test its functions in isolation.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../vm.sh
source "$SCRIPT_DIR/../vm.sh"
# vm.sh enables errexit; tests deliberately exercise failure paths.
set +e

TESTS_RUN=0
TESTS_FAILED=0
TMPROOT=""

cleanup() { [ -n "$TMPROOT" ] && rm -rf "$TMPROOT"; }
trap cleanup EXIT

TMPROOT="$(mktemp -d)"
# The tests decide HOST_SKILLS themselves; the caller's shell must not leak in.
unset HOST_SKILLS HOST_MOUNTS HOST_NETWORK HOST_GIT_TOKENS

fail() {
    TESTS_FAILED=$((TESTS_FAILED + 1))
    echo "  FAIL: $1"
    echo "    expected: $2"
    echo "    actual:   $3"
}

assert_eq() {
    TESTS_RUN=$((TESTS_RUN + 1))
    if [ "$2" = "$3" ]; then
        echo "  ok: $1"
    else
        fail "$1" "$2" "$3"
    fi
}

assert_contains() {
    TESTS_RUN=$((TESTS_RUN + 1))
    case "$3" in
        *"$2"*) echo "  ok: $1" ;;
        *)      fail "$1" "contains: $2" "$3" ;;
    esac
}

assert_not_contains() {
    TESTS_RUN=$((TESTS_RUN + 1))
    case "$3" in
        *"$2"*) fail "$1" "must NOT contain: $2" "$3" ;;
        *)      echo "  ok: $1" ;;
    esac
}

# Join array elements with '|' so boundaries are visible in assertions.
join_bar() {
    local out="" x
    for x in "$@"; do
        if [ -z "$out" ]; then out="$x"; else out="$out|$x"; fi
    done
    printf '%s' "$out"
}

# --- container_name -----------------------------------------------------

echo "container_name:"
assert_eq "strips leading slash and joins path segments" \
    "Users_oster_git_my_project" "$(container_name /Users/oster/git/my-project)"
assert_eq "collapses runs of separators" \
    "a_b" "$(container_name '/a//b/')"
assert_eq "replaces characters docker rejects" \
    "proj_v1_2" "$(container_name 'proj v1.2')"

# --- resolve_project ----------------------------------------------------

echo "resolve_project:"
RPROJ="$TMPROOT/rp/proj"
mkdir -p "$RPROJ" "$TMPROOT/rp/other"
ODDPROJ="$TMPROOT/odd #1: proj"
mkdir -p "$ODDPROJ"
RPROJ_ABS="$(cd "$RPROJ" && pwd)"
assert_eq "keeps an absolute path"          "$RPROJ_ABS" "$(resolve_project "$RPROJ")"
assert_eq "drops a trailing slash"          "$RPROJ_ABS" "$(resolve_project "$RPROJ/")"
assert_eq "resolves '..' segments"          "$RPROJ_ABS" "$(resolve_project "$TMPROOT/rp/other/../proj")"
assert_eq "resolves '.' relative to cwd"    "$RPROJ_ABS" "$(cd "$RPROJ" && resolve_project .)"
assert_eq "resolves a relative path"        "$RPROJ_ABS" "$(cd "$TMPROOT/rp/other" && resolve_project ../proj)"
assert_eq "every spelling gives one container name" \
    "$(container_name "$RPROJ_ABS")" "$(container_name "$(resolve_project "$TMPROOT/rp/other/../proj/.")")"
assert_eq "a missing directory is left as given" \
    "$TMPROOT/rp/missing" "$(resolve_project "$TMPROOT/rp/missing")"

# --- load_env_file ------------------------------------------------------

echo "load_env_file:"
ENVPROJ="$TMPROOT/envproj"
mkdir -p "$ENVPROJ"
cat > "$ENVPROJ/.env" <<'EOF'
# a comment
   # an indented comment

PLAIN=value
QUOTED="double quoted"
SQUOTED='single quoted'
WITH_EQUALS=a=b=c
EMPTY=
  INDENTED=yes
not a valid line
EOF
env_out="$(load_env_file "$ENVPROJ")"
assert_contains "reads plain values"        "PLAIN=value"              "$env_out"
assert_contains "strips double quotes"      "QUOTED=double quoted"     "$env_out"
assert_contains "strips single quotes"      "SQUOTED=single quoted"    "$env_out"
assert_contains "keeps = inside the value"  "WITH_EQUALS=a=b=c"        "$env_out"
assert_contains "keeps empty values"        "EMPTY="                   "$env_out"
assert_contains "accepts indented keys"     "INDENTED=yes"             "$env_out"
assert_not_contains "skips comments"        "a comment"                "$env_out"
assert_not_contains "skips malformed lines" "not a valid line"         "$env_out"
assert_eq "missing .env yields nothing" "" "$(load_env_file "$TMPROOT/does-not-exist")"

# --- env_get / env_without ---------------------------------------------

echo "env_get / env_without:"
LINES="A=1
HOST_EXTRA_HOSTS=mini:10.0.0.1
B=2"
assert_eq "env_get returns the value"     "mini:10.0.0.1" "$(env_get HOST_EXTRA_HOSTS "$LINES")"
assert_eq "env_get tolerates missing key" ""              "$(env_get NOPE "$LINES")"
assert_not_contains "env_without drops the key" "HOST_EXTRA_HOSTS" "$(env_without HOST_EXTRA_HOSTS "$LINES")"
assert_contains "env_without keeps the rest"    "B=2"              "$(env_without HOST_EXTRA_HOSTS "$LINES")"

# --- host_dns -----------------------------------------------------------

echo "host_dns:"
cat > "$TMPROOT/resolv.conf" <<'EOF'
search example.com
nameserver 127.0.0.53
nameserver 192.168.1.1
nameserver fe80::1
nameserver 8.8.8.8
EOF
dns_out="$(host_dns "$TMPROOT/resolv.conf")"
assert_eq "keeps routable IPv4 servers, drops loopback and IPv6" \
    "192.168.1.1
8.8.8.8" "$dns_out"
assert_eq "missing resolv.conf yields nothing" "" "$(host_dns "$TMPROOT/nope.conf")"

# --- build_container_spec ----------------------------------------------

echo "build_container_spec:"
SPECPROJ="$TMPROOT/specproj"
mkdir -p "$SPECPROJ"
cat > "$SPECPROJ/.env" <<'EOF'
HOST_EXTRA_HOSTS=mini:192.168.178.138,llama:192.168.178.9
ANTHROPIC_API_KEY=from-file
FILE_ONLY=yes
EOF
RESOLV_CONF="$TMPROOT/resolv.conf"
build_container_spec "$SPECPROJ" "ANTHROPIC_API_KEY=from-cli" "HOST_EXTRA_HOSTS=cli:10.0.0.9"

assert_eq "collects host DNS servers" "192.168.1.1|8.8.8.8" "$(join_bar ${SPEC_DNS[@]+"${SPEC_DNS[@]}"})"
assert_eq "CLI hosts precede .env hosts (first /etc/hosts match wins)" \
    "cli:10.0.0.9|mini:192.168.178.138|llama:192.168.178.9" \
    "$(join_bar ${SPEC_HOSTS[@]+"${SPEC_HOSTS[@]}"})"
spec_env="$(join_bar ${SPEC_ENV[@]+"${SPEC_ENV[@]}"})"
assert_contains "keeps .env-only variables" "FILE_ONLY=yes" "$spec_env"
assert_eq "CLI -e overrides .env; each variable passed once" \
    "FILE_ONLY=yes|ANTHROPIC_API_KEY=from-cli" "$spec_env"
assert_not_contains "HOST_EXTRA_HOSTS never becomes a container env var" \
    "HOST_EXTRA_HOSTS" "$spec_env"

build_container_spec "$TMPROOT/no-such-project"
assert_eq "no .env and no CLI vars yields an empty env spec" "" \
    "$(join_bar ${SPEC_ENV[@]+"${SPEC_ENV[@]}"})"
assert_eq "no .env yields no extra hosts" "" \
    "$(join_bar ${SPEC_HOSTS[@]+"${SPEC_HOSTS[@]}"})"

# --- host skills --------------------------------------------------------

echo "host skills:"
# Mirror the real layout: a hub folder whose entries are a real skill folder,
# absolute links into other repos, plus a second folder of relative links into
# the hub (like ~/.claude/skills -> ../../.agents/skills/x).
SK="$TMPROOT/skills"
mkdir -p "$SK/repo/dist/linked" "$SK/hub/real" "$SK/hub/no-skill-md" "$SK/claude" "$SK/other/real" "$SK/other/extra" "$SK/sp ace/with space"
for d in "$SK/repo/dist/linked" "$SK/hub/real" "$SK/other/real" "$SK/other/extra" "$SK/sp ace/with space"; do
    echo "---" > "$d/SKILL.md"
done
ln -s "$SK/repo/dist/linked" "$SK/hub/linked"
ln -s "$SK/nowhere" "$SK/hub/dangling"
touch "$SK/hub/.DS_Store" "$SK/hub/a-file"
ln -s ../hub/linked "$SK/claude/linked"

hs="$(host_skill_dirs "$SK/hub" | tr '\t' '=' | sort | tr '\n' ' ')"
REAL_REPO="$(cd -P "$SK/repo/dist/linked" && pwd -P)"
REAL_HUB="$(cd -P "$SK/hub/real" && pwd -P)"
assert_eq "lists skill folders, resolving links to the real folder" \
    "linked=$REAL_REPO real=$REAL_HUB " "$hs"
assert_contains "follows a chain of relative links" "linked=$REAL_REPO" \
    "$(host_skill_dirs "$SK/claude" | tr '\t' '=')"

build_container_spec "$TMPROOT/no-such-project" "HOST_SKILLS=$SK/hub,$SK/other"
skills="$(join_bar ${SPEC_SKILLS[@]+"${SPEC_SKILLS[@]}"} | tr '\t' '=')"
assert_eq "collects skills from several folders; the first folder wins a name" \
    "linked=$REAL_REPO|real=$REAL_HUB|extra=$(cd -P "$SK/other/extra" && pwd -P)" "$skills"
assert_not_contains "HOST_SKILLS never becomes a container env var" "HOST_SKILLS" \
    "$(join_bar ${SPEC_ENV[@]+"${SPEC_ENV[@]}"})"

render_docker_args
rendered="$(join_bar ${DOCKER_SPEC_ARGS[@]+"${DOCKER_SPEC_ARGS[@]}"})"
assert_contains "mounts each skill read-only where pi looks" \
    "--mount|type=bind,source=$REAL_REPO,target=/home/agent/.agents/skills/linked,readonly" "$rendered"
assert_contains "and where Claude Code looks" \
    "--mount|type=bind,source=$REAL_REPO,target=/home/agent/.agent-config/claude/skills/linked,readonly" "$rendered"
assert_eq "two mounts per skill" "6" "$(printf '%s\n' "${DOCKER_SPEC_ARGS[@]}" | grep -c '^--mount$')"

build_container_spec "$TMPROOT/no-such-project" "HOST_SKILLS=$SK/sp ace"
render_docker_args
assert_contains "a path with spaces stays one mount argument" \
    "source=$(cd -P "$SK/sp ace/with space" && pwd -P),target=/home/agent/.agents/skills/with space,readonly" \
    "$(join_bar "${DOCKER_SPEC_ARGS[@]}")"

build_container_spec "$TMPROOT/no-such-project"
assert_eq "off by default" "" "$(join_bar ${SPEC_SKILLS[@]+"${SPEC_SKILLS[@]}"})"

HOST_SKILLS="$SK/other"
build_container_spec "$TMPROOT/no-such-project"
assert_contains "an exported HOST_SKILLS enables it everywhere" "extra=" \
    "$(join_bar ${SPEC_SKILLS[@]+"${SPEC_SKILLS[@]}"} | tr '\t' '=')"
build_container_spec "$TMPROOT/no-such-project" "HOST_SKILLS="
assert_eq "-e HOST_SKILLS= turns it off for one run" "" \
    "$(join_bar ${SPEC_SKILLS[@]+"${SPEC_SKILLS[@]}"})"
SKPROJ="$TMPROOT/skproj"; mkdir -p "$SKPROJ"
echo "HOST_SKILLS=$SK/claude" > "$SKPROJ/.env"
build_container_spec "$SKPROJ"
assert_eq ".env beats the exported value" "linked=$REAL_REPO" \
    "$(join_bar ${SPEC_SKILLS[@]+"${SPEC_SKILLS[@]}"} | tr '\t' '=')"
build_container_spec "$SKPROJ" "HOST_SKILLS=$SK/other"
assert_contains "-e beats .env" "extra=" \
    "$(join_bar ${SPEC_SKILLS[@]+"${SPEC_SKILLS[@]}"} | tr '\t' '=')"
unset HOST_SKILLS

HOME_SAVE="$HOME"; HOME="$SK"
build_container_spec "$TMPROOT/no-such-project" "HOST_SKILLS=~/other"
HOME="$HOME_SAVE"
assert_contains "expands a leading ~" "extra=" \
    "$(join_bar ${SPEC_SKILLS[@]+"${SPEC_SKILLS[@]}"} | tr '\t' '=')"

warn="$(build_container_spec "$TMPROOT/no-such-project" "HOST_SKILLS=$SK/missing" 2>&1 >/dev/null)"
assert_contains "warns about a missing folder" "HOST_SKILLS folder not found" "$warn"

# --- extra mounts (-m / HOST_MOUNTS) ----------------------------------

echo "extra mounts:"
EM="$TMPROOT/em"
mkdir -p "$EM/app" "$EM/lib" "$EM/docs" "$EM/sp ace"
EM_ABS="$(cd "$EM" && pwd)"
spec_mounts() { join_bar ${SPEC_MOUNTS[@]+"${SPEC_MOUNTS[@]}"} | tr '\t' '='; }

parse_args "$EM/app" -m "$EM/lib" -m "$EM/docs:ro"
assert_eq "parse_args collects repeated -m" "$EM/lib|$EM/docs:ro" \
    "$(join_bar ${PARSED_MOUNTS[@]+"${PARSED_MOUNTS[@]}"})"
build_container_spec "$EM_ABS/app"
assert_eq "-m folders, read-write by default, :ro read-only" \
    "$EM_ABS/lib=rw|$EM_ABS/docs=ro" "$(spec_mounts)"

render_docker_args
rendered="$(join_bar ${DOCKER_SPEC_ARGS[@]+"${DOCKER_SPEC_ARGS[@]}"})"
assert_contains "mounts a folder at its own path" \
    "--mount|type=bind,source=$EM_ABS/lib,target=$EM_ABS/lib" "$rendered"
assert_contains "adds readonly for :ro" \
    "--mount|type=bind,source=$EM_ABS/docs,target=$EM_ABS/docs,readonly" "$rendered"
assert_not_contains "no readonly for read-write folders" "target=$EM_ABS/lib,readonly" "$rendered"

parse_args "$EM/app" -m ../lib -m "$EM/lib/" -m "$EM/app"
assert_eq "-m is relative to the current directory; duplicates and the project are skipped" \
    "$EM_ABS/lib=rw" "$(cd "$EM/docs" && build_container_spec "$EM_ABS/app" && spec_mounts)"

parse_args "$EM/app"
echo 'HOST_MOUNTS=../lib,../docs:ro' > "$EM/app/.env"
build_container_spec "$EM_ABS/app"
assert_eq "HOST_MOUNTS in .env is relative to the project" \
    "$EM_ABS/lib=rw|$EM_ABS/docs=ro" "$(cd / && build_container_spec "$EM_ABS/app" && spec_mounts)"
assert_not_contains "HOST_MOUNTS never becomes a container env var" "HOST_MOUNTS" \
    "$(join_bar ${SPEC_ENV[@]+"${SPEC_ENV[@]}"})"

parse_args "$EM/app" -m "$EM/sp ace"
build_container_spec "$EM_ABS/app" "HOST_MOUNTS="
assert_eq "-m still applies when -e HOST_MOUNTS= clears the setting" \
    "$EM_ABS/sp ace=rw" "$(spec_mounts)"
rm "$EM/app/.env"

HOME_SAVE="$HOME"; HOME="$EM"
parse_args "$EM/app" -m "~/lib:ro"
build_container_spec "$EM_ABS/app"
HOME="$HOME_SAVE"
assert_eq "expands a leading ~" "$EM_ABS/lib=ro" "$(spec_mounts)"

parse_args "$EM/app" -m "$EM/missing"
rc=0; out="$( (build_container_spec "$EM_ABS/app") 2>&1)" || rc=$?
assert_eq "a missing folder is an error" "1" "$rc"
assert_contains "and says which one" "not a directory: $EM/missing" "$out"
parse_args "$EM/app"

# --- SANDBOX_ variables, HOST_NETWORK, HOST_GIT_TOKENS -------------------

echo "sandbox variables:"
SBPROJ="$TMPROOT/sbproj"; mkdir -p "$SBPROJ"
cat > "$SBPROJ/.env" <<'EOF'
DATABASE_URL=postgres://u:p@localhost:5433/app
SANDBOX_DATABASE_URL=postgres://u:p@db:5432/app
PLAIN=1
SANDBOX_ONLY_HERE=yes
HOST_NETWORK=app_default
EOF
parse_args "$SBPROJ"
build_container_spec "$SBPROJ"
sb_env="$(join_bar ${SPEC_ENV[@]+"${SPEC_ENV[@]}"})"
assert_contains "SANDBOX_X sets X in the sandbox" "DATABASE_URL=postgres://u:p@db:5432/app" "$sb_env"
assert_not_contains "and replaces the host value" "localhost:5433" "$sb_env"
assert_not_contains "SANDBOX_ keys are not passed as such" "SANDBOX_" "$sb_env"
assert_contains "a SANDBOX_ key without a plain twin works too" "ONLY_HERE=yes" "$sb_env"
assert_eq "each variable once" "1" "$(printf '%s\n' ${SPEC_ENV[@]+"${SPEC_ENV[@]}"} | grep -c '^DATABASE_URL=')"
build_container_spec "$SBPROJ" "DATABASE_URL=from-cli"
assert_contains "-e X beats .env's SANDBOX_X" "DATABASE_URL=from-cli" \
    "$(join_bar ${SPEC_ENV[@]+"${SPEC_ENV[@]}"})"
assert_eq "HOST_NETWORK from .env" "app_default" "$SPEC_NETWORK"
assert_not_contains "HOST_NETWORK is not a container variable" "HOST_NETWORK" "$sb_env"
render_docker_args
assert_contains "joins the network" "--network|app_default" "$(join_bar "${DOCKER_SPEC_ARGS[@]}")"
build_container_spec "$SBPROJ" "HOST_NETWORK="
assert_eq "-e HOST_NETWORK= turns it off" "" "$SPEC_NETWORK"

echo "git tokens:"
TOK="$TMPROOT/tokens"; mkdir -p "$TOK"; echo "s3cret-token" > "$TOK/alstapp"; echo "other" > "$TOK/thoster"
build_container_spec "$TMPROOT/no-such-project" "HOST_GIT_TOKENS=git.alstapp.de=$TOK/alstapp,git.thoster.net=$TOK/thoster"
render_docker_args
rendered="$(join_bar "${DOCKER_SPEC_ARGS[@]}")"
assert_contains "mounts each token file read-only per host" \
    "--mount|type=bind,source=$TOK/alstapp,target=/run/agent-sandbox/git-tokens/git.alstapp.de,readonly" "$rendered"
assert_contains "configures a credential helper per host" \
    "-e|GIT_CONFIG_KEY_1=credential.https://git.thoster.net.helper" "$rendered"
assert_contains "the helper reads the mounted file" \
    "tr -d '[:space:]' < /run/agent-sandbox/git-tokens/git.alstapp.de" "$rendered"
assert_contains "counts the entries" "-e|GIT_CONFIG_COUNT=2" "$rendered"
assert_not_contains "the token itself is never an argument" "s3cret-token" "$rendered"

# The helper really works with git: run it the way git does.
helper_value="$(printf '%s\n' "${DOCKER_SPEC_ARGS[@]}" | grep '^GIT_CONFIG_VALUE_0=' | cut -d= -f2-)"
# (No system or global git config: the host's own helpers must not answer.)
helper_out="$(printf 'protocol=https\nhost=git.alstapp.de\n\n' | GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
    GIT_TERMINAL_PROMPT=0 GIT_CONFIG_COUNT=1 \
    GIT_CONFIG_KEY_0="credential.https://git.alstapp.de.helper" \
    GIT_CONFIG_VALUE_0="${helper_value//\/run\/agent-sandbox\/git-tokens\/git.alstapp.de/$TOK/alstapp}" \
    git credential fill 2>/dev/null)"
assert_contains "git gets the token as user name" "username=s3cret-token" "$helper_out"
assert_contains "and x-oauth-basic as password" "password=x-oauth-basic" "$helper_out"

echo 'HOST_GIT_TOKENS=git.example.org=../tokens/alstapp' > "$SBPROJ/.env"
build_container_spec "$SBPROJ"
assert_eq "a relative token path in .env is relative to the project" \
    "git.example.org=$TOK/alstapp" "$(join_bar ${SPEC_GIT_TOKENS[@]+"${SPEC_GIT_TOKENS[@]}"} | tr '\t' '=' | sed 's#sbproj/\.\./##')"
rc=0; out="$( (build_container_spec "$TMPROOT/no-such-project" "HOST_GIT_TOKENS=git.example.org=$TOK/missing") 2>&1)" || rc=$?
assert_eq "a missing token file is an error" "1" "$rc"
assert_contains "naming the host" "git token file for git.example.org not found" "$out"
rc=0; out="$( (build_container_spec "$TMPROOT/no-such-project" "HOST_GIT_TOKENS=$TOK/alstapp") 2>&1)" || rc=$?
assert_eq "an entry without host= is an error" "1" "$rc"
rm "$SBPROJ/.env"

# --- render_docker_args -------------------------------------------------

echo "render_docker_args:"
build_container_spec "$SPECPROJ" "X=1"
render_docker_args
rendered="$(join_bar ${DOCKER_SPEC_ARGS[@]+"${DOCKER_SPEC_ARGS[@]}"})"
assert_contains "emits --dns per server"   "--dns|192.168.1.1"                "$rendered"
assert_contains "emits --add-host per host" "--add-host|mini:192.168.178.138" "$rendered"
assert_contains "emits -e per variable"     "-e|X=1"                          "$rendered"

# --- parse_args ---------------------------------------------------------

echo "parse_args:"
parse_args ~/proj -p 3000:3000 -p 8080:80 -e A=1 -e B=2
assert_eq "captures the project"     "$HOME/proj"        "$PARSED_PROJECT"
assert_eq "captures repeated -p"     "3000:3000|8080:80" "$(join_bar ${PARSED_PORTS[@]+"${PARSED_PORTS[@]}"})"
assert_eq "captures repeated -e"     "A=1|B=2"           "$(join_bar ${PARSED_ENV[@]+"${PARSED_ENV[@]}"})"
assert_eq "no passthrough by default" ""                 "$(join_bar ${PARSED_CMD[@]+"${PARSED_CMD[@]}"})"

parse_args proj -- npm test --grep "two words"
assert_eq "passthrough preserves argument boundaries" \
    "npm|test|--grep|two words" "$(join_bar ${PARSED_CMD[@]+"${PARSED_CMD[@]}"})"

parse_args proj -- --provider anthropic -p 1:1
assert_eq "flags after -- are passthrough, not vm.sh options" \
    "--provider|anthropic|-p|1:1" "$(join_bar ${PARSED_CMD[@]+"${PARSED_CMD[@]}"})"
assert_eq "options after -- do not reach vm.sh" "" "$(join_bar ${PARSED_PORTS[@]+"${PARSED_PORTS[@]}"})"

rc=0; (parse_args proj -p 2>/dev/null) || rc=$?
assert_eq "-p without a value fails" "1" "$rc"
rc=0; (parse_args proj extra 2>/dev/null) || rc=$?
assert_eq "a second positional argument fails" "1" "$rc"

# --- starting containers (docker stubbed) -------------------------------

# Stub docker: `inspect` answers from DOCKER_RUNNING, every call is recorded
# one argument per line (so boundaries stay visible), separated by "--END--".
DOCKER_CALLS="$TMPROOT/docker-calls"
DOCKER_RUNNING=false
DOCKER_VOLUME_EXISTS=true
DOCKER_NETWORK_EXISTS=true
DOCKER_PS_OUT=""
docker() {
    case "$1 ${2:-}" in
        "inspect "*)     echo "$DOCKER_RUNNING"; return 0 ;;
        "network inspect") [ "$DOCKER_NETWORK_EXISTS" = true ]; return ;;
        "ps "*)          printf '%s\n' "$DOCKER_PS_OUT"; return 0 ;;
    esac
    printf '%s\n' "$@" "--END--" >> "$DOCKER_CALLS"
    if [ "$1 ${2:-}" = "volume inspect" ]; then [ "$DOCKER_VOLUME_EXISTS" = true ]; return; fi
}
# The recorded `docker run` call, its arguments joined with '|'.
last_run() {
    local out="" line in_run=false
    while IFS= read -r line; do
        if [ "$line" = "--END--" ]; then in_run=false; continue; fi
        if [ "$in_run" = false ] && [ "$line" = "run" ]; then in_run=true; out=""; continue; fi
        [ "$in_run" = true ] && out="${out:+$out|}$line"
    done < "$DOCKER_CALLS"
    printf '%s' "$out"
}

RESOLV_CONF="$TMPROOT/resolv.conf"

echo "run_agent:"
: > "$DOCKER_CALLS"
run_agent claude "$SPECPROJ" -p 3000:3000 -e CLI=1 -- --model "opus 5" >/dev/null
run_line="$(last_run)"
assert_contains "attaches to the terminal and removes the container on exit" \
    "-it|--rm|--name|$(container_name "$SPECPROJ")" "$run_line"
assert_contains "mounts the project at its own path" "-v|$SPECPROJ:$SPECPROJ" "$run_line"
assert_contains "uses the project path as working directory" "-w|$SPECPROJ" "$run_line"
assert_contains "mounts the config volume" "-v|agent-sandbox-config:/home/agent/.agent-config" "$run_line"
assert_contains "gives Chromium enough shared memory" "--shm-size|1g" "$run_line"
assert_not_contains "no longer uses /workspace" "/workspace" "$run_line"
assert_contains "passes the spec (dns, hosts, env)" "--dns|192.168.1.1" "$run_line"
assert_contains "passes .env variables" "-e|FILE_ONLY=yes" "$run_line"
assert_contains "passes CLI variables" "-e|CLI=1" "$run_line"
assert_contains "publishes ports" "-p|3000:3000" "$run_line"
assert_contains "runs the agent with its arguments, boundaries intact" \
    "agent-sandbox:latest|claude|--model|opus 5" "$run_line"

: > "$DOCKER_CALLS"
run_agent claude "$SPECPROJ" -m "$EM/lib" -m "$EM/docs:ro" -- --model x >/dev/null
assert_contains "claude gets --add-dir=<folder> per extra mount (one argument, so a prompt after -- is not swallowed)" \
    "agent-sandbox:latest|claude|--add-dir=$EM_ABS/lib|--add-dir=$EM_ABS/docs|--model|x" "$(last_run)"
: > "$DOCKER_CALLS"
run_agent pi "$SPECPROJ" -m "$EM/lib" >/dev/null
assert_contains "pi gets the mount but no flag" "agent-sandbox:latest|pi" "$(last_run)"
assert_not_contains "pi gets no --add-dir" "--add-dir" "$(last_run)"
: > "$DOCKER_CALLS"
cmd_run "$SPECPROJ" -m "$EM/lib" >/dev/null
assert_contains "run mounts extra folders too" "target=$EM_ABS/lib" "$(last_run)"

DOCKER_RUNNING=true
: > "$DOCKER_CALLS"
rc=0; out="$( (run_agent pi "$RPROJ") 2>&1)" || rc=$?
assert_eq "refuses when the project's container is running" "1" "$rc"
assert_contains "explains how to stop it" "vm.sh stop $RPROJ_ABS" "$out"
assert_eq "does not remove or start any container" "" "$(cat "$DOCKER_CALLS")"
DOCKER_RUNNING=false

echo "cmd_run:"
: > "$DOCKER_CALLS"
cmd_run "$SPECPROJ" -- npm run "dev server" >/dev/null
run_line="$(last_run)"
assert_contains "runs detached with a TTY and --rm" "-d|-it|--rm" "$run_line"
assert_contains "uses the same mounts as the agents" "-v|$SPECPROJ:$SPECPROJ|-w|$SPECPROJ" "$run_line"
assert_contains "runs the command after --, boundaries intact" \
    "agent-sandbox:latest|npm|run|dev server" "$run_line"

: > "$DOCKER_CALLS"
cmd_run "$SPECPROJ" >/dev/null
assert_eq "without -- it runs the image's default command" "agent-sandbox:latest" \
    "$(last_run | awk -F'|' '{print $NF}')"

: > "$DOCKER_CALLS"
cmd_run "$ODDPROJ" >/dev/null
assert_contains "a path with spaces, '#' and ': ' stays one argument" \
    "-v|$ODDPROJ:$ODDPROJ" "$(last_run)"

echo "platform folders (.venv, node_modules):"
PYPROJ="$TMPROOT/pyproj"; mkdir -p "$PYPROJ"; touch "$PYPROJ/pyproject.toml"
PYNAME="$(container_name "$PYPROJ")"
DOCKER_VOLUME_EXISTS=false
: > "$DOCKER_CALLS"
cmd_run "$PYPROJ" >/dev/null
calls="$(tr '\n' '|' < "$DOCKER_CALLS")"
assert_contains "creates the project's .venv volume" "volume|create|agent-sandbox-$PYNAME-venv" "$calls"
assert_contains "and hands it to the agent user" "--user|root|-v|agent-sandbox-$PYNAME-venv:/v|--entrypoint|chown|agent-sandbox:latest|agent:agent|/v" "$calls"
assert_contains "mounts it over the project's .venv" \
    "--mount|type=volume,source=agent-sandbox-$PYNAME-venv,target=$PYPROJ/.venv" "$(last_run)"
assert_not_contains "no node_modules volume without package.json" "node_modules" "$(last_run)"
assert_contains "tells the agent" "AGENT_SANDBOX_PLATFORM_DIRS=.venv" "$(last_run)"
DOCKER_VOLUME_EXISTS=true
: > "$DOCKER_CALLS"
mkdir -p "$PYPROJ/node_modules"
cmd_run "$PYPROJ" >/dev/null
assert_not_contains "an existing volume is reused, not created" "volume|create" "$(tr '\n' '|' < "$DOCKER_CALLS")"
assert_contains "an existing node_modules folder gets its volume too" \
    "target=$PYPROJ/node_modules" "$(last_run)"
: > "$DOCKER_CALLS"
cmd_run "$SPECPROJ" >/dev/null
assert_not_contains "a project without markers gets no volumes" "type=volume" "$(last_run)"
: > "$DOCKER_CALLS"
cmd_rm "$PYPROJ" >/dev/null
calls="$(tr '\n' '|' < "$DOCKER_CALLS")"
assert_contains "rm removes the .venv volume" "volume|rm|agent-sandbox-$PYNAME-venv" "$calls"
assert_contains "and the node_modules volume" "volume|rm|agent-sandbox-$PYNAME-node_modules" "$calls"

echo "network and sandbox info:"
DOCKER_PS_OUT="db|kladde-db-1|127.0.0.1:5433->5432/tcp
validator|kladde-validator-1|127.0.0.1:8081->8080/tcp
|loose-container|"
assert_eq "lists services by compose name with their inside ports" \
    "db:5432 validator:8080 loose-container" "$(network_services kladde_default)"
: > "$DOCKER_CALLS"
cmd_run "$SPECPROJ" -e HOST_NETWORK=kladde_default -m "$EM/docs:ro" -p 8000:8000 >/dev/null
run_line="$(last_run)"
assert_contains "joins the network" "--network|kladde_default" "$run_line"
assert_contains "names the reachable services" "AGENT_SANDBOX_SERVICES=db:5432 validator:8080 loose-container" "$run_line"
assert_contains "marks the sandbox" "-e|AGENT_SANDBOX=1" "$run_line"
assert_contains "names the project" "AGENT_SANDBOX_PROJECT=$SPECPROJ" "$run_line"
assert_contains "lists extra folders" "AGENT_SANDBOX_MOUNTS=$EM_ABS/docs (read-only)" "$run_line"
assert_contains "lists published ports" "AGENT_SANDBOX_PORTS=8000:8000" "$run_line"
DOCKER_NETWORK_EXISTS=false
rc=0; out="$( (cmd_run "$SPECPROJ" -e HOST_NETWORK=nope_default) 2>&1)" || rc=$?
assert_eq "a missing network is an error" "1" "$rc"
assert_contains "with a hint" "Docker network 'nope_default' (HOST_NETWORK) does not exist" "$out"
DOCKER_NETWORK_EXISTS=true
DOCKER_PS_OUT=""

unset -f docker

# --- summary ------------------------------------------------------------

echo
if [ "$TESTS_FAILED" -eq 0 ]; then
    echo "PASS: $TESTS_RUN assertions"
    exit 0
fi
echo "FAIL: $TESTS_FAILED of $TESTS_RUN assertions failed"
exit 1
