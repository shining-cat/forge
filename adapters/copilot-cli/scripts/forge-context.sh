#!/bin/bash
# forge-context.sh — Forge session context layer
# Called by GitHub Copilot CLI hooks (PostToolUse, PreToolUse, Stop) and skills.
# Manages breadcrumbs, checkpoint nudges, gate logic, and recovery prompts.

set -euo pipefail

COPILOT_DIR="${COPILOT_HOME:-$HOME/.copilot}"

# Copilot CLI exposes the session id to tool subprocesses as
# COPILOT_AGENT_SESSION_ID; the SessionStart hook's COPILOT_SESSION_ID export
# never reaches them, so fall back to it.
COPILOT_SESSION_ID="${COPILOT_SESSION_ID:-${COPILOT_AGENT_SESSION_ID:-}}"

HOME_DIR="$HOME"

# Resolve marker path from forge.conf VAULT_PATH
# Allow tests to override the config path.
# teammate-notice is purely HOME-relative (sentinel + $COPILOT_DIR/settings.json)
# and needs neither forge.conf nor VAULT_PATH, so it is exempt from the config
# gate — it must work in vault-less contexts (and tests override HOME alone).
FORGE_CONF="${FORGE_CONF_OVERRIDE:-$COPILOT_DIR/forge.conf}"
if [[ "${1:-}" != "teammate-notice" && "${1:-}" != "render-backlog-cell" ]]; then
  if [ ! -f "$FORGE_CONF" ]; then
    echo "[forge-context] ERROR: forge.conf not found at $FORGE_CONF" >&2
    exit 1
  fi
  # `|| true`: without it, a forge.conf missing the VAULT_PATH line makes grep
  # exit 1 and abort under `set -euo pipefail` — before the friendly empty-check
  # below can emit its message. Swallow so the explicit error path governs.
  VAULT_PATH=$(grep '^VAULT_PATH=' "$FORGE_CONF" | cut -d= -f2- || true)
  if [ -z "$VAULT_PATH" ]; then
    echo "[forge-context] ERROR: VAULT_PATH not set in $FORGE_CONF" >&2
    exit 1
  fi
fi
# Empty default keeps the vault-derived paths below valid under `set -u` for the
# config-exempt paths (which never read any of them).
VAULT_PATH="${VAULT_PATH:-}"
MARKER="$VAULT_PATH/_shared/forge-active"
STOP_COUNT_FILE="$VAULT_PATH/_shared/forge-session-stops"
FRICTION_LOG="$VAULT_PATH/_shared/friction-log.md"
FRICTION_CLASSIFIED="$VAULT_PATH/_shared/friction-classified.json"
# Catalog defaults to source-of-truth; tests can override
FORGE_PATTERN_CATALOG="${FORGE_PATTERN_CATALOG:-$COPILOT_DIR/skills/forge/references/script-replacement-patterns.md}"

# Vault drift thresholds — recover() warns when any one is exceeded
VAULT_DRIFT_COMMITS_AHEAD=5
VAULT_DRIFT_DIRTY_FILES=10
VAULT_DRIFT_DAYS_SINCE=7

# ── Per-repo vault audit helpers (used by do_recover's vault-state section) ──
# Vault can host nested `.git` directories (e.g. Vault/PRO/.git → Schibsted GHEC
# while outer Vault/.git → personal GitHub). Outer's .gitignore excludes the
# nested subtree, so nested drift is invisible to a naive outer-only audit.
# These helpers audit one repo at a time so the driver in do_recover can iterate.

# Build a short, user-readable label for a vault repo: "<rel-path> → <remote-host>".
# Outer repo (path == VAULT_PATH) shows as "vault root". Nested repos show their
# relative subpath. "(no remote)" if no origin is configured.
vault_repo_label() {
  local repo_path="$1"
  local rel host
  if [ "$repo_path" = "$VAULT_PATH" ]; then
    rel="vault root"
  else
    rel="${repo_path#$VAULT_PATH/}/"
  fi
  # Extract the host (or SSH alias) from the origin URL: works for
  #   https://host/owner/repo(.git)?           → host
  #   git@host:owner/repo(.git)?               → host
  #   ssh://git@host[:port]/owner/repo(.git)?  → host
  # If origin is missing, host stays empty (label drops the arrow segment).
  host="$(git -C "$repo_path" remote get-url origin 2>/dev/null \
    | sed -E 's#^https?://([^/]+)/.*#\1#; s#^ssh://[^@]+@([^/:]+).*#\1#; s#^[^@]+@([^:]+):.*#\1#' \
    || true)"
  if [ -n "$host" ]; then
    echo "$rel → $host"
  else
    echo "$rel (no remote)"
  fi
}

# Audit one vault repo. Prints one status line prefixed with [label] (clean or
# detailed counts), and returns 0 if any drift threshold trips, 1 otherwise.
# The caller decides what to do with the aggregated drift signal.
audit_one_vault_repo() {
  local repo_path="$1" label="$2" has_upstream="$3"
  local dirty ahead behind untracked_dirs status_text
  dirty="$(git -C "$repo_path" status --short 2>/dev/null | wc -l | tr -d ' ')"
  ahead="$(git -C "$repo_path" rev-list --count '@{u}..HEAD' 2>/dev/null || echo 0)"
  behind="$(git -C "$repo_path" rev-list --count 'HEAD..@{u}' 2>/dev/null || echo 0)"
  untracked_dirs="$(git -C "$repo_path" status --short 2>/dev/null \
    | awk '/^\?\?/ {print $2}' | awk -F/ '{print $1}' | sort -u | wc -l | tr -d ' ')"

  if [ "$dirty" -eq 0 ] && [ "$ahead" -eq 0 ] && [ "$behind" -eq 0 ]; then
    if [ "$has_upstream" -eq 1 ]; then
      status_text="Clean, in sync with origin."
    else
      status_text="Clean. (No remote — stays on your laptop.)"
    fi
    echo "[$label] $status_text"
  else
    local parts=()
    [ "$dirty" -gt 0 ]          && parts+=("Dirty: $dirty")
    [ "$untracked_dirs" -gt 0 ] && parts+=("Untracked dirs: $untracked_dirs")
    [ "$ahead" -gt 0 ]          && parts+=("Unpushed: $ahead")
    [ "$behind" -gt 0 ]         && parts+=("Behind: $behind")
    # Join with " · " separator (IFS-based join only takes the first char).
    local joined
    printf -v joined '%s · ' "${parts[@]}"
    joined="${joined% · }"
    echo "[$label] $joined"
  fi

  # Drift threshold check — return 0 (drift) if any threshold trips, else 1.
  local last_ts age_days=0
  last_ts="$(git -C "$repo_path" log -1 --format=%ct 2>/dev/null || echo 0)"
  [ "$last_ts" -gt 0 ] && age_days=$(( ( $(date +%s) - last_ts ) / 86400 ))

  if [ "$dirty" -ge "$VAULT_DRIFT_DIRTY_FILES" ] \
    || [ "$ahead" -ge "$VAULT_DRIFT_COMMITS_AHEAD" ] \
    || [ "$age_days" -ge "$VAULT_DRIFT_DAYS_SINCE" ]; then
    return 0
  fi
  return 1
}

# Brain-dump nag interval (minutes since last entry) — override via forge.conf
# by setting `BRAINDUMP_INTERVAL_MIN=<int>`. Default 10. Tester item #7.
BRAINDUMP_INTERVAL_MIN="$(grep '^BRAINDUMP_INTERVAL_MIN=' "$FORGE_CONF" 2>/dev/null | cut -d= -f2- || true)"
BRAINDUMP_INTERVAL_MIN="${BRAINDUMP_INTERVAL_MIN:-10}"

# Delta-aware checkpoint pressure (see 2026-08-03-delta-aware-checkpoint-pressure).
# IDLE_GAP_MIN: gap (minutes) between tool calls above which a pause counts as a
# step-away and is banked into the idle accumulator (so returning from coffee /
# lunch / a meeting doesn't force a spurious checkpoint/braindump refresh).
IDLE_GAP_MIN="$(grep '^IDLE_GAP_MIN=' "$FORGE_CONF" 2>/dev/null | cut -d= -f2- || true)"
IDLE_GAP_MIN="${IDLE_GAP_MIN:-10}"
# COMMIT_GATE_MAX_UNLOGGED: commits stacked since the checkpoint's mtime before
# the commit gate denies (count-based tolerance, replaces the old 15-min clock).
COMMIT_GATE_MAX_UNLOGGED="$(grep '^COMMIT_GATE_MAX_UNLOGGED=' "$FORGE_CONF" 2>/dev/null | cut -d= -f2- || true)"
COMMIT_GATE_MAX_UNLOGGED="${COMMIT_GATE_MAX_UNLOGGED:-5}"

# End-of-week day (ISO day-of-week, Mon=1..Sun=7). Default 5 (Friday). On this
# day, do_wrap_up_state upgrades eod_window→eow_window and past_eod→past_eow.
EOW_DAY="$(grep '^EOW_DAY=' "$FORGE_CONF" 2>/dev/null | cut -d= -f2- || true)"
EOW_DAY="${EOW_DAY:-5}"

# Minutes-before-projected-EOD on EOW_DAY within which the weekly-wrap nudge may
# surface. Narrower-or-equal to the daily eod window so the EOW line only appears
# in the final stretch of the last worked day (2026-06-12 friction: the nudge
# leaked at session entry, hours early). Default 60 (last hour).
EOW_LAST_HOUR_MIN="$(grep '^EOW_LAST_HOUR_MIN=' "$FORGE_CONF" 2>/dev/null | cut -d= -f2- || true)"
EOW_LAST_HOUR_MIN="${EOW_LAST_HOUR_MIN:-60}"

# Look-ahead horizon (minutes) for do_next_meeting. Default 30.
MEETING_WINDOW_MIN="$(grep '^MEETING_WINDOW_MIN=' "$FORGE_CONF" 2>/dev/null | cut -d= -f2- || true)"
MEETING_WINDOW_MIN="${MEETING_WINDOW_MIN:-30}"

# Gap (in days) after which a weekly wrap-up is "due" again. Default 5 — so a
# wrap done on Friday morning won't re-trigger if the user re-enters Forge
# Friday afternoon, but a wrap not done by next Wednesday will. Override via
# forge.conf or env (tests use env=0 to force `due`).
FORGE_WEEKLY_WRAP_GAP_DAYS="${FORGE_WEEKLY_WRAP_GAP_DAYS:-$(grep '^FORGE_WEEKLY_WRAP_GAP_DAYS=' "$FORGE_CONF" 2>/dev/null | cut -d= -f2- || true)}"
FORGE_WEEKLY_WRAP_GAP_DAYS="${FORGE_WEEKLY_WRAP_GAP_DAYS:-5}"

# Checkpoint-nag suppression (do_stop) — both gates must pass for the nag to fire.
# Reframes the nag from "clock-driven" ("X minutes since checkpoint") to
# "activity-driven" ("work done in this session that isn't recorded"). Covers
# end-of-day → start-of-day, lunch pauses, conference talks, etc.
NAG_SUPPRESS_GRACE_MIN=30        # A — first N min of any fresh session entry: no nag
NAG_SUPPRESS_ACTIVITY_STOPS=10   # C — until N Stop events in this session: no nag

# Read the marker file and return the project name.
# Empty stdout if marker is missing/empty/__pending__.
# Handles both JSON markers (new, session-isolated) and plain-string markers (legacy).
extract_marker_project() {
  [ ! -f "$MARKER" ] && return 0
  local marker_text proj
  marker_text=$(cat "$MARKER" 2>/dev/null | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
  case "$marker_text" in
    ""|"__pending__") return 0 ;;
  esac
  if printf '%s' "$marker_text" | jq empty >/dev/null 2>&1; then
    proj=$(printf '%s' "$marker_text" | jq -sr '
      if length == 1 and (.[0] | type) == "object"
      then .[0].project | select(type == "string") else empty end
    ' 2>/dev/null) || return 0
    [ -z "$proj" ] || printf '%s\n' "$proj"
  else
    case "$marker_text" in \{*|\[*|\"*) return 0 ;; esac
    printf '%s\n' "$marker_text" | head -1
  fi
  return 0
}

# Given a project name, scan $VAULT_PATH/*/{project}/ to determine which ENV
# (top-level vault subdirectory) contains it. Echoes the ENV name on stdout,
# empty if not found or ambiguous. Marker JSON does not store ENV — this is
# the canonical way to resolve project→ENV.
extract_marker_env() {
  local project="$1"
  [ -z "$project" ] && return 0
  [ -z "${VAULT_PATH:-}" ] && return 0
  local match=""
  local count=0
  local d env
  for d in "$VAULT_PATH"/*/"$project"; do
    [ -d "$d" ] || continue
    env=$(basename "$(dirname "$d")")
    case "$env" in
      _*) continue ;;  # skip _shared, _templates, _meta
    esac
    match="$env"
    count=$((count + 1))
  done
  if [ "$count" = "1" ]; then
    echo "$match"
  fi
  return 0
}

# Returns the marker's `started_at` field as a Unix epoch (seconds), or empty
# if unavailable / unparseable. Used by do_stop's A+C suppression to compute
# session age and detect fresh sessions for counter reset.
get_marker_started_at_epoch() {
  [ ! -f "$MARKER" ] && return 0
  local started_at_iso
  started_at_iso=$(jq -r '.started_at // empty' "$MARKER" 2>/dev/null)
  [ -z "$started_at_iso" ] && return 0
  # set-marker writes ISO 8601 like 2026-05-19T15:20:05+0200 (date '+%Y-%m-%dT%H:%M:%S%z').
  # macOS date -j parses with the matching format spec.
  date -j -f '%Y-%m-%dT%H:%M:%S%z' "$started_at_iso" '+%s' 2>/dev/null || true
}

# Increment the per-session Stop counter and echo the new value.
# State file shape (two lines): cached_started_at\ncount\n
# When the marker's started_at differs from the cached one, treats it as a new
# session and resets to 0 before incrementing.
# Returns 0 (echoed) if the marker has no started_at — in that case the gate
# can't make a useful decision and the caller should treat as "passes through".
increment_stop_count() {
  local current_started_at cached_started_at cached_count
  current_started_at=$(jq -r '.started_at // empty' "$MARKER" 2>/dev/null)
  if [ -z "$current_started_at" ]; then
    echo "0"
    return 0
  fi

  if [ -f "$STOP_COUNT_FILE" ]; then
    cached_started_at=$(awk 'NR==1' "$STOP_COUNT_FILE" 2>/dev/null)
    cached_count=$(awk 'NR==2' "$STOP_COUNT_FILE" 2>/dev/null)
  fi

  if [ "${cached_started_at:-}" != "$current_started_at" ]; then
    cached_count=0
  fi

  cached_count=$(( ${cached_count:-0} + 1 ))
  printf '%s\n%d\n' "$current_started_at" "$cached_count" > "$STOP_COUNT_FILE"
  echo "$cached_count"
}

# Returns 0 (true) if the current GitHub Copilot CLI session owns the active Forge marker,
# 1 (false) if another session owns it OR no Forge is active.
# Used to gate hooks (post-tool, gate, stop) so they only fire in the window that ran /forge.
# Legacy plain-string markers (from before JSON migration) → return 0 to preserve old
# behavior — sibling windows will continue to leak hooks until /forge is re-invoked.
session_owns_forge() {
  [ ! -f "$MARKER" ] && return 1
  local marker_text marker_session current_session phase="${1:-active}"
  marker_text=$(cat "$MARKER" 2>/dev/null | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
  case "$marker_text" in
    ""|"__pending__") return 1 ;;
  esac
  if ! printf '%s' "$marker_text" | jq empty >/dev/null 2>&1; then
    case "$marker_text" in \{*|\[*|\"*) return 1 ;; esac
    [ "$phase" = active ]  # Legacy project markers are not owned transitions.
    return
  fi
  # Compare JSON strings: raw command substitution strips trailing newlines.
  marker_session=$(printf '%s' "$marker_text" | jq -ces --arg phase "$phase" '
    select(length == 1) | .[0] | objects
    | select((has("project") and .project == null) == ($phase == "pending"))
    | select($phase != "active-json" or (.project | strings | test("\\S")))
    | .session_id | strings | select(test("\\S"))
  ' 2>/dev/null) || return 1
  current_session="${COPILOT_SESSION_ID:-}"
  if [ -n "$current_session" ]; then
    [[ "$current_session" =~ [^[:space:]] ]] || return 1
    current_session=$(jq -cn --arg session "$current_session" '$session') || return 1
  elif [ -n "${STDIN_JSON:-}" ]; then
    current_session=$(printf '%s' "$STDIN_JSON" | jq -ce '
      (.session_id // .sessionId // empty)
      | select(type == "string") | select(test("\\S"))
    ' 2>/dev/null) || return 1
  else
    return 1
  fi
  [ "$marker_session" = "$current_session" ]
}

# Returns 0 (true) if MAINTAINER_MODE=true in forge.conf, 1 otherwise.
# Used to gate maintainer-only surfaces (open-task audit, BACKLOG staleness
# audit) from session-entry output so end-user mode stays focused on project
# work. Persona-level gates (Petra's proactive suggestions about
# decisions/INDEX/BACKLOG/vault-hygiene/etc.) live in the forge SKILL.md
# "Maintainer mode" section — this script-level gate complements them by
# suppressing the raw audit data that would otherwise feed those suggestions.
is_maintainer_mode() {
  [ -f "$FORGE_CONF" ] || return 1
  grep -q '^MAINTAINER_MODE=true$' "$FORGE_CONF"
}

# Reconcile marker against most-recent-checkpoint frontmatter.
# Emits a one-line warning to stderr if marker disagrees with truth.
# Skips silently for missing/empty/__pending__ markers.
reconcile_marker() {
  local marker_value
  marker_value=$(extract_marker_project)
  if [ -z "$marker_value" ]; then
    return 0
  fi
  # Compare the marker against ITS OWN project's checkpoint — NOT the globally
  # newest checkpoint by mtime. The global-newest heuristic false-positives during
  # an excursion (marker=B but A's checkpoint is newest → spurious mismatch). The
  # honest question is only ever "does the ACTIVE project's checkpoint agree?".
  local vault_dir; vault_dir="$(get_vault_dir "$marker_value" 2>/dev/null)"
  [ -z "$vault_dir" ] && return 0
  local own_checkpoint="$vault_dir/current-checkpoint.md"
  [ -f "$own_checkpoint" ] || return 0
  local checkpoint_project checkpoint_date
  checkpoint_project=$(grep '^project:' "$own_checkpoint" 2>/dev/null | head -1 | sed 's/project:[[:space:]]*//' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' || true)
  checkpoint_date=$(grep '^date:' "$own_checkpoint" 2>/dev/null | head -1 | sed 's/date:[[:space:]]*//' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' || true)
  if [ -n "$checkpoint_project" ] && [ "$checkpoint_project" != "$marker_value" ]; then
    echo "[Keeper] Marker mismatch: forge-active says \"$marker_value\" but that project's checkpoint frontmatter says \"$checkpoint_project\" (${checkpoint_date:-unknown date}). Check the checkpoint's project field." >&2
  fi
}

# Returns 0 if the wellness coach is on strike (tool use blocked), 1 otherwise.
# Used by do_stop and do_post_tool to suppress nags during a strike — without
# this short-circuit, Keeper's Stop hook fires on every response and the user
# cannot satisfy it (writing a checkpoint requires tool calls the strike blocks),
# producing a hook-deadlock loop. See friction log 2026-05-07 — "Hook
# coordination deadlock loop". Fail-open: if wellness file is missing or
# unreadable, treat as not-on-strike (wellness-disabled installs unaffected).
is_wellness_strike_active() {
  python3 "$COPILOT_DIR/skills/wellness-coach/hooks/wellness_location.py" consented >/dev/null 2>&1 || return 1
  local prefs runtime strike
  prefs=$(python3 "$COPILOT_DIR/skills/wellness-coach/hooks/wellness_location.py" file wellness-preferences.json) || return 1
  runtime=$(python3 "$COPILOT_DIR/skills/wellness-coach/hooks/wellness_location.py" file wellness-runtime.json) || return 1
  [ -f "$prefs" ] || return 1
  strike="$(jq -r '.strike_active // false' "$prefs" 2>/dev/null)"
  [ -f "$runtime" ] && strike="$(jq -r '.strike_active // false' "$runtime" 2>/dev/null)"
  [ "$strike" = "true" ]
}

# Resolve vault directory for a project by scanning $VAULT_PATH/{env}/{project}/
# case-insensitively. Skips underscore-prefixed env dirs (_shared, _templates).
# Emits stderr warning + empty stdout if no match.
get_vault_dir() {
  local project="$1"
  local unique="${2:-}" match=""
  local target_lower
  target_lower="$(echo "$project" | tr '[:upper:]' '[:lower:]')"
  local env_dir env_name proj_dir proj_name
  for env_dir in "$VAULT_PATH"/*/; do
    [ -d "$env_dir" ] || continue
    env_name="$(basename "$env_dir")"
    case "$env_name" in _*) continue ;; esac
    for proj_dir in "$env_dir"*/; do
      [ -d "$proj_dir" ] || continue
      proj_name="$(basename "$proj_dir")"
      if [ "$(echo "$proj_name" | tr '[:upper:]' '[:lower:]')" = "$target_lower" ]; then
        if [ "$unique" != --unique ]; then
          echo "${proj_dir%/}"
          return 0
        fi
        if [ -n "$match" ]; then
          echo "[forge-context] ambiguous vault project '$project'; the marker requires a unique project name" >&2
          return 1
        fi
        match="${proj_dir%/}"
      fi
    done
  done
  if [ -n "$match" ]; then
    echo "$match"
    return 0
  fi
  echo "[forge-context] no vault dir found for project '$project' under $VAULT_PATH" >&2
  return 1
}

# Resolve the Forge project from FORGE_PROJECT_REPO when explicitly configured.
# This is distinct from FORGE_REPO, which identifies the installed tooling clone.
# Other projects (and unconfigured Forge installs) use REPO_ROOTS.
# REPO_ROOTS in forge.conf is a colon-separated list of directories to scan.
# If unset, falls back to the grandparent of FORGE_REPO (derived from the same
# forge.conf) — preserves the maintainer's effective behavior for installs that
# predate REPO_ROOTS becoming an explicit config key, without baking any layout
# convention into forge code. Each root is scanned at depth 1 (flat layout:
# ROOT/project/) and at depth 2 (env-nested layout: ROOT/env/project/),
# case-insensitively. Underscore-prefixed and Vault* directories at the env
# level are skipped.
# Emits stderr warning + empty stdout if no match.
get_project_dir() {
  local project="$1"
  local target_lower
  target_lower="$(echo "$project" | tr '[:upper:]' '[:lower:]')"

  if [ "$target_lower" = "forge" ]; then
    local forge_project_repo repo_root
    forge_project_repo="$(grep '^FORGE_PROJECT_REPO=' "$FORGE_CONF" 2>/dev/null | head -1 | cut -d= -f2- || true)"
    if [ -n "$forge_project_repo" ]; then
      repo_root="$(git -C "$forge_project_repo" rev-parse --show-toplevel 2>/dev/null || true)"
      if [ -z "$repo_root" ] || [ "$repo_root" != "$(cd "$forge_project_repo" 2>/dev/null && pwd -P)" ]; then
        echo "[forge-context] invalid FORGE_PROJECT_REPO: $forge_project_repo (expected a Git checkout root)" >&2
        return 1
      fi
      echo "$forge_project_repo"
      return 0
    fi
  fi

  local repo_roots
  repo_roots="$(grep '^REPO_ROOTS=' "$FORGE_CONF" 2>/dev/null | cut -d= -f2- || true)"
  if [ -z "$repo_roots" ]; then
    # Derive from FORGE_REPO's grandparent. Warn once per session so the user
    # knows REPO_ROOTS isn't explicit — re-running install.sh writes it.
    local forge_repo
    forge_repo="$(grep '^FORGE_REPO=' "$FORGE_CONF" 2>/dev/null | cut -d= -f2- || true)"
    if [ -n "$forge_repo" ]; then
      repo_roots="$(dirname "$(dirname "$forge_repo")")"
      local sid="${COPILOT_SESSION_ID:-$$}"
      local infer_marker="/tmp/forge-context-repo-roots-inferred-${sid}"
      if [ ! -f "$infer_marker" ]; then
        echo "[forge-context] REPO_ROOTS not set in forge.conf — using inferred '$repo_roots' (FORGE_REPO grandparent). Re-run install.sh to make this explicit." >&2
        touch "$infer_marker"
      fi
    fi
  fi

  local root sub_dir sub_name proj_dir proj_name
  local IFS=':'
  for root in $repo_roots; do
    # Expand leading ~ to $HOME so users can write paths the natural way.
    case "$root" in
      "~"*) root="$HOME${root#\~}" ;;
    esac
    [ -d "$root" ] || continue
    # Depth 1: flat layout (ROOT/project/)
    for proj_dir in "$root"/*/; do
      [ -d "$proj_dir" ] || continue
      proj_name="$(basename "$proj_dir")"
      if [ "$(echo "$proj_name" | tr '[:upper:]' '[:lower:]')" = "$target_lower" ]; then
        echo "${proj_dir%/}"
        return 0
      fi
    done
    # Depth 2: env-nested layout (ROOT/env/project/)
    for sub_dir in "$root"/*/; do
      [ -d "$sub_dir" ] || continue
      sub_name="$(basename "$sub_dir")"
      case "$sub_name" in _*|Vault*) continue ;; esac
      for proj_dir in "$sub_dir"*/; do
        [ -d "$proj_dir" ] || continue
        proj_name="$(basename "$proj_dir")"
        if [ "$(echo "$proj_name" | tr '[:upper:]' '[:lower:]')" = "$target_lower" ]; then
          echo "${proj_dir%/}"
          return 0
        fi
      done
    done
  done
  # Emit warning once per session — repeated misses during a single session
  # are the same miss; cascading through every PreToolUse hook spams stderr
  # and drowns useful output. Marker is keyed on session id so concurrent
  # sessions each get one warning, and PID-based fallback ensures uniqueness
  # outside of GitHub Copilot CLI (e.g. manual script runs).
  local sid="${COPILOT_SESSION_ID:-$$}"
  local warn_marker="/tmp/forge-context-warned-${sid}"
  if [ ! -f "$warn_marker" ]; then
    echo "[forge-context] no project repo found for '$project' under: $repo_roots" >&2
    touch "$warn_marker" 2>/dev/null || true
  fi
  # Contract: warn-don't-exit. Miss returns 0 with empty stdout so callers
  # under `set -e` (notably the PreToolUse/PostToolUse hooks) don't surface
  # a "Failed with non-blocking status code" on every tool call for
  # greenfield projects that have no repo yet. All real callers already
  # guard with `[ -n "$PROJECT_DIR" ] && [ -d "$PROJECT_DIR" ]`.
  return 0
}

# ── Helper: longest common char prefix of two strings ───────────────────
_lcp() {
  local a="$1" b="$2" i=0 n=${#1} m=${#2} max
  max=$(( n < m ? n : m ))
  while [ "$i" -lt "$max" ] && [ "${a:$i:1}" = "${b:$i:1}" ]; do
    i=$(( i + 1 ))
  done
  printf '%s' "${a:0:$i}"
}

# ── Helper: longest common *directory* prefix of two absolute paths ──────
# Component-boundary aware: /a/b/foo and /a/b/foobar share /a/b (NOT the
# char prefix /a/b/foo). Trailing-slash sentinels turn a full-component match
# into one that ends in "/", so trimming back to the last slash always lands on
# a real directory boundary. Emits empty when the only shared prefix is "/".
_common_dir_prefix() {
  local a="${1%/}/" b="${2%/}/" p
  p="$(_lcp "$a" "$b")"
  printf '%s' "${p%/*}"
}

# ── Subcommand: trust-anchor ────────────────────────────────────────────
# Prints the longest common directory prefix of VAULT_PATH + every REPO_ROOTS
# entry — the folder a Forge user trusts ONCE so parallel agent-team fan-out
# panes (which inherit the lead session's cwd) never re-hit GitHub Copilot CLI's
# folder-trust gate. See task 2026-08-07-pretrust-parallel-fanout-folder-gate.
#
# Rejects (return 1, empty stdout) an over-broad or bogus anchor — $HOME, an
# ancestor of $HOME, "/", or a path that doesn't exist — because a too-broad
# trust anchor is worse than none. Callers fall back to no -c / in-process.
do_trust_anchor() {
  local repo_roots
  repo_roots="$(grep '^REPO_ROOTS=' "$FORGE_CONF" 2>/dev/null | cut -d= -f2- || true)"

  local -a paths=()
  [ -n "${VAULT_PATH:-}" ] && paths+=("${VAULT_PATH%/}")

  local r oldifs="$IFS"
  IFS=':'
  for r in $repo_roots; do
    case "$r" in "~"*) r="$HOME${r#\~}" ;; esac
    [ -n "$r" ] && paths+=("${r%/}")
  done
  IFS="$oldifs"

  local n=${#paths[@]}
  if [ "$n" -eq 0 ]; then
    echo "[forge-context] trust-anchor: no VAULT_PATH / REPO_ROOTS to derive from" >&2
    return 1
  fi

  local anchor="${paths[0]}" i
  for (( i = 1; i < n; i++ )); do
    anchor="$(_common_dir_prefix "$anchor" "${paths[$i]}")"
    [ -n "$anchor" ] || break
  done
  anchor="${anchor%/}"

  if [ -z "$anchor" ]; then
    echo "[forge-context] trust-anchor: no common directory prefix" >&2
    return 1
  fi

  # Reject $HOME or any ancestor of $HOME (too broad). Boundary-safe via the
  # trailing-slash form: "/home/u/" starts with "/home/" but NOT "/home/us/".
  local home_slash="${HOME%/}/" anchor_slash="${anchor%/}/"
  case "$home_slash" in
    "$anchor_slash"*)
      echo "[forge-context] trust-anchor: '$anchor' is \$HOME or an ancestor — too broad" >&2
      return 1 ;;
  esac

  if [ ! -d "$anchor" ]; then
    echo "[forge-context] trust-anchor: '$anchor' is not an existing directory" >&2
    return 1
  fi

  printf '%s\n' "$anchor"
}

# ── Sourceable boundary ─────────────────────────────────────────────────
# Everything below runs only when this file is executed as a script.
# When sourced (e.g., from forge-compaction.sh or forge-session-end.sh to
# reuse the helpers above), VAULT_PATH/MARKER resolution + all helper
# definitions (extract_marker_project,
# session_owns_forge, reconcile_marker, is_wellness_strike_active, get_vault_dir,
# get_project_dir) stay in scope, but no stdin is consumed and no
# subcommand dispatch runs.
if [ "${BASH_SOURCE[0]}" != "$0" ]; then
  return 0
fi

# ── Per-subcommand setup ────────────────────────────────────────────────
# Hook subcommands (post-tool, gate, stop) consume a JSON payload on stdin
# from GitHub Copilot CLI. Write subcommands (set-marker, append-braindump) and
# write-adjacent subcommands (vault-sync) are invoked directly by Claude via
# the Bash tool — their stdin is non-TTY but EMPTY, so an unconditional
# `cat` on stdin would block forever waiting for EOF.
#
# Also: set-marker operates on the marker file itself (writes pending/JSON/
# clear), so it MUST skip the marker-existence + project-resolution guards
# below — by definition it runs when the marker is missing or __pending__.
STDIN_JSON=""
SUBCMD_PEEK="${1:-}"
case "$SUBCMD_PEEK" in
  set-marker|park|resume|append-friction|pin-friction|archive-friction-entries|harvest-friction|promote-friction|bootstrap-harvest|audit-prose-rules|skill-budgets|framework-budget|bootstrap-classify|resolve-task|friction-tail|weekly-wrap-due|weekly-wrap-line|teammate-notice|draft-invite-line|draft-list|mark-weekly-wrap-done|substrate-check|checkout-state|vault-state|list-projects|review-sync|repo-gh|write-checkpoint|new-task|set-task-status|bump-backlog-header|add-recently-shipped|render-backlog-cell|update-backlog-row|vault-rm|run-tests|trust-anchor)
    # No stdin read, no guards. These operate on marker/shared state only.
    # trust-anchor reads only VAULT_PATH + REPO_ROOTS from forge.conf (no
    # marker / active project needed) — install.sh and forge-shell-init.sh
    # call it before any project is chosen.
    # resolve-task scans the whole vault by slug — it doesn't need a resolved
    # active project, and is safe to invoke even when Forge isn't active
    # (e.g. from a post-commit hook in a sibling GitHub Copilot CLI window).
    # friction-tail reads $VAULT_PATH/_shared/friction-log.md directly — no
    # project context needed.
    # draft-list / draft-invite-line scan every tasks/drafts dir under
    # $VAULT_PATH (whole-vault, project-independent) and read no stdin, so they
    # belong here beside each other — NOT in the catch-all, whose spurious
    # `cat` + marker requirement made draft-list exit silently with no active
    # project (task 2026-07-27-fix-draft-list-exit1).
    # skill-budgets reads $FORGE_REPO/core/skill-budgets.conf directly and
    # doesn't need marker context — also future-proofs against pre-commit /
    # `gh pr comment` invocations that won't have a tty.
    # substrate-check checks the Copilot executable — project-independent.
    # write-checkpoint / new-task / set-task-status / bump-backlog-header /
    # add-recently-shipped / update-backlog-row — Tier 1 vault-write subcommands
    # (see core/references/vault-write-protocol.md). They resolve project from
    # the marker themselves (via extract_marker_project + get_vault_dir) so
    # they can write through the hook's pre-existing allowlist without
    # double-resolution. Each rejects when no active project is resolvable.
    # vault-rm — guarded deletion under VAULT_PATH. Needs VAULT_PATH (so it
    # stays under the config gate above) but NOT a marker / active project: it
    # operates on an explicit path argument, so it must skip the marker-exit
    # guards rather than silently `exit 0` when Forge isn't active.
    ;;
  append-braindump|vault-sync|wrap-up-state|check-install|reconcile-marker|recover|get-active-age|pressure-pulse|touch-checkpoint)
    # No stdin read. Guards still apply — these need a resolved project.
    # get-active-age / pressure-pulse are TEST-ONLY affordances (delta-aware
    # checkpoint pressure): they let the test harness drive get_active_age_minutes
    # and pressure_pulse deterministically. They resolve the project here so
    # CHECKPOINT_FILE / BRAINDUMP_FILE / VAULT_DIR are available to the pulse.
    # touch-checkpoint is the user-facing "reviewed, no new state" affirm — it
    # needs CHECKPOINT_FILE resolved and writes it, so it belongs in this
    # project-resolved branch (not the no-guard marker/shared-state branch).
    if [ ! -f "$MARKER" ]; then exit 0; fi
    PROJECT_NAME="$(extract_marker_project)"
    if [ -z "$PROJECT_NAME" ]; then exit 0; fi
    VAULT_DIR="$(get_vault_dir "$PROJECT_NAME")"
    PROJECT_DIR="$(get_project_dir "$PROJECT_NAME")"
    CHECKPOINT_FILE="$VAULT_DIR/current-checkpoint.md"
    BRAINDUMP_FILE="$VAULT_DIR/braindump.md"
    BREADCRUMBS_FILE="$VAULT_DIR/breadcrumbs.log"
    ;;
  *)
    # Hook subcommands (post-tool, gate, stop) + status (called by
    # statusline.sh with session_id JSON piped in via `echo "$input" | ...`)
    # + unknown subcommands — read stdin if present, then apply guards.
    #
    # NOTE: `status` MUST live in this branch — statusline.sh's subprocess
    # context does NOT inherit $COPILOT_SESSION_ID from GitHub Copilot CLI's
    # parent, so session_owns_forge depends on STDIN_JSON for the comparison.
    # Putting status in the no-stdin branch causes the ⚠ "(other window)"
    # chip to render in every window. See 2026-05-12 friction-log entry
    # (3-bug statusline stack) — this is the regression-guard comment.
    if [ ! -t 0 ]; then
      STDIN_JSON="$(cat)"
    fi
    if [ ! -f "$MARKER" ]; then exit 0; fi
    PROJECT_NAME="$(extract_marker_project)"
    if [ -z "$PROJECT_NAME" ]; then exit 0; fi
    VAULT_DIR="$(get_vault_dir "$PROJECT_NAME")"
    PROJECT_DIR="$(get_project_dir "$PROJECT_NAME")"
    CHECKPOINT_FILE="$VAULT_DIR/current-checkpoint.md"
    BRAINDUMP_FILE="$VAULT_DIR/braindump.md"
    BREADCRUMBS_FILE="$VAULT_DIR/breadcrumbs.log"
    ;;
esac

# ── Helper: age of checkpoint in minutes ────────────────────────────────
# Returns min(wall-clock-age, gap-since-last-signal) so a 13h checkpoint after
# a 14h Forge-idle gap (overnight, weekend, vacation) isn't flagged stale —
# the user hasn't been working, so the checkpoint isn't actually behind.
# Sentinel: when gap == 999999999 (no signals — fresh install), fall through
# to raw age so the nag still fires on a genuinely empty vault.
get_checkpoint_age_minutes() {
  if [ ! -f "$CHECKPOINT_FILE" ]; then
    echo "9999"
    return
  fi
  local now mtime raw_age_sec gap effective_sec
  now="$(date +%s)"
  mtime="$(stat -f %m "$CHECKPOINT_FILE" 2>/dev/null || stat -c %Y "$CHECKPOINT_FILE" 2>/dev/null || echo 0)"
  raw_age_sec=$(( now - mtime ))

  gap="$("$COPILOT_DIR/scripts/forge-gap-since-last-signal.sh" 2>/dev/null || echo 999999999)"
  if [ "$gap" = "999999999" ] || [ "$gap" -ge "$raw_age_sec" ]; then
    effective_sec=$raw_age_sec
  else
    effective_sec=$gap
  fi
  echo $(( effective_sec / 60 ))
}

# ── Helper: age of braindump in minutes ─────────────────────────────────
get_braindump_age_minutes() {
  if [ ! -f "$BRAINDUMP_FILE" ]; then
    echo "9999"
    return
  fi
  local now
  now="$(date +%s)"
  local mtime
  mtime="$(stat -f %m "$BRAINDUMP_FILE" 2>/dev/null || stat -c %Y "$BRAINDUMP_FILE" 2>/dev/null || echo 0)"
  echo $(( (now - mtime) / 60 ))
}

# ── Delta-aware checkpoint pressure: state helpers ──────────────────────
# See spec 2026-08-03-delta-aware-checkpoint-pressure.md. Two state files under
# $VAULT_PATH/_shared/ (NOT globbed by forge-gap-since-last-signal.sh, so no
# signal pollution):
#   .forge-heartbeat       — empty file; mtime = epoch of last tool call.
#   .forge-pressure-state  — key=value lines: idle_accum / ckpt_seen_mtime /
#                            ckpt_idle_base / bd_seen_mtime / bd_idle_base.
# active_age(file) = raw_age - (idle_accum - <file>_idle_base), clamped >= 0.
# Baselines rebase lazily (in the pulse) when the tracked file's mtime advances,
# implementing "reset on write" without hooking the keeper's Write.
# bash-3.2-safe: plain vars + grep/cut only (NO namerefs, NO assoc arrays).
_pressure_state_file() { echo "$VAULT_PATH/_shared/.forge-pressure-state"; }
_heartbeat_file()      { echo "$VAULT_PATH/_shared/.forge-heartbeat"; }

_ps_get_key() {  # $1=key ; echoes value or 0
  local f; f="$(_pressure_state_file)"
  [ -f "$f" ] || { echo 0; return; }
  # `|| true`: grep exits 1 when the key is absent (partial write / manual edit
  # / cross-version state file). Under `set -euo pipefail` that 1 propagates
  # through `| cut` and would abort _ps_load → pressure_pulse → do_post_tool
  # mid-flight. Swallow it so the `${v:-0}` fallback governs instead.
  local v; v="$(grep "^$1=" "$f" 2>/dev/null | cut -d= -f2- || true)"
  echo "${v:-0}"
}
_ps_load() {
  PS_IDLE_ACCUM="$(_ps_get_key idle_accum)"
  PS_CKPT_SEEN="$(_ps_get_key ckpt_seen_mtime)"
  PS_CKPT_BASE="$(_ps_get_key ckpt_idle_base)"
  PS_BD_SEEN="$(_ps_get_key bd_seen_mtime)"
  PS_BD_BASE="$(_ps_get_key bd_idle_base)"
}
_ps_save() {
  local f; f="$(_pressure_state_file)"
  mkdir -p "$(dirname "$f")"
  printf 'idle_accum=%s\nckpt_seen_mtime=%s\nckpt_idle_base=%s\nbd_seen_mtime=%s\nbd_idle_base=%s\n' \
    "${PS_IDLE_ACCUM:-0}" "${PS_CKPT_SEEN:-0}" "${PS_CKPT_BASE:-0}" "${PS_BD_SEEN:-0}" "${PS_BD_BASE:-0}" > "$f"
}
_file_mtime() { stat -f %m "$1" 2>/dev/null || stat -c %Y "$1" 2>/dev/null || echo 0; }

# Bank idle since last heartbeat, pulse the heartbeat, lazily rebase per-file baselines.
pressure_pulse() {
  [ -n "$VAULT_PATH" ] || return 0
  local now hb hb_mtime gap idle_gap_sec
  now="$(date +%s)"
  hb="$(_heartbeat_file)"
  _ps_load
  if [ -f "$hb" ]; then
    hb_mtime="$(_file_mtime "$hb")"
    gap=$(( now - hb_mtime ))
    [ "$gap" -lt 0 ] && gap=0
    idle_gap_sec=$(( IDLE_GAP_MIN * 60 ))
    if [ "$gap" -gt "$idle_gap_sec" ]; then
      PS_IDLE_ACCUM=$(( PS_IDLE_ACCUM + gap ))
    fi
  fi
  mkdir -p "$(dirname "$hb")"; : > "$hb"   # pulse
  # Lazy per-file baseline rebase (reset-on-write): if the tracked file's mtime
  # advanced past the last observed value, snapshot the current accumulator.
  if [ -f "$CHECKPOINT_FILE" ]; then
    local cm; cm="$(_file_mtime "$CHECKPOINT_FILE")"
    if [ "$cm" -gt "${PS_CKPT_SEEN:-0}" ]; then PS_CKPT_SEEN="$cm"; PS_CKPT_BASE="$PS_IDLE_ACCUM"; fi
  fi
  if [ -f "$BRAINDUMP_FILE" ]; then
    local bm; bm="$(_file_mtime "$BRAINDUMP_FILE")"
    if [ "$bm" -gt "${PS_BD_SEEN:-0}" ]; then PS_BD_SEEN="$bm"; PS_BD_BASE="$PS_IDLE_ACCUM"; fi
  fi
  _ps_save
}

# $1 = raw age (minutes), $2 = prefix (ckpt|bd). Echo active age = raw - idle_delta_min, clamped >=0.
get_active_age_minutes() {
  local raw="$1" prefix="$2" base idle_delta_min active
  _ps_load
  case "$prefix" in
    ckpt) base="${PS_CKPT_BASE:-0}" ;;
    bd)   base="${PS_BD_BASE:-0}" ;;
    *)    base=0 ;;
  esac
  idle_delta_min=$(( ( ${PS_IDLE_ACCUM:-0} - base ) / 60 ))
  [ "$idle_delta_min" -lt 0 ] && idle_delta_min=0
  active=$(( raw - idle_delta_min ))
  [ "$active" -lt 0 ] && active=0
  echo "$active"
}

# ── Subcommand: touch-checkpoint (delta-aware "reviewed, no new state") ──
# Approach C escape hatch: the user comes back from a step-away, glances at the
# checkpoint, and there is genuinely nothing new to log. Append a single
# `_reviewed HH:MM — no new state_` line (stripping any prior one so repeated
# touches never stack), which bumps the checkpoint mtime → resets the checkpoint
# nag clock to zero WITHOUT a full checkpoint rewrite or a Keeper dispatch. Then
# rebase the checkpoint baseline so only idle banked AFTER this touch is ever
# subtracted again. Resets the CHECKPOINT clock only (not the braindump).
# See 2026-08-03-delta-aware-checkpoint-pressure.
do_touch_checkpoint() {
  if [ -z "${CHECKPOINT_FILE:-}" ] || [ ! -f "$CHECKPOINT_FILE" ]; then
    echo "[touch-checkpoint] no checkpoint for project '${PROJECT_NAME:-?}' — write one first (/forge-checkpoint)." >&2
    exit 1
  fi
  local hhmm tmp
  hhmm="$(date +%H:%M)"
  tmp="$(mktemp)"
  # Strip any prior review line so repeated touches don't stack. `|| true` keeps
  # set -e happy when grep -v emits nothing (checkpoint was only a review line).
  grep -v '^_reviewed .* — no new state_$' "$CHECKPOINT_FILE" > "$tmp" || true
  printf '_reviewed %s — no new state_\n' "$hhmm" >> "$tmp"
  # Rewrite in place (cat > preserves the original file's perms/inode); the
  # truncate+write bumps mtime to now, which is what resets the raw checkpoint age.
  cat "$tmp" > "$CHECKPOINT_FILE"
  rm -f "$tmp"
  # Rebase the checkpoint baseline to the current accumulator + new mtime.
  _ps_load
  PS_CKPT_SEEN="$(_file_mtime "$CHECKPOINT_FILE")"
  PS_CKPT_BASE="${PS_IDLE_ACCUM:-0}"
  _ps_save
  echo "[touch-checkpoint] reviewed at $hhmm — checkpoint nag reset (no new state)."
}

# ── Subcommand: post-tool (breadcrumb logging) ─────────────────────────
do_post_tool() {
  # Session-isolation gate: only fire in the window that owns Forge.
  # Sibling GitHub Copilot CLI windows reading the same marker file exit silently here
  # so they don't leak braindump prompts / push nudges. Legacy plain-string
  # markers preserve old global behavior (helper returns true).
  session_owns_forge || exit 0

  # Delta-aware pressure: bank idle since the last tool call, pulse the heartbeat,
  # and lazily rebase per-file baselines. Runs before the no-stdin return because
  # the pulse needs no stdin — every owned tool call counts as activity.
  pressure_pulse

  if [ -z "$STDIN_JSON" ]; then
    return
  fi

  # Extract tool name and most relevant input field
  local parsed
  parsed="$(python3 -c "
import json, sys

data = json.loads(sys.argv[1])
tool = data.get('tool_name', 'Unknown')

inp = data.get('tool_input', {})

# Pick the most relevant input field per tool
if tool == 'Bash':
    summary = inp.get('command', '')
elif tool == 'Edit':
    summary = inp.get('file_path', '')
elif tool == 'Write':
    summary = inp.get('file_path', '')
elif tool == 'Read':
    summary = inp.get('file_path', '')
elif tool == 'Glob':
    summary = inp.get('pattern', '')
elif tool == 'Grep':
    summary = inp.get('pattern', '')
elif tool == 'Skill':
    summary = inp.get('skill', '')
else:
    # Fallback: first string value in tool_input
    summary = ''
    for v in inp.values():
        if isinstance(v, str):
            summary = v
            break

print(tool)
print(summary)
" "$STDIN_JSON" 2>/dev/null)" || return 0

  local tool_name input_summary
  tool_name="$(echo "$parsed" | head -1)"
  input_summary="$(echo "$parsed" | tail -1)"

  # Shorten paths: strip home directory prefix
  local tilde="~"
  input_summary="${input_summary//$HOME_DIR/$tilde}"

  # Truncate bash commands at 80 chars
  if [ "$tool_name" = "Bash" ] && [ "${#input_summary}" -gt 80 ]; then
    input_summary="${input_summary:0:80}…"
  fi

  # Append breadcrumb line
  local timestamp
  timestamp="$(date '+%Y-%m-%d %H:%M:%S')"

  mkdir -p "$(dirname "$BREADCRUMBS_FILE")"
  echo "$timestamp | $tool_name | $input_summary" >> "$BREADCRUMBS_FILE"

  # Wellness coach on strike — breadcrumb still recorded above, but suppress all nags
  # below (brain-dump, push/PR nudge). User can't act on them during a strike,
  # and Keeper's Stop hook would loop on the resulting empty responses.
  # NOTE: trailer parsing (further down) is mechanical and also gated by
  # strike — during a strike there are no git commits to parse anyway, so
  # this is moot in practice.
  if is_wellness_strike_active; then
    return 0
  fi

  # Parse the Bash command once for use by trailer parsing + push/PR nudge.
  local command
  command="$(echo "$STDIN_JSON" | python3 -c "import sys,json; print(json.load(sys.stdin).get('tool_input',{}).get('command',''))" 2>/dev/null)" || command=""

  # ── Plan C: auto-resolve tasks from `Resolves task:` commit trailers ─
  # When `git commit` lands, scan the just-committed message for
  # `Resolves task: <slug>` trailers and flip matching open-task files to
  # tasks/resolved/. Pattern reuses do_gate's matcher for consistency.
  #
  # MUST run before the brain-dump section: that section has early `return 0`
  # branches (subagent guard, just-dumped, per-response cooldown) that would
  # otherwise skip trailer parsing whenever a recent brain-dump nag fired.
  # Trailer parsing is mechanical work, not a notification — it should fire
  # on every commit regardless of nag-throttling state.
  #
  # Requires `git -C <path>` form so we know which repo to inspect. The
  # bare `git commit` form (relies on cwd) is skipped — post-tool runs
  # from GitHub Copilot CLI's wd, not the user's commit wd, so cwd is unreliable.
  # All commits driven through Claude follow the `git -C` convention
  # anyway (MEMORY.md: "NEVER use cd && git, ALWAYS use git -C").
  #
  # Idempotent: do_resolve_task no-ops on already-resolved files. If the
  # commit failed (hook reject), HEAD is unchanged and we re-parse the
  # previous commit's trailers — still safe.
  case "$command" in
    *"git commit"*|*"git -C"*commit*)
      local repo_dir=""
      if [[ "$command" =~ git[[:space:]]+-C[[:space:]]+([^[:space:]]+) ]]; then
        repo_dir="${BASH_REMATCH[1]}"
      fi
      if [ -n "$repo_dir" ] && [ -d "$repo_dir/.git" ]; then
        local commit_msg commit_sha pr_spec="" trailer_slug
        commit_msg="$(git -C "$repo_dir" log -1 --format=%B HEAD 2>/dev/null || true)"
        commit_sha="$(git -C "$repo_dir" log -1 --format=%H HEAD 2>/dev/null || true)"
        if [ -n "$commit_msg" ]; then
          if [[ "$commit_msg" =~ ([a-zA-Z0-9_.-]+/[a-zA-Z0-9_.-]+#[0-9]+) ]]; then
            pr_spec="${BASH_REMATCH[1]}"
          fi
          while IFS= read -r trailer_slug; do
            [ -z "$trailer_slug" ] && continue
            "$0" resolve-task "$trailer_slug" "$commit_sha" "$pr_spec" >&2 || true
          done < <(printf '%s\n' "$commit_msg" | sed -n 's/^Resolves task:[[:space:]]*\(.*\)$/\1/p' | tr -d '\r')
        fi
      fi
      ;;
  esac

  # ── Daily mid-session install-drift note ──────────────────────────────
  # Placed BEFORE the brain-dump section (which has early `return 0` branches)
  # so it isn't swallowed by nag throttling. Skips in subagents (no daily fetch
  # from a dispatched agent). Own once-per-day throttle inside the helper. When
  # it fires it emits + returns, taking precedence over a braindump/push nudge
  # for that single tool call — acceptable at once/day. See helper above.
  local pt_agent_id drift_note
  pt_agent_id="$(echo "$STDIN_JSON" | jq -r '.agent_id // empty' 2>/dev/null)"
  if [ -z "$pt_agent_id" ]; then
    drift_note="$(maybe_daily_install_drift_note)"
    if [ -n "$drift_note" ]; then
      jq -nc --arg ctx "$drift_note" \
        '{hookSpecificOutput:{hookEventName:"PostToolUse",additionalContext:$ctx}}'
      return 0
    fi
  fi

  # ── Brain dump prompt (interval-driven; tunable + no-novelty skip) ─────
  # Stacked throttle: subagent guard + just-dumped mtime + per-response cooldown
  # + no-novelty marker. Interval threshold is tunable via BRAINDUMP_INTERVAL_MIN
  # in forge.conf (default 10). Tester item #7.
  # Fixes per-tool-call refire pattern (see vault task keeper-braindump-hook-suppress-in-subagents).
  local dump_age checkpoint_age output session_id agent_id now braindump_mtime cooldown_marker cooldown_age last_braindump_line
  dump_age="$(get_active_age_minutes "$(get_braindump_age_minutes)" bd)"
  checkpoint_age="$(get_checkpoint_age_minutes)"
  output=""

  # Defensive subagent guard — GitHub Copilot CLI issue #34692 says PostToolUse
  # may not fire in subagents, but observed counter-evidence; harmless either way.
  agent_id="$(echo "$STDIN_JSON" | jq -r '.agent_id // empty' 2>/dev/null)"
  if [ -n "$agent_id" ]; then
    return 0
  fi

  # Just-dumped check — if braindump.md was touched within 60s, suppress.
  now="$(date +%s)"
  if [ -f "$BRAINDUMP_FILE" ]; then
    braindump_mtime="$(stat -f %m "$BRAINDUMP_FILE" 2>/dev/null || stat -c %Y "$BRAINDUMP_FILE" 2>/dev/null || echo 0)"
    if [ $((now - braindump_mtime)) -lt 60 ]; then
      return 0
    fi
  fi

  # Per-response cooldown — if marker exists and is fresh, suppress.
  session_id="$(echo "$STDIN_JSON" | jq -r '.session_id // empty' 2>/dev/null)"
  if [ -n "$session_id" ]; then
    cooldown_marker="/tmp/forge-braindump-cooldown-${session_id}"
    if [ -f "$cooldown_marker" ]; then
      cooldown_age="$(stat -f %m "$cooldown_marker" 2>/dev/null || stat -c %Y "$cooldown_marker" 2>/dev/null || echo 0)"
      if [ $((now - cooldown_age)) -lt 60 ]; then
        return 0
      fi
    fi
  fi

  # No-novelty signal — if the last non-empty line of braindump.md contains
  # the literal "(no new state)" or "(nns)", the user has signaled nothing has
  # changed since the previous entry. Suppress nag until a new entry is
  # appended without the marker. This is the user's explicit escape hatch:
  # cheap to write, instantly silences cadence-driven nagging, self-clears on
  # the next real entry.
  if [ -f "$BRAINDUMP_FILE" ]; then
    last_braindump_line="$(awk 'NF {line=$0} END {print line}' "$BRAINDUMP_FILE" 2>/dev/null)"
    case "$last_braindump_line" in
      *"(no new state)"*|*"(nns)"*)
        return 0
        ;;
    esac
  fi

  if [ "$dump_age" -ge "$BRAINDUMP_INTERVAL_MIN" ]; then
    # Touch the cooldown marker before emitting (suppresses next tool call within 60s).
    [ -n "$session_id" ] && touch "/tmp/forge-braindump-cooldown-${session_id}" 2>/dev/null
    output="{\"hookSpecificOutput\":{\"hookEventName\":\"PostToolUse\",\"additionalContext\":\"[Keeper] Brain dump due (${dump_age}min since last). Append 2-3 lines to braindump.md: what you're working on, what you just figured out, what's next. If genuinely nothing new, append '(no new state)' to silence until next real entry. File: $BRAINDUMP_FILE\"}}"
  fi

  # ── Push/PR nudge (checkpoint reminder on push or PR creation) ──────
  case "$command" in
    *"git push"*|*"git -C"*push*|*"gh pr create"*)
      if [ "$checkpoint_age" -ge 2 ]; then
        output="{\"hookSpecificOutput\":{\"hookEventName\":\"PostToolUse\",\"additionalContext\":\"[Keeper] Push/PR detected on project $PROJECT_NAME. Checkpoint is ${checkpoint_age} minutes old. Write a checkpoint now — run /forge-checkpoint.\"}}"
      fi
      ;;
  esac

  # Output JSON if any action needed
  if [ -n "$output" ]; then
    echo "$output"
  fi
}

# ── Subcommand: gate (conditional commit gate) ────────────────────────
# Extract the target repo directory from a git-commit Bash command. Handles the
# two forms the MEMORY convention produces: `git -C <path> ... commit` and
# `cd <path> && git commit ...`. Returns empty for the bare `git commit` form
# (cwd unknown to the hook → caller skips). Best-effort; unquoted paths only.
extract_commit_repo_dir() {
  local cmd="$1" dir=""
  if printf '%s' "$cmd" | grep -Eq 'git +-C +'; then
    dir="$(printf '%s' "$cmd" | grep -Eo 'git +-C +[^ ]+' | head -1 | sed -E 's/git +-C +//')"
  elif printf '%s' "$cmd" | grep -Eq '(^|[;&]| )cd +'; then
    dir="$(printf '%s' "$cmd" | grep -Eo 'cd +[^ ]+' | head -1 | sed -E 's/cd +//')"
  fi
  # Strip one layer of surrounding quotes; expand a leading ~.
  dir="${dir%\"}"; dir="${dir#\"}"; dir="${dir%\'}"; dir="${dir#\'}"
  case "$dir" in "~"*) dir="${HOME_DIR}${dir#\~}" ;; esac
  printf '%s' "$dir"
}

# Branch-discipline check (PreToolUse, decision = "ask", NOT deny). Committing
# directly onto main/master in a PR-workflow code repo is usually a missed
# feature-branch checkout (friction 2026-06-05, PR #72 recovery). Scope: only
# repos under REPO_ROOTS, and never the vault (committing to vault main is the
# normal workflow). "ask" preserves the escape hatch for legitimate hotfix
# commits. Emits the ask JSON + exits on match; returns 0 (caller continues) on
# any non-match / unknown.
branch_check_ask() {
  local cmd="$1"

  local repo_dir
  repo_dir="$(extract_commit_repo_dir "$cmd")"
  [ -z "$repo_dir" ] && return 0
  [ -d "$repo_dir" ] || return 0

  # Vault commits to main are normal → skip (checked before REPO_ROOTS so the
  # vault is excluded even when it sits under a repo root).
  if [ -n "$VAULT_PATH" ]; then
    case "$repo_dir/" in "$VAULT_PATH"/*) return 0 ;; esac
  fi

  # Only enforce inside configured code-repo roots.
  local repo_roots
  repo_roots="$(grep '^REPO_ROOTS=' "$FORGE_CONF" 2>/dev/null | cut -d= -f2- || true)"
  [ -z "$repo_roots" ] && return 0
  local in_roots=0 root
  local OLDIFS="$IFS"; IFS=:
  for root in $repo_roots; do
    [ -n "$root" ] || continue
    case "$repo_dir/" in "$root"/*) in_roots=1; break ;; esac
  done
  IFS="$OLDIFS"
  [ "$in_roots" -eq 1 ] || return 0

  # On main/master? `symbolic-ref --short` reports the branch even on an unborn
  # branch (no commits yet) and fails cleanly on detached HEAD (→ skip).
  local branch
  branch="$(git -C "$repo_dir" symbolic-ref --short HEAD 2>/dev/null || true)"
  case "$branch" in main|master) ;; *) return 0 ;; esac

  # Something to commit? Staged changes, or an auto-staging -a/-am flag.
  local has_work=0
  if ! git -C "$repo_dir" diff --cached --quiet 2>/dev/null; then has_work=1; fi
  if printf '%s' "$cmd" | grep -Eq 'commit[^|&;]* -[A-Za-z]*a'; then has_work=1; fi
  [ "$has_work" -eq 1 ] || return 0

  local base reason
  base="$(basename "$repo_dir")"
  reason="[Keeper] About to commit on '$branch' in $base — a code repo under REPO_ROOTS. PR-workflow repos branch first; this is usually a missed feature-branch checkout. If intentional (hotfix, direct-push repo), approve. If not: \`git -C $repo_dir branch <feature>\` then \`git -C $repo_dir reset --soft @{u}\` to move these staged changes onto a branch."
  jq -nc --arg reason "$reason" '{
    hookSpecificOutput: {
      hookEventName: "PreToolUse",
      permissionDecision: "ask",
      permissionDecisionReason: $reason
    }
  }'
  exit 0
}

do_gate() {
  # Session-isolation gate: don't block commits in sibling GitHub Copilot CLI windows
  # that didn't run /forge themselves. See session_owns_forge().
  session_owns_forge || exit 0

  if [ -z "$STDIN_JSON" ]; then
    exit 0
  fi

  # Verify this is actually a git commit command
  local command
  command="$(echo "$STDIN_JSON" | python3 -c "import sys,json; print(json.load(sys.stdin).get('tool_input',{}).get('command',''))" 2>/dev/null)" || command=""
  case "$command" in
    *"git commit"*|*"git -C"*commit*)
      ;;
    *)
      exit 0
      ;;
  esac

  # Vault-targeted commits skip the stale-checkpoint deny. The checkpoint,
  # tasks, and BACKLOG all live IN the vault, so a vault-bookkeeping commit is a
  # distinct activity from capturing uncaptured code work — and on high-cadence
  # ship days it fired the deny repeatedly (~5x on 2026-06-18) for commits whose
  # work was already captured in PR descriptions + commit messages. Checkpoint
  # discipline is still enforced by the Stop hook (turn-end, 30/60 min),
  # independent of this commit gate. Code-repo commits stay gated. Mirrors
  # branch_check_ask's vault exclusion; reuses extract_commit_repo_dir.
  # See 2026-06-05-keeper-stale-checkpoint-guard-high-cadence.
  local commit_repo_dir skip_stale=0
  commit_repo_dir="$(extract_commit_repo_dir "$command")"
  if [ -n "$commit_repo_dir" ] && [ -n "$VAULT_PATH" ]; then
    case "$commit_repo_dir/" in "$VAULT_PATH"/*) skip_stale=1 ;; esac
  fi

  # Count-based tolerance: deny once enough commits have accumulated since the
  # last checkpoint refresh, rather than on raw wall-clock age. Anchor on the
  # checkpoint file's mtime and count commits authored after it in the target
  # repo. Fails LENIENT by design: an Obsidian-sync mtime bump on the checkpoint
  # only shrinks the --since window → under-counts → never a spurious deny.
  # See 2026-08-03-delta-aware-checkpoint-pressure.
  # HEAD must resolve: an unborn branch (repo with zero commits) makes `git log`
  # exit 128, which under `set -euo pipefail` would abort do_gate mid-flight
  # (pipefail propagates the 128 through `| wc -l`) — silently skipping the
  # branch-discipline check below. Guard on HEAD, and keep `|| unlogged=0` as a
  # belt-and-suspenders against any other git-log failure mode.
  local ckpt_mtime unlogged=0
  if [ -f "$CHECKPOINT_FILE" ] && [ -n "$commit_repo_dir" ] && [ -d "$commit_repo_dir/.git" ] \
     && git -C "$commit_repo_dir" rev-parse --verify -q HEAD >/dev/null 2>&1; then
    ckpt_mtime="$(stat -f %m "$CHECKPOINT_FILE" 2>/dev/null || stat -c %Y "$CHECKPOINT_FILE" 2>/dev/null || echo 0)"
    unlogged="$(git -C "$commit_repo_dir" log --oneline --since="@$ckpt_mtime" 2>/dev/null | wc -l | tr -d ' ')" || unlogged=0
    [ -z "$unlogged" ] && unlogged=0
  fi

  if [ "$skip_stale" -eq 0 ] && [ "$unlogged" -ge "$COMMIT_GATE_MAX_UNLOGGED" ]; then
    local reason="[Keeper] ${unlogged} commits since the last checkpoint refresh (limit ${COMMIT_GATE_MAX_UNLOGGED}, project: $PROJECT_NAME). Write a checkpoint in a SEPARATE Bash call before committing — run /forge-checkpoint (or \`forge-context.sh write-checkpoint\`), then commit in a second call. Chaining the checkpoint write into the same compound as \`git commit\` is rejected before the checkpoint runs, so re-running the same one-liner loops."

    # Compound-rejection postscript: PreToolUse deny rejects the ENTIRE Bash
    # command as one unit — neither half of `git add … && git commit …` runs.
    # Builders dispatched in subagent contexts have misread this: assuming the
    # `git add` survived and retrying only the `git commit`, which then fails
    # with "no changes added to commit" (the pre-commit lint hook runs
    # unconditionally and returns trivial PASS on an empty index, masking the
    # real cause — see 2026-06-08-commit-failure-unstages-files). Loud
    # failure beats silent assumption: when the denied compound carries `git
    # add`, spell out the re-run contract. ERE matches both the bare `git add`
    # form and the per-repo `git -C <path> add` form Builders use under
    # MEMORY.md's "ALWAYS use git -C" convention.
    if printf '%s' "$command" | grep -Eq 'git( +-C +[^ ]+)? +add'; then
      reason="${reason} Note: the entire compound (including any chained \`git add\`) was rejected. After refreshing the checkpoint, re-run the WHOLE command, not just the trailing \`git commit\`."
    fi

    # Emit via jq so the reason string is JSON-escaped safely (backticks,
    # quotes, newlines all survive the trip into permissionDecisionReason).
    jq -nc --arg reason "$reason" '{
      hookSpecificOutput: {
        hookEventName: "PreToolUse",
        permissionDecision: "deny",
        permissionDecisionReason: $reason
      }
    }'
    exit 0
  fi

  # Checkpoint is fresh — fall through to branch discipline (ask, not deny).
  # Stale-deny above is strictly stronger and returns first when it fires.
  branch_check_ask "$command"

  exit 0
}

# ── Subcommand: stop (staleness check on session end) ──────────────────
do_stop() {
  # A forced wellness reply (or checkpoint continuation) must not trigger another nag.
  if echo "$STDIN_JSON" | jq -e '.stop_hook_active == true' >/dev/null 2>&1; then
    exit 0
  fi

  # Session-isolation gate: don't fire checkpoint nag in sibling GitHub Copilot CLI
  # windows that didn't run /forge themselves. See session_owns_forge().
  session_owns_forge || exit 0

  # Wellness coach on strike — suppress nag. User cannot write a checkpoint while tool
  # use is blocked, and every response triggers another Stop hook fire,
  # producing a deadlock loop. Resume nagging when strike lifts naturally.
  if is_wellness_strike_active; then
    exit 0
  fi

  # A+C nag suppression — reframe nag from clock-driven to activity-driven so
  # end-of-day → start-of-day, lunch pauses, etc. don't fire spurious nags.
  # Both gates must pass for the original mtime check to even run.
  local started_at_epoch now_epoch session_age_min stop_count
  started_at_epoch=$(get_marker_started_at_epoch)
  now_epoch=$(date '+%s')
  # Always increment the per-session counter so it reflects reality even when
  # A suppresses (so C is accurate the moment grace expires).
  stop_count=$(increment_stop_count)

  if [ -n "$started_at_epoch" ]; then
    session_age_min=$(( (now_epoch - started_at_epoch) / 60 ))
    # A — entry grace: first N min of any fresh session: no nag
    if [ "$session_age_min" -lt "$NAG_SUPPRESS_GRACE_MIN" ]; then
      exit 0
    fi
  fi
  # C — activity gate: until N Stop events in this session: no nag
  if [ "$stop_count" -lt "$NAG_SUPPRESS_ACTIVITY_STOPS" ]; then
    exit 0
  fi

  local age
  age="$(get_active_age_minutes "$(get_checkpoint_age_minutes)" ckpt)"

  if [ "$age" -ge 60 ]; then
    cat <<EOF
{"decision":"block","reason":"[Keeper] Checkpoint is ${age} minutes old (project: $PROJECT_NAME). Write a checkpoint now before continuing — run /forge-checkpoint."}
EOF
    exit 2
  elif [ "$age" -ge 30 ]; then
    cat <<EOF
{"systemMessage":"[Keeper] Checkpoint is ${age} minutes old (project: $PROJECT_NAME). Consider updating it soon."}
EOF
  fi
  exit 0
}

# ── Subcommand: recover (session start reconstruction) ─────────────────
# Auto-archive: move task files with `status: resolved` frontmatter from tasks/open/
# to tasks/resolved/. Routes by file shape:
#   - top-level *.md in tasks/open/   → standalone task; mv file
#   - umbrella.md inside subfolder    → umbrella; mv whole subfolder
#   - other file inside subfolder     → sub-task in umbrella; SKIP (per the convention
#                                       that resolved sub-tasks stay alongside open
#                                       siblings until the umbrella itself resolves)
#
# Scans both the active project's vault dir and _shared. Silent when nothing pending.
# Requires VAULT_PATH/.git (auto-archive without git would lose the moves silently).
do_auto_archive() {
  [ -d "$VAULT_PATH/.git" ] || return 0

  local roots=()
  [ -d "$VAULT_DIR/tasks/open" ] && roots+=("$VAULT_DIR")
  [ -d "$VAULT_PATH/_shared/tasks/open" ] && roots+=("$VAULT_PATH/_shared")
  [ ${#roots[@]} -eq 0 ] && return 0

  local moved_count=0
  local moved_list=""
  local root open_dir resolved_dir f status base parent_dir parent_base

  for root in "${roots[@]}"; do
    open_dir="$root/tasks/open"
    resolved_dir="$root/tasks/resolved"
    mkdir -p "$resolved_dir"

    # Use find with -print0 in case any path contains spaces (vault paths can)
    while IFS= read -r -d '' f; do
      # Parse `status:` from frontmatter (between the first two `---` lines).
      # Strip optional surrounding quotes/whitespace.
      status=$(awk '
        /^---[[:space:]]*$/ { c++; if (c==2) exit; next }
        c==1 && /^status:/ {
          sub(/^status:[[:space:]]*/, "")
          gsub(/^["'"'"']|["'"'"']$/, "")
          gsub(/[[:space:]]+$/, "")
          print
          exit
        }
      ' "$f" 2>/dev/null)

      [ "$status" = "resolved" ] || continue

      base=$(basename "$f")
      parent_dir=$(dirname "$f")
      parent_base=$(basename "$parent_dir")

      if [ "$base" = "umbrella.md" ] && [ "$parent_dir" != "$open_dir" ]; then
        # Umbrella — move whole containing subfolder.
        # Try git mv first (preserves single-rename in status); fall back to plain mv
        # if anything inside is untracked (git mv fails partial-fail on mixed states).
        if git -C "$VAULT_PATH" mv "${parent_dir#$VAULT_PATH/}" "${resolved_dir#$VAULT_PATH/}/$parent_base" 2>/dev/null \
          || mv "$parent_dir" "$resolved_dir/$parent_base" 2>/dev/null; then
          moved_count=$((moved_count + 1))
          moved_list="${moved_list}  - ${parent_base}/ (umbrella, whole folder)"$'\n'
        else
          echo "[auto-archive] WARN: failed to mv umbrella subfolder $parent_base/" >&2
        fi
      elif [ "$parent_dir" = "$open_dir" ]; then
        # Standalone task or issue at top level. Same try-git-then-plain pattern —
        # uncommitted task files are valid (status:resolved set during the same session
        # the work shipped, before the commit lands).
        if git -C "$VAULT_PATH" mv "${f#$VAULT_PATH/}" "${resolved_dir#$VAULT_PATH/}/$base" 2>/dev/null \
          || mv "$f" "$resolved_dir/$base" 2>/dev/null; then
          moved_count=$((moved_count + 1))
          moved_list="${moved_list}  - $base"$'\n'
        else
          echo "[auto-archive] WARN: failed to mv standalone task $base" >&2
        fi
      fi
      # else: sub-task inside an umbrella subfolder (not named umbrella.md) — skip per punt
    done < <(find "$open_dir" -type f -name '*.md' -print0 2>/dev/null)
  done

  if [ "$moved_count" -gt 0 ]; then
    echo ""
    echo "--- Auto-archive ---"
    echo "Moved $moved_count resolved task(s) to tasks/resolved/:"
    printf "%s" "$moved_list"
    echo "Update BACKLOG to remove these rows."
  fi
}

# ── Subcommand: resolve-task (Plan C — script-driven task closure) ──────
# Flip a single open task to `status: resolved` and git-mv it to
# tasks/resolved/. Invoked two ways:
#   (1) Directly:  forge-context.sh resolve-task <slug> [<sha>] [<pr-spec>]
#   (2) Auto via do_post_tool: when a `git commit` lands carrying one or more
#       `Resolves task: <slug>` trailers in its message body, do_post_tool
#       re-execs this subcommand per trailer.
#
# Slug match is substring across $VAULT_PATH/**/tasks/open/*.md. Refuses
# (warn, exit 0) on 0 matches or >1 matches — no auto-pick. Idempotent if
# the file is already status: resolved (skips flip, still relocates if
# somehow still in tasks/open/).
#
# Note: pairs with do_auto_archive (which flips nothing but archives
# anything already marked status: resolved). resolve-task does both: flip
# + archive. They're complementary, not redundant — auto-archive cleans up
# resolved-but-not-moved (e.g. manual edits), resolve-task is the
# commit-driven closure path.
rewrite_task_frontmatter() {
  local source="$1" destination="$2" status="$3" today="$4" mode="$5" pr_spec="${6:-}"
  python3 - "$source" "$destination" "$status" "$today" "$mode" "$pr_spec" <<'PY'
import re
import sys
from pathlib import Path

source, destination, status, today, mode, pr_spec = sys.argv[1:]
data = Path(source).read_bytes()
lines = data.splitlines(keepends=True)
newline = b"\r\n" if b"\r\n" in data[: data.find(b"\n") + 1] else b"\n"

if lines and lines[0].rstrip(b"\r\n") == b"---":
    end = next((i for i in range(1, len(lines)) if lines[i].rstrip(b"\r\n") == b"---"), None)
    if end is None:
        sys.exit("task frontmatter has no closing delimiter")
    frontmatter, body = lines[1:end], b"".join(lines[end + 1:])
    opening, closing = lines[0], lines[end]
else:
    frontmatter, body = [], data
    opening = closing = b"---" + newline

existing = {}
for line in frontmatter:
    match = re.match(rb"^(status|updated|resolved|shipped_via):[ \t]*(.*?)[\r\n]*$", line)
    if match and match[1] not in existing:
        existing[match[1]] = match[2]

was_resolved = existing.get(b"status", b"").strip(b"'\" ") == b"resolved"
values = {b"status": status.encode()}
if mode == "status" or not was_resolved:
    values[b"updated"] = today.encode()
if mode == "resolve" and not was_resolved:
    values[b"resolved"] = today.encode()
if pr_spec:
    values[b"shipped_via"] = pr_spec.encode()

result = []
seen = set()
for line in frontmatter:
    match = re.match(rb"^(status|updated|resolved|shipped_via):", line)
    if match and match[1] in values:
        key = match[1]
        if key not in seen:
            result.append(key + b": " + values[key] + newline)
            seen.add(key)
    else:
        result.append(line)
for key, value in values.items():
    if key not in seen:
        result.append(key + b": " + value + newline)
Path(destination).write_bytes(opening + b"".join(result) + closing + body)
PY
}

do_resolve_task() {
  local slug="${1:-}"
  local sha="${2:-}"
  local pr_spec="${3:-}"
  if [ -z "$slug" ]; then
    echo "[resolve-task] ERR: slug required" >&2
    return 1
  fi
  slug="${slug%.md}"

  if [ -z "${VAULT_PATH:-}" ] || [ ! -d "$VAULT_PATH" ]; then
    echo "[resolve-task] ERR: VAULT_PATH unset or missing ($VAULT_PATH)" >&2
    return 1
  fi

  # Exact-match only: a candidate is a tasks/open/ file whose basename minus
  # .md equals the slug exactly. Substring matching was a data-loss footgun —
  # `resolve-task grocy` once matched (and mutated + staged) an unrelated
  # in-progress `…-grocy-feature.md` the user never named. Refuse anything but
  # an exact hit; on a near-miss, hint but never resolve. Non-zero exit lets
  # callers detect the no-op (the auto-fire trailer path swallows it via
  # `|| true`, so idempotent re-fires stay harmless). See task
  # 2026-07-27-fix-resolve-task-slug-mismatch.
  local matches=() f
  while IFS= read -r -d '' f; do
    matches+=("$f")
  done < <(find "$VAULT_PATH" -type f -name "${slug}.md" -path "*/tasks/open/*" -print0 2>/dev/null)

  if [ "${#matches[@]}" -eq 0 ]; then
    local hints=() h
    while IFS= read -r -d '' h; do
      hints+=("$h")
    done < <(find "$VAULT_PATH" -type f -name "*${slug}*.md" -path "*/tasks/open/*" -print0 2>/dev/null)
    if [ "${#hints[@]}" -gt 0 ]; then
      echo "[resolve-task] ERR: no task exactly named '$slug' in tasks/open/ — pass the exact slug. Did you mean:" >&2
      printf '  %s\n' "${hints[@]##*/}" >&2
    else
      echo "[resolve-task] ERR: no open task matching '$slug' — nothing to resolve" >&2
    fi
    return 2
  fi
  if [ "${#matches[@]}" -gt 1 ]; then
    echo "[resolve-task] ERR: ambiguous '$slug' — ${#matches[@]} exact matches across projects:" >&2
    printf '  %s\n' "${matches[@]}" >&2
    return 2
  fi

  local task_file="${matches[0]}"
  local task_dir task_base task_root resolved_dir today
  task_dir="$(dirname "$task_file")"
  task_base="$(basename "$task_file")"
  task_root="${task_dir%/tasks/open}"
  resolved_dir="$task_root/tasks/resolved"
  mkdir -p "$resolved_dir"
  today="$(date +%Y-%m-%d)"

  local tmp="$task_file.tmp.$$"
  if ! rewrite_task_frontmatter "$task_file" "$tmp" resolved "$today" resolve "$pr_spec"; then
    rm -f "$tmp"
    echo "[resolve-task] ERR: could not rewrite frontmatter for $task_base" >&2
    return 1
  fi
  mv "$tmp" "$task_file"

  # git mv if vault is a git repo AND the file is tracked; else plain mv.
  local moved=0 rel_from rel_to
  rel_from="${task_file#$VAULT_PATH/}"
  rel_to="${resolved_dir#$VAULT_PATH/}/$task_base"
  if git -C "$VAULT_PATH" rev-parse --git-dir >/dev/null 2>&1; then
    if git -C "$VAULT_PATH" ls-files --error-unmatch "$rel_from" >/dev/null 2>&1; then
      if git -C "$VAULT_PATH" mv "$rel_from" "$rel_to" 2>/dev/null; then
        moved=1
        # Leave the rename UNSTAGED (working tree = D + ??). vault-sync is the
        # commit mechanism and refuses to run while ANY file is pre-staged, so
        # a staged rename would block the whole ship→resolve→sync flow. See
        # task 2026-07-27-resolve-task-vault-sync-staging-collision.
        git -C "$VAULT_PATH" reset -q -- "$rel_from" "$rel_to" 2>/dev/null || true
      fi
    fi
  fi
  if [ "$moved" -eq 0 ]; then
    mv "$task_file" "$resolved_dir/$task_base" 2>/dev/null || {
      echo "[resolve-task] ERR: failed to mv $task_base to resolved/" >&2
      return 1
    }
  fi

  local note=""
  [ -n "$sha" ] && note=" (commit ${sha:0:7})"
  [ -n "$pr_spec" ] && note="${note} (shipped via $pr_spec)"
  echo "[resolve-task] $task_base → tasks/resolved/${note}"
}

# ── Open-task staleness audit (recovery sibling of auto-archive) ────────
# Auto-archive only fires for tasks whose frontmatter already says `status: resolved`.
# The drift pattern (shipped tasks left at `status: open`) is invisible to it. This
# audit surfaces candidates: top-level *.md files in tasks/open/ where
#   - mtime older than STALE_DAYS, AND
#   - filename slug NOT mentioned anywhere in current-checkpoint.md, AND
#   - filename slug NOT present in the project's BACKLOG.md active tables
#     (rows outside the collapsed `<details>` "Recently shipped" history block)
# All three conditions together filter out actively-paused work. The BACKLOG
# crosscheck closes a common false-positive: long-tail open tasks that the
# Keeper has explicitly listed in BACKLOG.md but that aren't enumerated in a
# `session: closed` EOD-summary checkpoint (so the checkpoint-only filter
# misses them after a weekend gap). Visibility-only — never auto-flips
# frontmatter; user/Claude verifies + flips per task.
#
# Also flags `tasks/done/` folders as one-time-migration prompts. `resolved/` is
# the canonical bucket; `done/` is a legacy alias from an older vault layout.
# ── Helper: read a single frontmatter field value ──────────────────────
# Returns the trimmed value (with surrounding quotes stripped), or empty
# string if the field is absent or the file has no frontmatter. Reads
# only between the first two `---` fences so body content with a colon
# (e.g. `## status: blocked` in prose) doesn't leak in.
#
# Usage: value=$(fm_field "$task_file" status)
fm_field() {
  local file="$1" key="$2"
  [ -f "$file" ] || return 0
  awk -v key="$key" '
    /^---[[:space:]]*$/ { c++; if (c==2) exit; next }
    c==1 {
      pat = "^" key ":"
      if (match($0, pat)) {
        sub(pat "[[:space:]]*", "")
        gsub(/^["'"'"']|["'"'"']$/, "")
        gsub(/[[:space:]]+$/, "")
        print
        exit
      }
    }
  ' "$file" 2>/dev/null
}

STALE_TASK_DAYS=7
audit_open_tasks_one() {
  local proj_dir="$1"
  local open_dir="$proj_dir/tasks/open"
  local checkpoint="$proj_dir/current-checkpoint.md"
  local backlog="$proj_dir/BACKLOG.md"
  [ -d "$open_dir" ] || return 0

  local now stale_threshold_secs cp_text backlog_active
  now="$(date +%s)"
  stale_threshold_secs=$(( STALE_TASK_DAYS * 86400 ))
  cp_text=""
  [ -f "$checkpoint" ] && cp_text="$(cat "$checkpoint" 2>/dev/null)"

  # Extract BACKLOG content OUTSIDE any `<details>...</details>` block. The
  # convention: active prioritized rows live in plain markdown tables; closed
  # work is collapsed into a `<details>` "Recently shipped" history block at
  # the bottom. We only treat the active region as "Keeper says this is open".
  backlog_active=""
  if [ -f "$backlog" ]; then
    backlog_active="$(awk '
      /<details/    { in_details=1; next }
      /<\/details>/ { in_details=0; next }
      !in_details   { print }
    ' "$backlog" 2>/dev/null)"
  fi

  local f base slug short_slug mtime age_secs age_days
  while IFS= read -r -d '' f; do
    [ "$(dirname "$f")" = "$open_dir" ] || continue

    # Skip tasks whose frontmatter declares they're not actively in scope.
    # Three exclusions, each motivated by a recurring false positive in the
    # 2026-06-05 audit-sweep:
    #   park: true              → intentional plan-prep reference, read at event-time
    #                             (next-migration-playbook-corrections)
    #   status: blocked         → waiting on external dependency
    #                             (PF-1799 — blocked on PF-1718 outcome)
    #   status: needs-refinement → real intent, awaiting design/refinement headspace
    #                             (finn-kb-deeper-integration — awaiting forge cruise velocity)
    # The companion `awaiting:` frontmatter field is informational only —
    # captures *what* needs to happen before the task can move. Audit doesn't
    # read it; the human reading the task does.
    case "$(fm_field "$f" status)" in
      blocked|needs-refinement) continue ;;
    esac
    [ "$(fm_field "$f" park)" = "true" ] && continue

    base="$(basename "$f")"
    slug="${base%.md}"
    short_slug="${slug#????-??-??-}"

    mtime="$(stat -f %m "$f" 2>/dev/null || stat -c %Y "$f" 2>/dev/null || echo 0)"
    age_secs=$(( now - mtime ))
    [ "$age_secs" -ge "$stale_threshold_secs" ] || continue

    if [ -n "$cp_text" ]; then
      printf '%s' "$cp_text" | grep -qF "$slug" 2>/dev/null && continue
      printf '%s' "$cp_text" | grep -qF "$short_slug" 2>/dev/null && continue
    fi

    if [ -n "$backlog_active" ]; then
      printf '%s' "$backlog_active" | grep -qF "$slug" 2>/dev/null && continue
      printf '%s' "$backlog_active" | grep -qF "$short_slug" 2>/dev/null && continue
    fi

    age_days=$(( age_secs / 86400 ))
    echo "$age_days|$base"
  done < <(find "$open_dir" -maxdepth 1 -type f -name '*.md' -print0 2>/dev/null) \
    | sort -t'|' -k1,1 -rn
}

do_open_task_audit() {
  local stale_blocks="" migration_warnings=""
  local env_dir env_name proj_dir proj_name

  # Iterate concrete envs (skip _shared/_templates) plus _shared explicitly.
  local scan_dirs=()
  for env_dir in "$VAULT_PATH"/*/; do
    [ -d "$env_dir" ] || continue
    env_name="$(basename "$env_dir")"
    case "$env_name" in _*) ;; *) :;; esac
    case "$env_name" in
      _shared) scan_dirs+=("$env_dir") ;;
      _*) continue ;;
      *)
        for proj_dir in "$env_dir"*/; do
          [ -d "$proj_dir" ] || continue
          scan_dirs+=("$proj_dir")
        done
        ;;
    esac
  done

  local scan_dir
  for scan_dir in "${scan_dirs[@]}"; do
    proj_dir="${scan_dir%/}"
    proj_name="$(basename "$(dirname "$proj_dir")")/$(basename "$proj_dir")"
    [ "$(basename "$proj_dir")" = "_shared" ] && proj_name="_shared"

    if [ -d "$proj_dir/tasks/done" ]; then
      local done_count
      done_count="$(find "$proj_dir/tasks/done" -maxdepth 1 -type f -name '*.md' 2>/dev/null | wc -l | tr -d ' ')"
      migration_warnings="${migration_warnings}  - ${proj_name}: tasks/done/ exists (${done_count} files) — migrate to tasks/resolved/ (canonical bucket)"$'\n'
    fi

    local rows
    rows="$(audit_open_tasks_one "$proj_dir")"
    if [ -n "$rows" ]; then
      stale_blocks="${stale_blocks}  ${proj_name}:"$'\n'
      stale_blocks="${stale_blocks}$(echo "$rows" | awk -F'|' '{printf "    - %s (%dd)\n", $2, $1}')"$'\n'
    fi
  done

  if [ -z "$stale_blocks" ] && [ -z "$migration_warnings" ]; then
    return 0
  fi

  echo ""
  echo "--- Open-Task Audit ---"
  if [ -n "$migration_warnings" ]; then
    echo "Legacy 'done/' folder(s) — migrate to canonical 'resolved/':"
    printf "%s" "$migration_warnings"
  fi
  if [ -n "$stale_blocks" ]; then
    echo "Possibly-shipped tasks (>${STALE_TASK_DAYS}d, not in checkpoint):"
    printf "%s" "$stale_blocks"
    echo "Verify each (ship via PR? status already flipped?) then update frontmatter."
  fi
}

# ── BACKLOG.md staleness audit ──────────────────────────────────────────
# Each project's BACKLOG.md is hand-curated from tasks/open/ + tasks/resolved/
# inventory. It drifts whenever a task moves between buckets without a BACKLOG
# refresh. Two cheap signals:
#   - BACKLOG mtime at least 1 day behind the most recent tasks/{open,resolved}/
#     mtime (0d gaps are noise — same-session BACKLOG edits land near task edits)
#   - distinct wikilink count in BACKLOG diverges from tasks/open/*.md count
#     (slack ±3 — banner mentions of closed-since-last-update + wikilinks to
#      umbrella sub-tasks inflate the count harmlessly)
# Visibility-only: prints which BACKLOGs look stale and how. Manual regen via
# /forge-backlog (or hand-edit) is the closure step.
BACKLOG_ROW_COUNT_SLACK=3
BACKLOG_MTIME_GAP_MIN_DAYS=1
do_backlog_audit() {
  local drift_lines=""
  local env_dir env_name proj_dir proj_name backlog

  local scan_dirs=()
  for env_dir in "$VAULT_PATH"/*/; do
    [ -d "$env_dir" ] || continue
    env_name="$(basename "$env_dir")"
    case "$env_name" in
      _shared) scan_dirs+=("$env_dir") ;;
      _*) continue ;;
      *)
        for proj_dir in "$env_dir"*/; do
          [ -d "$proj_dir" ] || continue
          scan_dirs+=("$proj_dir")
        done
        ;;
    esac
  done

  local scan_dir
  for scan_dir in "${scan_dirs[@]}"; do
    proj_dir="${scan_dir%/}"
    backlog="$proj_dir/BACKLOG.md"
    [ -f "$backlog" ] || continue

    proj_name="$(basename "$(dirname "$proj_dir")")/$(basename "$proj_dir")"
    [ "$(basename "$proj_dir")" = "_shared" ] && proj_name="_shared"

    local backlog_mtime newest_task_mtime
    backlog_mtime="$(stat -f %m "$backlog" 2>/dev/null || stat -c %Y "$backlog" 2>/dev/null || echo 0)"

    newest_task_mtime=0
    local t_dir m
    for t_dir in "$proj_dir/tasks/open" "$proj_dir/tasks/resolved" "$proj_dir/tasks/done"; do
      [ -d "$t_dir" ] || continue
      m="$(find "$t_dir" -type f -name '*.md' -exec stat -f %m {} \; 2>/dev/null | sort -rn | head -1)"
      [ -z "$m" ] && m="$(find "$t_dir" -type f -name '*.md' -exec stat -c %Y {} \; 2>/dev/null | sort -rn | head -1)"
      if [ -n "$m" ] && [ "$m" -gt "$newest_task_mtime" ]; then
        newest_task_mtime="$m"
      fi
    done

    local issues=""
    if [ "$newest_task_mtime" -gt "$backlog_mtime" ]; then
      local gap_days=$(( (newest_task_mtime - backlog_mtime) / 86400 ))
      if [ "$gap_days" -ge "$BACKLOG_MTIME_GAP_MIN_DAYS" ]; then
        issues="older than tasks/ activity (${gap_days}d gap)"
      fi
    fi

    local open_count backlog_refs
    open_count=0
    if [ -d "$proj_dir/tasks/open" ]; then
      open_count="$(find "$proj_dir/tasks/open" -maxdepth 1 -type f -name '*.md' 2>/dev/null | wc -l | tr -d ' ')"
    fi
    # Count wikilinks only in the ACTIVE region — everything OUTSIDE any
    # `<details>...</details>` block. The history block (per
    # [[feedback_backlog_remove_completed_rows]]) is wrapped in `<details>`
    # and accumulates wikilinks to closed tasks by design; counting those
    # blurs the active-row signal this audit cares about and flags healthy
    # BACKLOGs as "diverging".
    #
    # This mirrors the active-region extraction used by audit_open_tasks_one
    # above. Naive text-marker matches (e.g. `/Recently shipped/`) trip on
    # active rows whose description PROSE mentions "Recently shipped"
    # (the task that filed this fix is exactly such a row — meta enough
    # to bite itself).
    #
    # `|| true` — grep no-match returns 1, which `pipefail` propagates and
    # `set -e` would abort on. BACKLOGs with zero wikilinks are valid (e.g.
    # an empty starter file).
    backlog_refs="$(
      awk '
        /<details/    { in_details=1; next }
        /<\/details>/ { in_details=0; next }
        !in_details   { print }
      ' "$backlog" 2>/dev/null |
        { grep -oE '\[\[[0-9]{4}-[0-9]{2}-[0-9]{2}-[^]]+\]\]' 2>/dev/null || true; } |
        sort -u | wc -l | tr -d ' '
    )"

    if [ "$open_count" -gt 0 ] && [ "$backlog_refs" -gt 0 ]; then
      local diff
      diff=$(( open_count - backlog_refs ))
      local abs_diff="${diff#-}"
      if [ "$abs_diff" -gt "$BACKLOG_ROW_COUNT_SLACK" ]; then
        [ -n "$issues" ] && issues="${issues}; "
        issues="${issues}row count diverges (${backlog_refs} wikilinks vs ${open_count} open tasks)"
      fi
    fi

    if [ -n "$issues" ]; then
      drift_lines="${drift_lines}  - ${proj_name}: ${issues}"$'\n'
    fi
  done

  if [ -n "$drift_lines" ]; then
    echo ""
    echo "--- BACKLOG Staleness ---"
    printf "%s" "$drift_lines"
    echo "Refresh by hand or via the project's BACKLOG regen workflow."
  fi
}

# Convert a YYYY-MM-DD date to epoch seconds (BSD + GNU date). Echoes 0 on a
# value `date` can't parse, so callers can guard.
date_to_epoch() {
  date -j -f "%Y-%m-%d" "$1" +%s 2>/dev/null || date -d "$1" +%s 2>/dev/null || echo 0
}

do_recover() {
  echo "=== FORGE RECOVERY — $PROJECT_NAME ==="

  # Checkpoint baseline
  if [ -f "$CHECKPOINT_FILE" ]; then
    local cp_mod now cp_age_min cp_date
    cp_mod="$(stat -f %m "$CHECKPOINT_FILE" 2>/dev/null || stat -c %Y "$CHECKPOINT_FILE" 2>/dev/null || echo 0)"
    now="$(date +%s)"
    cp_age_min=$(( (now - cp_mod) / 60 ))
    cp_date="$(date -r "$cp_mod" "+%Y-%m-%dT%H:%M" 2>/dev/null || date -d "@$cp_mod" "+%Y-%m-%dT%H:%M" 2>/dev/null)"
    echo "Checkpoint: $cp_date (${cp_age_min} minutes ago)"
  else
    echo "Checkpoint: NONE"
    local cp_mod="0"
  fi

  # Per-project last-activity — honest project recency, distinct from the
  # checkpoint-file mtime above (contaminated by Obsidian sync / marker writes /
  # vault git ops) and from the global wellness cold-start gap (spans ALL
  # projects). Two trustworthy project-specific sources shown side by side so
  # divergence is visible: (1) checkpoint frontmatter `date:` — set by Keeper
  # only on a genuine refresh, never touched by sync; (2) last vault commit
  # touching this project's dir (`git -C` resolves the containing repo, so
  # nested PRO/ works too). See 2026-06-13-entry-summary-per-project-last-touched.
  if [ -f "$CHECKPOINT_FILE" ]; then
    local vault_proj_dir fm_date last_commit_date today_epoch
    vault_proj_dir="$(dirname "$CHECKPOINT_FILE")"
    today_epoch="$(date +%s)"
    # (1) frontmatter `date:` — first such line inside the leading --- block.
    fm_date="$(awk '/^---[[:space:]]*$/{n++; next} n==1 && /^date:/{v=$2; gsub(/["'\'' ]/,"",v); print v; exit}' "$CHECKPOINT_FILE" 2>/dev/null)"
    # (2) last vault commit touching this project dir.
    last_commit_date="$(git -C "$vault_proj_dir" log -1 --format=%cs -- . 2>/dev/null || true)"
    echo "Last project activity:"
    if [ -n "$fm_date" ]; then
      local fm_epoch fm_age
      fm_epoch="$(date_to_epoch "$fm_date")"
      if [ "$fm_epoch" != "0" ]; then
        fm_age=$(( (today_epoch - fm_epoch) / 86400 ))
        echo "  Checkpoint frontmatter: $fm_date (${fm_age}d ago)"
      else
        echo "  Checkpoint frontmatter: $fm_date (unparseable)"
      fi
    else
      echo "  Checkpoint frontmatter: (no date: field)"
    fi
    if [ -n "$last_commit_date" ]; then
      local lc_epoch lc_age
      lc_epoch="$(date_to_epoch "$last_commit_date")"
      lc_age=$(( (today_epoch - lc_epoch) / 86400 ))
      echo "  Last vault commit:      $last_commit_date (${lc_age}d ago)"
      # Divergence: vault content moved after the last genuine checkpoint refresh
      # (e.g. brain dump appended, tasks edited) — the mtime "0 min ago" would
      # otherwise read as a fresh session when the checkpoint is days stale.
      if [ -n "$fm_date" ]; then
        local fm_e
        fm_e="$(date_to_epoch "$fm_date")"
        if [ "$fm_e" != "0" ] && [ $(( lc_epoch - fm_e )) -ge 172800 ]; then
          echo "  → divergence: vault activity $(( (lc_epoch - fm_e) / 86400 ))d after last checkpoint refresh — re-read the checkpoint, it may be stale"
        fi
      fi
    else
      echo "  Last vault commit:      (none tracked)"
    fi
  fi

  # Git state
  if [ -n "$PROJECT_DIR" ] && [ -d "$PROJECT_DIR" ]; then
    local branch git_status
    branch="$(git -C "$PROJECT_DIR" branch --show-current 2>/dev/null)"
    git_status="$(git -C "$PROJECT_DIR" status --short 2>/dev/null)"
    echo "Branch: ${branch:-detached}"
    if [ -z "$git_status" ]; then
      echo "Git state: clean"
    else
      echo "Git state: uncommitted changes"
      echo "$git_status" | head -10 | sed 's/^/  /'
    fi

    # Commits since checkpoint
    if [ -f "$CHECKPOINT_FILE" ]; then
      echo ""
      echo "--- Commits since checkpoint ---"
      local since_date commits
      since_date="$(date -r "$cp_mod" "+%Y-%m-%dT%H:%M:%S" 2>/dev/null || date -d "@$cp_mod" "+%Y-%m-%dT%H:%M:%S" 2>/dev/null)"
      commits="$(git -C "$PROJECT_DIR" log --oneline --since="$since_date" 2>/dev/null)"
      if [ -n "$commits" ]; then
        echo "$commits"
      else
        echo "(none)"
      fi
    fi
  fi

  # Brain dump
  if [ -f "$BRAINDUMP_FILE" ] && [ -s "$BRAINDUMP_FILE" ]; then
    echo ""
    echo "--- Brain dump (unfolded) ---"
    cat "$BRAINDUMP_FILE"
  fi

  # Breadcrumb summary
  if [ -f "$BREADCRUMBS_FILE" ] && [ -s "$BREADCRUMBS_FILE" ]; then
    echo ""
    echo "--- Breadcrumb summary ---"
    local total tool_counts files
    total="$(wc -l < "$BREADCRUMBS_FILE" | tr -d ' ')"
    tool_counts="$(awk -F' \\| ' '{print $2}' "$BREADCRUMBS_FILE" | sort | uniq -c | sort -rn | head -5 | awk '{printf "%s %s, ", $1, $2}' | sed 's/, $//')"
    echo "$total tool calls: $tool_counts"

    files="$(awk -F' \\| ' '$2 ~ /Edit|Write/ {print $3}' "$BREADCRUMBS_FILE" | sort -u | head -10)"
    if [ -n "$files" ]; then
      echo "Files modified:"
      echo "$files" | sed 's/^/  /'
    fi
  fi

  # PRs (if project has a git remote)
  if [ -n "$PROJECT_DIR" ] && [ -d "$PROJECT_DIR" ]; then
    local remote
    # `|| true` because `git remote get-url origin` exits 128 on a repo with
    # no `origin` set yet (brand-new project, local-only sandbox). Without it,
    # `set -euo pipefail` aborts recover before the audits run.
    remote="$(git -C "$PROJECT_DIR" remote get-url origin 2>/dev/null || true)"
    if [ -n "$remote" ]; then
      echo ""
      echo "--- PRs ---"
      # Extract host from remote URL — works for github.com and any GitHub
      # Enterprise instance without hardcoding hostnames. Supports both SSH
      # (git@host:org/repo.git) and HTTPS (https://host/org/repo.git) forms.
      local host repo pr_json
      host="$(echo "$remote" | sed -nE 's#^(https?://|git@)([^/:]+)[/:].*#\2#p')"
      [ -z "$host" ] && host="github.com"
      repo="$(echo "$remote" | sed "s|.*${host}[:/]||;s|\.git$||")"
      pr_json="$(GH_HOST="$host" gh pr list --author @me --repo "$repo" --state open --limit 5 --json number,title,reviewDecision 2>/dev/null)"
      if [ -n "$pr_json" ] && [ "$pr_json" != "[]" ]; then
        echo "$pr_json" | python3 -c "
import sys,json
for pr in json.load(sys.stdin):
    status = pr.get('reviewDecision','PENDING').lower().replace('_',' ')
    print(f'#{pr[\"number\"]} {pr[\"title\"]}: {status}')
" 2>/dev/null
      else
        echo "(no open PRs)"
      fi
    fi
  fi

  # Auto-archive resolved tasks before reporting vault state — so the dirty count
  # downstream reflects the post-archive moves (signal to user that there are
  # uncommitted moves to commit).
  do_auto_archive

  # Drift safety net — auto-archive only catches tasks whose frontmatter already
  # says `status: resolved`. These audits surface candidates that the trigger
  # (manual frontmatter flip) missed. Visibility-only, no auto-mutation.
  # Gated to maintainer mode: in end-user mode these are vault-hygiene noise
  # that distracts from project work. The subcommands themselves remain
  # callable directly (`forge-context.sh open-task-audit`) if a user wants
  # an explicit one-off check.
  if is_maintainer_mode; then
    do_open_task_audit
    do_backlog_audit
  fi

  # Install drift — surface if Forge runtime is behind the source repo.
  do_check_install_drift

  # Statusline health — surface if statusline.sh errors at runtime, since
  # GitHub Copilot CLI renders nothing on non-zero exit (silent UX failure).
  do_check_statusline_health

  # Vault state — surfaces drift in the vault repo itself (not the project repo).
  # Loss of laptop = loss of all decisions/checkpoints/plans if the vault never gets pushed.
  # Header + warning wording is self-orienting (signals "your vault, not the Forge source repo")
  # so first-time users don't pattern-match "uncommitted" to "I should push to shining-cat/forge".
  #
  # Multi-repo aware: the vault can host nested `.git` directories (e.g. Vault/PRO/.git
  # mounted to a Schibsted GHEC remote, while the outer Vault/.git syncs to a personal
  # GitHub). The outer's .gitignore excludes nested-repo subtrees, so PRO drift would
  # be invisible to a naive outer-only audit. We scan one level deep under VAULT_PATH
  # for additional `.git` dirs and audit each independently; thresholds apply per-repo;
  # the drift nudge fires when ANY repo trips. Discovered 2026-05-29 — task
  # 2026-05-29-vault-audit-nested-pro-repo.
  if [ -d "$VAULT_PATH/.git" ]; then
    echo ""
    echo "--- Your vault (local history) ---"

    # Discover repos: outer + any nested .git directories one level deep.
    local vault_repos=("$VAULT_PATH")
    local nested
    for nested in "$VAULT_PATH"/*/.git; do
      [ -d "$nested" ] || continue
      vault_repos+=("$(dirname "$nested")")
    done

    local any_drift=0
    local any_no_upstream=0
    local repo
    for repo in "${vault_repos[@]}"; do
      local label has_upstream
      label="$(vault_repo_label "$repo")"
      has_upstream=0
      git -C "$repo" rev-parse --abbrev-ref --symbolic-full-name '@{u}' >/dev/null 2>&1 && has_upstream=1
      [ "$has_upstream" -eq 0 ] && any_no_upstream=1

      # audit_one_vault_repo prints the status line and returns 0 on drift, 1 on clean.
      if audit_one_vault_repo "$repo" "$label" "$has_upstream"; then
        any_drift=1
      fi
    done

    if [ "$any_drift" -eq 1 ]; then
      if [ "$any_no_upstream" -eq 1 ]; then
        echo "[!] Your vault has drift — commit + push when you reach a natural pause. (Some repos have no remote — those stay on your laptop until pushed.)"
      else
        echo "[!] Your vault has drift — commit + push when you reach a natural pause."
      fi
    fi
  elif ! grep -q '^VAULT_GIT_DECLINED=true' "$COPILOT_DIR/forge.conf" 2>/dev/null; then
    echo ""
    echo "--- Your vault (local history) ---"
    echo "Not under version control. Decisions, checkpoints, plans live only on this disk."
    echo "Run \`git -C $VAULT_PATH init\` to enable history + recovery."
  fi

  # Personal wind-down phrases (slice 3 — prose wind-down trigger learning loop).
  # Surface the user's learned phrases on entry so Petra recognizes them as
  # canonical (no educational tip needed) throughout the session. Silent when
  # the file doesn't exist or holds an empty list.
  local wd_file="$VAULT_PATH/_shared/wind-down-phrases.json"
  if [ -f "$wd_file" ] && command -v jq >/dev/null 2>&1; then
    local wd_phrases
    wd_phrases=$(jq -r '.phrases[]?' "$wd_file" 2>/dev/null)
    if [ -n "$wd_phrases" ]; then
      echo ""
      echo "--- Personal wind-down phrases ---"
      echo "$wd_phrases" | paste -sd, - | sed 's/,/, /g'
    fi
  fi

  echo "========================"

  # Truncate breadcrumbs (fresh session)
  if [ -f "$BREADCRUMBS_FILE" ]; then
    > "$BREADCRUMBS_FILE"
  fi
}

# ── Statusline health check ───────────────────────────────────────────
# Surface "statusline script errors" at session entry so silent renders don't
# go unnoticed. GitHub Copilot CLI renders NOTHING when $COPILOT_DIR/statusline.sh exits
# non-zero — pure silent UX failure mode. The 2026-06-01 incident proved how
# long that can last (4 days of blackout from PR #42 smoke-test residue, found
# only when the user noticed). PR #50 closed the install-time corruption path
# for A2-preserve files; this catches RUNTIME failures from ANY cause
# (env breakage, dependency removal, downstream-script regression, etc.).
#
# Silent when OK. One block of output when the script errors. Gated on
# .statusLine being configured in settings.json — no statusline = no failure.
do_check_statusline_health() {
  local sl="$COPILOT_DIR/statusline.sh"
  [ -x "$sl" ] || return 0

  # Skip the probe if GitHub Copilot CLI isn't configured to use a statusline.
  # If .statusLine is absent, CC renders no chip and the script never runs;
  # probing it would surface false-positive warnings for users who don't
  # have a statusline.
  local settings="$COPILOT_DIR/settings.json"
  if [ -f "$settings" ]; then
    if ! jq -e '.statusLine' "$settings" >/dev/null 2>&1; then
      return 0
    fi
  fi

  # Minimal mock JSON covering every field statusline.sh reads. Includes
  # .version + .session_id even though defaults handle their absence — fewer
  # branches mocked = fewer false-positive failure modes in the probe itself.
  local mock='{"model":{"display_name":"X"},"workspace":{"current_dir":"/","project_dir":"/"},"cost":{"total_cost_usd":0,"total_duration_ms":0,"total_lines_added":0,"total_lines_removed":0},"version":"0","session_id":"probe"}'

  # Capture-without-aborting: script header is `set -euo pipefail`, so a
  # non-zero exit from $sl would terminate the parent recover unless we
  # explicitly handle it. The `|| exit_code=$?` pattern matches the
  # convention used in do_check_install_drift (see `behind=$(... || echo 0)`).
  local out exit_code=0
  out=$(echo "$mock" | "$sl" 2>&1) || exit_code=$?

  if [ "$exit_code" -ne 0 ]; then
    echo ""
    echo "--- Statusline state ---"
    echo "[!] Statusline script errored (exit $exit_code) — chip will not render in GitHub Copilot CLI."
    echo "    Script: $sl"
    # First few lines of stderr/stdout merge are typically the most informative
    # (e.g. bash syntax error pointer, missing-command name, jq parse error).
    if [ -n "$out" ]; then
      echo "$out" | head -3 | sed 's/^/    /'
    fi
    echo "    Fix: check the script for syntax errors / missing deps;"
    echo "         compare against source-of-truth in your Forge install dir."
  fi
}

# ── Subcommand: status (statusline integration) ───────────────────────
do_status() {
  local age
  age="$(get_checkpoint_age_minutes)"

  local branch=""
  if [ -n "$PROJECT_DIR" ] && [ -d "$PROJECT_DIR" ]; then
    # Prefer the session's own checkout when it is the project's repo or one of
    # its worktrees; otherwise the mapped project dir. Never guess beyond that:
    # an unrelated cwd must not leak its branch into the project chip.
    local cwd cwd_root branch_dir="$PROJECT_DIR"
    cwd="$(echo "${STDIN_JSON:-}" | jq -r '.workspace.current_dir // empty' 2>/dev/null)"
    [ -n "$cwd" ] || cwd="$PWD"
    cwd_root="$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null || true)"
    if [ -n "$cwd_root" ] && git -C "$PROJECT_DIR" worktree list --porcelain 2>/dev/null \
        | grep -qxF "worktree $cwd_root"; then
      branch_dir="$cwd_root"
    fi
    branch="$(git -C "$branch_dir" branch --show-current 2>/dev/null)"
  fi

  # Checkpoint freshness chip: 💾 always (semantic = "save state"), color = urgency
  # green ≤15min, yellow ≤30min, red >30min. "ago" suffix anchors elapsed-time meaning.
  # Exception: `session: closed` in checkpoint frontmatter → dormant (gray), no urgency.
  # A cleanly-closed project's stale checkpoint isn't neglect; it's intentional dormancy.
  local session_state=""
  if [ -f "$CHECKPOINT_FILE" ]; then
    session_state="$(awk '/^---$/{c++; next} c==1 && /^session:/ {gsub(/[[:space:]]/,"",$2); print $2; exit}' "$CHECKPOINT_FILE" 2>/dev/null)"
  fi
  local indicator
  if [ "$session_state" = "closed" ]; then
    indicator=$(printf "\033[90m💾 dormant\033[0m")
  else
    local color
    if [ "$age" -le 15 ]; then
      color='\033[32m'  # green
    elif [ "$age" -le 30 ]; then
      color='\033[33m'  # yellow
    else
      color='\033[31m'  # red
    fi
    indicator=$(printf "${color}💾 %sm ago\033[0m" "$age")
  fi

  # Ownership chip: ⚒ = this session owns the marker, ⚠ = another window owns it.
  # Makes session-isolation visible — sibling GitHub Copilot CLI windows that didn't run /forge
  # see the warning and know Forge hooks are gated off here. Legacy plain-string markers
  # preserve old global behavior (helper returns true → ⚒ everywhere, like before).
  local project_chip
  if session_owns_forge; then
    project_chip="⚒ $PROJECT_NAME"
  else
    project_chip=$(printf "\033[33m⚠ %s (other window)\033[0m" "$PROJECT_NAME")
  fi

  # Excursion chip: if a project is parked, surface it so the return ticket is
  # never lost. ⏸ = parked. Both the statusline (which delegates here) and Petra's
  # header inherit this. Reads .parked.project from the marker JSON.
  local parked_project=""
  [ -f "$MARKER" ] && parked_project=$(jq -r '.parked.project // empty' "$MARKER" 2>/dev/null)
  if [ -n "$parked_project" ]; then
    project_chip="$project_chip ⏸ $parked_project"
  fi

  echo "$project_chip | 🌿 ${branch:-n/a} | $indicator"
}

# ── Daily mid-session install-drift note ──────────────────────────────
# do_check_install_drift (below) fires only at /forge ENTRY. Users who keep a
# long-running session open and skip the eod/eow rituals never re-enter, so they
# never learn their install is behind. This helper re-surfaces the same check on
# a once-per-day throttle from do_post_tool (fires on tool use → reaches them
# mid-session). Operates on FORGE_REPO (the install clone), so it works for every
# user regardless of which project is active. Unlike the entry check it does an
# ACTIVE fetch — the target population never fetches, so a cached count would
# read stale forever (that's the load-bearing difference). Best-effort + bounded:
# the throttle marker is stamped BEFORE the fetch, so a slow/offline fetch can't
# retrigger on the next tool call. Returns the note text (empty = nothing to say).
# See 2026-06-05-versioning-and-changelog (repurposed to this).
maybe_daily_install_drift_note() {
  local forge_repo marker now last_check behind fetch_cmd
  forge_repo=$(grep '^FORGE_REPO=' "$FORGE_CONF" 2>/dev/null | cut -d= -f2- | tr -d '[:space:]' || true)
  [ -z "$forge_repo" ] && return 0
  [ -d "$forge_repo/.git" ] || return 0

  # Once-per-day throttle, shared across sessions (no session id in the name).
  marker="/tmp/forge-drift-daily-check"
  now=$(date +%s)
  if [ -f "$marker" ]; then
    last_check=$(stat -f %m "$marker" 2>/dev/null || stat -c %Y "$marker" 2>/dev/null || echo 0)
    [ $(( now - last_check )) -lt 86400 ] && return 0
  fi
  # Stamp first so a hanging/failing fetch doesn't retrigger every tool call.
  touch "$marker" 2>/dev/null

  # Active fetch, time-bounded if a timeout binary is available (macOS often
  # only has gtimeout via coreutils; fall back to a plain fetch otherwise).
  if command -v timeout >/dev/null 2>&1; then fetch_cmd="timeout 15 git"
  elif command -v gtimeout >/dev/null 2>&1; then fetch_cmd="gtimeout 15 git"
  else fetch_cmd="git"; fi
  $fetch_cmd -C "$forge_repo" fetch --quiet 2>/dev/null || return 0

  behind=$(git -C "$forge_repo" rev-list --count 'HEAD..@{u}' 2>/dev/null || echo 0)
  [ "$behind" -gt 0 ] || return 0

  printf '[Keeper] Daily check: your Forge install is %s commit(s) behind upstream. Update when convenient: (cd %s && git pull && ./install.sh --interactive). Details: $COPILOT_DIR/scripts/forge-context.sh check-install' \
    "$behind" "$forge_repo"
}

# ── Install drift check ───────────────────────────────────────────────
# Surface "Forge install is N commits behind upstream" at session entry so users
# know to re-run install.sh. Cached-state only (no network) — pairs with the
# explicit `check-install` subcommand below for an active fetch+check.
#
# Reads FORGE_REPO from forge.conf. Silent when in sync AND fetched in last 7 days.
do_check_install_drift() {
  local forge_repo
  forge_repo=$(grep '^FORGE_REPO=' "$FORGE_CONF" 2>/dev/null | cut -d= -f2- | tr -d '[:space:]' || true)
  [ -z "$forge_repo" ] && return 0
  [ -d "$forge_repo/.git" ] || return 0

  local behind ahead
  behind=$(git -C "$forge_repo" rev-list --count 'HEAD..@{u}' 2>/dev/null || echo 0)
  ahead=$(git -C "$forge_repo" rev-list --count '@{u}..HEAD' 2>/dev/null || echo 0)

  # Stale-fetch warning — user hasn't `git fetch`'d in a week.
  local fetch_head="$forge_repo/.git/FETCH_HEAD"
  local fetch_age_days=99999
  if [ -f "$fetch_head" ]; then
    local fetch_mtime now
    fetch_mtime=$(stat -f %m "$fetch_head" 2>/dev/null || stat -c %Y "$fetch_head" 2>/dev/null || echo 0)
    now=$(date +%s)
    fetch_age_days=$(( (now - fetch_mtime) / 86400 ))
  fi

  if [ "$behind" -eq 0 ] && [ "$ahead" -eq 0 ] && [ "$fetch_age_days" -lt 7 ]; then
    return 0  # silent — in sync and recently fetched
  fi

  echo ""
  echo "--- Install state ---"
  if [ "$behind" -gt 0 ]; then
    echo "[!] Forge install is $behind commit(s) behind upstream."
    echo "    Update:  (cd $forge_repo && git pull && ./install.sh --interactive)"
    echo "    Preview: (cd $forge_repo && git pull && ./install.sh --preview)"
    echo "    Note: --preview splits overwrites (~) from preserved customizations (≈)."
    echo "          Locally-tuned files (statusline.sh, references) are never overwritten;"
    echo "          their upstream content is written as a <file>.upstream.<ts> sibling."
  fi
  if [ "$ahead" -gt 0 ]; then
    echo "    Local: $ahead commit(s) ahead of upstream (maintainer-side work)."
  fi
  if [ "$fetch_age_days" -ge 7 ] && [ "$behind" -eq 0 ] && [ "$ahead" -eq 0 ]; then
    echo "Last upstream fetch: $fetch_age_days days ago."
    echo "    Refresh: git -C $forge_repo fetch  (then re-run /forge to recheck)"
  fi

  # Rollback hint: if any backup artifacts exist under $COPILOT_DIR/, surface that
  # restoration is available. Only fires when drift is already being reported
  # (the early-return at the top guards the silent in-sync case), so this reads
  # as "you might want to roll back instead of/alongside updating".
  if [ -n "$(_rollback_discover)" ]; then
    echo "    Rollback available: $COPILOT_DIR/scripts/forge-context.sh rollback-install list"
  fi
}

# ── Subcommand: check-install ─────────────────────────────────────────
# Explicit "fetch + report" — call this when the user wants an active drift
# check (vs the cached check baked into do_recover). Useful as a slash-command
# target or shell alias when you've been working a while and want a fresh read.
do_check_install() {
  local forge_repo
  forge_repo=$(grep '^FORGE_REPO=' "$FORGE_CONF" 2>/dev/null | cut -d= -f2- | tr -d '[:space:]' || true)
  if [ -z "$forge_repo" ] || [ ! -d "$forge_repo/.git" ]; then
    echo "FORGE_REPO not configured or not a git repo — nothing to check."
    return 0
  fi

  echo "Fetching from upstream..."
  if ! git -C "$forge_repo" fetch --quiet 2>&1; then
    echo "[!] git fetch failed (offline? auth?). Falling back to cached state."
  fi
  do_check_install_drift
  # If we just fetched and result is silent, do_check_install_drift returned
  # nothing — surface a confirmation so the user knows the check ran.
  local behind ahead
  behind=$(git -C "$forge_repo" rev-list --count 'HEAD..@{u}' 2>/dev/null || echo 0)
  ahead=$(git -C "$forge_repo" rev-list --count '@{u}..HEAD' 2>/dev/null || echo 0)
  if [ "$behind" -eq 0 ] && [ "$ahead" -eq 0 ]; then
    echo "Forge install is in sync with upstream."
  fi
}

# ── Subcommand: rollback-install ────────────────────────────────────────
# User-facing entry point for consuming the backup artifacts that install.sh
# leaves behind under $COPILOT_DIR/:
#   *.pre-update.<ts>   — saved by safe_cp before overwriting (Slice 2)
#   *.pre-remove.<ts>   — saved by remove_path before deleting (Slice 2)
#   *.upstream.<ts>     — A2 preserve-policy sibling, never auto-cleaned (Slice 3)
#
# Verb surface (default = list when no verb given):
#   list             — grouped inventory of all backup artifacts
#   restore <path>   — restore a .pre-update / .pre-remove backup over its target
#   accept-upstream <path>
#                    — replace target with the .upstream sibling (A2 update opt-in)
#   clean            — prune old backups; --keep-last N (default 3) / --older-than DAYS / --dry-run
do_rollback_install() {
  local verb="${1:-list}"
  case "$verb" in
    list)            _rollback_list "${@:2}" ;;
    restore)         _rollback_restore "${@:2}" ;;
    accept-upstream) _rollback_accept_upstream "${@:2}" ;;
    clean)           _rollback_clean "${@:2}" ;;
    -h|--help|help)
      cat <<'EOF'
Usage: forge-context.sh rollback-install [verb] [args...]

Verbs:
  list                       Inventory of backup artifacts under $COPILOT_DIR/ (default)
  restore <path>             Restore a .pre-update / .pre-remove backup over its target
  accept-upstream <path>     Replace target with the .upstream sibling (A2 update opt-in)
  clean [--keep-last N]      Prune old backups (default: keep last 3 per target)
        [--older-than DAYS]  Only consider backups older than DAYS days
        [--dry-run]          Show what would be removed without removing
EOF
      ;;
    *)
      echo "rollback-install: unknown verb '$verb'" >&2
      echo "Run 'forge-context.sh rollback-install --help' for usage." >&2
      return 1
      ;;
  esac
}

_rollback_discover() {
  local home_claude="$COPILOT_DIR"
  [ -d "$home_claude" ] || return 0

  find "$home_claude" \
    \( -path "$home_claude/projects" -o \
       -path "$home_claude/worktrees" -o \
       -path "$home_claude/todos" -o \
       -path "$home_claude/shell-snapshots" -o \
       -path "$home_claude/statsig" -o \
       -path "$home_claude/sessions" -o \
       -path "$home_claude/file-history" -o \
       -path "$home_claude/paste-cache" -o \
       -path "$home_claude/image-cache" -o \
       -path "$home_claude/cache" \) -prune \
    -o \( -name '*.pre-update.[0-9]*-[0-9]*' -o \
          -name '*.pre-remove.[0-9]*-[0-9]*' -o \
          -name '*.upstream.[0-9]*-[0-9]*' \) \
       \( -type f -o -type l \) -print 2>/dev/null | \
  while IFS= read -r backup; do
    local base kind ts target ftype
    base="${backup##*/}"
    case "$base" in
      *.pre-update.[0-9]*-[0-9]*) kind=pre-update ;;
      *.pre-remove.[0-9]*-[0-9]*) kind=pre-remove ;;
      *.upstream.[0-9]*-[0-9]*)   kind=upstream ;;
      *) continue ;;
    esac
    ts="${backup##*.}"
    target="${backup%.${kind}.${ts}}"
    if [ -L "$backup" ]; then
      ftype=symlink
    else
      ftype=file
    fi
    printf '%s\t%s\t%s\t%s\t%s\n' "$kind" "$target" "$backup" "$ts" "$ftype"
  done
}

_rollback_list() {
  local home_claude="$COPILOT_DIR"
  local c_yellow=$'\033[33m' c_red=$'\033[31m' c_cyan=$'\033[36m' c_dim=$'\033[2m' c_off=$'\033[0m'
  local tsv
  tsv=$(_rollback_discover)
  if [ -z "$tsv" ]; then
    echo "No rollback artifacts under $home_claude."
    echo "(install.sh creates them under .pre-update.<ts> / .pre-remove.<ts> / .upstream.<ts>.)"
    return 0
  fi

  echo "Rollback artifacts under $home_claude"
  echo

  _rollback_list_kind() {
    local kind="$1" glyph="$2" color="$3" label="$4"
    local rows
    rows=$(printf '%s\n' "$tsv" | awk -F'\t' -v k="$kind" '$1==k')
    printf '%s%s%s %s — %s\n' "$color" "$glyph" "$c_off" "$kind" "$label"
    if [ -z "$rows" ]; then
      printf '  %s(none)%s\n\n' "$c_dim" "$c_off"
      return 0
    fi
    printf '%s\n' "$rows" | awk -F'\t' '
      { tgt=$2; ts=$4; ftype=$5
        count[tgt]++
        if (ts > latest[tgt]) { latest[tgt]=ts; latest_ftype[tgt]=ftype }
      }
      END {
        for (t in count) printf "%s\t%d\t%s\t%s\n", t, count[t], latest[t], latest_ftype[t]
      }' | sort | while IFS=$'\t' read -r target count latest ftype; do
      local display plural
      display="${target/#$HOME_DIR/~}"
      [ "$count" -eq 1 ] && plural="" || plural="s"
      if [ "$kind" = "upstream" ]; then
        printf '  %-58s (%d backup%s, latest %s, %s)\n' \
          "$display" "$count" "$plural" "$latest" "$ftype"
      else
        printf '  %-58s (%d backup%s, latest %s)\n' \
          "$display" "$count" "$plural" "$latest"
      fi
    done
    echo
  }

  _rollback_list_kind pre-update '~' "$c_yellow" "saved before overwriting on update"
  _rollback_list_kind pre-remove '-' "$c_red"    "saved before deletion on update"
  _rollback_list_kind upstream   '≈' "$c_cyan"   "A2 preserve siblings (drift indicators)"

  local total pu pr up plural
  total=$(printf '%s\n' "$tsv" | wc -l | tr -d ' ')
  pu=$(printf '%s\n' "$tsv" | awk -F'\t' '$1=="pre-update"' | wc -l | tr -d ' ')
  pr=$(printf '%s\n' "$tsv" | awk -F'\t' '$1=="pre-remove"' | wc -l | tr -d ' ')
  up=$(printf '%s\n' "$tsv" | awk -F'\t' '$1=="upstream"' | wc -l | tr -d ' ')
  [ "$total" -eq 1 ] && plural="" || plural="s"
  printf '%sTotal:%s %d backup artifact%s (%d pre-update, %d pre-remove, %d upstream)\n\n' \
    "$c_dim" "$c_off" "$total" "$plural" "$pu" "$pr" "$up"

  cat <<'EOF'
Verbs:
  Restore one:     forge-context.sh rollback-install restore <target>
  Accept update:   forge-context.sh rollback-install accept-upstream <target>
  Prune old ones:  forge-context.sh rollback-install clean [--keep-last N] [--older-than DAYS]
EOF
}

_rollback_restore() {
  local target="${1:-}"
  if [ -z "$target" ]; then
    echo "rollback-install restore: missing <target> argument." >&2
    echo "Usage: forge-context.sh rollback-install restore <target>" >&2
    echo "(run 'rollback-install list' to see available targets)" >&2
    return 1
  fi

  # Normalize the target path. Accept either an absolute path or one with a
  # leading ~ that the shell didn't expand. Strip a trailing backup suffix in
  # case the user pasted a backup path by mistake — they almost certainly meant
  # the underlying target.
  case "$target" in
    '~'/*) target="$HOME_DIR/${target#'~'/}" ;;
  esac
  case "$target" in
    *.pre-update.[0-9]*-[0-9]*|*.pre-remove.[0-9]*-[0-9]*|*.upstream.[0-9]*-[0-9]*)
      local suffix="${target##*.}"
      local kind_part="${target%.*}"; kind_part="${kind_part##*.}"
      target="${target%.${kind_part}.${suffix}}"
      echo "(interpreting as target: $target)"
      ;;
  esac

  # Find latest .pre-update / .pre-remove backup for this target. (We
  # deliberately exclude .upstream — that's accept-upstream's domain.)
  local row backup kind ts
  row=$(_rollback_discover | awk -F'\t' -v t="$target" '
    ($1=="pre-update" || $1=="pre-remove") && $2==t' | sort -t $'\t' -k4 | tail -1)
  if [ -z "$row" ]; then
    echo "No .pre-update or .pre-remove backups found for: $target" >&2
    echo "(run 'rollback-install list' to see what's available; .upstream backups need accept-upstream)" >&2
    return 1
  fi
  kind=$(printf '%s\n' "$row" | awk -F'\t' '{print $1}')
  backup=$(printf '%s\n' "$row" | awk -F'\t' '{print $3}')
  ts=$(printf '%s\n' "$row" | awk -F'\t' '{print $4}')

  echo "Restoring from: $backup"
  echo "        target: $target"
  echo "        kind:   $kind (saved $ts)"
  echo

  # Show the diff between backup and current target. Three sub-cases:
  if [ -e "$target" ] || [ -L "$target" ]; then
    echo "Diff (backup → current target, up to 60 lines):"
    diff -u "$backup" "$target" 2>/dev/null | head -60 || true
    echo
  else
    echo "(target currently absent on disk — restore will re-create it)"
    echo
  fi

  # Conservative default: N. Destructive op.
  local answer
  if [ -t 0 ]; then
    printf "Apply restore? [y/N] " >/dev/tty
    read -r answer </dev/tty
  else
    echo "(non-tty: refusing to apply restore without explicit --yes — aborting)" >&2
    return 1
  fi
  case "${answer:-N}" in
    y|Y|yes|YES) ;;
    *) echo "Aborted (no changes)."; return 0 ;;
  esac

  # Save current state before overwriting, so the rollback is itself reversible.
  if [ -e "$target" ] || [ -L "$target" ]; then
    local pre_rollback_ts
    pre_rollback_ts=$(date +%Y%m%d-%H%M%S)
    local pre_rollback="${target}.pre-rollback.${pre_rollback_ts}"
    cp -p "$target" "$pre_rollback" 2>/dev/null || cp "$target" "$pre_rollback"
    echo "Saved current state to: $pre_rollback"
  fi

  # Atomic-ish replace: write to .tmp sibling, then mv into place.
  local tmp="${target}.restore.tmp.$$"
  mkdir -p "$(dirname "$target")"
  cp -p "$backup" "$tmp" 2>/dev/null || cp "$backup" "$tmp"
  mv -f "$tmp" "$target"
  echo "Restored: $target"
}

_rollback_accept_upstream() {
  local target="${1:-}"
  if [ -z "$target" ]; then
    echo "rollback-install accept-upstream: missing <target> argument." >&2
    echo "Usage: forge-context.sh rollback-install accept-upstream <target>" >&2
    echo "(run 'rollback-install list' to see available targets with ≈ markers)" >&2
    return 1
  fi

  case "$target" in
    '~'/*) target="$HOME_DIR/${target#'~'/}" ;;
  esac
  case "$target" in
    *.upstream.[0-9]*-[0-9]*)
      local suffix="${target##*.}"
      local kind_part="${target%.*}"; kind_part="${kind_part##*.}"
      target="${target%.${kind_part}.${suffix}}"
      echo "(interpreting as target: $target)"
      ;;
  esac

  local row backup ts ftype
  row=$(_rollback_discover | awk -F'\t' -v t="$target" '$1=="upstream" && $2==t' | sort -t $'\t' -k4 | tail -1)
  if [ -z "$row" ]; then
    echo "No .upstream sibling found for: $target" >&2
    echo "(only A2 preserve-policy files get .upstream siblings — see 'rollback-install list')" >&2
    return 1
  fi
  backup=$(printf '%s\n' "$row" | awk -F'\t' '{print $3}')
  ts=$(printf '%s\n' "$row" | awk -F'\t' '{print $4}')
  ftype=$(printf '%s\n' "$row" | awk -F'\t' '{print $5}')

  echo "Accept upstream from: $backup"
  echo "              target: $target"
  echo "              saved:  $ts (sibling is a $ftype)"
  echo

  # Detect drift first so we don't bother the user when there's nothing to do.
  local in_sync=0
  if [ -L "$backup" ] && [ -L "$target" ]; then
    [ "$(readlink "$backup")" = "$(readlink "$target")" ] && in_sync=1
  elif [ ! -L "$backup" ] && [ -f "$backup" ] && [ ! -L "$target" ] && [ -f "$target" ]; then
    cmp -s "$backup" "$target" && in_sync=1
  fi
  if [ "$in_sync" = "1" ]; then
    echo "Target is already in sync with upstream. Nothing to do."
    return 0
  fi

  # Show what would change, varying by file/symlink combinations.
  if [ -L "$backup" ]; then
    echo "Upstream sibling is a symlink → $(readlink "$backup")"
    if [ -L "$target" ]; then
      echo "Current target is a symlink → $(readlink "$target")"
      echo "(accept-upstream will re-point the target symlink to the upstream destination.)"
    elif [ -e "$target" ]; then
      echo "Current target is a regular file ($(wc -c <"$target" | tr -d ' ') bytes)."
      echo "(accept-upstream will replace the file with a symlink to the upstream destination.)"
    else
      echo "Current target does not exist."
      echo "(accept-upstream will create a symlink to the upstream destination.)"
    fi
  else
    if [ -L "$target" ]; then
      echo "Current target is a symlink → $(readlink "$target")"
      echo "(accept-upstream will replace the symlink with the upstream file content.)"
    elif [ -e "$target" ]; then
      echo "Diff (current target → upstream, up to 60 lines):"
      diff -u "$target" "$backup" 2>/dev/null | head -60 || true
    else
      echo "Current target does not exist. (accept-upstream will create it from upstream.)"
    fi
  fi
  echo

  local answer
  if [ -t 0 ]; then
    printf "Apply accept-upstream? [y/N] " >/dev/tty
    read -r answer </dev/tty
  else
    echo "(non-tty: refusing to apply accept-upstream without explicit --yes — aborting)" >&2
    return 1
  fi
  case "${answer:-N}" in
    y|Y|yes|YES) ;;
    *) echo "Aborted (no changes)."; return 0 ;;
  esac

  # Save current state (file or symlink) before overwriting.
  if [ -e "$target" ] || [ -L "$target" ]; then
    local pre_rollback_ts pre_rollback
    pre_rollback_ts=$(date +%Y%m%d-%H%M%S)
    pre_rollback="${target}.pre-rollback.${pre_rollback_ts}"
    if [ -L "$target" ]; then
      cp -P "$target" "$pre_rollback"
    else
      cp -p "$target" "$pre_rollback" 2>/dev/null || cp "$target" "$pre_rollback"
    fi
    echo "Saved current state to: $pre_rollback"
  fi

  mkdir -p "$(dirname "$target")"
  if [ -L "$backup" ]; then
    local link_dst
    link_dst=$(readlink "$backup")
    rm -f "$target"
    ln -s "$link_dst" "$target"
  else
    local tmp="${target}.accept.tmp.$$"
    cp -p "$backup" "$tmp" 2>/dev/null || cp "$backup" "$tmp"
    [ -L "$target" ] && rm -f "$target"
    mv -f "$tmp" "$target"
  fi
  echo "Accepted upstream: $target"
}

_rollback_clean() {
  local keep_last=3 older_than="" dry_run=0 assume_yes=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --keep-last)
        shift; keep_last="${1:-}"
        if ! [[ "$keep_last" =~ ^[0-9]+$ ]]; then
          echo "clean: --keep-last requires a non-negative integer (got: ${keep_last:-<missing>})" >&2
          return 1
        fi
        if [ "$keep_last" -eq 0 ]; then
          echo "clean: refusing --keep-last 0 (would delete ALL backups including the most recent)." >&2
          echo "If that's really what you want, delete them manually with find(1)." >&2
          return 1
        fi
        ;;
      --older-than)
        shift; older_than="${1:-}"
        if ! [[ "$older_than" =~ ^[0-9]+$ ]] || [ "$older_than" -lt 1 ]; then
          echo "clean: --older-than requires a positive integer (days) (got: ${older_than:-<missing>})" >&2
          return 1
        fi
        ;;
      --dry-run) dry_run=1 ;;
      --yes|-y) assume_yes=1 ;;
      -h|--help|help)
        cat <<'EOF'
Usage: forge-context.sh rollback-install clean [options]

Options:
  --keep-last N      Keep the N newest backups per (kind, target). Default: 3.
                     N=0 is refused (would wipe everything).
  --older-than DAYS  Only delete backups older than DAYS days (combine with --keep-last
                     to keep recent ones regardless of age).
  --dry-run          Show what would be deleted, but make no changes.
  --yes, -y          Skip the interactive prompt (required for non-tty use).

By default, ALL backup kinds (.pre-update, .pre-remove, .upstream) are eligible
for pruning. The keep-last default of 3 is conservative enough to preserve at
least one .upstream sibling per A2 target in normal use.
EOF
        return 0
        ;;
      *)
        echo "clean: unknown argument '$1'" >&2
        echo "(run 'rollback-install clean --help' for usage)" >&2
        return 1
        ;;
    esac
    shift
  done

  local tsv
  tsv=$(_rollback_discover)
  if [ -z "$tsv" ]; then
    echo "No rollback artifacts to clean."
    return 0
  fi

  local cutoff=""
  if [ -n "$older_than" ]; then
    cutoff=$(date -v-"${older_than}"d +%Y%m%d-%H%M%S 2>/dev/null \
             || date -d "${older_than} days ago" +%Y%m%d-%H%M%S 2>/dev/null \
             || echo "")
    if [ -z "$cutoff" ]; then
      echo "clean: could not compute cutoff date (date(1) compatibility)" >&2
      return 1
    fi
  fi

  local delete_list
  delete_list=$(printf '%s\n' "$tsv" | sort -t $'\t' -k1,1 -k2,2 -k4,4r | awk -F'\t' -v keep="$keep_last" -v cutoff="$cutoff" '
    {
      key = $1 "\t" $2
      seen[key]++
      if (seen[key] <= keep) next
      if (cutoff != "" && $4 >= cutoff) next
      print $0
    }')

  if [ -z "$delete_list" ]; then
    echo "Nothing to clean — all backups within keep-last=$keep_last${older_than:+ and newer than $older_than days}."
    return 0
  fi

  local count
  count=$(printf '%s\n' "$delete_list" | wc -l | tr -d ' ')

  if [ "$dry_run" = "1" ]; then
    echo "Dry-run — would delete $count backup file(s):"
  else
    echo "Will delete $count backup file(s):"
  fi
  printf '%s\n' "$delete_list" | awk -F'\t' -v home="$HOME_DIR" '
    { d=$3; sub("^" home, "~", d); printf "  %s (%s)\n", d, $1 }'
  echo

  if [ "$dry_run" = "1" ]; then
    echo "(dry-run — no changes made; rerun without --dry-run to apply)"
    return 0
  fi

  if [ "$assume_yes" = "1" ]; then
    :  # skip prompt
  elif [ -t 0 ]; then
    local answer
    printf "Delete these %d file(s)? [y/N] " "$count" >/dev/tty
    read -r answer </dev/tty
    case "${answer:-N}" in
      y|Y|yes|YES) ;;
      *) echo "Aborted (no changes)."; return 0 ;;
    esac
  else
    echo "(non-tty: refusing to delete without explicit --yes — aborting)" >&2
    return 1
  fi

  local deleted=0 failed=0
  while IFS=$'\t' read -r kind target backup ts ftype; do
    if rm -f "$backup" 2>/dev/null; then
      deleted=$((deleted + 1))
    else
      failed=$((failed + 1))
      echo "  [!] failed to delete: $backup" >&2
    fi
  done <<EOF
$delete_list
EOF
  echo "Deleted: $deleted / $count"
  [ "$failed" -gt 0 ] && return 1
  return 0
}

# ── Subcommand: wrap-up-state ─────────────────────────────────────────
# Returns Petra's wrap-up signal as one of:
#   too_early    — session < WRAP_UP_TOO_EARLY_MIN; suppress wrap-up suggestions
#   eod_window   — within WRAP_UP_EOD_WINDOW_MIN of preferred_end_of_day; PROACTIVELY nudge
#   past_eod     — past preferred_end_of_day; nudge harder
#   eow_window   — same as eod_window, but on EOW_DAY (Friday by default); ALSO trigger weekly-wrap
#   past_eow     — same as past_eod, but on EOW_DAY; ALSO trigger weekly-wrap
#   mid_session  — neither extreme; no nudge either way
#   unknown      — no marker, no preferred_end_of_day, or stat failed; default to silent
#
# The EOW states are strictly stronger than their EOD counterparts: callers
# that only care about end-of-day behavior can treat eow_window like eod_window
# (and past_eow like past_eod). Callers wanting weekly-wrap behavior dispatch
# on the eow_* variants specifically.
#
# Reads:
#   - $MARKER mtime as session-age proxy (when /forge entered)
#   - the resolved wellness preferences for preferred_end_of_day (HH:MM)
#   - $EOW_DAY (loaded from forge.conf at startup, defaults to 5 = Friday)
#
# Petra consults this from her SKILL.md "wrap-up state awareness" rule before
# suggesting wrap-up mid-session.
WRAP_UP_TOO_EARLY_MIN=60
WRAP_UP_EOD_WINDOW_MIN=60

do_wrap_up_state() {
  # Session age — minutes since marker mtime (when /forge was entered)
  if [ ! -f "$MARKER" ]; then
    echo "unknown"
    return 0
  fi
  local marker_mtime now session_age_min
  marker_mtime=$(stat -f %m "$MARKER" 2>/dev/null || stat -c %Y "$MARKER" 2>/dev/null || echo 0)
  now=$(date +%s)
  if [ "$marker_mtime" -eq 0 ]; then
    echo "unknown"
    return 0
  fi
  session_age_min=$(( (now - marker_mtime) / 60 ))

  # Too-early gate — session just started, no wrap-up talk
  if [ "$session_age_min" -lt "$WRAP_UP_TOO_EARLY_MIN" ]; then
    echo "too_early"
    return 0
  fi

  # EOD window — needs consented wellness preferences.
  python3 "$COPILOT_DIR/skills/wellness-coach/hooks/wellness_location.py" consented >/dev/null 2>&1 || { echo "mid_session"; return 0; }
  local prefs; prefs=$(python3 "$COPILOT_DIR/skills/wellness-coach/hooks/wellness_location.py" file wellness-preferences.json) || return 1
  if [ ! -f "$prefs" ]; then
    echo "mid_session"
    return 0
  fi
  local eod
  eod=$(jq -r '.preferred_end_of_day // ""' "$prefs" 2>/dev/null)
  if [ -z "$eod" ] || [ "$eod" = "null" ]; then
    echo "mid_session"
    return 0
  fi

  # Compare current HH:MM to EOD HH:MM (minutes-since-midnight)
  local now_hm eod_min now_min minutes_to_eod
  now_hm=$(date +%H:%M)
  eod_min=$(echo "$eod" | awk -F: '{print ($1*60)+$2}' 2>/dev/null)
  now_min=$(echo "$now_hm" | awk -F: '{print ($1*60)+$2}' 2>/dev/null)
  if [ -z "$eod_min" ] || [ -z "$now_min" ]; then
    echo "mid_session"
    return 0
  fi
  minutes_to_eod=$((eod_min - now_min))

  # Compute base eod state, then upgrade to eow on EOW_DAY.
  local base_state today_dow
  if [ "$minutes_to_eod" -le 0 ]; then
    base_state="past_eod"
  elif [ "$minutes_to_eod" -le "$WRAP_UP_EOD_WINDOW_MIN" ]; then
    base_state="eod_window"
  else
    echo "mid_session"
    return 0
  fi

  today_dow=$(date +%u 2>/dev/null)
  if [ "$today_dow" = "$EOW_DAY" ]; then
    case "$base_state" in
      eod_window)
        # Only flip to eow (which triggers the weekly-wrap line) inside the
        # final EOW_LAST_HOUR_MIN before EOD. Earlier in the eod window on
        # EOW_DAY, stay eod_window — daily nudge yes, weekly-wrap line no.
        if [ "$minutes_to_eod" -le "$EOW_LAST_HOUR_MIN" ]; then
          echo "eow_window"
        else
          echo "eod_window"
        fi
        ;;
      past_eod)   echo "past_eow" ;;
    esac
  else
    echo "$base_state"
  fi
}

# ── Subcommand: weekly-wrap-due ───────────────────────────────────────
# Print `due` if the weekly wrap hasn't run within FORGE_WEEKLY_WRAP_GAP_DAYS,
# else `not-due`. Read from $VAULT_PATH/_shared/forge-runtime.json. Missing or
# malformed file → `due` (treat as "never run"). Exit 0 either way.
#
# Used by:
#   - forge SKILL.md Step 6 entry summary (conditionally render "Weekly wrap: due")
#   - forge-exit SKILL.md Notes (suggest /forge-weekly on Friday exit)
#   - forge-weekly SKILL.md Step 0 idempotency guard
FORGE_RUNTIME_FILE="$VAULT_PATH/_shared/forge-runtime.json"

do_weekly_wrap_due() {
  if [ ! -f "$FORGE_RUNTIME_FILE" ]; then
    echo "due"
    return 0
  fi
  local last_ts last_epoch now_epoch age_days
  last_ts=$(jq -r '.last_weekly_wrap_timestamp // empty' "$FORGE_RUNTIME_FILE" 2>/dev/null)
  if [ -z "$last_ts" ] || [ "$last_ts" = "null" ]; then
    echo "due"
    return 0
  fi
  # Parse ISO8601 timestamp. Try BSD date first (macOS), then GNU date.
  last_epoch=$(date -j -f "%Y-%m-%dT%H:%M:%S" "$last_ts" "+%s" 2>/dev/null \
            || date -d "$last_ts" "+%s" 2>/dev/null \
            || echo "")
  if [ -z "$last_epoch" ]; then
    # Malformed timestamp — treat as never run, force re-wrap
    echo "due"
    return 0
  fi
  now_epoch=$(date +%s)
  age_days=$(( (now_epoch - last_epoch) / 86400 ))
  if [ "$age_days" -ge "$FORGE_WEEKLY_WRAP_GAP_DAYS" ]; then
    echo "due"
  else
    echo "not-due"
  fi
}

# ── Subcommand: weekly-wrap-line ──────────────────────────────────────
# Deterministic gate for the entry-summary weekly-wrap nudge. Emits the exact
# line to render VERBATIM when BOTH wrap-up-state ∈ {eow_window, past_eow} AND
# weekly-wrap-due == due; emits NOTHING (empty) otherwise. Petra renders the
# output as-is and never computes or narrates the condition herself — this
# collapses the two-signal judgment into one script decision, closing the
# recurring "knew-the-gate, surfaced-anyway / editorialized 'due but holding'"
# friction (2026-06-12, recurrence 4). See 2026-06-12-eow-wrap-line-strict-gate.
do_weekly_wrap_line() {
  local state due
  state="$(do_wrap_up_state)"
  case "$state" in
    eow_window|past_eow) ;;
    *) return 0 ;;
  esac
  due="$(do_weekly_wrap_due)"
  [ "$due" = "due" ] || return 0
  echo "Weekly wrap: due — end of the week. Run the weekly wrap before logging off? \`/forge-weekly\`"
}

# ── Subcommand: teammate-notice (first-use Pattern-A panes notice) ─────────
# Self-gating, deterministic (Petra surfaces stdout verbatim, like weekly-wrap-line).
# Prints the one-time notice + creates the sentinel ONLY when all hold:
#   (1) sentinel $COPILOT_DIR/forge-teammate-notice-shown absent
#   (2) running inside tmux ($TMUX non-empty)
#   (3) teammateMode resolves to panes (auto|tmux) in $COPILOT_DIR/settings.json
# Otherwise prints nothing (exit 0). HOME-relative so tests can override HOME.
do_teammate_notice() {
  local sentinel="$COPILOT_DIR/forge-teammate-notice-shown"
  [ -f "$sentinel" ] && return 0
  [ -z "${TMUX:-}" ] && return 0
  local settings="$COPILOT_DIR/settings.json" mode=""
  if [ -f "$settings" ]; then
    mode="$(grep -o '"teammateMode"[[:space:]]*:[[:space:]]*"[^"]*"' "$settings" | head -1 | sed -E 's/.*"teammateMode"[[:space:]]*:[[:space:]]*"([^"]*)".*/\1/')"
  fi
  case "$mode" in
    auto|tmux) ;;            # panes will render — proceed
    *) return 0 ;;           # in-process / iterm2 / unset → no panes, stay silent
  esac
  printf '%s\n' "Petra: First time fanning out parallel agents — they'll open as split-panes in your tmux window, one per agent. Want them tucked into the background list instead? Say so and I'll flip a single setting with you (\`teammateMode\` → \`in-process\`)."
  : > "$sentinel" 2>/dev/null || true
}

# ── Subcommand: mark-weekly-wrap-done ─────────────────────────────────
# Write last_weekly_wrap_timestamp=now + last_weekly_wrap_week=YYYY-WNN to
# $VAULT_PATH/_shared/forge-runtime.json. Creates the file if missing.
# Idempotent — re-running just overwrites with current timestamp.
#
# Called by forge-weekly SKILL.md Step 5 once the ceremony has completed.
do_mark_weekly_wrap_done() {
  local now_ts iso_week
  now_ts=$(date "+%Y-%m-%dT%H:%M:%S")
  # ISO 8601 week (YYYY-WNN). Both BSD and GNU date support %G-W%V.
  iso_week=$(date "+%G-W%V")

  if [ ! -f "$FORGE_RUNTIME_FILE" ]; then
    # Lazy-create with just the keys we care about
    printf '{\n  "last_weekly_wrap_timestamp": "%s",\n  "last_weekly_wrap_week": "%s"\n}\n' \
      "$now_ts" "$iso_week" > "$FORGE_RUNTIME_FILE"
    echo "marked: $now_ts ($iso_week)"
    return 0
  fi

  # Merge into existing file — preserve any other keys other tooling may add.
  local tmp
  tmp=$(mktemp)
  jq --arg ts "$now_ts" --arg wk "$iso_week" \
     '.last_weekly_wrap_timestamp = $ts | .last_weekly_wrap_week = $wk' \
     "$FORGE_RUNTIME_FILE" > "$tmp" && mv "$tmp" "$FORGE_RUNTIME_FILE"
  echo "marked: $now_ts ($iso_week)"
}

# ── Subcommand: vault-sync ────────────────────────────────────────────
# Walk each vault git repo's status, group dirty files by top-level directory,
# suggest a commit message per group. Default mode prints a report and exits.
# `--commit` runs an interactive walkthrough: Y/N per group, runs git add+commit,
# then asks to push. Skipped groups stay unstaged for the user to handle later.
#
# do_vault_sync drives the OUTER repo ($VAULT_PATH) plus every nested private repo
# listed in VAULT_PRIVATE_ROOTS — each gitignored by the outer repo and carrying
# its own remote (e.g. PRO → Schibsted GHEC). The per-repo walk lives in
# _vault_sync_repo, so every repo pushes to its own configured origin.
#
# Bash-3.2 compatible (no associative arrays). Designed to be safe to re-run.

# Prompt on the controlling terminal, returning $2 (the default) when there is no
# TTY — e.g. when Claude invokes vault-sync via the Bash tool, where stdin is
# empty non-TTY — or when FORGE_ASSUME_DEFAULTS=1 (tests / unattended automation).
# Mirrors the printf>/dev/tty; read</dev/tty idiom used by the backup-restore paths.
prompt_or_default() {
  local prompt_str="$1" default_val="$2" answer=""
  # Guard on the controlling terminal, not stat perms. [ -r /dev/tty ] &&
  # [ -w /dev/tty ] can BOTH pass on a device node that still ENXIOs ("device
  # not configured") when opened in a non-interactive shell (Claude Bash, cron)
  # — spewing tty errors that read as failure. [ -t 0 ] is false in exactly
  # those non-TTY contexts, so we fall straight through to the default.
  if [ "${FORGE_ASSUME_DEFAULTS:-}" != "1" ] && [ -t 0 ]; then
    printf "%s" "$prompt_str" >/dev/tty
    read -r answer </dev/tty || answer=""
  fi
  printf '%s' "${answer:-$default_val}"
}

# Sync a single git repo ($1 = repo root): report grouped dirty files, and in
# commit mode ($2 = true) interactively commit each group then push to origin.
_vault_sync_repo() {
  local repo="$1" commit_mode="$2"

  if [ ! -d "$repo/.git" ]; then
    echo "Not a git repo ($repo). Run \`git -C $repo init\` to enable sync."
    return 0
  fi

  # Refuse if anything is already staged — vault-sync owns the staging area.
  local pre_staged
  pre_staged=$(git -C "$repo" diff --cached --name-only 2>/dev/null | wc -l | tr -d ' ')
  if [ "$pre_staged" -gt 0 ]; then
    echo "[!] $pre_staged file(s) already staged in $repo. vault-sync won't touch them."
    echo "    Commit or unstage them first, then re-run."
    return 1
  fi

  local dirty_short
  dirty_short=$(git -C "$repo" status --short 2>/dev/null)
  if [ -z "$dirty_short" ]; then
    echo "=== Vault sync: $repo ==="
    echo "Clean. Nothing to sync."
    return 0
  fi

  # Extract paths from `git status --short` output, handling renames (" R old -> new").
  # git wraps paths containing whitespace or special chars in double quotes (e.g. `D "_shared/has space.md"`);
  # strip leading/trailing quotes so the group-name parser below sees plain path segments
  # (otherwise the leading `"` bleeds into the group label and into the suggested commit message).
  local dirty_paths
  dirty_paths=$(echo "$dirty_short" | awk '{
    $1=""; sub(/^[[:space:]]+/, "")
    if (/ -> /) sub(/.*-> /, "")
    sub(/^"/, "")
    sub(/"$/, "")
    print
  }')

  # Drop transient install artifacts (e.g. _templates/*.upstream.*) — regenerated
  # by install.sh and never meant to be committed.
  local skipped_upstream
  skipped_upstream=$(echo "$dirty_paths" | grep -c '\.upstream\.' || true)
  dirty_paths=$(echo "$dirty_paths" | grep -v '\.upstream\.' || true)

  if [ -z "$dirty_paths" ]; then
    echo "=== Vault sync: $repo ==="
    [ "${skipped_upstream:-0}" -gt 0 ] && echo "  (skipped $skipped_upstream transient *.upstream.* artifact(s))"
    echo "Clean. Nothing to sync."
    return 0
  fi

  # Compute unique top-level dirs in first-seen order.
  local toplevels
  toplevels=$(echo "$dirty_paths" | awk -F/ '
    NF==1 { key="(root)" }
    NF>1  { key=$1 }
    !seen[key]++ { print key }
  ')

  echo "=== Vault sync: $repo ==="
  if [ "$commit_mode" = false ]; then
    echo "Report mode. Re-run with --commit to interactively commit + push."
  fi
  [ "${skipped_upstream:-0}" -gt 0 ] && echo "  (skipped $skipped_upstream transient *.upstream.* artifact(s))"

  local total_committed=0

  while IFS= read -r toplevel; do
    [ -z "$toplevel" ] && continue
    echo ""
    echo "--- Group: $toplevel ---"

    local files
    if [ "$toplevel" = "(root)" ]; then
      files=$(echo "$dirty_paths" | awk -F/ 'NF==1 {print}')
    else
      files=$(echo "$dirty_paths" | awk -F/ -v k="$toplevel" 'NF>1 && $1==k {print}')
    fi

    echo "$files" | sed '/^$/d' | sed 's/^/  /'

    # Suggested commit message — based on top-level dir + first-file path shape.
    local suggested_msg first_file project_path
    case "$toplevel" in
      _shared)    suggested_msg="shared: update shared/cross-cutting vault state" ;;
      _templates) suggested_msg="templates: update vault templates" ;;
      _meta)      suggested_msg="meta: update vault metadata" ;;
      "(root)")   suggested_msg="vault: root-level updates" ;;
      *)
        first_file=$(echo "$files" | head -1)
        # If path looks like ENV/PROJECT/..., scope is ENV/PROJECT.
        if echo "$first_file" | grep -q '^[^/]\+/[^/]\+/'; then
          project_path=$(echo "$first_file" | cut -d/ -f1-2)
          suggested_msg="$project_path: vault updates"
        else
          suggested_msg="$toplevel: vault updates"
        fi
        ;;
    esac
    echo "  → suggested commit: \"$suggested_msg\""

    if [ "$commit_mode" = true ]; then
      local answer
      answer=$(prompt_or_default "  Commit this group? [Y/n]: " "Y")
      case "${answer:-Y}" in
        [Yy]*|"")
          while IFS= read -r f; do
            [ -z "$f" ] && continue
            git -C "$repo" add "$f" 2>/dev/null
          done <<< "$files"
          if git -C "$repo" commit -m "$suggested_msg" >/dev/null 2>&1; then
            echo "  ✓ committed"
            total_committed=$((total_committed + 1))
          else
            echo "  ✗ commit failed (see git status)"
          fi
          ;;
        *)
          echo "  skipped"
          ;;
      esac
    fi
  done <<< "$toplevels"

  if [ "$commit_mode" = true ] && [ "$total_committed" -gt 0 ]; then
    echo ""
    local push_answer
    push_answer=$(prompt_or_default "Push $total_committed commit(s) from $repo to origin? [Y/n]: " "Y")
    case "${push_answer:-Y}" in
      [Yy]*|"")
        if git -C "$repo" push 2>&1; then
          echo "✓ pushed"
        else
          echo "✗ push failed — run \`git -C $repo push\` manually"
        fi
        ;;
      *)
        echo "skipped push — $total_committed commit(s) staged locally"
        ;;
    esac
  fi

  echo ""
  echo "================="
}

do_vault_sync() {
  local commit_mode=false
  if [ "${1:-}" = "--commit" ]; then
    commit_mode=true
  fi

  # Outer repo (personal GitHub). `|| true` so a pre-staged `return 1` reports
  # but doesn't abort the nested pass under `set -e`.
  _vault_sync_repo "$VAULT_PATH" "$commit_mode" || true

  # Nested private repos — each gitignored by the outer repo and carrying its own
  # remote. Data-driven from VAULT_PRIVATE_ROOTS in forge.conf; each entry guarded
  # by a .git check so roots that aren't git repos (empty/uninitialized) are skipped.
  local private_roots root
  private_roots=$(grep '^VAULT_PRIVATE_ROOTS=' "$FORGE_CONF" 2>/dev/null | cut -d= -f2- || true)
  local IFS=','
  for root in $private_roots; do
    root=$(echo "$root" | tr -d '[:space:]')
    [ -n "$root" ] && [ -d "$VAULT_PATH/$root/.git" ] || continue
    echo ""
    echo "### Nested repo: $root ###"
    _vault_sync_repo "$VAULT_PATH/$root" "$commit_mode" || true
  done
}

# ── Helper: flip `session: closed` → `session: open` in checkpoint frontmatter ──
# Idempotent — no-op if file missing, `session:` line absent, or value already
# anything other than "closed". Mutates only the first `session:` line inside
# the first frontmatter block (--- ... ---), never the body.
#
# Why: `/forge-exit` writes `session: closed` so the statusline can render
# `💾 dormant` for cleanly-closed projects. But on re-entry that flag persists
# until the next checkpoint write, leaving statusline misleadingly "dormant"
# during an actively-resumed session. Flipping at marker-activation time fixes
# the visual mismatch immediately. (See 2026-06-03 forge checkpoint Progress
# note — the bug surfaced when statusline showed dormant for hours of active
# work after re-entering on `forge` project.)
flip_session_to_open() {
  local checkpoint_path="$1"
  [ -f "$checkpoint_path" ] || return 0
  awk '
    BEGIN { c = 0; flipped = 0 }
    /^---$/ { c++ }
    c == 1 && flipped == 0 && /^session:[[:space:]]*closed[[:space:]]*$/ {
      sub(/closed/, "open")
      flipped = 1
    }
    { print }
  ' "$checkpoint_path" > "${checkpoint_path}.tmp" && mv "${checkpoint_path}.tmp" "$checkpoint_path"
}

# ── Subcommand: set-marker (write the forge-active marker file) ─────────
# Replaces direct Write-tool calls from Claude during session entry/exit.
# Routing through this script avoids GitHub Copilot CLI's overwrite-confirmation
# prompt that fires on every Write to an existing file (separate from the
# permission allowlist). This script is fully allowlisted as
# Bash($COPILOT_DIR/scripts/forge-context.sh *), so the marker write completes
# silently.
#
# Forms:
#   set-marker pending           → writes an owned JSON marker with project:null
#                                  (step 1b of /forge entry, before project chosen)
#   set-marker pending --from-active → roll back only this session's active marker
#   set-marker active <project|ENV/project> → writes a JSON marker with session_id,
#                                  project, started_at, tmux_pane
#                                  (step 1c, after project disambiguated)
#                                  AND flips the project checkpoint's frontmatter
#                                  `session: closed` → `session: open` if needed
#                                  so statusline doesn't render dormant on resume.
#   set-marker active <project> --from-pending → activate only this session's launch
#   set-marker clear             → empties the marker (used by /forge-exit)
do_set_marker() {
  local form="${1:-}"
  local marker_json
  case "$form" in
    pending)
      if [ "${2:-}" = --from-active ] && ! session_owns_forge active-json; then
        echo "[forge-context] Cannot roll back: this session no longer owns the active marker" >&2
        return 1
      fi
      marker_json="$(render_owned_marker "")" || return 1
      printf '%s\n' "$marker_json" > "$MARKER"
      ;;
    active)
      local selection="${2:-}" project project_vault_dir vault_env
      if [ -z "$selection" ]; then
        echo "[forge-context] set-marker active requires <project> arg" >&2
        exit 1
      fi
      if [ "${3:-}" = --from-pending ] && ! session_owns_forge pending; then
        echo "[forge-context] Cannot activate: this session no longer owns the launch marker" >&2
        return 1
      fi
      project_vault_dir="$(get_vault_dir "${selection##*/}" --unique)" || return 1
      vault_env="${project_vault_dir%/*}"
      if [[ "$selection" == */* && "${selection%/*}" != "${vault_env##*/}" ]]; then
        echo "[forge-context] project '$selection' does not match its vault environment '${vault_env##*/}'" >&2
        return 1
      fi
      project="${project_vault_dir##*/}"
      marker_json="$(render_owned_marker "$project")" || return 1
      # Publish only after the checkpoint is ready; resume trusts an active marker.
      flip_session_to_open "$project_vault_dir/current-checkpoint.md" || return 1
      printf '%s\n' "$marker_json" > "$MARKER"
      ;;
    clear)
      : > "$MARKER"
      ;;
    *)
      echo "Usage: forge-context.sh set-marker {pending [--from-active]|active <project> [--from-pending]|clear}" >&2
      exit 1
      ;;
  esac
}

render_owned_marker() {
  local session="${COPILOT_SESSION_ID:-}" started
  if [[ ! "$session" =~ [^[:space:]] ]]; then
    echo "[forge-context] set-marker requires a nonblank session ID (COPILOT_SESSION_ID or COPILOT_AGENT_SESSION_ID)" >&2
    return 1
  fi
  started="$(date +'%Y-%m-%dT%H:%M:%S%z')" || return 1
  jq -cn --arg session "$session" --arg project "$1" \
    --arg started "$started" --arg pane "${TMUX_PANE:-}" \
    '{session_id:$session, project:($project | select(length > 0) // null), started_at:$started,
      tmux_pane:(if $pane == "" then null else $pane end)}'
}

# ── Subcommand: park (excursion — re-point marker to another project) ──
# Usage: forge-context.sh park <target-project> <reason>
# Marker-state ONLY. Petra authors the return-ticket checkpoint for the current
# project via write-checkpoint BEFORE calling this. Preserves session_id /
# started_at / tmux_pane (same work session → wellness pacing + Stop-nag counter
# keep running). Lifts the current project into a `parked` slot with the reason.
# The marker then honestly names <target-project>, so all context-scoping targets
# where the user actually is. Exit 2 on: bad args, no active marker, already
# parked, or unknown/ambiguous target.
do_park() {
  local target="${1:-}" reason="${2:-}"
  if [ -z "$target" ] || [ -z "$reason" ]; then
    echo "[forge-context] park requires <target-project> <reason>" >&2; exit 2
  fi
  [ -f "$MARKER" ] || { echo "[forge-context] park: no active Forge marker" >&2; exit 2; }
  local mt; mt=$(cat "$MARKER" 2>/dev/null)
  local sid proj started pane parked
  sid=$(echo "$mt" | jq -r '.session_id // empty' 2>/dev/null)
  proj=$(echo "$mt" | jq -r '.project // empty' 2>/dev/null)
  started=$(echo "$mt" | jq -r '.started_at // empty' 2>/dev/null)
  pane=$(echo "$mt" | jq -c '.tmux_pane // null' 2>/dev/null)
  parked=$(echo "$mt" | jq -r '.parked // empty' 2>/dev/null)
  if [ -z "$proj" ]; then
    echo "[forge-context] park: marker is not an active JSON marker" >&2; exit 2
  fi
  if [ -n "$parked" ]; then
    local pp; pp=$(echo "$mt" | jq -r '.parked.project' 2>/dev/null)
    echo "[forge-context] park: already parked ($pp). resume first before parking again." >&2; exit 2
  fi
  local cur_env target_env
  cur_env=$(extract_marker_env "$proj")
  target_env=$(extract_marker_env "$target")
  if [ -z "$target_env" ]; then
    echo "[forge-context] park: unknown/ambiguous target project '$target'" >&2; exit 2
  fi
  local parked_at; parked_at="$(date +'%Y-%m-%dT%H:%M:%S%z')"
  # Emit compact single-line (no trailing newline) to match the canonical
  # printf-based writer in do_set_marker — keeps park/resume byte-neutral.
  printf '%s' "$(jq -nc \
    --arg sid "$sid" --arg proj "$target" --arg started "$started" --argjson pane "$pane" \
    --arg pproj "$proj" --arg penv "$cur_env" --arg preason "$reason" --arg pat "$parked_at" \
    '{session_id:$sid, project:$proj, started_at:$started, tmux_pane:$pane,
      parked:{project:$pproj, env:$penv, reason:$preason, parked_at:$pat}}')" > "$MARKER"
  local tdir; tdir="$(get_vault_dir "$target" 2>/dev/null)"
  [ -n "$tdir" ] && flip_session_to_open "$tdir/current-checkpoint.md"
}

# ── Subcommand: resume (excursion return — pop parked project back into marker) ──
# Usage: forge-context.sh resume
# Restores project = parked.project, drops the parked slot, preserves
# session_id / started_at / tmux_pane. Exit 2 if nothing is parked.
do_resume() {
  [ -f "$MARKER" ] || { echo "[forge-context] resume: no active Forge marker" >&2; exit 2; }
  local mt; mt=$(cat "$MARKER" 2>/dev/null)
  local pproj; pproj=$(echo "$mt" | jq -r '.parked.project // empty' 2>/dev/null)
  if [ -z "$pproj" ]; then
    echo "[forge-context] resume: nothing parked" >&2; exit 2
  fi
  local sid started pane
  sid=$(echo "$mt" | jq -r '.session_id // empty' 2>/dev/null)
  started=$(echo "$mt" | jq -r '.started_at // empty' 2>/dev/null)
  pane=$(echo "$mt" | jq -c '.tmux_pane // null' 2>/dev/null)
  # Emit compact single-line (no trailing newline) to match the canonical
  # printf-based writer in do_set_marker — restores the original marker byte-for-byte.
  printf '%s' "$(jq -nc --arg sid "$sid" --arg proj "$pproj" --arg started "$started" --argjson pane "$pane" \
    '{session_id:$sid, project:$proj, started_at:$started, tmux_pane:$pane}')" > "$MARKER"
  local rdir; rdir="$(get_vault_dir "$pproj" 2>/dev/null)"
  [ -n "$rdir" ] && flip_session_to_open "$rdir/current-checkpoint.md"
}

# ── Subcommand: append-braindump (append entry to active braindump) ─────
# Replaces `cat >> braindump.md <<EOF ... EOF` heredoc patterns from Claude.
# Same prompt-bypass rationale as set-marker: this script is fully allowlisted;
# the heredoc form is not (and adds compound-command risk with trailing `echo`).
#
# Arg: single positional string (multi-line allowed via embedded newlines).
# Prepends a blank line for entry separation, ensures trailing newline.
do_append_braindump() {
  local content="${1:-}"
  if [ -z "$content" ]; then
    echo "[forge-context] append-braindump requires <content> arg" >&2
    exit 1
  fi
  if [ ! -f "$BRAINDUMP_FILE" ]; then
    : > "$BRAINDUMP_FILE"
  fi
  printf '\n%s\n' "$content" >> "$BRAINDUMP_FILE"
}

# ── Subcommand: append-friction (structured friction-log entry + JSON index) ──
# Writes to both friction-log.md (human-readable) and friction-classified.json
# (machine-readable). Validates --pattern against catalog; on invalid pattern,
# falls back to pattern=unknown + validation_failed=true tag, writes anyway,
# returns non-zero exit.
#
# Auto-creates stub task at --action-ref when --recurrence == 1.
#
# Args (all required unless noted):
#   --date YYYY-MM-DD
#   --description "..."
#   --pattern <slug-from-catalog|needs_new_pattern>
#   --recurrence <N>
#   --action-ref "tasks/open/<slug>.md|needs_new_pattern"
do_friction_tail() {
  # Print the N most recent entries of friction-log.md, sorted by date in
  # the H2 header. Default mode is --headline: one line per entry
  # ("<date>  <title>"), which is what session-entry priming needs.
  # --full prints the entire entry body (the legacy behavior) — opt into
  # this only when investigating a specific recent friction event.
  #
  # Sort-by-date (not by file position) because the file has historically
  # been a mix of prepended and appended entries; "last 5 by position"
  # returned a mix of old and new entries. Date is the right semantic.
  #
  # Pinned entries (those with `- **Pinned:** true` bullet) are filtered
  # out by default — they are canonical references kept for grep, not
  # routine recent-friction signal. Pass --include-pinned to see them.
  local n=5 mode="headline" include_pinned=false
  while [ $# -gt 0 ]; do
    case "$1" in
      --headline)       mode="headline"; shift ;;
      --full)           mode="full"; shift ;;
      --include-pinned) include_pinned=true; shift ;;
      [0-9]*)           n="$1"; shift ;;
      *) echo "[friction-tail] unknown arg: $1" >&2; return 2 ;;
    esac
  done
  local file="$VAULT_PATH/_shared/friction-log.md"
  [ -f "$file" ] || return 0
  python3 - "$file" "$n" "$mode" "$include_pinned" <<'PYEOF'
import re, sys
path, n, mode, include_pinned_str = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4]
include_pinned = include_pinned_str == "true"
with open(path) as f:
    text = f.read()
parts = re.split(r'(?=^#{2,3} )', text, flags=re.MULTILINE)
entries = [p for p in parts if re.match(r'^#{2,3} ', p)]
def is_pinned(entry_text):
    return bool(re.search(r'^\s*-\s+\*\*Pinned:\*\*\s+true\b',
                          entry_text, re.MULTILINE | re.IGNORECASE))
if not include_pinned:
    entries = [e for e in entries if not is_pinned(e)]
def date_key(e):
    m = re.search(r'(\d{4}-\d{2}-\d{2})', e)
    return m.group(1) if m else '0000-00-00'
entries.sort(key=date_key)
last = entries[-n:]
if mode == "full":
    sys.stdout.write(''.join(last).rstrip() + '\n')
else:
    for e in last:
        head = e.splitlines()[0]
        head = re.sub(r'^#{2,3}\s+', '', head)
        print(head)
PYEOF
}

do_append_friction() {
  local date_arg="" desc="" pattern="" recurrence="" action_ref="" pinned=false
  while [ $# -gt 0 ]; do
    case "$1" in
      --date)         date_arg="$2"; shift 2 ;;
      --description)  desc="$2"; shift 2 ;;
      --pattern)      pattern="$2"; shift 2 ;;
      --recurrence)   recurrence="$2"; shift 2 ;;
      --action-ref)   action_ref="$2"; shift 2 ;;
      --pinned)       pinned=true; shift ;;
      *) echo "[append-friction] unknown arg: $1" >&2; exit 2 ;;
    esac
  done

  # Only --description is irreducible. The other four have an obvious correct
  # value for an un-triaged one-off, so default them: a fresh, unclassified
  # friction event IS date=today, pattern=needs_new_pattern, recurrence=0, and
  # has no task stub yet (action-ref=needs_new_pattern). This lets the common
  # case be `append-friction --description "..."` instead of a five-flag
  # incantation nobody could invoke without grepping the source (2026-07-23).
  # Callers that HAVE triaged (harvest/promote flow, tests) still pass explicit
  # flags and override these defaults.
  [ -n "$date_arg" ]    || date_arg="$(date +%F)"
  [ -n "$pattern" ]     || pattern="needs_new_pattern"
  [ -n "$recurrence" ]  || recurrence="0"
  [ -n "$action_ref" ]  || action_ref="needs_new_pattern"

  if [ -z "$desc" ]; then
    echo "[append-friction] missing required arg: --description" >&2
    exit 2
  fi

  # Validate --recurrence is a non-negative integer (stored as JSON number).
  # Catches callers passing labels like "first-observed" or "unknown" which
  # would otherwise leak as `jq: invalid JSON text passed to --argjson`.
  if ! printf '%s' "$recurrence" | grep -qE '^[0-9]+$'; then
    echo "[append-friction] --recurrence must be a non-negative integer (got: '$recurrence')" >&2
    exit 2
  fi

  # Validate --action-ref is the no-stub escape value OR a task path. Without
  # this, a non-path string was used verbatim as the stub's output path,
  # writing a garbage file at vault root (e.g. literal "none", a prose sketch
  # from the classifier's action_sketch field, "commit: TBD this session" —
  # 2026-06-06/08). Accept `needs_new_pattern` (no stub) or any path containing
  # a `tasks/open/` or `tasks/resolved/` segment (covers the project-relative
  # `tasks/open/x.md`, the env-prefixed `PERSO/forge/tasks/open/x.md`, and the
  # `_shared/tasks/open/x.md` forms). Reject everything else at the boundary
  # before any file mutation (same write-nothing-on-reject contract as the
  # --recurrence check above).
  case "$action_ref" in
    needs_new_pattern) ;;
    *tasks/open/?*|*tasks/resolved/?*) ;;
    *)
      echo "[append-friction] --action-ref must be 'needs_new_pattern' (no stub created) or a task path under tasks/open/ or tasks/resolved/ (got: '$action_ref'). The classifier emits a prose action_sketch, not a path — pass 'needs_new_pattern' when no task file exists yet." >&2
      exit 2
      ;;
  esac

  # Validate pattern against catalog (or accept escape value)
  local validation_failed=false
  local original_pattern="$pattern"
  if [ "$pattern" != "needs_new_pattern" ] && [ "$pattern" != "unknown" ]; then
    if [ ! -f "$FORGE_PATTERN_CATALOG" ]; then
      echo "[append-friction] WARN: catalog not found at $FORGE_PATTERN_CATALOG; accepting pattern unchecked" >&2
    else
      if ! grep -qE "^## ${pattern}\$" "$FORGE_PATTERN_CATALOG"; then
        echo "[append-friction] FAIL: pattern '$pattern' not in catalog; falling back to 'unknown'" >&2
        validation_failed=true
        pattern="unknown"
      fi
    fi
  fi

  # Ensure files exist
  mkdir -p "$(dirname "$FRICTION_LOG")"
  [ -f "$FRICTION_LOG" ] || : > "$FRICTION_LOG"
  if [ ! -f "$FRICTION_CLASSIFIED" ]; then
    echo '{"entries":[]}' > "$FRICTION_CLASSIFIED"
  fi

  # Append to friction-log.md (human-readable)
  {
    printf '\n### %s — %s\n' "$date_arg" "$desc"
    printf -- '- **Pattern:** %s\n' "$pattern"
    printf -- '- **Recurrence:** %s\n' "$recurrence"
    printf -- '- **Action:** %s\n' "$action_ref"
    if [ "$pinned" = "true" ]; then
      printf -- '- **Pinned:** true\n'
    fi
    if [ "$validation_failed" = "true" ]; then
      printf -- '- **Validation:** failed (original pattern: %s)\n' "$original_pattern"
    fi
  } >> "$FRICTION_LOG"

  # Append to friction-classified.json (machine-readable)
  tmp_json=$(mktemp)
  jq -c --arg d "$date_arg" \
     --arg desc "$desc" \
     --arg p "$pattern" \
     --arg op "$original_pattern" \
     --argjson r "$recurrence" \
     --arg a "$action_ref" \
     --argjson vf "$validation_failed" \
     --argjson pin "$pinned" \
     '.entries += [{
        date: $d,
        description: $desc,
        pattern: $p,
        recurrence: $r,
        action_ref: $a,
        validation_failed: $vf,
        original_pattern: $op,
        pinned: $pin
     }]' "$FRICTION_CLASSIFIED" > "$tmp_json"
  mv "$tmp_json" "$FRICTION_CLASSIFIED"

  # Auto-create stub task if recurrence == 1 and action-ref is a real path
  if [ "$recurrence" = "1" ] && [ "$action_ref" != "needs_new_pattern" ]; then
    # Auto-prefix relative tasks/ paths. Prefer the active Forge project subtree
    # so friction events stay with their project (e.g., forge-on-forge friction
    # lands in PERSO/forge/tasks/, not _shared/tasks/). Fall back to _shared/
    # when no marker is active or project→ENV can't be resolved — that path
    # works for users who don't run forge-on-forge.
    local resolved_ref="$action_ref"
    if [[ "$action_ref" == tasks/* ]]; then
      local marker_project marker_env
      marker_project=$(extract_marker_project)
      marker_env=""
      [ -n "$marker_project" ] && marker_env=$(extract_marker_env "$marker_project")
      if [ -n "$marker_project" ] && [ -n "$marker_env" ]; then
        resolved_ref="$marker_env/$marker_project/$action_ref"
      else
        resolved_ref="_shared/$action_ref"
      fi
    fi
    local stub_path="$VAULT_PATH/$resolved_ref"
    if [ ! -f "$stub_path" ]; then
      mkdir -p "$(dirname "$stub_path")"
      cat > "$stub_path" <<EOF
---
created: $date_arg
updated: $date_arg
project: forge
type: task
status: needs-triage
tags: [friction-stub, $pattern]
---

# $desc

## What / Why

Auto-created from friction-log entry. Classified as **$pattern**. See [[script-replacement-patterns]] for pattern details and [[friction-classifier]] for the routing logic.

**Original friction:** $desc

## Plan

(triage required — flesh out the fix per the pattern's How-it-works)

## Progress

## Resolution
EOF
    fi
  fi

  # Exit code: non-zero if validation failed (write-then-flag)
  if [ "$validation_failed" = "true" ]; then
    exit 1
  fi
}

# ── Subcommand: pin-friction ──────────────────────────────────────────
# Mark an existing friction entry as pinned: it stays out of friction-tail's
# default output and survives harvest archival. Useful for canonical
# references cited by ongoing work (e.g. design rationale entries).
#
# Args:
#   --entry "<YYYY-MM-DD>|<description-prefix>"   match by (date, prefix)
#
# Updates both surfaces in lockstep:
#   1. friction-log.md — inserts `- **Pinned:** true` bullet right after the
#      H2/H3 heading line, if not already present
#   2. friction-classified.json — sets pinned: true on the matching entry
#
# Idempotent: pinning an already-pinned entry is a no-op (no duplicate bullet,
# no JSON change). Exit 0 on success, 1 if no entry matched.
do_pin_friction() {
  local entry_spec=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --entry) entry_spec="$2"; shift 2 ;;
      *) echo "[pin-friction] unknown arg: $1" >&2; return 2 ;;
    esac
  done
  if [ -z "$entry_spec" ]; then
    echo "[pin-friction] missing required arg: --entry \"<date>|<desc-prefix>\"" >&2
    return 2
  fi
  local date_part="${entry_spec%%|*}"
  local prefix_part="${entry_spec#*|}"
  if [ "$date_part" = "$entry_spec" ] || [ -z "$prefix_part" ]; then
    echo "[pin-friction] --entry must be \"<date>|<desc-prefix>\"" >&2
    return 2
  fi
  if [ ! -f "$FRICTION_LOG" ]; then
    echo "[pin-friction] friction-log not found at $FRICTION_LOG" >&2
    return 1
  fi

  # Edit markdown + JSON in one python pass so the match logic is shared.
  python3 - "$FRICTION_LOG" "$FRICTION_CLASSIFIED" "$date_part" "$prefix_part" <<'PYEOF'
import json, re, sys
md_path, json_path, date, prefix = sys.argv[1:5]

with open(md_path) as f:
    text = f.read()
parts = re.split(r'(?=^#{2,3} )', text, flags=re.MULTILINE)
matched_md = False
new_parts = []
for p in parts:
    head_match = re.match(r'^(#{2,3})\s+(\S+)\s+[—-]\s+(.+?)\n', p)
    if head_match and head_match.group(2) == date and head_match.group(3).startswith(prefix):
        if re.search(r'^\s*-\s+\*\*Pinned:\*\*\s+true\b', p, re.MULTILINE | re.IGNORECASE):
            new_parts.append(p)
            matched_md = True
            continue
        lines = p.split('\n', 1)
        heading = lines[0]
        rest = lines[1] if len(lines) > 1 else ''
        new_parts.append(heading + '\n- **Pinned:** true\n' + rest)
        matched_md = True
    else:
        new_parts.append(p)
if matched_md:
    with open(md_path, 'w') as f:
        f.write(''.join(new_parts))

matched_json = False
if json_path and __import__('os').path.exists(json_path):
    with open(json_path) as f:
        data = json.load(f)
    for entry in data.get('entries', []):
        if entry.get('date') == date and entry.get('description', '').startswith(prefix):
            if entry.get('pinned') is not True:
                entry['pinned'] = True
            matched_json = True
    if matched_json:
        with open(json_path, 'w') as f:
            json.dump(data, f, separators=(',', ':'))

if not matched_md and not matched_json:
    print(f"[pin-friction] no entry matched date={date} prefix={prefix!r}", file=sys.stderr)
    sys.exit(1)
if not matched_md:
    print(f"[pin-friction] WARN: JSON updated but no markdown entry matched date={date} prefix={prefix!r}", file=sys.stderr)
if not matched_json:
    print(f"[pin-friction] WARN: markdown updated but no JSON entry matched date={date} prefix={prefix!r}", file=sys.stderr)
PYEOF
}

# ── Subcommand: archive-friction-entries ─────────────────────────────
# Move matched friction-log entries to per-ISO-week archive files. Pure
# mechanics — does NOT prompt or propose; callers (harvest-friction,
# bootstrap-harvest) decide WHICH entries to archive.
#
# Args:
#   --entry "<YYYY-MM-DD>|<description-prefix>"  (repeatable)
#
# Or read entries from stdin, one "<date>|<prefix>" per line.
#
# Updates both surfaces in lockstep:
#   1. friction-log.md — removes matched entry blocks; trailing `---` separators
#      collapsed so we don't leave double-divider artifacts
#   2. friction-log-archive/YYYY-W<ISO-week>.md — appended (created on first
#      entry for a given week). Routed per-entry by the entry's own date.
#   3. friction-classified.json — sets archived_in: "YYYY-WNN" on matched
#      entries (kept for pattern analytics; we don't delete from JSON)
#
# Idempotent: an entry already archived (archived_in set in JSON, or already
# absent from friction-log.md) is a no-op. Exit 0 = success even if some
# entries didn't match (logged to stderr). Exit non-zero only on hard errors.
#
# Pinned entries are NEVER archived even if requested. Caller's responsibility
# to filter, but we also guard here as defense-in-depth.
do_archive_friction_entries() {
  local entries=()
  local from_stdin=false
  while [ $# -gt 0 ]; do
    case "$1" in
      --entry) entries+=("$2"); shift 2 ;;
      --from-stdin) from_stdin=true; shift ;;
      *) echo "[archive-friction-entries] unknown arg: $1" >&2; return 2 ;;
    esac
  done
  # Read entries from stdin only when explicitly requested (avoids hanging
  # in non-TTY contexts like GitHub Copilot CLI's bash tool, which never closes stdin)
  if [ "$from_stdin" = "true" ]; then
    while IFS= read -r line; do
      [ -n "$line" ] && entries+=("$line")
    done
  fi
  if [ ${#entries[@]} -eq 0 ]; then
    echo "[archive-friction-entries] no entries specified (use --entry or --from-stdin)" >&2
    return 2
  fi
  if [ ! -f "$FRICTION_LOG" ]; then
    echo "[archive-friction-entries] friction-log not found at $FRICTION_LOG" >&2
    return 1
  fi
  local archive_dir="$VAULT_PATH/_shared/friction-log-archive"
  mkdir -p "$archive_dir"

  # Hand the work to python — needs heading parsing, ISO-week calc, json edit.
  # Entry specs come via argv (not stdin) because `python3 -` consumes stdin
  # for the script itself, which would silently swallow piped entries.
  python3 - "$FRICTION_LOG" "$FRICTION_CLASSIFIED" "$archive_dir" "${entries[@]}" <<'PYEOF'
import datetime, json, os, re, sys
md_path, json_path, archive_dir = sys.argv[1:4]
specs = []
for arg in sys.argv[4:]:
    if not arg or '|' not in arg:
        continue
    date, prefix = arg.split('|', 1)
    specs.append((date, prefix))

def iso_week_tag(date_str):
    y, m, d = (int(x) for x in date_str.split('-'))
    iso_year, iso_week, _ = datetime.date(y, m, d).isocalendar()
    return f"{iso_year}-W{iso_week:02d}"

with open(md_path) as f:
    text = f.read()
parts = re.split(r'(?=^#{2,3} )', text, flags=re.MULTILINE)
# parts[0] is the preamble (title + intro) before any heading; preserve.
preamble = parts[0] if parts and not re.match(r'^#{2,3} ', parts[0]) else ''
entry_parts = [p for p in parts if re.match(r'^#{2,3} ', p)]

def is_pinned(entry_text):
    return bool(re.search(r'^\s*-\s+\*\*Pinned:\*\*\s+true\b',
                          entry_text, re.MULTILINE | re.IGNORECASE))

def entry_key(p):
    m = re.match(r'^#{2,3}\s+(\S+)\s+[—-]\s+(.+?)\n', p)
    return (m.group(1), m.group(2)) if m else (None, None)

matched_indices = set()
archived_by_week = {}  # week_tag -> [entry_text]
for i, p in enumerate(entry_parts):
    date, title = entry_key(p)
    if not date:
        continue
    for spec_date, spec_prefix in specs:
        if date == spec_date and title.startswith(spec_prefix):
            if is_pinned(p):
                print(f"[archive-friction-entries] skip pinned: {date} {title[:40]!r}", file=sys.stderr)
                continue
            tag = iso_week_tag(date)
            archived_by_week.setdefault(tag, []).append(p.rstrip() + '\n')
            matched_indices.add(i)
            break

if not matched_indices:
    print("[archive-friction-entries] no entries matched (idempotent no-op)", file=sys.stderr)
else:
    # Rewrite friction-log.md without matched entries.
    kept = [p for i, p in enumerate(entry_parts) if i not in matched_indices]
    # Each entry block already contains its leading separator if any; re-stitch
    # with the original preamble. Collapse runs of `---\n---` introduced if a
    # removed entry sat between two separators in the source.
    new_text = preamble + ''.join(kept)
    new_text = re.sub(r'(?:\n---\n){2,}', '\n---\n', new_text)
    new_text = new_text.rstrip() + '\n'
    with open(md_path, 'w') as f:
        f.write(new_text)
    # Append each entry to its week's archive file.
    for week_tag, blocks in archived_by_week.items():
        archive_path = os.path.join(archive_dir, f"{week_tag}.md")
        is_new = not os.path.exists(archive_path)
        with open(archive_path, 'a') as f:
            if is_new:
                f.write(f"# Friction Archive — {week_tag}\n\n")
                f.write("Entries harvested and archived from `friction-log.md`. Searchable on demand; not read by recovery.\n\n---\n")
            for block in blocks:
                f.write('\n' + block)
                if not block.endswith('---\n'):
                    f.write('\n---\n')
    print(f"[archive-friction-entries] archived {len(matched_indices)} entries across {len(archived_by_week)} week(s)", file=sys.stderr)

# Update JSON: set archived_in on matched entries.
if os.path.exists(json_path):
    with open(json_path) as f:
        data = json.load(f)
    json_updates = 0
    for entry in data.get('entries', []):
        ed = entry.get('date', '')
        edesc = entry.get('description_prefix', entry.get('description', ''))
        for spec_date, spec_prefix in specs:
            if ed == spec_date and edesc.startswith(spec_prefix):
                if entry.get('pinned') is True:
                    continue
                if 'archived_in' in entry:
                    continue  # idempotent
                entry['archived_in'] = iso_week_tag(ed)
                json_updates += 1
                break
    if json_updates:
        with open(json_path, 'w') as f:
            json.dump(data, f, separators=(',', ':'))
        print(f"[archive-friction-entries] marked {json_updates} JSON entries with archived_in", file=sys.stderr)
PYEOF
}

# ── Subcommand: harvest-friction ──────────────────────────────────────
# Output JSON proposals for promoting/archiving friction entries.
#
# Reads FRICTION_CLASSIFIED, filters to: not pinned, not already archived,
# date within --days N window (default 30). Applies the heuristic from
# B-friction-log-lifecycle.md to propose a target per entry.
#
# Flags:
#   --days N    look back window in days (default 30)
#   --pretty    pretty-print the JSON output
#
# Output: JSON array of proposals (or empty `[]` if none).
# Each proposal: {entry_id, date, description, pattern, recurrence,
#                 action_ref, proposed_target, justification}
#
# entry_id format: "YYYY-MM-DD|<first-40-chars-of-description>"
# (matches the format consumed by archive-friction-entries --entry)
do_harvest_friction() {
  local days=30
  local pretty=false
  while [ $# -gt 0 ]; do
    case "$1" in
      --days)   days="$2"; shift 2 ;;
      --pretty) pretty=true; shift ;;
      *) echo "[harvest-friction] unknown arg: $1" >&2; return 2 ;;
    esac
  done
  if [ ! -f "$FRICTION_CLASSIFIED" ]; then
    echo "[harvest-friction] no friction-classified.json at $FRICTION_CLASSIFIED" >&2
    echo "[]"; return 0
  fi
  python3 - "$FRICTION_CLASSIFIED" "$VAULT_PATH" "$days" "$pretty" <<'PYEOF'
import datetime, json, os, sys
classified_path, vault_path, days_str, pretty_str = sys.argv[1:5]
days = int(days_str)
pretty = pretty_str == "true"
today = datetime.date.today()
cutoff = today - datetime.timedelta(days=days)

with open(classified_path) as f:
    data = json.load(f)

UNCLASSIFIED = {"needs_new_pattern", "", None}

def classify(entry):
    action_ref = entry.get('action_ref')
    recurrence = entry.get('recurrence', 1)
    entry_date_str = entry.get('date', '')
    try:
        entry_date = datetime.date.fromisoformat(entry_date_str)
    except ValueError:
        return ("archive-only", "malformed date — informational only")

    if action_ref not in UNCLASSIFIED:
        # action_ref looks like a path (vault-relative); check existence
        ref_path = os.path.join(vault_path, action_ref)
        if os.path.exists(ref_path):
            return ("archive-only", f"already promoted to {action_ref}")
        else:
            return ("task", f"action_ref={action_ref} missing — rewrite")

    if recurrence >= 2:
        return ("task", f"pattern recurring (n={recurrence}) — structural fix needed")

    age_days = (today - entry_date).days
    if age_days < 14:
        return ("task", "recent + unclassified — likely needs new pattern")

    return ("archive-only", "old + unclassified — informational only")

proposals = []
for entry in data.get('entries', []):
    if entry.get('pinned') is True:
        continue
    if 'archived_in' in entry and entry.get('archived_in'):
        continue
    entry_date_str = entry.get('date', '')
    try:
        entry_date = datetime.date.fromisoformat(entry_date_str)
    except ValueError:
        continue
    if entry_date < cutoff:
        continue

    desc = entry.get('description', '')
    desc_prefix = desc[:40]
    target, justification = classify(entry)
    proposals.append({
        "entry_id": f"{entry_date_str}|{desc_prefix}",
        "date": entry_date_str,
        "description": desc,
        "pattern": entry.get('pattern', ''),
        "recurrence": entry.get('recurrence', 1),
        "action_ref": entry.get('action_ref', ''),
        "proposed_target": target,
        "justification": justification,
    })

# Sort: tasks first (more urgent), then by date desc within each group
proposals.sort(key=lambda p: (p['proposed_target'] != 'task', p['date']), reverse=False)
proposals.sort(key=lambda p: (p['proposed_target'] != 'task', -int(p['date'].replace('-', ''))))

if pretty:
    print(json.dumps(proposals, indent=2, ensure_ascii=False))
else:
    print(json.dumps(proposals, separators=(',', ':'), ensure_ascii=False))
PYEOF
}

# ── Subcommand: promote-friction ──────────────────────────────────────
# Execute a promotion decision for a single friction entry.
#
# MVP scope: --target archive chains to archive-friction-entries.
# For task/decision/feedback targets, the script doesn't auto-scaffold —
# slug/title/body need conversation context, so Petra writes those files
# directly via the Write tool. The script then can be called with
# --target archive to clean up the raw entry.
#
# Flags:
#   --entry "<date>|<desc-prefix>"   required, identifies the source entry
#   --target <archive|task|decision|feedback>   required
#
# For non-archive targets, emits a hint with the suggested scaffold path
# and exits 0 without modifying anything. Petra then writes the file
# and re-invokes with --target archive.
do_promote_friction() {
  local entry=""
  local target=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --entry)  entry="$2"; shift 2 ;;
      --target) target="$2"; shift 2 ;;
      *) echo "[promote-friction] unknown arg: $1" >&2; return 2 ;;
    esac
  done
  if [ -z "$entry" ] || [ -z "$target" ]; then
    echo "[promote-friction] usage: promote-friction --entry '<date>|<prefix>' --target <archive|task|decision|feedback>" >&2
    return 2
  fi
  case "$target" in
    archive)
      do_archive_friction_entries --entry "$entry"
      ;;
    task|decision|feedback)
      local date_part="${entry%%|*}"
      local prefix_part="${entry#*|}"
      cat <<HINT >&2
[promote-friction] target=$target needs Petra to scaffold the file.

Source entry: $date_part — $prefix_part

Suggested next steps:
  1. Write the $target file with proper title/slug from conversation context:
HINT
      case "$target" in
        task)
          echo "       Path: \$VAULT_PATH/<ENV>/<project>/tasks/open/${date_part}-<slug>.md" >&2
          ;;
        decision)
          echo "       Path: \$VAULT_PATH/<ENV>/<project>/decisions/${date_part}-<slug>.md" >&2
          ;;
        feedback)
          echo "       Path: $COPILOT_DIR/projects/.../memory/feedback_<topic>.md" >&2
          ;;
      esac
      cat <<HINT2 >&2
  2. Add a back-link to the source friction entry.
  3. Re-invoke: forge-context.sh promote-friction --entry '$entry' --target archive
     (to remove the raw entry from friction-log.md)
HINT2
      return 0
      ;;
    *)
      echo "[promote-friction] unknown target: $target (expected archive|task|decision|feedback)" >&2
      return 2
      ;;
  esac
}

# ── Subcommand: bootstrap-harvest ────────────────────────────────────
# Non-interactive sweep that archives all unpinned/unarchived friction entries
# older than --older-than DAYS (default 30). No promotion prompts — old entries
# go straight to the per-week archive. Designed for one-shot reduction of the
# accumulated friction-log; subsequent maintenance happens via harvest-friction
# + promote-friction (Slice 3).
#
# Flags:
#   --older-than N    archive entries older than N days (default 30)
#   --dry-run         show what would be archived; don't write
#
# Output: human-readable summary line + (if --dry-run) JSON list to stdout.
do_bootstrap_harvest() {
  local days=30
  local dry_run=false
  while [ $# -gt 0 ]; do
    case "$1" in
      --older-than) days="$2"; shift 2 ;;
      --dry-run)    dry_run=true; shift ;;
      *) echo "[bootstrap-harvest] unknown arg: $1" >&2; return 2 ;;
    esac
  done
  if [ ! -f "$FRICTION_CLASSIFIED" ]; then
    echo "[bootstrap-harvest] no friction-classified.json at $FRICTION_CLASSIFIED" >&2
    return 1
  fi

  # Compute list of entry_ids to archive via python (uses ISO dates)
  local entry_ids_raw
  entry_ids_raw="$(python3 - "$FRICTION_CLASSIFIED" "$days" <<'PYEOF'
import datetime, json, sys
classified_path, days_str = sys.argv[1:3]
days = int(days_str)
cutoff = datetime.date.today() - datetime.timedelta(days=days)
with open(classified_path) as f:
    data = json.load(f)
ids = []
for entry in data.get('entries', []):
    if entry.get('pinned') is True:
        continue
    if entry.get('archived_in'):
        continue
    date_str = entry.get('date', '')
    try:
        d = datetime.date.fromisoformat(date_str)
    except ValueError:
        continue
    if d >= cutoff:
        continue
    desc = entry.get('description', '')[:80]
    ids.append(f"{date_str}|{desc}")
for i in ids:
    print(i)
PYEOF
)"

  if [ -z "$entry_ids_raw" ]; then
    echo "[bootstrap-harvest] nothing to archive (no entries older than $days days)" >&2
    return 0
  fi

  local count
  count=$(printf '%s\n' "$entry_ids_raw" | wc -l | tr -d ' ')

  if [ "$dry_run" = "true" ]; then
    echo "[bootstrap-harvest] DRY-RUN: would archive $count entries older than $days days:" >&2
    printf '%s\n' "$entry_ids_raw"
    return 0
  fi

  echo "[bootstrap-harvest] archiving $count entries older than $days days..." >&2
  # Build --entry args from the id list
  local -a entry_args=()
  while IFS= read -r line; do
    [ -n "$line" ] && entry_args+=(--entry "$line")
  done <<< "$entry_ids_raw"

  # Match the description-prefix lengths used in friction-log.md headings.
  # archive-friction-entries uses startswith match, so the 80-char prefix
  # from JSON will match the heading title's first 80 chars (or full title
  # if shorter). This relies on the JSON description being a verbatim copy
  # of the markdown heading title — see do_append_friction.
  do_archive_friction_entries "${entry_args[@]}"
}

# ── Subcommand: audit-prose-rules ──────────────────────────────────────
# Scans for prose patterns that smell script-replaceable (MUST/Never/Remember/
# always/REQUIRED). Cross-references friction-log for recurrence signal.
# Fingerprint cache dedups across runs.
#
# Flags:
#   --json     output JSON instead of human report
#   --since DATE  accepted but currently unused (best-effort placeholder)
#
# Env overrides (for tests):
#   FORGE_AUDIT_SCAN_ROOT  (default: forge installed paths)
#   FORGE_AUDIT_CACHE      (default: ~/.cache/forge/audit-fingerprints.json)
do_audit_prose_rules() {
  local json_mode=false
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) json_mode=true; shift ;;
      --since) shift 2 ;;
      *) shift ;;
    esac
  done

  local scan_root="${FORGE_AUDIT_SCAN_ROOT:-$COPILOT_DIR/skills/forge}"
  local cache="${FORGE_AUDIT_CACHE:-$HOME_DIR/.cache/forge/audit-fingerprints.json}"
  mkdir -p "$(dirname "$cache")"
  [ -f "$cache" ] || echo '{"fingerprints":[]}' > "$cache"

  local pattern_regex='\b(MUST|REQUIRED|Never|Always|always|never|Remember|REMEMBER)\b'

  local findings_raw
  findings_raw=$(grep -rEn "$pattern_regex" "$scan_root" \
    --include='*.md' --include='*.sh' 2>/dev/null || true)

  local new_findings=""
  local all_fps=""
  if [ -n "$findings_raw" ]; then
    while IFS= read -r line; do
      local fp
      fp=$(printf '%s' "$line" | shasum -a 1 2>/dev/null | awk '{print $1}')
      [ -z "$fp" ] && fp=$(printf '%s' "$line" | shasum | awk '{print $1}')
      all_fps="$all_fps $fp"
      if ! jq -e --arg f "$fp" '.fingerprints | index($f)' "$cache" > /dev/null 2>&1; then
        new_findings="$new_findings$line"$'\n'
      fi
    done <<< "$findings_raw"
  fi

  # Regenerate cache from the CURRENT scan, not by union with previous.
  # If a finding's prose is later edited or removed, its fingerprint drops out
  # and a re-introduction will re-fire as a new finding — intentional.
  local tmp_cache
  tmp_cache=$(mktemp)
  if [ -n "$all_fps" ]; then
    printf '%s\n' "$all_fps" | tr ' ' '\n' | grep -v '^$' | jq -R . | jq -s '{fingerprints: .}' > "$tmp_cache"
  else
    echo '{"fingerprints":[]}' > "$tmp_cache"
  fi
  mv "$tmp_cache" "$cache"

  if [ "$json_mode" = "true" ]; then
    if [ -n "$new_findings" ]; then
      # NOTE: macOS `head -c -1` is unsupported (BSD head). Use sed to strip trailing newline.
      printf '%s' "$new_findings" | sed -e '$ {/^$/d;}' | jq -Rs 'split("\n") | map(select(length > 0)) | map(split(":") | {file: .[0], line: .[1], match: (.[2:] | join(":"))}) | {findings: .}'
    else
      echo '{"findings":[]}'
    fi
  else
    if [ -z "$new_findings" ]; then
      echo "[audit] no new findings (0 new since last run)"
    else
      local count
      # `grep -c .` returns 1 on zero matches AND prints "0". Combined with `|| echo 0`
      # under set -e, that produced "0\n0". Use wc -l on non-empty input directly.
      count=$(printf '%s\n' "$new_findings" | sed -e '$ {/^$/d;}' | grep -c . 2>/dev/null || true)
      [ -z "$count" ] && count=0
      echo "[audit] $count new finding(s):"
      # Reformat each grep line "file:lineno:content" to "<KEYWORD> <file>:<lineno>: <content>"
      # so callers can pattern-match on "<KEYWORD>.*<filename>" without caring about path prefixes.
      local line file_part lineno content first_match
      while IFS= read -r line; do
        [ -z "$line" ] && continue
        file_part=$(printf '%s' "$line" | awk -F: '{print $1}')
        lineno=$(printf '%s' "$line" | awk -F: '{print $2}')
        content=$(printf '%s' "$line" | cut -d: -f3-)
        first_match=$(printf '%s' "$content" | grep -oE "$pattern_regex" | head -1)
        printf '%s %s:%s: %s\n' "${first_match:-MATCH}" "$file_part" "$lineno" "$content"
      done <<< "$new_findings"
    fi
  fi
}

# ── Subcommand: skill-budgets ──────────────────────────────────────────
# Reads $FORGE_REPO/core/skill-budgets.conf (lines of "path=N"), wc -l
# each file, classifies green (≤80% of budget) / yellow (80–100%) / red
# (>100%). Default human table; --json for machine output; --quiet to
# suppress green rows. Exit 1 if any red row, else 0.
#
# Why no install-time copy of the config: budgets are intrinsically tied
# to source-repo paths, so reading from $FORGE_REPO avoids drift.
do_skill_budgets() {
  local json_mode=false quiet_mode=false
  while [ $# -gt 0 ]; do
    case "$1" in
      --json)  json_mode=true; shift ;;
      --quiet) quiet_mode=true; shift ;;
      *) shift ;;
    esac
  done

  local forge_repo
  forge_repo=$(grep '^FORGE_REPO=' "$FORGE_CONF" 2>/dev/null | cut -d= -f2- | tr -d '[:space:]' || true)
  if [ -z "$forge_repo" ]; then
    echo "[skill-budgets] FORGE_REPO not set in $FORGE_CONF" >&2
    exit 2
  fi

  local conf="$forge_repo/core/skill-budgets.conf"
  if [ ! -f "$conf" ]; then
    echo "[skill-budgets] config not found: $conf" >&2
    exit 2
  fi

  local use_color=false
  if [ "$json_mode" = "false" ] && [ -t 1 ]; then
    use_color=true
  fi
  local c_green="" c_yellow="" c_red="" c_reset=""
  if [ "$use_color" = "true" ]; then
    c_green=$'\033[32m'
    c_yellow=$'\033[33m'
    c_red=$'\033[31m'
    c_reset=$'\033[0m'
  fi

  local rows="[]"
  local any_red=false
  local any_row=false

  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%#*}"
    line="$(printf '%s' "$line" | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    [ -z "$line" ] && continue
    case "$line" in *=*) ;; *) continue ;; esac

    any_row=true
    local rel_path budget full status pct actual
    rel_path="${line%%=*}"
    budget="${line#*=}"
    rel_path="$(printf '%s' "$rel_path" | sed -e 's/[[:space:]]*$//')"
    budget="$(printf '%s' "$budget" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"

    if ! printf '%s' "$budget" | grep -qE '^[0-9]+$'; then
      status="red"; actual="0"; pct="0"
      any_red=true
      rows=$(printf '%s' "$rows" | jq --arg p "$rel_path" --arg b "$budget" '. + [{path:$p, actual:0, budget:0, pct:0, status:"red", note:"invalid budget"}]')
      continue
    fi

    full="$forge_repo/$rel_path"
    if [ ! -f "$full" ]; then
      status="red"; actual="N/A"; pct="N/A"
      any_red=true
      rows=$(printf '%s' "$rows" | jq --arg p "$rel_path" --argjson b "$budget" '. + [{path:$p, actual:null, budget:$b, pct:null, status:"red", note:"FILE NOT FOUND"}]')
      continue
    fi

    if ! actual=$(wc -l < "$full" 2>/dev/null); then
      status="red"; actual="N/A"; pct="N/A"
      any_red=true
      rows=$(printf '%s' "$rows" | jq --arg p "$rel_path" --argjson b "$budget" '. + [{path:$p, actual:null, budget:$b, pct:null, status:"red", note:"READ ERROR"}]')
      continue
    fi
    actual=$(printf '%s' "$actual" | tr -d '[:space:]')

    if [ "$budget" -le 0 ]; then
      pct=0
    else
      pct=$(( actual * 100 / budget ))
    fi

    if [ "$pct" -le 80 ]; then
      status="green"
    elif [ "$pct" -le 100 ]; then
      status="yellow"
    else
      status="red"
      any_red=true
    fi

    rows=$(printf '%s' "$rows" | jq --arg p "$rel_path" --argjson a "$actual" --argjson b "$budget" --argjson pc "$pct" --arg s "$status" '. + [{path:$p, actual:$a, budget:$b, pct:$pc, status:$s}]')
  done < "$conf"

  if [ "$any_row" = "false" ]; then
    if [ "$json_mode" = "true" ]; then
      echo "[]"
    else
      echo "[skill-budgets] no budgets configured in $conf"
    fi
    exit 0
  fi

  if [ "$json_mode" = "true" ]; then
    printf '%s\n' "$rows" | jq .
  else
    # In quiet mode, only print header if at least one non-green row exists.
    # Without this, --quiet on an all-green run prints just the header — noise
    # for pre-commit / pipe consumers that expect empty stdout on success.
    if [ "$quiet_mode" = "false" ] || printf '%s' "$rows" | jq -e 'any(.[]; .status != "green")' >/dev/null 2>&1; then
      printf '%-7s %-70s %-12s %s\n' "STATUS" "PATH" "ACTUAL/BUDGET" "PCT"
    fi
    printf '%s\n' "$rows" | jq -r '.[] | [.status, .path, (.actual|tostring), (.budget|tostring), (.pct|tostring), (.note // "")] | @tsv' | \
    while IFS=$'\t' read -r st path actual_v budget_v pct_v note; do
      if [ "$quiet_mode" = "true" ] && [ "$st" = "green" ]; then
        continue
      fi
      local color="" label
      case "$st" in
        green)  color="$c_green";  label="GREEN " ;;
        yellow) color="$c_yellow"; label="YELLOW" ;;
        red)    color="$c_red";    label="RED   " ;;
      esac
      local pct_str="${pct_v}%"
      [ "$pct_v" = "null" ] && pct_str="N/A"
      local count_str="${actual_v}/${budget_v}"
      [ "$actual_v" = "null" ] && count_str="N/A/${budget_v}"
      if [ -n "$note" ]; then
        printf '%s%s%s %-70s %-12s %-6s %s\n' "$color" "$label" "$c_reset" "$path" "$count_str" "$pct_str" "($note)"
      else
        printf '%s%s%s %-70s %-12s %s\n' "$color" "$label" "$c_reset" "$path" "$count_str" "$pct_str"
      fi
    done
  fi

  if [ "$any_red" = "true" ]; then
    exit 1
  fi
}

# ── Subcommand: framework-budget ───────────────────────────────────────
# Reads $FORGE_REPO/core/framework-budget.conf (lines of "<category>|<label>|
# <source-type>|<source-spec>"), measures bytes for each component (file = wc
# -c on path; script-out = run command and wc -c the stdout), groups by
# category, computes totals, identifies top 3 hot spots. Default human table
# with subtotals; --json for machine output; --quiet for one-line summary.
#
# Token estimation heuristic: bytes / 4 (~0.25 tokens per byte). Not BPE-
# precise; close enough for sorting and hot-spot identification.
#
# Missing-source handling: components whose source path doesn't exist or
# whose script invocation fails report 0 bytes and continue (no crash).
#
# Why config-driven: the component list evolves as Forge changes; editing
# the config is lighter than patching the script. Follows skill-budgets
# precedent.
do_framework_budget() {
  local json_mode=false quiet_mode=false
  while [ $# -gt 0 ]; do
    case "$1" in
      --json)  json_mode=true; shift ;;
      --quiet) quiet_mode=true; shift ;;
      --help|-h)
        cat <<'EOF'
forge-context.sh framework-budget — measure framework entry tax

Reports per-component byte/token cost of what every Forge session pays
before any project work begins. Components are defined in
$FORGE_REPO/core/framework-budget.conf.

Usage:
  forge-context.sh framework-budget          Human-readable table (default)
  forge-context.sh framework-budget --json   Machine-readable JSON
  forge-context.sh framework-budget --quiet  One-line summary
  forge-context.sh framework-budget --help   This help
EOF
        return 0 ;;
      *) shift ;;
    esac
  done

  local forge_repo
  forge_repo=$(grep '^FORGE_REPO=' "$FORGE_CONF" 2>/dev/null | cut -d= -f2- | tr -d '[:space:]' || true)
  if [ -z "$forge_repo" ]; then
    echo "[framework-budget] FORGE_REPO not set in $FORGE_CONF" >&2
    exit 2
  fi

  local conf="$forge_repo/core/framework-budget.conf"
  if [ ! -f "$conf" ]; then
    echo "[framework-budget] config not found: $conf" >&2
    exit 2
  fi

  # Expand $HOME / $VAULT_PATH / $FORGE_REPO / $HOME_DIR in source specs.
  # These are the only allowed expansion vars; everything else is literal.
  local home_dir="${HOME_DIR:-$HOME}"
  local vault_path
  vault_path=$(grep '^VAULT_PATH=' "$FORGE_CONF" 2>/dev/null | cut -d= -f2- | tr -d '[:space:]' || true)

  local rows="[]"

  while IFS= read -r line || [ -n "$line" ]; do
    # Strip comments and trim whitespace.
    line="${line%%#*}"
    line="$(printf '%s' "$line" | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    [ -z "$line" ] && continue
    case "$line" in *\|*\|*\|*) ;; *) continue ;; esac

    local category label source_type source_spec
    category="${line%%|*}"; line="${line#*|}"
    label="${line%%|*}"; line="${line#*|}"
    source_type="${line%%|*}"; source_spec="${line#*|}"

    # Expand allowed vars. Use plain sed substitution rather than eval to
    # avoid arbitrary-code-execution risk from config contents.
    local expanded="$source_spec"
    expanded="${expanded//\$HOME/$HOME}"
    expanded="${expanded//\$HOME_DIR/$home_dir}"
    expanded="${expanded//\$VAULT_PATH/$vault_path}"
    expanded="${expanded//\$FORGE_REPO/$forge_repo}"

    local bytes=0
    case "$source_type" in
      file)
        if [ -f "$expanded" ]; then
          bytes=$(wc -c < "$expanded" 2>/dev/null | tr -d '[:space:]' || echo 0)
        fi
        ;;
      script-out)
        # source_spec is "<command> <args...>". Run via bash -c, capture stdout
        # bytes only (discard stderr to keep noise out of the count).
        if command -v bash >/dev/null 2>&1; then
          # shellcheck disable=SC2086
          bytes=$(bash -c "$expanded" 2>/dev/null | wc -c | tr -d '[:space:]' || echo 0)
        fi
        ;;
      *)
        bytes=0
        ;;
    esac

    [ -z "$bytes" ] && bytes=0

    rows=$(printf '%s' "$rows" | jq \
      --arg cat "$category" \
      --arg lab "$label" \
      --arg src "$source_type" \
      --argjson b "$bytes" \
      '. + [{category:$cat, label:$lab, source_type:$src, bytes:$b, kb:($b/1024|floor), est_tokens:($b/4|floor)}]')
  done < "$conf"

  # Aggregate by category.
  local cats
  cats=$(printf '%s' "$rows" | jq '[group_by(.category)[] | {category:.[0].category, bytes:(map(.bytes)|add), kb:((map(.bytes)|add)/1024|floor), est_tokens:((map(.bytes)|add)/4|floor), count:length}]')

  # Total.
  local total
  total=$(printf '%s' "$rows" | jq '{bytes:(map(.bytes)|add), kb:((map(.bytes)|add)/1024|floor), est_tokens:((map(.bytes)|add)/4|floor)}')

  # Top 3 hot spots (by bytes, descending).
  local top
  top=$(printf '%s' "$rows" | jq '[sort_by(-.bytes) | .[0:3] | .[] | {label, kb, bytes}]')

  if [ "$json_mode" = "true" ]; then
    jq -n --argjson c "$rows" --argjson ag "$cats" --argjson t "$total" --argjson hs "$top" \
      '{components: $c, categories: $ag, total: $t, top_hot_spots: $hs}'
    return 0
  fi

  if [ "$quiet_mode" = "true" ]; then
    local total_kb total_tok total_count
    total_kb=$(printf '%s' "$total" | jq -r '.kb')
    total_tok=$(printf '%s' "$total" | jq -r '.est_tokens')
    total_count=$(printf '%s' "$rows" | jq 'length')
    local cat_count
    cat_count=$(printf '%s' "$cats" | jq 'length')
    echo "Framework entry tax: ${total_kb} KB, ~${total_tok} tokens (${total_count} components across ${cat_count} categories)"
    return 0
  fi

  # Human mode: grouped table.
  echo "Framework entry tax — token-footprint audit"
  echo "============================================"
  echo ""

  local cat_list
  cat_list=$(printf '%s' "$cats" | jq -r '.[].category')
  for c in $cat_list; do
    local cat_count cat_kb cat_tok
    cat_count=$(printf '%s' "$cats" | jq -r --arg c "$c" '.[] | select(.category == $c) | .count')
    cat_kb=$(printf '%s' "$cats" | jq -r --arg c "$c" '.[] | select(.category == $c) | .kb')
    cat_tok=$(printf '%s' "$cats" | jq -r --arg c "$c" '.[] | select(.category == $c) | .est_tokens')
    printf '%s (%s component%s):\n' "$c" "$cat_count" "$([ "$cat_count" -eq 1 ] && echo "" || echo "s")"
    printf '%s' "$rows" | jq -r --arg c "$c" '.[] | select(.category == $c) | "  \(.label)|\(.kb)|\(.est_tokens)"' | \
      while IFS='|' read -r lab kb tok; do
        printf '  %-44s %6s KB  ~%6s tok\n' "$lab" "$kb" "$tok"
      done
    printf '  %-44s %6s KB  ~%6s tok\n' " " "──────" "─────────"
    printf '  %-44s %6s KB  ~%6s tok\n' " " "$cat_kb" "$cat_tok"
    echo ""
  done

  echo "═══════════════════════════════════════════════════════════════════════════"
  local t_kb t_tok
  t_kb=$(printf '%s' "$total" | jq -r '.kb')
  t_tok=$(printf '%s' "$total" | jq -r '.est_tokens')
  printf 'TOTAL: %s KB  ~%s tokens framework entry tax\n' "$t_kb" "$t_tok"
  echo "═══════════════════════════════════════════════════════════════════════════"
  echo ""
  echo "Top 3 hot spots:"
  printf '%s' "$top" | jq -r '.[] | "\(.label)|\(.kb)"' | nl -w2 -s'. ' | \
    while IFS='|' read -r prefix_label kb; do
      printf '  %s %6s KB\n' "$prefix_label" "$kb"
    done
}

# ── Subcommand: bootstrap-classify ──────────────────────────────────────
# One-shot. Reads existing friction-log.md, runs keyword-heuristic
# classification, writes friction-classified.json. Used to retro-fit the
# friction-meta-framework onto historical entries that pre-date append-friction.
do_bootstrap_classify() {
  if [ ! -f "$FRICTION_LOG" ]; then
    echo "[bootstrap-classify] no friction-log at $FRICTION_LOG; nothing to do"
    echo '{"entries":[]}' > "$FRICTION_CLASSIFIED"
    return 0
  fi

  # Parse: each entry starts with ## or ### YYYY-MM-DD — description.
  # Historical hand-written entries use ##; future append-friction entries use ###. Accept both.
  local entries_json="[]"
  local current_date="" current_desc="" current_body=""

  process_entry() {
    [ -z "$current_date" ] && return
    [ -z "$current_desc" ] && return
    local combined="$current_desc $current_body"
    local pattern="needs_new_pattern"
    # Heuristics (case-insensitive)
    if echo "$combined" | grep -qiE 'permission prompt|allowlist|approval prompt'; then
      pattern="allowlist-patch"
    elif echo "$combined" | grep -qiE 'hook (fired|misfire|wrongly)|nag (fired|during entry)'; then
      pattern="marker-state-guard"
    elif echo "$combined" | grep -qiE 'header|format drift|verbatim|reproduce'; then
      pattern="hook-injection"
    elif echo "$combined" | grep -qiE 'compound command|heredoc|wrapper|subcommand'; then
      pattern="wrapper-subcommand"
    elif echo "$combined" | grep -qiE 'template|frontmatter|structured (text|format)'; then
      pattern="template-slot"
    fi
    entries_json=$(echo "$entries_json" | jq \
      --arg d "$current_date" \
      --arg desc "$current_desc" \
      --arg p "$pattern" \
      '. += [{date: $d, description: $desc, pattern: $p, recurrence: 1, action_ref: "needs_new_pattern", validation_failed: false, original_pattern: $p}]')
  }

  local line
  while IFS= read -r line; do
    # Accept em-dash (—) OR ASCII hyphen (-) as separator: append-friction emits em-dash,
    # but historical hand-written entries often use a plain hyphen.
    if [[ "$line" =~ ^###?[[:space:]]+([0-9]{4}-[0-9]{2}-[0-9]{2})[[:space:]]+[—-][[:space:]]+(.+)$ ]]; then
      process_entry
      current_date="${BASH_REMATCH[1]}"
      current_desc="${BASH_REMATCH[2]}"
      current_body=""
    else
      current_body="$current_body $line"
    fi
  done < "$FRICTION_LOG"
  process_entry

  echo "$entries_json" | jq '{entries: .}' > "$FRICTION_CLASSIFIED"
  local count
  count=$(echo "$entries_json" | jq 'length')
  echo "[bootstrap-classify] classified $count entries → $FRICTION_CLASSIFIED"
}

# ── Subcommand: learn-wind-down (slice 3 — personal phrase learning) ──
# Append a user-confirmed wind-down phrase to the personal vault list at
# ${VAULT_PATH}/_shared/wind-down-phrases.json. Normalizes the phrase
# (lowercase, trim, collapse internal whitespace) before dedup so different
# castings of the same phrase don't get stored as separate entries.
#
# File format: {"phrases": ["phrase1", "phrase2", ...]}
#
# Behavior:
#   - File missing → initialize with empty array, then append
#   - Phrase already present (after normalization) → no-op, exit 0
#   - jq not available → fall back to plain-text append in a sibling
#     `.txt` file so we don't silently drop the learning signal
#
# Usage: forge-context.sh learn-wind-down "<phrase>"
do_learn_wind_down() {
  local phrase="${1:-}"
  if [ -z "$phrase" ]; then
    echo "[forge-context] learn-wind-down requires <phrase> arg" >&2
    exit 1
  fi

  local file="$VAULT_PATH/_shared/wind-down-phrases.json"
  mkdir -p "$(dirname "$file")"

  # Normalize: lowercase, trim, collapse internal whitespace
  local normalized
  normalized=$(printf '%s' "$phrase" | tr '[:upper:]' '[:lower:]' | awk '{$1=$1; print}')
  if [ -z "$normalized" ]; then
    echo "[forge-context] learn-wind-down: phrase empty after normalization" >&2
    exit 1
  fi

  # jq fallback — plain-text append, marked for later migration
  if ! command -v jq >/dev/null 2>&1; then
    local txt_fallback="$VAULT_PATH/_shared/wind-down-phrases.txt"
    if ! grep -Fxq "$normalized" "$txt_fallback" 2>/dev/null; then
      printf '%s\n' "$normalized" >> "$txt_fallback"
      echo "Logged '$normalized' to $txt_fallback (jq missing — JSON store skipped)"
    else
      echo "Already in list: '$normalized'"
    fi
    return 0
  fi

  if [ ! -f "$file" ]; then
    printf '{"phrases": []}\n' > "$file"
  fi

  if jq -e --arg p "$normalized" '.phrases | index($p) != null' "$file" >/dev/null 2>&1; then
    echo "Already in list: '$normalized'"
    return 0
  fi

  local tmp
  tmp=$(mktemp)
  if jq --arg p "$normalized" '.phrases += [$p]' "$file" > "$tmp"; then
    mv "$tmp" "$file"
    echo "Logged '$normalized' to $file"
  else
    rm -f "$tmp"
    echo "[forge-context] learn-wind-down: jq update failed" >&2
    exit 1
  fi
}

# ── Subcommand: wind-down-list (slice 3 — discoverability) ────────────
# Print the user's personal wind-down phrases, one per line. Silent-ok when
# the file doesn't exist yet (returns 0, no output) so callers can pipe it
# without conditionals.
do_wind_down_list() {
  local file="$VAULT_PATH/_shared/wind-down-phrases.json"
  [ -f "$file" ] || return 0
  if ! command -v jq >/dev/null 2>&1; then
    cat "$file"
    return 0
  fi
  jq -r '.phrases[]?' "$file"
}

# ── Subcommand: next-meeting ──────────────────────────────────────────
# Print the next non-declined calendar meeting starting within $MEETING_WINDOW_MIN
# minutes (loaded from forge.conf at startup, default 30).
#
# Output: a single line `HH:MM|title|minutes_until`, or no output when nothing
# is imminent / calendar disabled / provider unconfigured. Fetch failures
# return non-zero so they cannot be mistaken for an empty calendar. Petra chains this with
# `wrap-up-state` at wrap-up moments so she paces against both EOD and any
# imminent meeting interruption.
#
# Delegates to forge-calendar.sh next-meeting which owns the gws call.
do_next_meeting() {
  local calendar_sh="$COPILOT_DIR/scripts/forge-calendar.sh"
  if [ ! -x "$calendar_sh" ]; then
    echo "[forge-context] calendar script not found at $calendar_sh" >&2
    return 1
  fi
  "$calendar_sh" next-meeting "$MEETING_WINDOW_MIN"
}

# ── Subcommand: substrate-check ───────────────────────────────────────
# Report Copilot CLI's native /fleet availability, independently of tmux.
# This verifies the executable on PATH, not a live parallel dispatch.
do_substrate_check() {
  if command -v copilot >/dev/null 2>&1; then
    echo "Copilot parallelism: available via /fleet (tmux not required; tmux-pane teams not implied)"
  else
    echo "Copilot parallelism: unverified — copilot executable not on PATH; check the CLI launch before parallel dispatch"
  fi
}

# ── Subcommand: checkout-state ────────────────────────────────────────
# Verify the checkpoint's checkout without requiring a separate git -C
# approval for each read-only query at Forge entry.
do_checkout_state() {
  local checkout="${1:-}" root branch changes
  if [ -z "$checkout" ] || [ ! -d "$checkout" ]; then
    echo "[checkout-state] expected an existing checkout directory" >&2
    return 2
  fi
  if ! root="$(git -C "$checkout" rev-parse --show-toplevel)"; then
    echo "[checkout-state] cannot resolve git root: $checkout" >&2
    return 1
  fi
  branch="$(git -C "$checkout" branch --show-current)"
  if [ -z "$branch" ]; then
    branch="detached at $(git -C "$checkout" rev-parse --short HEAD)"
  fi
  changes="$(git -C "$checkout" status --short)"
  printf 'Checkout: %s\nBranch: %s\n' "$root" "$branch"
  if [ -z "$changes" ]; then
    echo "Git state: clean"
  else
    printf 'Git state: uncommitted changes\n%s\n' "$changes"
  fi
  printf 'Recent commits:\n%s\n' "$(git -C "$checkout" --no-pager log --oneline -10 2>/dev/null)"
}

# ── Subcommand: vault-state ───────────────────────────────────────────
# One read-only call for the entry ceremony's vault facts, so the Keeper needs
# no raw git -C / find / grep / wc shell calls (each prompts for approval).
do_vault_state() {
  local vault="${VAULT_PATH:-}" project vdir friction
  if [ -z "$vault" ] || [ ! -d "$vault" ]; then
    echo "[vault-state] VAULT_PATH not set or missing" >&2
    return 2
  fi
  project="$(extract_marker_project)"
  if [ -z "$project" ] || ! vdir="$(get_vault_dir "$project")"; then
    echo "[vault-state] no active project resolvable from marker" >&2
    return 1
  fi
  printf 'Project dir: %s\n' "$vdir"
  printf 'Vault git: %s\n' "$(git -C "$vault" status --short --branch 2>&1 | head -1)"
  printf 'Vault uncommitted: %s\n' "$(git -C "$vault" status --short 2>/dev/null | wc -l | tr -d ' ')"
  printf 'Last vault commit: %s\n' "$(git -C "$vault" --no-pager log -1 --format='%cI %s' 2>/dev/null)"
  printf 'Decisions: %s\n' "$(find "$vdir/decisions" -maxdepth 1 -type f -name '*.md' 2>/dev/null | wc -l | tr -d ' ')"
  printf 'Open tasks: %s\n' "$(find "$vdir/tasks/open" -type f -name '*.md' 2>/dev/null | wc -l | tr -d ' ')"
  friction="$vault/_shared/friction-log.md"
  if [ -f "$friction" ]; then
    printf 'Friction entries: %s\n' "$(grep -c '^### ' "$friction" || true)"
    printf 'Recent friction headlines:\n%s\n' "$(grep '^### ' "$friction" | tail -5 | cut -c1-140)"
  else
    echo "Friction entries: log missing"
  fi
}

# ── Subcommand: list-projects ──────────────────────────────────────────
# Entry-picker list: "ENV/project<TAB>YYYY-MM-DD" per real project, grouped by
# env (alphabetical), most recent activity first within each env. Activity =
# newer of checkpoint frontmatter date and last vault commit touching the dir.
# Skips underscore-prefixed dirs and *-template dirs; requires INDEX.md or a checkpoint.
do_list_projects() {
  local vault="${VAULT_PATH:-}" env_dir env proj_dir name fm_date git_date act
  if [ -z "$vault" ] || [ ! -d "$vault" ]; then
    echo "[list-projects] VAULT_PATH not set or missing" >&2
    return 2
  fi
  for env_dir in "$vault"/*/; do
    env="$(basename "$env_dir")"
    case "$env" in _*) continue ;; esac
    for proj_dir in "$env_dir"*/; do
      [ -d "$proj_dir" ] || continue
      name="$(basename "$proj_dir")"
      case "$name" in _*|*-template) continue ;; esac
      [ -f "$proj_dir/INDEX.md" ] || [ -f "$proj_dir/current-checkpoint.md" ] || continue
      fm_date="$(sed -n 's/^date: *\([0-9-]*\).*/\1/p' "$proj_dir/current-checkpoint.md" 2>/dev/null | head -1 || true)"
      git_date="$(git -C "$proj_dir" log -1 --format=%cs -- . 2>/dev/null || true)"
      act="$(printf '%s\n%s\n' "$fm_date" "$git_date" | sort | tail -1)"
      printf '%s\t%s\t%s\n' "$env" "${act:-0000-00-00}" "$name"
    done
  done | sort -t$'\t' -k1,1 -k2,2r -k3,3 | awk -F'\t' '{printf "%s/%s\t%s\n", $1, $3, $2}'
}

# ── Subcommand: review-sync ────────────────────────────────────────────
# Scan tasks/reviews/ for PR-numbered review docs, query gh for each PR's
# state, and emit one line per doc whose PR is merged or closed-unmerged
# (i.e. ripe for the /promote-from-review cleanup flow).
#
# Output format (one line per merged/closed review doc):
#   ~ #<num> <title-prefix>: <state> — review doc cleanup queued
# where the leading `~` distinguishes reviewed-PR rows from own-PR rows
# in the entry-summary PR Sync block. Silent on open PRs (still active —
# review doc legitimately in place). Silent when no review docs exist.
#
# Args:
#   (default)   — scan the ACTIVE project only (resolved from forge-active marker)
#   --backfill  — scan every {ENV}/{PROJECT}/tasks/reviews/ under VAULT_PATH
#
# PR-number extraction: regex over filename + first 20 lines of each doc,
# dedup. Pattern: `pr-(\d+)` OR `#(\d+)` (capped at 4-6 digits to avoid
# matching anchors).
#
# Cross-host: per-project. Each project's git remote determines (host,
# owner/repo) for the gh call. Matches the existing PR sync pattern.
#
# Cost: one `gh pr view` per (doc, PR), typically ≤5 docs per project.
# Each call ~200ms. Acceptable for entry-time invocation.
do_review_sync() {
  local mode="${1:-active}"
  local scan_dirs=()

  case "$mode" in
    --backfill|backfill)
      # All projects: walk every {ENV}/{PROJECT}/tasks/reviews
      local env_dir env_name proj_dir
      for env_dir in "$VAULT_PATH"/*/; do
        [ -d "$env_dir" ] || continue
        env_name="$(basename "$env_dir")"
        case "$env_name" in _*) continue ;; esac
        for proj_dir in "$env_dir"*/; do
          [ -d "$proj_dir" ] || continue
          [ -d "${proj_dir%/}/tasks/reviews" ] || continue
          scan_dirs+=("${proj_dir%/}")
        done
      done
      ;;
    active|"")
      # Active project only — resolve via marker
      [ -f "$MARKER" ] || return 0
      local project; project="$(extract_marker_project)" || return 0
      [ -n "$project" ] || return 0
      local proj_dir; proj_dir="$(get_vault_dir "$project")"
      [ -d "$proj_dir/tasks/reviews" ] || return 0
      scan_dirs+=("$proj_dir")
      ;;
    *)
      echo "[review-sync] unknown mode: $mode (try: active | --backfill)" >&2
      return 2
      ;;
  esac

  command -v gh >/dev/null 2>&1 || return 0

  local scan_dir reviews_dir
  for scan_dir in "${scan_dirs[@]}"; do
    reviews_dir="$scan_dir/tasks/reviews"

    # Resolve project's git remote → (host, repo) for gh calls
    local project_dir_for_git project_name
    project_name="$(basename "$scan_dir")"
    project_dir_for_git="$(get_project_dir "$project_name")" || return 1
    [ -d "$project_dir_for_git/.git" ] || continue

    local remote host repo
    remote="$(git -C "$project_dir_for_git" remote get-url origin 2>/dev/null || true)"
    [ -n "$remote" ] || continue
    host="$(echo "$remote" | sed -nE 's#^(https?://|git@)([^/:]+)[/:].*#\2#p')"
    [ -z "$host" ] && host="github.com"
    repo="$(echo "$remote" | sed "s|.*${host}[:/]||;s|\.git$||")"

    # Walk review docs, extract PR numbers, dedup
    local f
    for f in "$reviews_dir"/*.md; do
      [ -f "$f" ] || continue
      # Filename + first 20 lines content
      local extracted
      extracted=$(
        {
          basename "$f"
          head -n 20 "$f" 2>/dev/null
        } |
          grep -oE 'pr-[0-9]{3,6}|#[0-9]{3,6}' |
          sed -E 's/^(pr-|#)//' |
          sort -un
      )
      [ -n "$extracted" ] || continue

      local pr_num
      while IFS= read -r pr_num; do
        [ -n "$pr_num" ] || continue
        # Query gh — state + title; silent on failure
        local pr_json state title
        pr_json="$(GH_HOST="$host" gh pr view "$pr_num" --repo "$repo" \
                    --json state,title 2>/dev/null || true)"
        [ -n "$pr_json" ] || continue
        state="$(echo "$pr_json" | jq -r '.state // empty' 2>/dev/null)"
        title="$(echo "$pr_json" | jq -r '.title // empty' 2>/dev/null)"
        case "$state" in
          MERGED|CLOSED)
            # Truncate title to 50 chars for the row
            local short_title="${title:0:50}"
            printf '~ #%s %s: %s — review doc cleanup queued\n' \
              "$pr_num" "$short_title" "$state"
            ;;
          OPEN|*)
            # Silent — review doc legitimately still active
            ;;
        esac
      done <<< "$extracted"
    done
  done
}

# ── Subcommand: repo-gh ───────────────────────────────────────────────
# Generic gh CLI wrapper. Collapses the (cd <repo> && GH_HOST=<host> gh ...) | jq
# cartesian product into one allowlisted call shape — solves the
# permission-prompt explosion when the user's gh is a per-cwd-routing zsh
# function and the call combines cd + env-var-prefix + gh subcommand +
# post-processing pipe (the three independent variation dimensions can't
# be matched by flat allowlist entries; same pitfall class as compound-
# command substrate check, see core/references/permission-patterns.md #2).
#
# Behaviour:
#   1. Resolves repo: --repo override, else active project's mapped repo
#      via get_project_dir, else error.
#   2. Resolves GH_HOST from `git remote get-url origin` — handles
#      git@host:, https://host/, ssh://git@host/.
#   3. Runs gh via `zsh -ic "cd <repo> && GH_HOST=<host> gh <args>"` so the
#      user's zsh `gh` function fires (it auto-routes GH_TOKEN per cwd).
#   4. Optional --jq <filter> pipes gh stdout through jq.
#
# Usage:
#   forge-context.sh repo-gh [--repo <path>] [--jq <filter>] [--] <gh args...>
#
# Examples:
#   forge-context.sh repo-gh pr view 12345 --json title,state,body
#   forge-context.sh repo-gh --jq '.[] | .user.login' \
#       api repos/owner/repo/pulls/12345/comments --paginate
#   forge-context.sh repo-gh --repo /path/to/other/repo issue list
do_repo_gh() {
  local repo="" jq_filter=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo) repo="$2"; shift 2 ;;
      --jq)   jq_filter="$2"; shift 2 ;;
      --)     shift; break ;;
      -h|--help)
        cat >&2 <<'USAGE'
Usage: forge-context.sh repo-gh [--repo <path>] [--jq <filter>] [--] <gh args...>

  --repo <path>   Override repo directory (defaults to active forge project's repo)
  --jq <filter>   Pipe gh stdout through jq with this filter
  --              Stop wrapper flag parsing; remaining args go to gh verbatim
USAGE
        return 0 ;;
      *) break ;;
    esac
  done

  if [ $# -eq 0 ]; then
    echo "[repo-gh] FAIL: no gh arguments provided" >&2
    echo "Usage: forge-context.sh repo-gh [--repo <path>] [--jq <filter>] [--] <gh args...>" >&2
    return 2
  fi

  # Resolve repo: explicit --repo wins; else fall back to active project.
  if [ -z "$repo" ]; then
    if [ ! -s "$MARKER" ]; then
      echo "[repo-gh] FAIL: no active forge project (marker empty) — use --repo <path>" >&2
      return 2
    fi
    local project
    project="$(jq -r '.project // empty' "$MARKER" 2>/dev/null)"
    if [ -z "$project" ]; then
      # Legacy plain-string marker (pre-JSON migration)
      project="$(tr -d '[:space:]' < "$MARKER")"
    fi
    if [ -z "$project" ]; then
      echo "[repo-gh] FAIL: cannot read project from marker — use --repo <path>" >&2
      return 2
    fi
    repo="$(get_project_dir "$project")"
    if [ -z "$repo" ]; then
      echo "[repo-gh] FAIL: cannot resolve repo for project '$project' — use --repo <path>" >&2
      return 2
    fi
  fi

  if [ ! -d "$repo/.git" ]; then
    echo "[repo-gh] FAIL: not a git repository: $repo" >&2
    return 2
  fi

  # Resolve GH_HOST from origin URL.
  # Handles: git@host:owner/repo[.git]  AND  https://host/...  AND  ssh://git@host/...
  local origin_url gh_host
  origin_url="$(git -C "$repo" remote get-url origin 2>/dev/null)" || {
    echo "[repo-gh] FAIL: no origin remote in $repo" >&2; return 2;
  }
  gh_host="$(printf '%s' "$origin_url" \
    | sed -E 's#^git@([^:]+):.*#\1#; s#^https?://([^/]+)/.*#\1#; s#^ssh://git@([^/]+)/.*#\1#')"
  if [ -z "$gh_host" ] || [ "$gh_host" = "$origin_url" ]; then
    echo "[repo-gh] FAIL: cannot parse host from origin '$origin_url'" >&2
    return 2
  fi

  # Build shell-quoted arg string for the zsh -ic command.
  # printf '%q' is a bash builtin that produces safe shell-quoted output.
  local quoted_args="" a
  for a in "$@"; do
    quoted_args="$quoted_args $(printf '%q' "$a")"
  done

  # zsh -ic: interactive shell sources .zshrc where the user's gh function
  # is defined (see feedback_gh_account_routing_by_cwd memory). Without -i,
  # the function wouldn't be loaded and per-cwd GH_TOKEN routing would break.
  local zsh_cmd
  zsh_cmd="cd $(printf '%q' "$repo") && GH_HOST=$(printf '%q' "$gh_host") gh$quoted_args"

  if [ -n "$jq_filter" ]; then
    zsh -ic "$zsh_cmd" | jq "$jq_filter"
  else
    zsh -ic "$zsh_cmd"
  fi
}

# ── Subcommand: draft-list ────────────────────────────────────────────
# Enumerate captured draft tasks across all drafts folders for the weekly-wrap
# triage step. Output is TSV with columns: path \t project \t title.
#
# - path:    full path to the draft .md file
# - project: from frontmatter `project:` if set; else inferred from the path
#            (e.g. /vault/PERSO/forge/tasks/drafts/ → "PERSO/forge"); else "—"
# - title:   first `# ` heading or the filename (no .md) if heading absent
#
# Skips files under `_discarded/` subdirs (those are awaiting auto-purge).
# Silent when no drafts exist anywhere — `forge-weekly` Step 2 short-circuits.
#
# Slice B of [[2026-05-05-user-draft-task-capture]]. Slice A shipped the
# capture template + docs; this subcommand powers the triage step Petra
# walks the user through during the weekly ceremony.
do_draft_list() {
  [ -z "${VAULT_PATH:-}" ] && return 0
  [ -d "$VAULT_PATH" ] || return 0
  # find every `tasks/drafts` dir under VAULT_PATH; iterate the .md files in
  # each, skipping the `_discarded/` grace-period subdir.
  find "$VAULT_PATH" -type d -name drafts -path "*/tasks/drafts" -print0 2>/dev/null |
  while IFS= read -r -d '' draft_dir; do
    for f in "$draft_dir"/*.md; do
      [ -f "$f" ] || continue
      case "$f" in *"/_discarded/"*) continue ;; esac

      # Extract `project:` from frontmatter (between the first two `---` lines)
      local project title rel
      project=$(awk '
        /^---[[:space:]]*$/ { c++; if (c==2) exit; next }
        c==1 && /^project:/ {
          sub(/^project:[[:space:]]*/, "")
          sub(/[[:space:]]+$/, "")
          print; exit
        }
      ' "$f")

      # First H1 heading; fall back to filename (no .md)
      title=$(grep -m1 '^# ' "$f" 2>/dev/null | sed 's/^# //' || true)
      [ -z "$title" ] && title=$(basename "$f" .md)

      # Infer project from path when frontmatter is blank
      if [ -z "$project" ]; then
        rel="${f#$VAULT_PATH/}"
        # Match {ENV}/{PROJECT}/tasks/drafts/...  (NOT _shared/tasks/drafts/...)
        if [[ "$rel" =~ ^([^/_][^/]*)/([^/]+)/tasks/drafts/ ]]; then
          project="${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"
        fi
      fi

      printf "%s\t%s\t%s\n" "$f" "${project:-—}" "$title"
    done
  done
}

# ── Subcommand: draft-invite-line ─────────────────────────────────────
# Deterministic entry-summary line. Counts captured drafts across all
# drafts folders (reusing do_draft_list) and emits a one-line INVITE to
# triage them later via /forge-weekly. Emits NOTHING when no drafts exist.
#
# Petra renders the output VERBATIM in the Step 6 entry summary and never
# triggers triage from session start — entry is for starting work, not
# housekeeping; the invite just makes mobile-captured drafts visible so the
# user can PLAN a triage pass later in the day. Mirrors weekly-wrap-line's
# render-verbatim-or-nothing contract (no narrating the gate).
do_draft_invite_line() {
  local n
  n="$(do_draft_list | grep -c . || true)"
  n="${n:-0}"
  [ "$n" -gt 0 ] 2>/dev/null || return 0
  if [ "$n" -eq 1 ]; then
    echo "Drafts waiting: 1 captured idea pending triage — \`/forge-weekly\` when you have headspace (not now; entry is for starting work)."
  else
    echo "Drafts waiting: $n captured ideas pending triage — \`/forge-weekly\` when you have headspace (not now; entry is for starting work)."
  fi
}

# ── Tier 1 vault-write subcommands ──────────────────────────────────────
# Shared infrastructure for the six Tier 1 subcommands below
# (write-checkpoint, new-task, set-task-status, bump-backlog-header,
# add-recently-shipped, update-backlog-row). See
# `core/references/vault-write-protocol.md` for the three-tier model
# rationale: these subcommands make operational-state vault writes silent
# by ergonomics (one Bash call, no diff render) rather than by Petra
# discipline (subagent dispatch, which kept getting bypassed when inline
# Edit felt faster in-the-moment).

# Path-prefix validation: resolve TARGET and BASE to absolute paths, then
# confirm TARGET is strictly inside BASE. Uses Python for portability —
# avoids depending on coreutils `realpath` (not always present on macOS)
# and `readlink -f` (not portable across BSD/GNU).
# Returns 0 if TARGET is inside BASE; 1 otherwise. Both paths must exist
# OR TARGET's parent must exist (we'll be writing a new file there).
vault_path_inside() {
  local target="$1" base="$2"
  python3 - "$target" "$base" <<'PY' 2>/dev/null || return 1
import os, sys
target = os.path.abspath(sys.argv[1])
base = os.path.abspath(sys.argv[2])
# Walk up target until we find an existing path so resolve doesn't fail
# on not-yet-created files.
probe = target
while probe and not os.path.exists(probe):
    parent = os.path.dirname(probe)
    if parent == probe:
        break
    probe = parent
real_target_dir = os.path.realpath(probe) if probe else target
real_base = os.path.realpath(base) if os.path.exists(base) else base
# Re-attach any path tail that didn't exist
tail = os.path.relpath(target, probe) if probe else ""
real_target = os.path.join(real_target_dir, tail) if tail and tail != "." else real_target_dir
try:
    common = os.path.commonpath([real_target, real_base])
except ValueError:
    sys.exit(1)
sys.exit(0 if common == real_base else 1)
PY
}

# Resolve the active project + vault dir. Echoes "<project>|<vault_dir>"
# on stdout (pipe-delimited so callers can `cut -d'|'`). Exits 2 with the
# given prefix on stderr if no active marker or project unresolvable.
# Tier 1 subcommands all need this; centralising avoids drift.
resolve_active_project_or_die() {
  local prefix="$1"
  if [ ! -f "$MARKER" ]; then
    echo "[$prefix] FAIL: no active forge session (marker missing at $MARKER)" >&2
    exit 2
  fi
  local project vault_dir
  project="$(extract_marker_project)"
  if [ -z "$project" ]; then
    echo "[$prefix] FAIL: no active project (marker empty or __pending__)" >&2
    exit 2
  fi
  vault_dir="$(get_vault_dir "$project" 2>/dev/null)"
  if [ -z "$vault_dir" ] || [ ! -d "$vault_dir" ]; then
    echo "[$prefix] FAIL: no vault directory found for project '$project' under $VAULT_PATH" >&2
    exit 2
  fi
  echo "$project|$vault_dir"
}

# ── Subcommand: write-checkpoint (Tier 1 — full checkpoint replacement) ──
# Replaces inline Edit/Write on current-checkpoint.md. Reads body from
# stdin (heredoc), prepends frontmatter computed from current system time
# + active marker's project field. Validates target stays inside
# $VAULT_PATH. Atomic write via temp file + mv.
#
# Usage:
#   forge-context.sh write-checkpoint <<'EOF'
#   # forge Checkpoint — title here
#
#   Body content here.
#   EOF
do_write_checkpoint() {
  local resolved project vault_dir target
  resolved="$(resolve_active_project_or_die "write-checkpoint")"
  project="${resolved%%|*}"
  vault_dir="${resolved##*|}"
  target="$vault_dir/current-checkpoint.md"

  if ! vault_path_inside "$target" "$VAULT_PATH"; then
    echo "[write-checkpoint] FAIL: target '$target' is not inside VAULT_PATH '$VAULT_PATH'" >&2
    exit 2
  fi

  # Read body from stdin. If stdin is a TTY (manual misuse), bail rather than block.
  if [ -t 0 ]; then
    echo "[write-checkpoint] FAIL: body must be piped on stdin (use a heredoc)" >&2
    exit 2
  fi
  local body
  body="$(cat)"
  if [ -z "$body" ]; then
    echo "[write-checkpoint] FAIL: stdin body is empty" >&2
    exit 2
  fi

  local today now_time
  today="$(date +%Y-%m-%d)"
  now_time="$(date +%H:%M)"

  local tmp="$target.tmp.$$"
  {
    printf -- '---\n'
    printf 'date: %s\n' "$today"
    printf 'time: "%s"\n' "$now_time"
    printf 'project: %s\n' "$project"
    printf 'session: open\n'
    printf -- '---\n\n'
    printf '%s' "$body"
    # Ensure trailing newline
    case "$body" in
      *$'\n') ;;
      *) printf '\n' ;;
    esac
  } > "$tmp" || {
    rm -f "$tmp" 2>/dev/null
    echo "[write-checkpoint] FAIL: could not write temp file" >&2
    exit 2
  }
  mv "$tmp" "$target" || {
    rm -f "$tmp" 2>/dev/null
    echo "[write-checkpoint] FAIL: could not atomically rename temp file to '$target'" >&2
    exit 2
  }

  local size
  size="$(wc -c < "$target" | tr -d ' ')"
  echo "[write-checkpoint] current-checkpoint.md updated (project: $project, $size bytes)"
}

# ── Subcommand: new-task (Tier 1 — template-driven task creation) ───────
# Creates a new task file at tasks/open/<slug>.md from a template-shaped
# frontmatter + H1 + body. Body comes from stdin (optional — defaults to
# the standard `## What / Why` skeleton).
#
# Required args: --slug <date-slug> --title <prose>
# Optional args: --status <s> --effort <e> --impact <i> --priority <p>
#                --tags <comma-list>
# Refuses to overwrite an existing file (exit 2).
do_new_task() {
  local slug="" title="" status="open" effort="" impact="" priority="" tags=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --slug)     slug="$2"; shift 2 ;;
      --title)    title="$2"; shift 2 ;;
      --status)   status="$2"; shift 2 ;;
      --effort)   effort="$2"; shift 2 ;;
      --impact)   impact="$2"; shift 2 ;;
      --priority) priority="$2"; shift 2 ;;
      --tags)     tags="$2"; shift 2 ;;
      *) echo "[new-task] FAIL: unknown arg '$1'" >&2; exit 2 ;;
    esac
  done

  if [ -z "$slug" ]; then
    echo "[new-task] FAIL: --slug required" >&2; exit 2
  fi
  if [ -z "$title" ]; then
    echo "[new-task] FAIL: --title required" >&2; exit 2
  fi

  local resolved project vault_dir target
  resolved="$(resolve_active_project_or_die "new-task")"
  project="${resolved%%|*}"
  vault_dir="${resolved##*|}"
  local open_dir="$vault_dir/tasks/open"
  target="$open_dir/$slug.md"

  if ! vault_path_inside "$target" "$VAULT_PATH"; then
    echo "[new-task] FAIL: target '$target' is not inside VAULT_PATH '$VAULT_PATH'" >&2
    exit 2
  fi
  # Also require it lands under the project's tasks/open/
  if ! vault_path_inside "$target" "$open_dir"; then
    echo "[new-task] FAIL: target '$target' is not inside '$open_dir'" >&2
    exit 2
  fi

  if [ -e "$target" ]; then
    echo "[new-task] FAIL: file already exists at '$target' (refusing to overwrite)" >&2
    exit 2
  fi

  mkdir -p "$open_dir" || {
    echo "[new-task] FAIL: could not create '$open_dir'" >&2; exit 2
  }

  # Body from stdin if piped; else default template skeleton
  local body=""
  if [ ! -t 0 ]; then
    body="$(cat)"
  fi
  if [ -z "$body" ]; then
    body=$'## What / Why\n\n## Design\n\n## Plan\n\n## Progress\n\n## Resolution\n\n## Related\n'
  fi

  # Render tags as YAML list. Caller passes "tag1,tag2" → [tag1, tag2].
  local tags_yaml="[]"
  if [ -n "$tags" ]; then
    tags_yaml="["
    local first=1 t
    local IFS=','
    for t in $tags; do
      t="$(echo "$t" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
      [ -z "$t" ] && continue
      if [ "$first" -eq 1 ]; then
        tags_yaml="$tags_yaml$t"; first=0
      else
        tags_yaml="$tags_yaml, $t"
      fi
    done
    tags_yaml="$tags_yaml]"
  fi

  local today
  today="$(date +%Y-%m-%d)"

  local tmp="$target.tmp.$$"
  {
    printf -- '---\n'
    printf 'created: %s\n' "$today"
    printf 'updated: %s\n' "$today"
    printf 'project: %s\n' "$project"
    printf 'type: task\n'
    printf 'status: %s\n' "$status"
    printf 'tags: %s\n' "$tags_yaml"
    [ -n "$effort" ]   && printf 'effort: %s\n' "$effort"
    [ -n "$impact" ]   && printf 'impact: %s\n' "$impact"
    [ -n "$priority" ] && printf 'priority: %s\n' "$priority"
    printf -- '---\n\n'
    printf '# %s\n\n' "$title"
    printf '%s' "$body"
    case "$body" in
      *$'\n') ;;
      *) printf '\n' ;;
    esac
  } > "$tmp" || {
    rm -f "$tmp" 2>/dev/null
    echo "[new-task] FAIL: could not write temp file" >&2
    exit 2
  }
  mv "$tmp" "$target" || {
    rm -f "$tmp" 2>/dev/null
    echo "[new-task] FAIL: atomic rename to '$target' failed" >&2
    exit 2
  }

  local rel="${target#$VAULT_PATH/}"
  echo "[new-task] $rel created"
}

# ── Subcommand: vault-rm (guarded under-vault deletion) ─────────────────
# Deletes a path that resolves to a real location strictly UNDER VAULT_PATH.
# Routed through the (already-allowlisted) forge-context.sh entrypoint so SAFE
# vault deletions run without a permission prompt — instead of the assistant
# wasting turns on cosmetic `rm` permutations after a denial.
#
# Guards (each FAIL → exit 2): arg + VAULT_PATH required; path must exist; the
# target's canonical real path (symlinks resolved) must be strictly under the
# vault root's canonical real path and never equal to it; and the target must
# not BE or CONTAIN a `.git` repo. Resolving BOTH sides with realpath before the
# prefix check is what defeats symlink escape (a vault-internal symlink to an
# outside path resolves outside → containment rejects it).
do_vault_rm() {
  local arg="${1:-}"
  [ -z "$arg" ] && { echo "[vault-rm] FAIL: usage: vault-rm <path-under-vault>" >&2; exit 2; }
  [ -z "${VAULT_PATH:-}" ] && { echo "[vault-rm] FAIL: VAULT_PATH unset" >&2; exit 2; }
  # Usage is "<path-under-vault>": resolve a non-absolute arg relative to
  # VAULT_PATH, not the CWD (vault-rm is invoked from anywhere, usually $HOME).
  # A '..' escape here still resolves outside and is caught by the realpath
  # containment check below, so this doesn't widen what can be deleted.
  case "$arg" in
    /*) ;;
    *) arg="$VAULT_PATH/$arg" ;;
  esac
  [ -e "$arg" ] || { echo "[vault-rm] FAIL: path does not exist: $arg" >&2; exit 2; }
  local target vroot
  target="$(realpath "$arg" 2>/dev/null)" || { echo "[vault-rm] FAIL: cannot resolve target" >&2; exit 2; }
  vroot="$(realpath "$VAULT_PATH" 2>/dev/null)" || { echo "[vault-rm] FAIL: cannot resolve VAULT_PATH" >&2; exit 2; }
  [ "$target" = "$vroot" ] && { echo "[vault-rm] FAIL: refusing to delete the vault root" >&2; exit 2; }
  case "$target/" in
    "$vroot"/*) ;;
    *) echo "[vault-rm] FAIL: target not under VAULT_PATH: $target" >&2; exit 2 ;;
  esac
  if [ "$(basename "$target")" = ".git" ] || [ -d "$target/.git" ] \
     || { [ -d "$target" ] && [ -n "$(find "$target" -name .git -type d -print -quit 2>/dev/null)" ]; }; then
    echo "[vault-rm] FAIL: refusing — target is/contains a .git repo" >&2; exit 2
  fi
  rm -rf -- "$target" && echo "[vault-rm] removed: ${target#$vroot/}"
}

# ── Subcommand: set-task-status (Tier 1 — frontmatter edit) ─────────────
# Updates `status:` (and refreshes `updated:`) on an existing task. If
# --add-progress is given, appends a timestamped line to the ## Progress
# section (warns if the section is missing).
#
# Searches tasks/open/<slug>.md AND tasks/resolved/<slug>.md.
# Required args: --slug <date-slug> --status <new-status>
# Optional: --add-progress <prose>
do_set_task_status() {
  local slug="" new_status="" progress=""
  local progress_set=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --slug)         slug="$2"; shift 2 ;;
      --status)       new_status="$2"; shift 2 ;;
      --add-progress) progress="$2"; progress_set=1; shift 2 ;;
      *) echo "[set-task-status] FAIL: unknown arg '$1'" >&2; exit 2 ;;
    esac
  done

  if [ -z "$slug" ]; then
    echo "[set-task-status] FAIL: --slug required" >&2; exit 2
  fi
  if [ -z "$new_status" ]; then
    echo "[set-task-status] FAIL: --status required" >&2; exit 2
  fi

  local resolved project vault_dir
  resolved="$(resolve_active_project_or_die "set-task-status")"
  project="${resolved%%|*}"
  vault_dir="${resolved##*|}"

  local target=""
  if [ -f "$vault_dir/tasks/open/$slug.md" ]; then
    target="$vault_dir/tasks/open/$slug.md"
  elif [ -f "$vault_dir/tasks/resolved/$slug.md" ]; then
    target="$vault_dir/tasks/resolved/$slug.md"
  fi
  if [ -z "$target" ]; then
    echo "[set-task-status] FAIL: no task file found for slug '$slug' under '$vault_dir/tasks/{open,resolved}/'" >&2
    exit 2
  fi
  if ! vault_path_inside "$target" "$VAULT_PATH"; then
    echo "[set-task-status] FAIL: target '$target' is not inside VAULT_PATH '$VAULT_PATH'" >&2
    exit 2
  fi

  local today now_time
  today="$(date +%Y-%m-%d)"
  now_time="$(date +%H:%M)"

  # Validate --add-progress up front, BEFORE touching the file. The status
  # rewrite and the progress append are promoted with a SINGLE final mv, so
  # they apply together or not at all — no more "status flipped but progress
  # skipped" if the append step fails (the old code mv'd the status change
  # first, then appended separately: non-atomic).
  if [ "$progress_set" -eq 1 ] && [ -z "$progress" ]; then
    echo "[set-task-status] FAIL: --add-progress requires a non-empty value" >&2
    exit 2
  fi

  # Step 1: frontmatter rewrite → tmp (NOT promoted to $target yet).
  local tmp="$target.tmp.$$"
  rewrite_task_frontmatter "$target" "$tmp" "$new_status" "$today" status || {
    rm -f "$tmp" 2>/dev/null
    echo "[set-task-status] FAIL: could not rewrite frontmatter" >&2
    exit 2
  }

  # Step 2 (optional): progress append transforms tmp → tmp2. `final` names the
  # file that gets promoted; a single mv at the end keeps status+progress atomic.
  local final="$tmp"
  local progress_note=""
  if [ "$progress_set" -eq 1 ]; then
    # Insert under the existing `## Progress` section if present.
    if grep -q '^## Progress' "$tmp"; then
      # Collapse newlines in the prose to ' · ': a progress entry is a single
      # timestamped bullet, and a literal newline in an awk -v value aborts BSD
      # awk (macOS) with "newline in string".
      local progress_clean="${progress//$'\n'/ · }"
      local tmp2="$target.tmp2.$$"
      awk -v line="- $today $now_time — $progress_clean" '
        BEGIN { inserted=0; in_section=0 }
        /^## Progress[[:space:]]*$/ {
          print
          in_section=1
          next
        }
        in_section && /^## / {
          if (!inserted) { print line; print ""; inserted=1 }
          in_section=0
          print
          next
        }
        { print }
        END {
          if (in_section && !inserted) {
            print ""
            print line
          }
        }
      ' "$tmp" > "$tmp2" || {
        rm -f "$tmp" "$tmp2" 2>/dev/null
        echo "[set-task-status] FAIL: could not append progress entry" >&2
        exit 2
      }
      final="$tmp2"
      progress_note=" (progress appended)"
    else
      echo "[set-task-status] WARN: '## Progress' section not found in '$target'; status updated but progress entry skipped" >&2
    fi
  fi

  # Single promotion — the only point $target is mutated.
  mv "$final" "$target" || {
    rm -f "$tmp" "$target.tmp2.$$" 2>/dev/null
    echo "[set-task-status] FAIL: could not write task file" >&2
    exit 2
  }
  # If a tmp2 was promoted, the intermediate frontmatter tmp is now orphaned.
  [ "$final" != "$tmp" ] && rm -f "$tmp" 2>/dev/null

  local base
  base="$(basename "$target")"
  echo "[set-task-status] $base → status: $new_status$progress_note"
}

# ── Subcommand: bump-backlog-header (Tier 1 — single-line header refresh) ──
# Updates the `**Updated:**` line in BACKLOG.md. Recomputes Active count
# from wikilink-task rows OUTSIDE any <details>...</details> block
# (mirrors the pattern do_backlog_audit uses at lines 1294-1302). Dormant
# count is preserved (too complex to auto-compute; user overrides
# manually). Latest prose is taken verbatim from --latest.
#
# Required: --latest <prose>
do_bump_backlog_header() {
  local latest=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --latest) latest="$2"; shift 2 ;;
      *) echo "[bump-backlog-header] FAIL: unknown arg '$1'" >&2; exit 2 ;;
    esac
  done

  if [ -z "$latest" ]; then
    echo "[bump-backlog-header] FAIL: --latest required" >&2; exit 2
  fi

  local resolved project vault_dir backlog
  resolved="$(resolve_active_project_or_die "bump-backlog-header")"
  project="${resolved%%|*}"
  vault_dir="${resolved##*|}"
  backlog="$vault_dir/BACKLOG.md"

  if [ ! -f "$backlog" ]; then
    echo "[bump-backlog-header] FAIL: BACKLOG.md not found at '$backlog'" >&2
    exit 2
  fi
  if ! vault_path_inside "$backlog" "$VAULT_PATH"; then
    echo "[bump-backlog-header] FAIL: target '$backlog' is not inside VAULT_PATH '$VAULT_PATH'" >&2
    exit 2
  fi

  # Active count: unique wikilink-task slugs OUTSIDE any <details> block.
  local active_count
  active_count="$(
    awk '
      /<details/    { in_details=1; next }
      /<\/details>/ { in_details=0; next }
      !in_details   { print }
    ' "$backlog" 2>/dev/null |
      { grep -oE '\[\[[0-9]{4}-[0-9]{2}-[0-9]{2}-[^]]+\]\]' 2>/dev/null || true; } |
      sort -u | wc -l | tr -d ' '
  )"

  # Preserve the existing Dormant count from the current header.
  local dormant_count
  dormant_count="$(grep -m1 '\*\*Updated:\*\*' "$backlog" 2>/dev/null \
    | sed -nE 's/.*\*\*Dormant:\*\*[[:space:]]*([0-9]+).*/\1/p')"
  if [ -z "$dormant_count" ]; then
    dormant_count=0
  fi

  local now_ts
  now_ts="$(date '+%Y-%m-%d %H:%M CEST')"

  local new_header
  new_header="**Updated:** ${now_ts} • **Active:** ${active_count} rows • **Dormant:** ${dormant_count} • **Latest:** ${latest}"

  # Replace the FIRST line starting with `**Updated:**`. Use python to keep
  # arbitrary characters in $latest safe (sed/awk substitution would need
  # heavy escaping for special chars in the latest prose).
  local tmp="$backlog.tmp.$$"
  # `set -e` would abort the whole script on python exit 3; wrap in `if` so
  # we can surface a Tier 1 FAIL message instead.
  local rc=0
  if HEADER_OUT="$new_header" python3 - "$backlog" > "$tmp" <<'PY'
import os, sys
path = sys.argv[1]
new_header = os.environ["HEADER_OUT"]
replaced = False
with open(path, 'r', encoding='utf-8') as fh:
    for line in fh:
        if not replaced and line.startswith("**Updated:**"):
            sys.stdout.write(new_header + "\n")
            replaced = True
        else:
            sys.stdout.write(line)
if not replaced:
    sys.exit(3)
PY
  then
    rc=0
  else
    rc=$?
  fi
  if [ "$rc" -ne 0 ]; then
    rm -f "$tmp" 2>/dev/null
    echo "[bump-backlog-header] FAIL: no '**Updated:**' header line found in '$backlog'" >&2
    exit 2
  fi
  mv "$tmp" "$backlog" || {
    rm -f "$tmp" 2>/dev/null
    echo "[bump-backlog-header] FAIL: atomic rename failed for '$backlog'" >&2
    exit 2
  }

  # Truncate latest for the log line so the output stays one-line in the conversation.
  local latest_trunc="$latest"
  if [ "${#latest_trunc}" -gt 80 ]; then
    latest_trunc="${latest_trunc:0:77}..."
  fi
  echo "[bump-backlog-header] BACKLOG.md header updated (active: ${active_count}, latest: ${latest_trunc})"
}

# ── Subcommand: add-recently-shipped (Tier 1 — prepend inside <details>) ──
# Prepends a `> **Shipped <date> — <title>:**` block (followed by the body
# lines) immediately after the `<summary>` line of BACKLOG's
# `<details>` Recently-shipped block.
#
# Required: --date "<YYYY-MM-DD HH:MM>" --title <prose>
# Body from stdin (use `--body -` for explicit intent; either way stdin
# is read when piped).
do_add_recently_shipped() {
  local date_str="" title="" body_flag=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --date)  date_str="$2"; shift 2 ;;
      --title) title="$2"; shift 2 ;;
      --body)  body_flag="$2"; shift 2 ;;
      *) echo "[add-recently-shipped] FAIL: unknown arg '$1'" >&2; exit 2 ;;
    esac
  done

  if [ -z "$date_str" ]; then
    echo "[add-recently-shipped] FAIL: --date required" >&2; exit 2
  fi
  if [ -z "$title" ]; then
    echo "[add-recently-shipped] FAIL: --title required" >&2; exit 2
  fi

  local body=""
  if [ ! -t 0 ]; then
    body="$(cat)"
  fi
  if [ -z "$body" ]; then
    echo "[add-recently-shipped] FAIL: body must be piped on stdin (use --body - <<EOF ... EOF)" >&2
    exit 2
  fi

  local resolved project vault_dir backlog
  resolved="$(resolve_active_project_or_die "add-recently-shipped")"
  project="${resolved%%|*}"
  vault_dir="${resolved##*|}"
  backlog="$vault_dir/BACKLOG.md"

  if [ ! -f "$backlog" ]; then
    echo "[add-recently-shipped] FAIL: BACKLOG.md not found at '$backlog'" >&2
    exit 2
  fi
  if ! vault_path_inside "$backlog" "$VAULT_PATH"; then
    echo "[add-recently-shipped] FAIL: '$backlog' is not inside VAULT_PATH" >&2
    exit 2
  fi
  if ! grep -q '<summary' "$backlog"; then
    echo "[add-recently-shipped] FAIL: no '<summary>' opener found in '$backlog' (no Recently-shipped block)" >&2
    exit 2
  fi

  local tmp="$backlog.tmp.$$"
  # `set -e` would abort on python exit 3; wrap in `if` to capture rc.
  local rc=0
  if ENTRY_DATE="$date_str" ENTRY_TITLE="$title" ENTRY_BODY="$body" \
       python3 - "$backlog" > "$tmp" <<'PY'
import os, sys
path = sys.argv[1]
date_str = os.environ["ENTRY_DATE"]
title = os.environ["ENTRY_TITLE"]
body = os.environ["ENTRY_BODY"]
# Normalise body: ensure exactly one trailing newline so the blank-line
# separator below renders cleanly.
body = body.rstrip("\n") + "\n"
entry_header = f"> **Shipped {date_str} — {title}:**\n"
inserted = False
with open(path, 'r', encoding='utf-8') as fh:
    for line in fh:
        sys.stdout.write(line)
        if not inserted and "<summary" in line:
            sys.stdout.write("\n")
            sys.stdout.write(entry_header)
            sys.stdout.write(body)
            inserted = True
if not inserted:
    sys.exit(3)
PY
  then
    rc=0
  else
    rc=$?
  fi
  if [ "$rc" -ne 0 ]; then
    rm -f "$tmp" 2>/dev/null
    echo "[add-recently-shipped] FAIL: insertion failed (no <summary> seen during scan?)" >&2
    exit 2
  fi
  mv "$tmp" "$backlog" || {
    rm -f "$tmp" 2>/dev/null
    echo "[add-recently-shipped] FAIL: atomic rename failed for '$backlog'" >&2
    exit 2
  }

  local size
  size="$(wc -c < "$backlog" | tr -d ' ')"
  echo "[add-recently-shipped] entry prepended to BACKLOG.md Recently shipped block ($size bytes)"
}

# ── Renderer: backlog cell glyphs ─────────────────────────────────────────
# Maps (dimension, value) → a two-line table-cell string "<glyphs><br><label>"
# for BACKLOG Effort/Impact/Status columns. Single source of truth for the
# Status aliases collapse to 6 buckets (🟢 active · 🟠 next · ⚪ open · 🔴 blocked ·
# ⏳ parked · 💡 shaping); effort=S|M|L, impact=S|M|L|?. Echoes the cell on stdout (no trailing newline); the
# subcommand wrapper adds the newline. Exits 2 on unknown dimension/value.
# Theme constraint: every glyph must render on BOTH light and dark bg.
# slot helper: one fixed-width centered box-slot (filled emoji or empty dot)
_render_backlog_slot() {
  printf '<span style="display:inline-block;width:1.3em;text-align:center">%s</span>' "$1"
}

render_backlog_cell() {
  local dim="$1" val="$2" v fill letter n out i
  case "$dim" in
    effort|impact)
      if [ "$dim" = "effort" ]; then fill="🟦"; else fill="🟪"; fi
      v="$(printf '%s' "$val" | tr '[:lower:]' '[:upper:]')"
      case "$dim/$v" in
        effort/S)  n=1; letter=S ;;
        effort/M)  n=2; letter=M ;;
        effort/L)  n=3; letter=L ;;
        impact/S)  n=1; letter=S ;;
        impact/M)  n=2; letter=M ;;
        impact/L)  n=3; letter=L ;;
        impact/\?) n=0; letter="?" ;;
        *) echo "[render-backlog-cell] FAIL: $dim level invalid (got '$val'); effort=S|M|L, impact=S|M|L|?" >&2; exit 2 ;;
      esac
      out='<span style="white-space:nowrap;font-size:0.85em">'
      for i in 1 2 3; do
        if [ "$i" -le "$n" ]; then
          out="$out$(_render_backlog_slot "$fill")"
        else
          out="$out$(_render_backlog_slot "·")"
        fi
      done
      out="$out</span><br>$letter"
      printf '%s' "$out"
      ;;
    status)
      v="$(printf '%s' "$val" | tr '[:upper:]' '[:lower:]')"
      case "$v" in
        active|underway|partial|in-progress|phase-*-only-remaining) printf '🟢<br>active' ;;
        next)                    printf '🟠<br>next' ;;
        open|needs-triage)       printf '⚪<br>open' ;;
        blocked|dormant|low/fuzzy|low-fuzzy|fuzzy) printf '🔴<br>blocked' ;;
        parked|deferred|scheduled|parked-indefinitely|parked-until-*) printf '⏳<br>parked' ;;
        shaping|idea|refine|needs-refinement) printf '💡<br>shaping' ;;
        *) echo "[render-backlog-cell] FAIL: unknown status '$val' (expected active|next|open|blocked|parked|shaping or a granular alias)" >&2; exit 2 ;;
      esac ;;
    *)
      echo "[render-backlog-cell] FAIL: dimension must be effort|impact|status (got '$dim')" >&2; exit 2 ;;
  esac
}

# ── Subcommand: render-backlog-cell (Tier 1 — pure stdout, no file write) ──
do_render_backlog_cell() {
  local dim="${1:-}" val="${2:-}"
  if [ -z "$dim" ] || [ -z "$val" ]; then
    echo "[render-backlog-cell] FAIL: usage: render-backlog-cell <effort|impact|status> <value>" >&2
    exit 2
  fi
  render_backlog_cell "$dim" "$val"
  printf '\n'
}

# ── Subcommand: update-backlog-row (Tier 1 — table row Status/Notes edit) ──
# Locates a BACKLOG row whose Task column contains [[<wikilink-slug>]] and
# replaces its Status and/or Notes column. Preserves Effort and Impact and
# cluster placement. Matches only rows OUTSIDE any <details> block
# (historical entries in Recently-shipped don't count as active rows).
#
# Required: --task <wikilink-slug>; at least one of --status / --notes.
do_update_backlog_row() {
  local slug="" new_status="" new_notes="" new_effort="" new_impact=""
  local status_set=0 notes_set=0 effort_set=0 impact_set=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --task)   slug="$2"; shift 2 ;;
      --status) new_status="$2"; status_set=1; shift 2 ;;
      --notes)  new_notes="$2"; notes_set=1; shift 2 ;;
      --effort) new_effort="$2"; effort_set=1; shift 2 ;;
      --impact) new_impact="$2"; impact_set=1; shift 2 ;;
      *) echo "[update-backlog-row] FAIL: unknown arg '$1'" >&2; exit 2 ;;
    esac
  done

  if [ -z "$slug" ]; then
    echo "[update-backlog-row] FAIL: --task required" >&2; exit 2
  fi
  if [ "$status_set" -eq 0 ] && [ "$notes_set" -eq 0 ] && [ "$effort_set" -eq 0 ] && [ "$impact_set" -eq 0 ]; then
    echo "[update-backlog-row] FAIL: at least one of --status/--notes/--effort/--impact required" >&2; exit 2
  fi

  local resolved project vault_dir backlog
  resolved="$(resolve_active_project_or_die "update-backlog-row")"
  project="${resolved%%|*}"
  vault_dir="${resolved##*|}"
  backlog="$vault_dir/BACKLOG.md"

  if [ ! -f "$backlog" ]; then
    echo "[update-backlog-row] FAIL: BACKLOG.md not found at '$backlog'" >&2
    exit 2
  fi
  if ! vault_path_inside "$backlog" "$VAULT_PATH"; then
    echo "[update-backlog-row] FAIL: '$backlog' is not inside VAULT_PATH" >&2
    exit 2
  fi

  # Render glyph cells BEFORE the splice. Declare local then assign on the
  # next simple command so errexit sees render_backlog_cell's exit code
  # (a `local x=$(cmd)` would mask it).
  if [ "$status_set" -eq 1 ]; then
    local status_cell; status_cell="$(render_backlog_cell status "$new_status")" || exit 2
    new_status="$status_cell"
  fi
  if [ "$effort_set" -eq 1 ]; then
    local effort_cell; effort_cell="$(render_backlog_cell effort "$new_effort")" || exit 2
    new_effort="$effort_cell"
  fi
  if [ "$impact_set" -eq 1 ]; then
    local impact_cell; impact_cell="$(render_backlog_cell impact "$new_impact")" || exit 2
    new_impact="$impact_cell"
  fi

  local tmp="$backlog.tmp.$$"
  # `set -e` would abort the whole script if python exits non-zero; capture
  # the exit code via an `if` block (which is allowed under errexit) so we
  # can surface a Tier 1-shaped FAIL message instead of the script aborting.
  local rc=0
  if SLUG="$slug" NEW_STATUS="$new_status" NEW_NOTES="$new_notes" \
       STATUS_SET="$status_set" NOTES_SET="$notes_set" \
       NEW_EFFORT="$new_effort" NEW_IMPACT="$new_impact" \
       EFFORT_SET="$effort_set" IMPACT_SET="$impact_set" \
       python3 - "$backlog" > "$tmp" <<'PY'
import os, sys
path = sys.argv[1]
slug = os.environ["SLUG"]
new_status = os.environ["NEW_STATUS"]
new_notes = os.environ["NEW_NOTES"]
status_set = os.environ["STATUS_SET"] == "1"
notes_set = os.environ["NOTES_SET"] == "1"
new_effort = os.environ["NEW_EFFORT"]
new_impact = os.environ["NEW_IMPACT"]
effort_set = os.environ["EFFORT_SET"] == "1"
impact_set = os.environ["IMPACT_SET"] == "1"

# A row references the task as a bare [[slug]] or, when written via
# add-backlog-row --label, as an aliased link [[slug|Title]] — where the pipe
# is usually backslash-escaped inside a markdown table cell ([[slug\|Title]]).
# Match all three openings so aliased rows are updatable too (mirrors
# do_remove_backlog_row's open_forms). Regression: 2026-08-10-update-backlog-row-aliased-wikilink.
open_forms = (f"[[{slug}]]", f"[[{slug}|", f"[[{slug}\\|")
in_details = False
replaced = False
with open(path, 'r', encoding='utf-8') as fh:
    for line in fh:
        # Track <details> region (case-insensitive open/close detection
        # matches do_backlog_audit's pattern). Rows inside details/Recently
        # shipped block are NOT updated.
        lowered = line.lower()
        if "<details" in lowered:
            in_details = True
        elif "</details>" in lowered:
            in_details = False
            sys.stdout.write(line)
            continue
        if (not in_details) and (not replaced) and any(f in line for f in open_forms) and line.lstrip().startswith("|"):
            # Split row into cells. A markdown table row looks like:
            #   | a | b | c | d | e |
            # The split yields leading + trailing empty strings; strip them.
            raw = line.rstrip("\n")
            parts = raw.split("|")
            # Strip first/last (the outer pipes wrap empties)
            if parts and parts[0].strip() == "":
                parts = parts[1:]
            if parts and parts[-1].strip() == "":
                parts = parts[:-1]
            # Expect 5 columns: Task | Effort | Impact | Status | Notes
            if len(parts) >= 5:
                if effort_set:
                    parts[1] = f" {new_effort} "
                if impact_set:
                    parts[2] = f" {new_impact} "
                if status_set:
                    parts[3] = f" {new_status} "
                if notes_set:
                    parts[4] = f" {new_notes} "
                rebuilt = "|" + "|".join(parts) + "|\n"
                sys.stdout.write(rebuilt)
                replaced = True
                continue
        sys.stdout.write(line)
if not replaced:
    sys.exit(3)
PY
  then
    rc=0
  else
    rc=$?
  fi
  if [ "$rc" -ne 0 ]; then
    rm -f "$tmp" 2>/dev/null
    echo "[update-backlog-row] FAIL: no active row found containing [[$slug]] in '$backlog' (rows inside <details> are not updated)" >&2
    exit 2
  fi
  mv "$tmp" "$backlog" || {
    rm -f "$tmp" 2>/dev/null
    echo "[update-backlog-row] FAIL: atomic rename failed for '$backlog'" >&2
    exit 2
  }

  local what=""
  if [ "$status_set" -eq 1 ]; then
    what="status='$new_status'"
  fi
  if [ "$notes_set" -eq 1 ]; then
    [ -n "$what" ] && what="$what, "
    what="${what}notes updated"
  fi
  echo "[update-backlog-row] $slug: $what"
}

# ── Subcommand: remove-backlog-row (Tier 1 — delete an existing row) ────
# Deletes the active Hot-table row whose Task cell contains [[slug]] from the
# active project's BACKLOG.md. Complements update-backlog-row (edit) and
# add-backlog-row (insert): before this, removing a shipped row from the Hot
# table (per feedback_backlog_remove_completed_rows) had no silent fast-path, so
# a one-line deletion fell all the way to a heavyweight Keeper subagent — ~8 min
# and 16 tool-uses for one line (2026-08-07 friction). Rows inside <details>
# (the Recently-shipped history block) are NEVER matched — history is preserved.
# Header counts are NOT touched here — run `bump-backlog-header` afterward.
#
# Required: --task <slug>
do_remove_backlog_row() {
  local slug=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --task) slug="$2"; shift 2 ;;
      *) echo "[remove-backlog-row] FAIL: unknown arg '$1'" >&2; exit 2 ;;
    esac
  done

  if [ -z "$slug" ]; then
    echo "[remove-backlog-row] FAIL: --task required" >&2; exit 2
  fi

  local resolved project vault_dir backlog
  resolved="$(resolve_active_project_or_die "remove-backlog-row")"
  project="${resolved%%|*}"
  vault_dir="${resolved##*|}"
  backlog="$vault_dir/BACKLOG.md"

  if [ ! -f "$backlog" ]; then
    echo "[remove-backlog-row] FAIL: BACKLOG.md not found at '$backlog'" >&2
    exit 2
  fi
  if ! vault_path_inside "$backlog" "$VAULT_PATH"; then
    echo "[remove-backlog-row] FAIL: '$backlog' is not inside VAULT_PATH" >&2
    exit 2
  fi

  local tmp="$backlog.tmp.$$"
  local rc=0
  if SLUG="$slug" python3 - "$backlog" > "$tmp" <<'PY'
import os, sys
path = sys.argv[1]
slug = os.environ["SLUG"]

# A row references the task as a bare [[slug]] or, when written via
# add-backlog-row --label, as an aliased link [[slug|Title]] — where the pipe
# is usually backslash-escaped inside a markdown table cell ([[slug\|Title]]).
# Match all three openings so aliased rows are removable too (the plain-[[slug]]
# needle silently missed them).
open_forms = (f"[[{slug}]]", f"[[{slug}|", f"[[{slug}\\|")
in_details = False
removed = False
with open(path, 'r', encoding='utf-8') as fh:
    for line in fh:
        # Track <details> region (case-insensitive, matching update-backlog-row).
        # Rows inside the Recently-shipped history block are NEVER removed.
        lowered = line.lower()
        if "<details" in lowered:
            in_details = True
        elif "</details>" in lowered:
            in_details = False
            sys.stdout.write(line)
            continue
        if (not in_details) and (not removed) and line.lstrip().startswith("|") and any(f in line for f in open_forms):
            # Drop this row: skip writing it, mark done so only the FIRST match
            # (there should only be one active row per slug) is removed.
            removed = True
            continue
        sys.stdout.write(line)
if not removed:
    sys.exit(3)
PY
  then
    rc=0
  else
    rc=$?
  fi
  if [ "$rc" -ne 0 ]; then
    rm -f "$tmp" 2>/dev/null
    echo "[remove-backlog-row] FAIL: no active row found containing [[$slug]] in '$backlog' (rows inside <details> are not removed)" >&2
    exit 2
  fi
  mv "$tmp" "$backlog" || {
    rm -f "$tmp" 2>/dev/null
    echo "[remove-backlog-row] FAIL: atomic rename failed for '$backlog'" >&2
    exit 2
  }

  echo "[remove-backlog-row] $slug: row removed"
}

# ── Subcommand: add-backlog-row (Tier 1 — insert a NEW row) ─────────────
# Inserts a new row into an existing section's table in the active project's
# BACKLOG.md. Complements update-backlog-row (which only edits existing rows):
# before this, filing a task had no silent fast-path for its BACKLOG row, so a
# one-line append fell all the way to a heavyweight Keeper subagent — seconds of
# fixed startup for milliseconds of work (2026-07-23). Renders the glyph cells
# with the same helpers update-backlog-row uses, then splices the row in below
# the target section's table separator. Refuses to insert if [[slug]] already
# appears anywhere in the file (dup guard). Header counts are NOT touched here —
# run `bump-backlog-header --latest "..."` afterward to refresh them.
#
# Required: --task <slug> --section <header-substring> --effort <S|M|L>
#           --impact <S|M|L|?> --status <state>
# Optional: --notes <text> --label <visible link text (default: bare [[slug]])>
do_add_backlog_row() {
  local slug="" section="" effort="" impact="" status="" notes="" label=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --task)    slug="$2"; shift 2 ;;
      --section) section="$2"; shift 2 ;;
      --effort)  effort="$2"; shift 2 ;;
      --impact)  impact="$2"; shift 2 ;;
      --status)  status="$2"; shift 2 ;;
      --notes)   notes="$2"; shift 2 ;;
      --label)   label="$2"; shift 2 ;;
      *) echo "[add-backlog-row] FAIL: unknown arg '$1'" >&2; exit 2 ;;
    esac
  done

  for req in slug section effort impact status; do
    if [ -z "${!req}" ]; then
      echo "[add-backlog-row] FAIL: --${req/slug/task} required" >&2; exit 2
    fi
  done

  local resolved project vault_dir backlog
  resolved="$(resolve_active_project_or_die "add-backlog-row")"
  project="${resolved%%|*}"
  vault_dir="${resolved##*|}"
  backlog="$vault_dir/BACKLOG.md"

  if [ ! -f "$backlog" ]; then
    echo "[add-backlog-row] FAIL: BACKLOG.md not found at '$backlog'" >&2; exit 2
  fi
  if ! vault_path_inside "$backlog" "$VAULT_PATH"; then
    echo "[add-backlog-row] FAIL: '$backlog' is not inside VAULT_PATH" >&2; exit 2
  fi

  # Render glyph cells (same helper update-backlog-row uses). Assign on a
  # separate line so errexit sees render_backlog_cell's exit code.
  local effort_cell impact_cell status_cell
  effort_cell="$(render_backlog_cell effort "$effort")" || exit 2
  impact_cell="$(render_backlog_cell impact "$impact")" || exit 2
  status_cell="$(render_backlog_cell status "$status")" || exit 2

  local link
  # Escape the wikilink alias pipe as \| so it is NOT parsed as a markdown
  # table column separator (unescaped, it spilled the alias into the next
  # column and misaligned the row — 2026-08-05). Obsidian reads [[t\|a]] as
  # an aliased link and keeps the table intact.
  if [ -n "$label" ]; then link="[[$slug\\|$label]]"; else link="[[$slug]]"; fi
  local new_row="| $link | $effort_cell | $impact_cell | $status_cell | $notes |"

  local tmp="$backlog.tmp.$$"
  local rc=0
  if SLUG="$slug" SECTION="$section" NEW_ROW="$new_row" \
       python3 - "$backlog" > "$tmp" <<'PY'
import os, sys
path = sys.argv[1]
slug = os.environ["SLUG"]
section = os.environ["SECTION"].lower()
new_row = os.environ["NEW_ROW"]

dup_needle = f"[[{slug}]]"
lines = open(path, encoding="utf-8").read().splitlines(keepends=True)

# Dup guard: refuse if the slug already appears anywhere (active or shipped).
if any(dup_needle in ln for ln in lines):
    sys.exit(5)

def is_sep(s):
    body = s.strip()
    if not body.startswith("|"):
        return False
    inner = body.replace("|", "").replace(":", "").replace("-", "").strip()
    return inner == "" and "-" in body

# Locate the section header (outside <details>), then the first table
# separator after it; insert the new row immediately below that separator.
in_details = False
sec_idx = -1
for idx, ln in enumerate(lines):
    low = ln.lower()
    if "<details" in low: in_details = True
    elif "</details>" in low: in_details = False
    if (not in_details) and ln.lstrip().startswith("#") and section in low:
        sec_idx = idx
        break
if sec_idx == -1:
    sys.exit(3)

sep_idx = -1
for idx in range(sec_idx + 1, len(lines)):
    ln = lines[idx]
    if ln.lstrip().startswith("#"):   # next header before any table = malformed
        break
    if is_sep(ln):
        sep_idx = idx
        break
if sep_idx == -1:
    sys.exit(4)

row = new_row if new_row.endswith("\n") else new_row + "\n"
lines.insert(sep_idx + 1, row)
sys.stdout.write("".join(lines))
PY
  then
    rc=0
  else
    rc=$?
  fi

  if [ "$rc" -ne 0 ]; then
    rm -f "$tmp" 2>/dev/null
    case "$rc" in
      3) echo "[add-backlog-row] FAIL: section matching '$section' not found in '$backlog'" >&2 ;;
      4) echo "[add-backlog-row] FAIL: no table separator found under section '$section' in '$backlog'" >&2 ;;
      5) echo "[add-backlog-row] FAIL: [[$slug]] already present in '$backlog' (refusing to duplicate)" >&2 ;;
      *) echo "[add-backlog-row] FAIL: row insertion failed (rc=$rc) for '$backlog'" >&2 ;;
    esac
    exit 2
  fi

  mv "$tmp" "$backlog" || {
    rm -f "$tmp" 2>/dev/null
    echo "[add-backlog-row] FAIL: atomic rename failed for '$backlog'" >&2
    exit 2
  }
  echo "[add-backlog-row] $slug: row added under '$section'"
}

# ── run-tests: forge suite runner ─────────────────────────────────────────
# Discovers every */tests/*.test.sh under FORGE_REPO and runs each in its own
# bash process (each test self-locates its script-under-test via BASH_SOURCE,
# so the repo copy is always what's exercised). Aggregates at the file level.
# Optional first arg is a substring filter on the test path.
# Exit: 0 all pass · 1 any file failed · 2 nothing to run (no match / none found).
# Routed through forge-context.sh so `$COPILOT_DIR/scripts/forge-context.sh
# run-tests` rides the existing Bash allowlist — no per-invocation prompt, which
# is the whole point (replaces ad-hoc `bash /tmp/run_suite.sh` dev scripts).
do_run_tests() {
  local filter="${1:-}"
  local forge_repo
  forge_repo="$(grep '^FORGE_REPO=' "$FORGE_CONF" 2>/dev/null | cut -d= -f2- | tr -d '[:space:]' || true)"
  if [ -z "$forge_repo" ] || [ ! -d "$forge_repo" ]; then
    echo "[run-tests] FORGE_REPO not configured or not a directory — re-run install.sh" >&2
    exit 2
  fi

  local c_green="" c_red="" c_reset=""
  if [ -t 1 ]; then
    c_green=$'\033[32m'; c_red=$'\033[31m'; c_reset=$'\033[0m'
  fi

  # Discover deterministically. `|| true` keeps set -e happy when nothing matches.
  local all_tests
  all_tests="$(find "$forge_repo" -type f -path '*/tests/*.test.sh' 2>/dev/null | sort || true)"
  if [ -z "$all_tests" ]; then
    echo "[run-tests] no test files found under $forge_repo" >&2
    exit 2
  fi

  local tests="$all_tests"
  if [ -n "$filter" ]; then
    tests="$(printf '%s\n' "$all_tests" | grep -F -- "$filter" || true)"
    if [ -z "$tests" ]; then
      echo "[run-tests] no test files matched filter: $filter" >&2
      exit 2
    fi
  fi

  local passed=0 failed=0 failed_list=""
  local t rel out rc
  while IFS= read -r t; do
    [ -z "$t" ] && continue
    rel="${t#"$forge_repo"/}"
    # `if out=$(...)` keeps set -e from aborting the runner on a failing test —
    # a bare `out=$(false)` assignment would trip errexit.
    # `</dev/null` is load-bearing: without it the child inherits this loop's
    # heredoc as stdin, and any test that reads stdin swallows the remaining
    # test paths, silently ending the run early (only the first N files run).
    if out="$(bash "$t" </dev/null 2>&1)"; then rc=0; else rc=$?; fi
    if [ "$rc" -eq 0 ]; then
      printf '%sPASS%s  %s\n' "$c_green" "$c_reset" "$rel"
      passed=$((passed+1))
    else
      printf '%sFAIL%s  %s\n' "$c_red" "$c_reset" "$rel"
      printf '%s\n' "$out" | sed 's/^/      /'
      failed=$((failed+1))
      failed_list="${failed_list}  - ${rel}"$'\n'
    fi
  done <<EOF
$tests
EOF

  local total=$((passed+failed))
  echo ""
  if [ "$failed" -eq 0 ]; then
    printf '%s── Suite: %d passed, 0 failed (%d files) ──%s\n' "$c_green" "$passed" "$total" "$c_reset"
    exit 0
  fi
  printf '%s── Suite: %d passed, %d failed (%d files) ──%s\n' "$c_red" "$passed" "$failed" "$total" "$c_reset"
  printf 'Failed:\n'
  printf '%s' "$failed_list"
  exit 1
}

# ── Dispatch ────────────────────────────────────────────────────────────
SUBCMD="${1:-}"

case "$SUBCMD" in
  post-tool)           do_post_tool ;;
  gate)                do_gate ;;
  stop)                do_stop ;;
  # TEST-ONLY: drive the delta-aware pressure helpers deterministically.
  get-active-age)      get_active_age_minutes "${2:-0}" "${3:-}" ;;
  pressure-pulse)      pressure_pulse ;;
  touch-checkpoint)    do_touch_checkpoint ;;
  recover)             do_recover ;;
  reconcile-marker)    reconcile_marker ;;
  status)              do_status ;;
  vault-sync)          do_vault_sync "${@:2}" ;;
  wrap-up-state)       do_wrap_up_state ;;
  weekly-wrap-due)     do_weekly_wrap_due ;;
  weekly-wrap-line)    do_weekly_wrap_line ;;
  teammate-notice)        do_teammate_notice ;;
  mark-weekly-wrap-done) do_mark_weekly_wrap_done ;;
  check-install)       do_check_install ;;
  rollback-install)    do_rollback_install "${@:2}" ;;
  open-task-audit)     do_open_task_audit ;;
  backlog-audit)       do_backlog_audit ;;
  set-marker)          do_set_marker "${@:2}" ;;
  park)                do_park "${@:2}" ;;
  resume)              do_resume "${@:2}" ;;
  append-braindump)    do_append_braindump "${@:2}" ;;
  append-friction)     do_append_friction "${@:2}" ;;
  friction-tail)       do_friction_tail "${@:2}" ;;
  pin-friction)        do_pin_friction "${@:2}" ;;
  archive-friction-entries) do_archive_friction_entries "${@:2}" ;;
  harvest-friction)    do_harvest_friction "${@:2}" ;;
  promote-friction)    do_promote_friction "${@:2}" ;;
  bootstrap-harvest)   do_bootstrap_harvest "${@:2}" ;;
  audit-prose-rules)   do_audit_prose_rules "${@:2}" ;;
  skill-budgets)       do_skill_budgets "${@:2}" ;;
  framework-budget)    do_framework_budget "${@:2}" ;;
  bootstrap-classify)  do_bootstrap_classify "${@:2}" ;;
  resolve-task)        do_resolve_task "${@:2}" ;;
  learn-wind-down)     do_learn_wind_down "${@:2}" ;;
  wind-down-list)      do_wind_down_list ;;
  next-meeting)        do_next_meeting ;;
  substrate-check)     do_substrate_check ;;
  checkout-state)      do_checkout_state "${2:-}" ;;
  vault-state)         do_vault_state ;;
  list-projects)       do_list_projects ;;
  review-sync)         do_review_sync "${@:2}" ;;
  repo-gh)             do_repo_gh "${@:2}" ;;
  draft-list)          do_draft_list ;;
  draft-invite-line)   do_draft_invite_line ;;
  write-checkpoint)        do_write_checkpoint "${@:2}" ;;
  new-task)                do_new_task "${@:2}" ;;
  set-task-status)         do_set_task_status "${@:2}" ;;
  bump-backlog-header)     do_bump_backlog_header "${@:2}" ;;
  add-recently-shipped)    do_add_recently_shipped "${@:2}" ;;
  render-backlog-cell)     do_render_backlog_cell "${@:2}" ;;
  update-backlog-row)      do_update_backlog_row "${@:2}" ;;
  add-backlog-row)         do_add_backlog_row "${@:2}" ;;
  remove-backlog-row)      do_remove_backlog_row "${@:2}" ;;
  vault-rm)                do_vault_rm "${@:2}" ;;
  run-tests)               do_run_tests "${@:2}" ;;
  trust-anchor)            do_trust_anchor ;;
  *)
    echo "Usage: forge-context.sh {post-tool|gate|stop|recover|reconcile-marker|status|vault-sync|wrap-up-state|weekly-wrap-due|weekly-wrap-line|teammate-notice|mark-weekly-wrap-done|check-install|rollback-install|open-task-audit|backlog-audit|set-marker|append-braindump|append-friction|friction-tail|pin-friction|archive-friction-entries|harvest-friction|promote-friction|bootstrap-harvest|audit-prose-rules|skill-budgets|framework-budget|bootstrap-classify|resolve-task|learn-wind-down|wind-down-list|next-meeting|substrate-check|checkout-state|vault-state|review-sync|repo-gh|draft-list|draft-invite-line|write-checkpoint|new-task|set-task-status|bump-backlog-header|add-recently-shipped|render-backlog-cell|update-backlog-row|add-backlog-row|remove-backlog-row|vault-rm|run-tests|trust-anchor}" >&2
    exit 1
    ;;
esac
