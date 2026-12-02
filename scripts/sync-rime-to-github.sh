#!/usr/bin/env bash
# Sync live Fcitx5/Rime data (雾凇 + 造词) into this repo and push to GitHub.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RIME_LIVE="${HOME}/.local/share/fcitx5/rime"
DEST="${REPO_ROOT}/rime-data"
LOCK_DIR="${XDG_RUNTIME_DIR:-/tmp}/ubuntu-macos-ime-rime-sync.lock"

log() { printf '[sync-rime] %s\n' "$*"; }

if ! mkdir "${LOCK_DIR}" 2>/dev/null; then
  log "another sync is running; exit"
  exit 0
fi
FCITX_STOPPED=0

restart_fcitx5() {
  local fcitx_bin
  fcitx_bin="$(command -v fcitx5 || true)"
  [[ -n "${fcitx_bin}" ]] || return 0
  # Launch in a detached transient unit so systemd oneshot cgroup cleanup won't kill fcitx5.
  if command -v systemd-run >/dev/null 2>&1 \
     && systemctl --user is-active default.target >/dev/null 2>&1; then
    if systemd-run --user --quiet --collect \
         --property=KillMode=process \
         --description="Fcitx5 input method" \
         "${fcitx_bin}" 2>/dev/null; then
      return 0
    fi
  fi
  setsid "${fcitx_bin}" -d >/dev/null 2>&1 < /dev/null &
}

stop_fcitx5() {
  local uid
  uid="$(id -u)"
  if command -v fcitx5-remote >/dev/null 2>&1; then
    fcitx5-remote -e >/dev/null 2>&1 || true
    for _ in 1 2 3 4 5 6 7 8; do
      pgrep -u "${uid}" -x fcitx5 >/dev/null || return 0
      sleep 0.25
    done
  fi
  pkill -u "${uid}" -x fcitx5 2>/dev/null || true
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
    pgrep -u "${uid}" -x fcitx5 >/dev/null || return 0
    sleep 0.25
  done
  pkill -9 -u "${uid}" -x fcitx5 2>/dev/null || true
  sleep 0.5
}

cleanup() {
  if [[ "${FCITX_STOPPED}" -eq 1 ]]; then
    restart_fcitx5 || true
    FCITX_STOPPED=0
  fi
  rmdir "${LOCK_DIR}" 2>/dev/null || true
}
trap cleanup EXIT

if [[ ! -d "${RIME_LIVE}" ]]; then
  log "missing live Rime dir: ${RIME_LIVE}"
  exit 1
fi

# 1) Pull latest 雾凇 (keep local customizations / userdb)
if [[ -d "${RIME_LIVE}/.git" ]]; then
  log "updating rime-ice upstream in live dir"
  git -C "${RIME_LIVE}" fetch --depth 1 origin main 2>/dev/null \
    || git -C "${RIME_LIVE}" fetch --depth 1 origin master 2>/dev/null \
    || true
  # Prefer rebase onto remote default branch tip without clobbering local files
  if git -C "${RIME_LIVE}" rev-parse --verify origin/main >/dev/null 2>&1; then
    git -C "${RIME_LIVE}" merge --ff-only origin/main 2>/dev/null \
      || git -C "${RIME_LIVE}" pull --ff-only origin main 2>/dev/null \
      || log "warn: could not fast-forward rime-ice (local changes?); continue with current tree"
  fi
fi

# 2) Export user dictionary to text (git-friendly)
log "exporting user dictionary"
mkdir -p "${DEST}/user"
EXPORT_TMP="$(mktemp)"
export_userdb() {
  (cd "${RIME_LIVE}" && rime_dict_manager -e rime_ice "${EXPORT_TMP}") >/dev/null 2>&1
}
# Prefer offline export; if Fcitx holds the LevelDB lock, bounce it briefly.
if ! export_userdb; then
  if pgrep -u "$(id -u)" -x fcitx5 >/dev/null 2>&1; then
    log "userdb locked; briefly restarting fcitx5 for export"
    FCITX_STOPPED=1
    stop_fcitx5
  fi
  export_userdb || true
  if [[ "${FCITX_STOPPED}" -eq 1 ]]; then
    restart_fcitx5
    FCITX_STOPPED=0
    sleep 1
  fi
fi
if [[ ! -s "${EXPORT_TMP}" ]]; then
  newest="$(ls -t "${RIME_LIVE}"/sync/*/rime_ice.userdb.txt 2>/dev/null | head -1 || true)"
  [[ -n "${newest}" ]] && cp -f "${newest}" "${EXPORT_TMP}"
fi
if [[ -s "${EXPORT_TMP}" ]]; then
  cp -f "${EXPORT_TMP}" "${DEST}/user/rime_ice.userdb.txt"
else
  log "warn: empty userdb export; keeping previous file if any"
fi
rm -f "${EXPORT_TMP}"

# Also keep custom phrase / patches beside user export
for f in custom_phrase.txt default.custom.yaml rime_ice.custom.yaml installation.yaml; do
  if [[ -f "${RIME_LIVE}/${f}" ]]; then
    cp -f "${RIME_LIVE}/${f}" "${DEST}/user/${f}"
  fi
done

# 3) Mirror full lexicon (exclude rebuildable / VCS / binary userdb)
log "mirroring lexicon into rime-data/"
mkdir -p "${DEST}/lexicon"
rsync -a --delete \
  --exclude '.git/' \
  --exclude 'build/' \
  --exclude 'sync/' \
  --exclude '*.userdb/' \
  --exclude '*.userdb' \
  --exclude 'user/' \
  --exclude '.github/' \
  --exclude 'AGENTS.md' \
  "${RIME_LIVE}/" "${DEST}/lexicon/"

# Stable copies of user overlays also live under lexicon (as used by Rime);
# keep DEST/user as the canonical backup for restore docs in script header.

# 4) Commit + push only rime-data (leave unrelated WIP untouched)
cd "${REPO_ROOT}"
git add -A -- rime-data

if git diff --cached --quiet; then
  log "no rime-data changes; skip commit"
  exit 0
fi

msg="chore(rime): daily sync lexicon + user dict ($(date +%Y-%m-%d))"
git commit -m "${msg}"
log "committed: ${msg}"

if git push origin HEAD; then
  log "pushed to GitHub"
else
  log "error: git push failed"
  exit 1
fi
