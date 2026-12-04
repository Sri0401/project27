# Incident: a silent redeploy loop took the VM down (December 2026)

**Status:** resolved · **Impact:** the site was down on 4 December 2026 until 05:01 UTC. For six weeks before that, production ran older code than the version it reported.

## Summary

From 24 October, the VM rebuilt and redeployed the application every 5 minutes, about 245 times a day, while reporting each run as a success. A failed `git checkout` was being ignored. Over the following weeks the constant rebuilding exhausted the 1 GB VM's memory. On 3 December Docker stopped responding, and on 4 December the site went down. A restart brought the site back. The fix makes every step of a rollout fail loudly and stops a failing commit from being retried in a loop.

## Timeline (UTC)

| When | What happened |
|---|---|
| 24 Oct 04:41 | Commit `d30ed9f`, which changed `deploy.sh`, is deployed. `git checkout` aborts: *"Your local changes to … deploy.sh would be overwritten"*. The script carries on, rebuilds the old code, labels it `d30ed9f` and logs "Deployed successfully". |
| 24 Oct onwards | Each 5-minute run sees `HEAD` still on `fa216e9` and deploys again, about 245 full rebuilds a day. |
| 28 Oct onwards | Rebuilds start hitting the 20-minute service timeout. Rollbacks and timeouts grow week by week. |
| 3 Dec 19:30 | The kernel journal reports constant memory pressure. |
| 3 Dec 20:46 | `dockerd` stops responding: health checks, exec and image lookups all time out. Outbound HTTPS to GitHub starts failing. |
| 4 Dec 04:35 | The deploy verification workflow finds port 80 refusing connections. |
| 4 Dec 04:47 | The VM is restarted. |
| 4 Dec 05:01 | The site is back, still running the October code. |

## Root cause

Two defects combined:

1. **A local change blocked every checkout.** `install.sh` runs `chmod +x deploy.sh`, but the file was committed without the executable bit. Git saw a mode change (`100644 → 100755`) as a local modification. A plain `git checkout` refuses to overwrite modified files, so the first commit that changed `deploy.sh` could never be checked out.
2. **The failure was swallowed.** The script uses `set -e`, but `roll_out` is called as `if roll_out … && healthy …`. Bash disables `set -e` inside functions called from an `if` condition. After the failed checkout, `roll_out` went on to write the new `APP_VERSION`, rebuild the old code and restart it. The health check compared `/api/health`'s version with the target, and the API reported the label from `.env`, so the check passed.

So the deploy did no harm on its own, but it repeated forever. Each repeat rebuilt every image and reloaded the dataset, which a 1 GB VM can only do so many times before it starts thrashing.

## Why it wasn't caught

- Every signal said "healthy": the deploy log, `/api/health` and the GitHub deploy workflow all reported the version label, not the code actually running.
- There was no check for "the same commit deployed more than once".

## Fix

[`deploy/vm/deploy.sh`](../../deploy/vm/deploy.sh):

- Every step in `roll_out` ends in `|| return 1`, so a failure stops the rollout instead of being ignored.
- `git checkout --force`: the VM never edits tracked files, so any local change is drift and must not block a deploy. `.env` is untracked and kept.
- After checkout, `HEAD` is compared with the target commit. The version label is only written once that matches.
- A commit that fails is written to `.deploy-failed` and not retried until a newer commit arrives. A bad release costs one build and one rollback, not one every 5 minutes.

The scripts in `deploy/vm/` are now committed with the executable bit, so `chmod` no longer creates a local change.

**Verified** with a simulation on Linux: a git repo where the script has been chmodded and a later commit edits it, with Docker and GitHub stubbed out.

| Scenario, 3 timer runs | Old script | New script |
|---|---|---|
| Commit that changes `deploy.sh` | Reports success 3 times, `HEAD` never moves, 3 rebuilds | Deploys once, `HEAD` = target, 1 rebuild |
| Release that fails its health check | Deploys and rolls back on every run, 6 rebuilds | Tries once, rolls back, then waits: 2 rebuilds |

**Follow-up:** `/api/health` now also reports `commit`, the git commit baked into the API image at build time. The deploy script and the GitHub deploy workflow both require it to match the release. A label that claims a release whose code was never built now fails the rollout, so this class of bug can't pass silently again.

## Lessons

- **`set -e` is not error handling.** Check each step explicitly in any function whose result is tested.
- **Report what is running, not what you meant to run.** Write the version label only after confirming the checkout.
- **Retries need a limit.** An automatic action that repeats on failure should back off or stop.
