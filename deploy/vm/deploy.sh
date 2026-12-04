#!/usr/bin/env bash
# Pull-based continuous deployment ("GitOps") for the UrbanPulse VM.
#
# A systemd timer runs this every 5 minutes. It deploys the latest commit on main, but only after
# GitHub Actions CI has passed for that exact commit. If the new version fails its health check,
# it rolls back to the previous commit.
#
# The VM only makes outbound requests to GitHub, so SSH can stay locked to the owner's IP.
# Logs: journalctl -u urbanpulse-deploy -n 50
set -euo pipefail

REPO_DIR="${REPO_DIR:-/home/azureuser/urbanpulse}"
BRANCH="${BRANCH:-main}"
CI_WORKFLOW="${CI_WORKFLOW:-CI}"
HEALTH_URL="${HEALTH_URL:-http://localhost/api/health}"
HEALTH_TIMEOUT="${HEALTH_TIMEOUT:-300}"
FAILED_FILE="${FAILED_FILE:-$REPO_DIR/.deploy-failed}"  # last commit that failed to deploy

log() { echo "[deploy] $*"; }

set_version() {
  if grep -qE '^APP_VERSION=' .env; then
    sed -i -E "s/^APP_VERSION=.*/APP_VERSION=$1/" .env
  else
    echo "APP_VERSION=$1" >> .env
  fi
}

# Every step ends in `|| return 1`: roll_out is called from an `if`, and bash ignores `set -e`
# inside a function called there. Without these, a failed checkout went unnoticed: the old code
# was rebuilt and labelled with the new version, health checks passed, and every 5-minute run
# tried again. That loop rebuilt the images ~245 times a day until the 1 GB VM ran out of memory.
roll_out() {
  local commit="$1"
  # --force: the VM never edits tracked files, so any local change (such as a file mode from
  # chmod) is drift, and must not block a deploy. .env is untracked and is kept.
  git checkout --quiet --force --detach "$commit" || return 1
  if [[ "$(git rev-parse HEAD)" != "$(git rev-parse "$commit^{commit}")" ]]; then
    log "Checkout of ${commit:0:7} did not take effect"
    return 1
  fi
  set_version "${commit:0:7}" || return 1
  # Baked into the API image and reported by /api/health as "commit": it comes from the code
  # actually checked out, so it can't disagree with what was built.
  GIT_COMMIT="$(git rev-parse --short=7 HEAD)" || return 1
  export GIT_COMMIT
  docker compose build --quiet || return 1
  # Load the dataset first (a cheap snapshot load; starts the databases if needed), then start the
  # new version. The new APP_VERSION makes Compose recreate the API, which records the manifest on
  # start-up. So by the time /api/health reports the new version, the release is fully in place.
  # Reporting the version earlier, then restarting, let the rollout check hit a restarting API.
  docker compose run --rm ingestor || return 1
  docker compose up -d --remove-orphans || return 1
}

healthy() {
  local deadline=$((SECONDS + HEALTH_TIMEOUT))
  while ((SECONDS < deadline)); do
    # "commit" is checked too when present. Commits from before it existed don't report it, and a
    # rollback to one of them must still count as healthy.
    if curl -fsS --max-time 5 "$HEALTH_URL"       | jq -e --arg v "${1:0:7}" '.status == "ok" and .version == $v and ((.commit // $v) == $v)' >/dev/null 2>&1; then
      return 0
    fi
    sleep 5
  done
  return 1
}

# Everything runs inside main(), which bash parses in full before running it. git checkout
# below replaces this file, and bash would otherwise read the new file mid-run.
main() {
  cd "$REPO_DIR"
  # Run as the repo owner so git does not complain about directory ownership.
  git config --global --add safe.directory "$REPO_DIR" 2>/dev/null || true

  git fetch --quiet origin "$BRANCH"
  current="$(git rev-parse HEAD)"
  target="$(git rev-parse "origin/$BRANCH")"

  deployed_version="$(grep -E '^APP_VERSION=' .env 2>/dev/null | cut -d= -f2 || true)"
  if [[ "$current" == "$target" && "$deployed_version" == "${target:0:7}" ]]; then
    return 0  # already running the latest commit
  fi

  # A commit that already failed (and was rolled back) is not retried every 5 minutes: each try
  # rebuilds every image, which on a 1 GB VM is enough to starve it. The next commit is tried as
  # normal. To retry the same commit by hand: rm "$FAILED_FILE".
  if [[ -f "$FAILED_FILE" && "$(cat "$FAILED_FILE")" == "$target" ]]; then
    return 0
  fi

  # Only deploy commits that passed CI. The repository is public, so no token is needed.
  repo_path="$(git remote get-url origin | sed -E 's#(https://github.com/|git@github.com:)##; s#\.git$##')"
  ci_result="$(curl -fsS --max-time 20 \
    "https://api.github.com/repos/${repo_path}/actions/runs?head_sha=${target}&event=push&per_page=20" \
    | jq -r --arg wf "$CI_WORKFLOW" '[.workflow_runs[] | select(.name == $wf)][0] | if . == null then "missing" else (.conclusion // .status) end')"

  if [[ "$ci_result" != "success" ]]; then
    log "Commit ${target:0:7} has CI result '$ci_result'; not deploying yet"
    return 0
  fi

  log "Deploying ${target:0:7} (currently ${current:0:7})"
  if roll_out "$target" && healthy "$target"; then
    docker image prune -f >/dev/null
    rm -f "$FAILED_FILE"
    log "Deployed ${target:0:7} successfully"
    exit 0
  fi

  echo "$target" > "$FAILED_FILE"
  log "Deployment of ${target:0:7} failed; rolling back to ${current:0:7}"
  roll_out "$current" || true
  if healthy "$current"; then
    log "Rolled back to ${current:0:7}"
  else
    log "Rollback to ${current:0:7} is also unhealthy; manual attention needed"
  fi
  exit 1
}

main "$@"
exit $?
