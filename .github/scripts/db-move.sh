#!/usr/bin/env bash
# Back up the app database, or move the app between the namespace's own Postgres
# (local) and the shared cluster (shared). See docs/database-move.md.
#
#   db-move.sh backup|to-shared|to-local
#
# Env: NS, LOCAL_URL, SHARED_URL (SHARED_URL is not needed for backup).
set -euo pipefail

action="${1:?usage: db-move.sh backup|to-shared|to-local}"
: "${NS:?}" "${LOCAL_URL:?}"
here="$(cd "$(dirname "$0")" && pwd)"
manifest="$here/../../k8s/db-move/job.yaml"
NODE="${NODE:-}"
POLL_SECONDS="${POLL_SECONDS:-5}"

# Set while the app is stopped or unproven; the exit trap puts it back there.
restore_url=""
color=""

say() { echo "[db-move] $*"; }
die() { say "ERROR: $*"; exit 1; }
k() { kubectl -n "$NS" "$@"; }
libpq() { printf '%s' "${1/postgresql+asyncpg:/postgresql:}"; }
current_url() { k get secret github-tamagotchi-secrets -o jsonpath='{.data.database-url}' | base64 -d; }

# The URL goes to kubectl on stdin so it never shows up in a process list or log.
set_url() {
  URL="$1" python3 -c 'import json,os; print(json.dumps({"stringData": {"database-url": os.environ["URL"]}}))' |
    k patch secret github-tamagotchi-secrets --type=merge --patch-file=/dev/stdin >/dev/null
}

stop_app() {
  k scale "deployment/github-tamagotchi-$color" --replicas=0 >/dev/null
  for _ in $(seq 1 36); do
    [ -z "$(k get pod -l "app=github-tamagotchi,version=$color" -o name)" ] && return 0
    sleep "$POLL_SECONDS"
  done
  die "the app pods did not stop"
}

smoke() {
  for _ in $(seq 1 12); do
    if k exec "deployment/github-tamagotchi-$color" -c github-tamagotchi -- python3 -c '
import json, sys, urllib.request
body = json.load(urllib.request.urlopen("http://localhost:8000/api/v1/health/ready", timeout=10))
sys.exit(0 if body["checks"]["database"]["status"] == "ok" else 1)' >/dev/null 2>&1; then
      return 0
    fi
    sleep "$POLL_SECONDS"
  done
  return 1
}

start_app() {
  k scale "deployment/github-tamagotchi-$color" --replicas=1 >/dev/null &&
    k rollout status "deployment/github-tamagotchi-$color" --timeout=600s >/dev/null &&
    smoke
}

finish() {
  rc=$?
  trap - EXIT
  if [ -n "$restore_url" ]; then
    say "putting the app back on its previous database"
    if { k scale "deployment/github-tamagotchi-$color" --replicas=0 >/dev/null &&
         set_url "$restore_url" && start_app; }; then
      say "the app is healthy on its previous database"
    else
      say "ERROR: the app did not come back; check deployment github-tamagotchi-$color in $NS"
    fi
    rc=1
  fi
  k delete secret db-move --ignore-not-found >/dev/null 2>&1 || true
  exit "$rc"
}
trap finish EXIT

# Runs db-copy.sh in the cluster with MODE=$1 and prints its report. Callers use
# "run_job ... ||", which turns off set -e here, so every step returns on error;
# a leftover successful Job must never be read as the result of this run.
run_job() {
  k delete job db-move --ignore-not-found --wait=true >/dev/null || return 1
  k delete secret db-move --ignore-not-found >/dev/null || return 1
  printf 'MODE=%s\nSOURCE_URL=%s\nTARGET_URL=%s\n' "$1" "$(libpq "$LOCAL_URL")" "$(libpq "${SHARED_URL:-}")" |
    k create secret generic db-move --from-env-file=/dev/stdin >/dev/null || return 1
  k create configmap db-move --from-file=db-copy.sh="$here/db-copy.sh" --dry-run=client -o yaml |
    k apply -f - >/dev/null || return 1
  sed -e "s/NAMESPACE/$NS/g" -e "s/NODE_NAME/$NODE/g" "$manifest" |
    { if [ -z "$NODE" ]; then grep -v '# only-with-node'; else cat; fi; } |
    k apply -f - >/dev/null || return 1

  state=""
  for _ in $(seq 1 120); do
    state="$(k get job db-move -o jsonpath='{.status.succeeded}/{.status.failed}')"
    case "$state" in 1/* | */1) break ;; esac
    sleep "$POLL_SECONDS"
  done
  k logs job/db-move | grep '^\[db-copy\]' || true
  case "$state" in 1/*) return 0 ;; *) return 1 ;; esac
}

case "$action" in
  backup)
    run_job backup || die "the backup or its restore test failed"
    exit 0
    ;;
  to-shared | to-local) : "${SHARED_URL:?}" ;;
  *) die "unknown action $action" ;;
esac

have="$(current_url)"
color="$(k get service github-tamagotchi -o jsonpath='{.spec.selector.version}')"
case "$color" in blue | green) ;; *) die "cannot tell which color is live" ;; esac
[ "$have" = "$LOCAL_URL" ] || [ "$have" = "$SHARED_URL" ] ||
  die "the app's current database URL matches neither secret; nothing changed"

if [ "$action" = to-shared ]; then want="$SHARED_URL"; else want="$LOCAL_URL"; fi
if [ "$have" = "$want" ]; then
  smoke || die "already on the requested database, but the health check fails"
  say "already on the requested database, health check passes; nothing changed"
  exit 0
fi

restore_url="$have"
stop_app
if [ "$action" = to-shared ]; then
  run_job load || die "the copy failed"
fi
set_url "$want"
start_app || die "the app is not healthy on the new database"
restore_url=""
say "done: the app is healthy after $action"
