#!/usr/bin/env bash
# Shared library for macOS desktop-notification hooks. Used by both
# Claude Code and Codex CLI dotfiles. Sourced by a thin per-app wrapper
# (`hooks/notify.sh`) that sets the per-app config vars below, then
# calls `notify_main "$@"`.
#
# Required config vars (set by the wrapper before sourcing):
#   NOTIFY_APP_TITLE         e.g. "Claude Code"
#   NOTIFY_STATE_DIR_NAME    e.g. "claude-notify" (under $TMPDIR)
#   NOTIFY_ENV_PREFIX        e.g. "CLAUDE_NOTIFY" — used for
#                            ${PREFIX}_MIN_ELAPSED, ${PREFIX}_DEBUG,
#                            ${PREFIX}_DEBUG_LOG
#
# Required functions (defined by the wrapper before sourcing):
#   notify_sound <type>      echoes the /System/Library/Sounds basename
#                            for <type>, or empty for silent
#   notify_timeout <type>    echoes the auto-close seconds for <type>
#                            (0 = persistent)
#
# (Functions rather than associative arrays because macOS ships with
# bash 3.2, which doesn't support `declare -A`.)
#
# Optional config vars:
#   NOTIFY_ICON              path to .png; appears in popup
#   NOTIFY_TRANSPARENT_PROCS array of process basenames find_shell_pid
#                            should walk through (default: empty, but
#                            typically (claude) or (codex))
#   NOTIFY_GROUP_PREFIX      group key prefix for alerter (default: app
#                            title lowercased, e.g. "claude-code")
#   NOTIFY_EXTENSION_ID      vscode://<ID>/focus URI authority (default:
#                            "mshakeg.terminal-focus")
#   NOTIFY_REGISTRY_PATH     terminal-focus extension registry (default:
#                            ~/Library/Application Support/code-terminal-focus/windows.json)
#
# Click behaviour:
# - For every notification, look the firing terminal's shell PID up in the
#   terminal-focus registry. If a window owns it, click runs `code
#   <workspace>` (bring that VS Code window to the foreground) then fires
#   the windowKey-gated focus URI so the extension calls terminal.show().
# - Registry miss → fallback to plain `code <cwd>` (workspace focus only).
# - Extension uninstalled (registry missing) → same fallback.
#
# Notification framework:
# - Uses `alerter` rather than `terminal-notifier` so each notification
#   can auto-close after a per-type timeout. terminal-notifier v2.0.0
#   has no expiration flag and `-remove` doesn't reach notifications
#   routed through `--sender`.
# - Sends as `com.apple.ScriptEditor2` so notifications still appear when
#   VS Code is frontmost (an icon owned by the same app is suppressed).
#
# Debugging:
# - Set ${NOTIFY_ENV_PREFIX}_DEBUG to a non-empty value (e.g.
#   CLAUDE_NOTIFY_DEBUG=1) to log every step to /tmp/notify-hook.log.
#   Override the path via ${NOTIFY_ENV_PREFIX}_DEBUG_LOG.

set -eu

PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:${PATH:-}"

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------

# Opt-in debug log helper. Reads ${NOTIFY_ENV_PREFIX}_DEBUG /
# ${NOTIFY_ENV_PREFIX}_DEBUG_LOG indirectly so a single library serves
# multiple apps with separate toggles.
nlog() {
  local debug_var="${NOTIFY_ENV_PREFIX}_DEBUG"
  local log_var="${NOTIFY_ENV_PREFIX}_DEBUG_LOG"
  [ -n "${!debug_var:-}" ] || return 0
  printf '%s\n' "$*" >> "${!log_var:-/tmp/notify-hook.log}" 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# Process-tree helpers
# ---------------------------------------------------------------------------

# Walk the parent process chain looking for the *outermost* user shell —
# the one VS Code's pty-host spawned for the integrated terminal. This is
# what vscode.window.terminals[i].processId reports, so the companion
# `terminal-focus` extension can match against it.
#
# The chain typically looks like:
#   notify.sh → sh -c (hook executor) → <app> → zsh (inner)
#                                              → <app> → zsh (outer) → Code Helper
# `<app>` is whatever the wrapper put in NOTIFY_TRANSPARENT_PROCS
# (e.g. `claude`, `codex`). We remember the most recently seen shell and
# stop at the first non-shell, non-transparent ancestor.
find_shell_pid() {
  local pid=$PPID
  local last_shell=""
  local hop comm base parent transparent
  for hop in 1 2 3 4 5 6 7 8 9 10; do
    comm=$(ps -o comm= -p "$pid" 2>/dev/null)
    base=${comm##*/}
    case "$base" in
      zsh|bash|fish|sh|dash) last_shell=$pid ;;
      *)
        # Is this one of the transparent app processes?
        transparent=0
        for proc in "${NOTIFY_TRANSPARENT_PROCS[@]:-}"; do
          [ "$base" = "$proc" ] && { transparent=1; break; }
        done
        if [ "$transparent" = "0" ]; then
          if [ -n "$last_shell" ]; then printf '%s' "$last_shell"; return; fi
          break
        fi
        ;;
    esac
    parent=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
    case "$parent" in ''|0|1) break ;; esac
    pid=$parent
  done
  [ -n "$last_shell" ] && { printf '%s' "$last_shell"; return; }
  printf '%s' "$PPID"
}

# ---------------------------------------------------------------------------
# Quoting
# ---------------------------------------------------------------------------

# Shell-quote a string for safe inclusion in click_cmd (evaluated via
# `eval` in the backgrounded subshell).
shquote() {
  local s=${1//\'/\'\\\'\'}
  printf "'%s'" "$s"
}

# ---------------------------------------------------------------------------
# Click action
# ---------------------------------------------------------------------------

# Click-action helper. Brings the VS Code window for the given workspace
# to the foreground (via `code <path>`, NOT `code -r` — see below) and
# then dispatches the windowKey-gated focus URI so the companion
# extension's handler in that window calls terminal.show().
#
# `code -r <path>` would mean "reuse the LAST ACTIVE window, force-open
# path there", which can clobber whichever VS Code window happened to be
# frontmost. Plain `code <path>` finds an existing window matching the
# workspace and focuses it.
focus_terminal() {
  local pid=${1:-} window_key=${2:-} workspace=${3:-}
  local ext_id="${NOTIFY_EXTENSION_ID:-mshakeg.terminal-focus}"
  nlog "[$(date '+%H:%M:%S')] focus_terminal pid=$pid w=$window_key workspace=$workspace"
  if [ -n "$workspace" ]; then
    local code_bin rc
    if code_bin=$(command -v code 2>/dev/null); then
      nlog "  running: $code_bin $workspace"
      rc=0
      "$code_bin" "$workspace" >/dev/null 2>&1 || rc=$?
      nlog "  code exit=$rc"
    fi
  fi
  # Brief settle so VS Code's IPC has time to land the focus change
  # before we dispatch the URI to it.
  sleep 0.2
  nlog "  dispatching URI pid=$pid w=$window_key"
  open "vscode://${ext_id}/focus?pid=${pid}&w=${window_key}" >/dev/null 2>&1 || true
}

# ---------------------------------------------------------------------------
# Main dispatch
# ---------------------------------------------------------------------------

# Internal: handles the `prompt-start` invocation. Records a per-session
# timestamp for the throttle to consult.
_notify_prompt_start() {
  command -v jq >/dev/null || exit 0
  local session_id safe_session
  session_id=$(jq -r '.session_id // empty')
  [ -n "$session_id" ] || exit 0
  safe_session=${session_id//[^a-zA-Z0-9_-]/_}
  date +%s > "$1/$safe_session"
}

# Internal: should we suppress this Stop notification because the turn
# was very short? Reads ${NOTIFY_ENV_PREFIX}_MIN_ELAPSED for the threshold.
_notify_should_throttle_stop() {
  local state_dir=$1 payload=$2
  local session_id safe_session threshold prompt_ts elapsed
  local var="${NOTIFY_ENV_PREFIX}_MIN_ELAPSED"
  session_id=$(printf '%s' "$payload" | jq -r '.session_id // empty')
  safe_session=${session_id//[^a-zA-Z0-9_-]/_}
  threshold="${!var:-5}"
  case "$threshold" in ''|*[!0-9]*) threshold=5 ;; esac
  if [ -n "$safe_session" ] && [ -f "$state_dir/$safe_session" ]; then
    prompt_ts=$(cat "$state_dir/$safe_session")
    case "$prompt_ts" in
      ''|*[!0-9]*) return 1 ;;
      *) elapsed=$(($(date +%s) - prompt_ts))
         [ "$elapsed" -lt "$threshold" ] && return 0 ;;
    esac
  fi
  return 1
}

# Internal: compute the click action up front, while we still have
# notify.sh's PPID chain available (find_shell_pid walks from $PPID).
_notify_compute_click_cmd() {
  local cwd=$1
  local registry="${NOTIFY_REGISTRY_PATH:-$HOME/Library/Application Support/code-terminal-focus/windows.json}"
  local window_key="" workspace_path="" shell_pid="" lookup code_bin
  if [ -f "$registry" ]; then
    shell_pid=$(find_shell_pid)
    lookup=$(jq -r --argjson pid "$shell_pid" '
      .windows[]
      | select(.pids | index($pid))
      | "\(.windowKey)\t\(.workspace)"
    ' "$registry" 2>/dev/null | head -1)
    if [ -n "$lookup" ]; then
      window_key=${lookup%%$'\t'*}
      workspace_path=${lookup#*$'\t'}
    fi
  fi
  if [ -n "$window_key" ]; then
    printf 'focus_terminal %s %s %s' \
      "$(shquote "$shell_pid")" \
      "$(shquote "$window_key")" \
      "$(shquote "$workspace_path")"
  elif code_bin=$(command -v code 2>/dev/null); then
    printf '%s %s' "$(shquote "$code_bin")" "$(shquote "$cwd")"
  fi
}

# Main entry point. Wrapper calls this with the hook's positional args
# (notification type, message) on $@ and JSON payload on stdin.
notify_main() {
  : "${NOTIFY_APP_TITLE:?NOTIFY_APP_TITLE must be set by the wrapper}"
  : "${NOTIFY_STATE_DIR_NAME:?NOTIFY_STATE_DIR_NAME must be set by the wrapper}"
  : "${NOTIFY_ENV_PREFIX:?NOTIFY_ENV_PREFIX must be set by the wrapper}"

  local state_dir="${TMPDIR:-/tmp}/$NOTIFY_STATE_DIR_NAME"
  mkdir -p "$state_dir"

  # --- prompt-start: record timestamp, no notification ---
  if [ "${1:-}" = "prompt-start" ]; then
    _notify_prompt_start "$state_dir"
    exit 0
  fi

  # --- notification mode ---
  local type="${1:-misc}"
  local message="${2:-$NOTIFY_APP_TITLE event}"

  command -v alerter >/dev/null || exit 0
  command -v jq >/dev/null || exit 0

  local payload cwd
  payload=$(cat)
  cwd=$(printf '%s' "$payload" | jq -r '.cwd // empty')
  [ -n "$cwd" ] || exit 0

  # For type=web, prepend the tool name (WebFetch/WebSearch) from the
  # PermissionRequest payload so the body reads e.g. "WebFetch needs
  # approval". Apps that never fire type=web (Codex today) are unaffected.
  if [ "$type" = "web" ]; then
    local tool_name
    tool_name=$(printf '%s' "$payload" | jq -r '.tool_name // empty')
    [ -n "$tool_name" ] && message="$tool_name $message"
  fi

  # Throttle stop popups during fast turns.
  if [ "$type" = "stop" ]; then
    _notify_should_throttle_stop "$state_dir" "$payload" && exit 0
  fi

  local name parent
  name=$(basename "$cwd")
  parent=$(basename "$(dirname "$cwd")")

  # Look up sound + timeout via wrapper-provided functions. notify_sound
  # echoes empty for silent; notify_timeout echoes 0 for persistent.
  local sound timeout
  sound=$(notify_sound "$type")
  timeout=$(notify_timeout "$type")

  local icon_args=()
  if [ -n "${NOTIFY_ICON:-}" ] && [ -f "$NOTIFY_ICON" ]; then
    icon_args=(--app-icon "file://$NOTIFY_ICON")
  fi

  local click_cmd
  click_cmd=$(_notify_compute_click_cmd "$cwd")
  nlog "[$(date '+%H:%M:%S')] type=$type cwd=$cwd click_cmd=$click_cmd"

  # Play the sound directly via afplay (backgrounded) for snappier
  # audible feedback. alerter's --sound routes through macOS Notification
  # Center, which gates audio on the same scheduling delay as the popup.
  if [ -n "$sound" ]; then
    local sound_file="/System/Library/Sounds/$sound.aiff"
    [ -f "$sound_file" ] && afplay "$sound_file" 2>/dev/null &
  fi

  # Default group prefix is the lowercased app title with spaces→dashes.
  # macOS bash 3.2 doesn't have `${var,,}`, so do it via tr.
  local group_prefix
  if [ -n "${NOTIFY_GROUP_PREFIX:-}" ]; then
    group_prefix=$NOTIFY_GROUP_PREFIX
  else
    group_prefix=$(printf '%s' "$NOTIFY_APP_TITLE" | tr '[:upper:] ' '[:lower:]-')
  fi

  # alerter blocks until interaction or timeout. Background the subshell
  # so the hook returns promptly; capture alerter's stdout to dispatch
  # on @CONTENTCLICKED without leaking the @TIMEOUT marker to hook stdout
  # (Claude Code / Codex parse PermissionRequest/Stop hook stdout as JSON).
  (
    local result
    result=$(alerter \
      --title "$NOTIFY_APP_TITLE" \
      --subtitle "$parent/$name" \
      --message "$message" \
      --group "${group_prefix}-${type}-${cwd}" \
      --sender com.apple.ScriptEditor2 \
      --timeout "$timeout" \
      "${icon_args[@]}" \
      2>/dev/null || true)
    nlog "[$(date '+%H:%M:%S')] alerter result=$result"
    case "$result" in
      @CONTENTCLICKED|@ACTIONCLICKED)
        [ -n "$click_cmd" ] && eval "$click_cmd" >/dev/null 2>&1 || true
        ;;
    esac
  ) </dev/null >/dev/null 2>&1 &
}
