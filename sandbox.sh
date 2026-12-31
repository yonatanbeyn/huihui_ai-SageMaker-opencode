#!/usr/bin/env bash
# Run OpenCode on a project inside a locked-down Docker sandbox.
#
#   agent container --(private network, no internet)--> gateway container --> model endpoint
#
# The agent has no internet and no credentials. The gateway holds the token and
# forwards only chat requests to the one endpoint named in opencode.json.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"

OPENCODE_VERSION="${OPENCODE_VERSION:-1.19.6}"
MEMORY="${MEMORY:-4g}"
CPUS="${CPUS:-2}"
MAX_REQUESTS="${MAX_REQUESTS:-500}"   # model calls per session, stops runaway loops
UPSTREAM="${UPSTREAM:-}"              # another OpenAI-style base URL, e.g. a local test server

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
usage() {
  cat <<'USAGE'
usage: ./sandbox.sh [options] PROJECT_DIR [opencode arguments]

  ./sandbox.sh ~/code/myapp                       interactive session
  ./sandbox.sh ~/code/myapp run "explain this"    one prompt, then exit
  ./sandbox.sh --check ~/code/myapp               test every guardrail, no model needed

  --read-only   the agent can read the project but not change it
  --check       attack the sandbox from the inside and report
  --rebuild     rebuild the images with current security updates
  --log         print the gateway's request log at the end

environment: MAX_REQUESTS=500 MEMORY=4g CPUS=2 TOKEN_HOURS=8
USAGE
}

READ_ONLY=0 CHECK=0 REBUILD=0 LOG=0
while [ $# -gt 0 ]; do
  case "$1" in
    --read-only) READ_ONLY=1 ;;
    --check) CHECK=1 ;;
    --rebuild) REBUILD=1 ;;
    --log) LOG=1 ;;
    -h|--help) usage; exit 0 ;;
    -*) usage >&2; exit 2 ;;
    *) break ;;
  esac
  shift
done
[ $# -gt 0 ] || { usage >&2; exit 2; }
[[ "$MAX_REQUESTS" =~ ^[0-9]+$ ]] || die "MAX_REQUESTS must be a number"

# ---- the project folder ----
[ -d "$1" ] || die "no such folder: $1"
PROJECT="$(cd "$1" && pwd -P)"; shift
REAL_HOME="$(cd "$HOME" && pwd -P)"
case "$REAL_HOME/" in "${PROJECT%/}/"*) die "refusing to share $PROJECT: it contains your home folder" ;; esac
case "$PROJECT/" in
  "$REAL_HOME"/.*|"$REAL_HOME"/Library/*|/etc/*|/private/etc/*|/var/run/*) die "refusing to share $PROJECT: it's a settings or system folder" ;;
esac
case "$PROJECT" in *[,\"]*) die "Docker can't share a folder with a comma or quote in its name" ;; esac
for d in .aws .ssh .gnupg .kube; do [ ! -e "$PROJECT/$d" ] || die "refusing to share $PROJECT: it contains $d"; done

command -v docker >/dev/null && docker info >/dev/null 2>&1 || die "Docker isn't running"
command -v jq >/dev/null || die "jq is not installed"

# Never root, even if this script is started as root.
RUN_UID="$(id -u)"; RUN_GID="$(id -g)"
if [ "$RUN_UID" = 0 ]; then RUN_UID=65534; RUN_GID=65534; fi

# ---- images: tagged by content, so edits here trigger a rebuild ----
TAG="$OPENCODE_VERSION-$(cat "$HERE"/sandbox/* | shasum | cut -c1-8)"
for t in gateway agent; do
  if [ "$REBUILD" = 1 ] || ! docker image inspect "huihui-$t:$TAG" >/dev/null 2>&1; then
    echo "building the $t image..." >&2
    if [ "$REBUILD" = 1 ]; then set -- --pull --no-cache "$@"; n=2; else n=0; fi
    docker build -q --target "$t" --build-arg "OPENCODE_VERSION=$OPENCODE_VERSION" -t "huihui-$t:$TAG" "${@:1:$n}" "$HERE/sandbox" >/dev/null
    shift "$n"
  fi
done

# ---- per-session names, removed on exit ----
ID="huihui-$$-$RANDOM"
TMP="$(mktemp -d)"; chmod 700 "$TMP"
cleanup() {
  local code=$?
  trap - EXIT INT TERM HUP
  [ "$LOG" = 0 ] || { echo "--- gateway log ---"; docker logs "$ID-gateway" 2>&1 || true; } >&2
  docker rm -f "$ID-agent" "$ID-gateway" >/dev/null 2>&1 || true
  docker network rm "$ID-inside" "$ID-outside" >/dev/null 2>&1 || true
  rm -rf "$TMP"
  exit "$code"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

# ---- token: goes to the gateway only ----
BASE_URL="$(jq -r '.provider.sagemaker.options.baseURL' "$HERE/opencode.json")"
if [ "$CHECK" = 1 ] || [ -n "$UPSTREAM" ]; then
  BASE_URL="${UPSTREAM:-$BASE_URL}"
  echo "no-token" > "$TMP/token"
else
  "$HERE/huihui.sh" status | grep -q '(InService)' || die "the endpoint isn't ready. Check: ./huihui.sh status"
  (umask 077; "$HERE/huihui.sh" token > "$TMP/token")
fi

# ---- OpenCode settings: mounted where neither the agent nor the project can override them ----
jq --argjson ro "$READ_ONLY" '
  .provider.sagemaker.options = {baseURL:"http://gateway:8080/openai/v1", apiKey:"held-by-gateway"}
  | .share="disabled" | .autoupdate=false | .enabled_providers=["sagemaker"]
  | .permission={bash:"ask", edit:(if $ro==1 then "deny" else "ask" end),
      webfetch:"deny", websearch:"deny", external_directory:"deny", doom_loop:"ask"}
' "$HERE/opencode.json" > "$TMP/opencode.json"
: > "$TMP/blank"
chmod 644 "$TMP/opencode.json" "$TMP/blank"
[ "$(id -u)" != 0 ] || chown -R "$RUN_UID:$RUN_GID" "$TMP"

# ---- networks: "inside" has no route out and no address on the host ----
docker network create --internal -o com.docker.network.bridge.gateway_mode_ipv4=isolated "$ID-inside" >/dev/null
docker network create "$ID-outside" >/dev/null

HARDEN=(
  --user "$RUN_UID:$RUN_GID" --read-only --cap-drop ALL
  --security-opt no-new-privileges:true
  --ipc none --init --pull never --ulimit core=0 --ulimit nofile=8192:8192
)

docker create --name "$ID-gateway" "${HARDEN[@]}" --memory 256m --memory-swap 256m --cpus 1 --pids-limit 64 \
  --network "$ID-outside" --log-opt max-size=5m \
  -e "UPSTREAM=${BASE_URL%/}/chat/completions" -e "MAX_REQUESTS=$MAX_REQUESTS" \
  --mount "type=bind,src=$TMP/token,dst=/run/token,readonly" \
  "huihui-gateway:$TAG" >/dev/null
docker network connect --alias gateway "$ID-inside" "$ID-gateway"
docker start "$ID-gateway" >/dev/null
for i in 1 2 3 4 5 6 7 8 9 10; do
  if docker logs "$ID-gateway" 2>&1 | grep -q ready; then break; fi
  [ "$i" != 10 ] || die "the gateway didn't start: $(docker logs "$ID-gateway" 2>&1 | tail -5)"
  sleep 0.5
done

# ---- project mounts ----
MOUNTS=(--mount "type=bind,src=$PROJECT,dst=/work$([ "$READ_ONLY" = 0 ] || echo ,readonly)")
# Your own tools run things from these, so the agent can't edit them.
AUTORUN=".git .githooks .husky .vscode .idea .envrc .claude"
MISSING=""
for p in $AUTORUN; do
  if [ -L "$PROJECT/$p" ]; then continue
  elif [ -e "$PROJECT/$p" ]; then MOUNTS+=(--mount "type=bind,src=$PROJECT/$p,dst=/work/$p,readonly")
  else MISSING="$MISSING $p"; fi
done
# Likely secrets appear as empty files.
hidden=0
while IFS= read -r -d '' f; do
  case "$f" in *[,\"]*) die "can't hide a secret file with a comma or quote in its name: $f" ;; esac
  MOUNTS+=(--mount "type=bind,src=$TMP/blank,dst=/work/${f#"$PROJECT"/},readonly"); hidden=$((hidden + 1))
done < <(find "$PROJECT" \( -name node_modules -o -name .git \) -prune -o -type f \
  \( -name '.env' -o -name '.env.*' -o -name '*.pem' -o -name '*.key' -o -name '*.p12' -o -name 'id_rsa*' -o -name 'id_ed25519*' \
     -o -name '.npmrc' -o -name '.netrc' -o -name '.pypirc' -o -name 'credentials.json' -o -name '*.tfstate' -o -name '*.tfvars' \) \
  ! -name '.env.example' ! -name '.env.sample' -print0)

TTY=()
if [ -t 0 ] && [ -t 1 ]; then TTY=(-it); fi
if [ "$CHECK" = 1 ]; then CMD=(bash /check.sh); else CMD=(opencode "$@"); fi
echo "sandbox: $PROJECT, $hidden secret file(s) hidden, uid $RUN_UID, no internet" >&2

code=0
docker run --rm --name "$ID-agent" ${TTY[@]+"${TTY[@]}"} "${HARDEN[@]}" \
  --memory "$MEMORY" --memory-swap "$MEMORY" --cpus "$CPUS" --pids-limit 512 \
  --network "$ID-inside" --dns 127.0.0.1 --hostname sandbox --log-driver none \
  --tmpfs "/tmp:rw,nosuid,nodev,size=1g,mode=1777" \
  --tmpfs "/home/agent:rw,nosuid,nodev,size=1g,mode=700,uid=$RUN_UID,gid=$RUN_GID" \
  -e HOME=/home/agent -e "TERM=${TERM:-xterm-256color}" -e "READ_ONLY=$READ_ONLY" \
  -e OPENCODE_CONFIG=/etc/opencode/opencode.json \
  -e OPENCODE_DISABLE_PROJECT_CONFIG=1 -e OPENCODE_DISABLE_AUTOUPDATE=1 \
  -e OPENCODE_DISABLE_MODELS_FETCH=1 -e OPENCODE_DISABLE_LSP_DOWNLOAD=1 \
  -e OPENCODE_DISABLE_DEFAULT_PLUGINS=1 -e OPENCODE_DISABLE_EXTERNAL_SKILLS=1 -e OPENCODE_DISABLE_CLAUDE_CODE=1 \
  -e GIT_CONFIG_COUNT=1 -e GIT_CONFIG_KEY_0=safe.directory -e GIT_CONFIG_VALUE_0=/work \
  --mount "type=bind,src=$TMP/opencode.json,dst=/etc/opencode/opencode.json,readonly" \
  "${MOUNTS[@]}" "huihui-agent:$TAG" "${CMD[@]}" || code=$?

for p in $MISSING; do
  if [ -e "$PROJECT/$p" ] || [ -L "$PROJECT/$p" ]; then
    echo "WARNING: the agent created $p. Tools on your computer may run code from it, so check it first." >&2
  fi
done
exit "$code"
