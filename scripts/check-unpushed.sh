#!/usr/bin/env bash
#
# check-unpushed.sh
# List repositories on the devbox that still hold local work, so teardown
# does not silently destroy it.
#
# Usage: check-unpushed.sh <target> <dev_user> [<repos_root>]
#
# A repository counts as holding local work when it has uncommitted changes,
# untracked files, or commits that are not on its upstream branch.
#
# Exit codes:
#   0  every repository is clean and pushed
#   1  at least one repository holds local work (paths are listed)
#   2  the devbox could not be reached, so the check could not run
#
set -uo pipefail

TARGET="${1:-}"
DEV_USER="${2:-}"
REPOS_ROOT="${3:-/home/${DEV_USER}/devel}"

if [ -z "${TARGET}" ] || [ -z "${DEV_USER}" ]; then
  echo "usage: check-unpushed.sh <target> <dev_user> [<repos_root>]" >&2
  exit 64
fi

SSH_OPTS=(
  -o StrictHostKeyChecking=accept-new
  -o UserKnownHostsFile=/dev/null
  -o ConnectTimeout=10
  -o BatchMode=yes
)

if ! ssh "${SSH_OPTS[@]}" "${DEV_USER}@${TARGET}" true 2>/dev/null; then
  echo "==> Could not reach ${DEV_USER}@${TARGET}; cannot check for local work." >&2
  exit 2
fi

# The scan runs on the devbox: repository locations are remote paths.
ssh "${SSH_OPTS[@]}" "${DEV_USER}@${TARGET}" bash -s -- "${REPOS_ROOT}" <<'REMOTE'
set -uo pipefail
root="$1"
found=1

# Repositories, plus the linked worktrees agents commonly leave behind
# (.worktrees/ and .claude/worktrees/). A worktree has .git as a file.
for dir in "$root"/*/ "$root"/*/.worktrees/*/ "$root"/*/.claude/worktrees/*/; do
  [ -e "${dir}.git" ] || continue
  name="${dir#"${root}"/}"
  name="${name%/}"

  dirty="$(git -C "${dir}" status --porcelain 2>/dev/null)"
  dirty_lines=0
  if [ -n "${dirty}" ]; then
    dirty_lines="$(printf '%s\n' "${dirty}" | wc -l | tr -d ' ')"
  fi

  if git -C "${dir}" rev-parse --abbrev-ref '@{u}' >/dev/null 2>&1; then
    ahead="$(git -C "${dir}" rev-list --count '@{u}..HEAD' 2>/dev/null || echo 0)"
    ahead_label="unpushed commit(s)"
  else
    # No upstream branch: count commits that exist on no remote at all, so a
    # fresh worktree of a pushed branch is not reported as unpushed work.
    ahead="$(git -C "${dir}" rev-list --count HEAD --not --remotes 2>/dev/null || echo 0)"
    ahead_label="commit(s) on no remote"
  fi

  if [ "${dirty_lines}" -gt 0 ] || [ "${ahead:-0}" -gt 0 ]; then
    found=0
    printf 'UNPUSHED\t%s\t%s changed path(s), %s %s\n' \
      "${name}" "${dirty_lines}" "${ahead:-0}" "${ahead_label}"
  fi
done

if [ "${found}" -eq 0 ]; then
  exit 1
fi

echo "All repositories under ${root} are clean and pushed."
exit 0
REMOTE
