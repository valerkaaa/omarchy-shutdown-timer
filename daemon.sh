#!/usr/bin/env bash
#
# daemon.sh — фоновый демон таймера выключения для Omarchy.
#
# Единственный источник правды о времени. UI (Panel.qml / Overlay.qml) только
# читает state.json и пишет команды в control; время сам не считает.
#
# Канал команд — файл control (совместимость и fallback прямой записью) плюс
# FIFO-пробуждение: short `control.sh` пишет файл и толкает FIFO, демон спит
# на `read -t` (bash builtin, без форков) и просыпается мгновенно. В IDLE без
# расписания демон просыпается раз в минуту, а не каждую секунду.
#
# Состояние: state.json (атомарная запись через mv). Переживает kill -9:
# при старте ACTIVE/PAUSED восстанавливается, а если время истекло в простое —
# показывается окно отсчёта, а не мгновенное выключение.
#
# ACTION_OVERRIDE=<cmd> подменяет системное действие (тесты: ACTION_OVERRIDE=echo).

umask 077   # state files are the user's business: settings may hold a webhook token

set -u

STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/omarchy/plugins/shutdown-timer"
mkdir -p "$STATE_DIR"

STATE_FILE="$STATE_DIR/state.json"
RESULTS_DIR="$STATE_DIR/results"
FIRED_FILE="$STATE_DIR/fired.tsv"
FADE_BRIGHTNESS="$STATE_DIR/fade.brightness"
FADE_VOLUME="$STATE_DIR/fade.volume"
HISTORY_FILE="$STATE_DIR/history.tsv"
SCHEDULES_FILE="$STATE_DIR/schedules.tsv"
CONTROL_FILE="$STATE_DIR/control"
CONTROL_DIR="$STATE_DIR/control.d"
FIFO="$STATE_DIR/wake"
PID_FILE="$STATE_DIR/daemon.pid"
LOCK_FILE="$STATE_DIR/daemon.lock"
LOG_FILE="$STATE_DIR/daemon.log"
FINGERPRINT_FILE="$STATE_DIR/daemon.fingerprint"
MODE_FILE="$STATE_DIR/daemon.mode"
# Serializes "read the timer, decide, commit the decision". The object is the
# state *directory* itself, not a lock file inside it: `flock` serializes inodes,
# so a lock file can be swapped for a fresh inode between the open and the lock
# and two processes end up holding two different "locks". A non-empty directory
# cannot be replaced that way — it can only be moved, which moves state.json out
# of the agreed location for every writer at once — and an fd on it is a stable
# object both writers can share.

# The daemon is deliberately detached and survives the shell — that is what
# makes a timer reliable across a UI restart. The same detachment means it can
# outlive the plugin itself: `omarchy plugin remove` deletes the directory and
# has no hook to stop us, so a daemon born from those files would still power
# the machine off on a timer armed before the widget disappeared. The one fact
# below is checked on every pass and again at the last moment before an action:
# no plugin files, no firing.
PLUGIN_DIR="${BASH_SOURCE[0]%/*}"
[[ "$PLUGIN_DIR" == "${BASH_SOURCE[0]}" ]] && PLUGIN_DIR="$PWD"
[[ "$PLUGIN_DIR" == /* ]] || PLUGIN_DIR="$PWD/$PLUGIN_DIR"
plugin_removed() { [[ ! -d "$PLUGIN_DIR" ]]; }

# The id the shell knows this plugin by, read once from the manifest.
PLUGIN_ID=""
if [[ -f "$PLUGIN_DIR/manifest.json" ]]; then
  _manifest=$(<"$PLUGIN_DIR/manifest.json")
  [[ $_manifest =~ \"id\":\ *\"([^\"]+)\" ]] && PLUGIN_ID="${BASH_REMATCH[1]}"
  unset _manifest
fi

# A daemon started by the widget must not fire after the plugin is disabled:
# `omarchy plugin disable` removes the bar entry and unloads the widget and the
# overlay, but it cannot call into the plugin (there is no hook), so the daemon
# checks the same fact the shell uses to decide "enabled" — the plugin id is
# referenced in shell.json. A daemon started from a terminal has no widget
# whose disappearance could be observed; SHUTDOWN_TIMER_UI is set by the QML
# when it launches the daemon, and only then does this check apply.
UI_MANAGED="${SHUTDOWN_TIMER_UI:-0}"
SHELL_CONFIG="${XDG_CONFIG_HOME:-$HOME/.config}/omarchy/shell.json"
plugin_disabled() {
  [[ "$UI_MANAGED" == "1" ]] || return 1
  [[ -n "$PLUGIN_ID" && -f "$SHELL_CONFIG" ]] || return 1
  # One read per tick, no fork: the loop's own rule is "no process per second".
  local cfg=""
  IFS= read -r -d '' cfg < "$SHELL_CONFIG" || true
  [[ $cfg != *"\"$PLUGIN_ID\""* ]]
}

# The build this process is running, written next to the pid. `control.sh
# ensure` compares it with the file on disk, so an in-place update replaces the
# old daemon instead of leaving code that predates the update in charge of an
# armed timer.
build_fingerprint() { stat -Lc '%d:%i:%s:%Y' -- "$PLUGIN_DIR/daemon.sh" 2>/dev/null || true; }

disarm_now() {
  # Removal/disable ends every request: a pending set must not re-arm a timer
  # for a plugin that is no longer there.
  clear_pending_file
  pending_kind=""
  restore_fade
  close_overlay
  # A disarm that never reached the disk is not a disarm. Retry briefly: a
  # transient full/read-only state dir must not leave ACTIVE behind for the
  # next install to restore and fire.
  local i
  for i in $(seq 1 25); do
    set_state "IDLE" "" 0 0 "" 0 0 "" && return 0
    sleep 0.2
  done
  log "could not persist IDLE while disarming — state on disk is still armed"
  return 1
}

OMARCHY_BIN="${OMARCHY_PATH:-/usr/share/omarchy}"
NOTIFY_SEND="${OMARCHY_BIN}/bin/omarchy-notification-send"
NOTIFICATIONS_STATE="$HOME/.local/state/omarchy/notifications.json"

ACTION_OVERRIDE="${ACTION_OVERRIDE:-}"
# Live dry-run switch: when this file is non-empty, the daemon logs the action
# and runs `<file contents> <action>` instead of the real power command. Set by
# `control.sh override`; unlike ACTION_OVERRIDE it does not need a restart, so
# an E2E can exercise a real firing without powering the machine off.
OVERRIDE_FILE="$STATE_DIR/action-override"
# A user request that could not be written into state.json lives here until the
# replacement state is committed. It must survive a daemon restart: otherwise a
# cancel that arrived during a broken write is lost and the old timer fires.
PENDING_FILE="$STATE_DIR/pending.transition"

log() {
  # A desktop plugin runs for months: keep the log bounded, one previous file.
  if [[ -f "$LOG_FILE" ]] && (( $(stat -c %s "$LOG_FILE" 2>/dev/null || echo 0) > 262144 )); then
    mv -f "$LOG_FILE" "$LOG_FILE.1" 2>/dev/null || true
  fi
  printf '%s %s\n' "$(date '+%F %T')" "$*" >> "$LOG_FILE"
}

# ---------- single instance ----------

# util-linux's flock is not optional here: it is the single-instance guard and
# the state lock. Without it the first `flock -n 200` fails as "command not
# found", which the `if !` below reads as "another instance holds the lock" —
# the daemon exits 0 with a wrong reason and the timer silently stops being
# served. Say what is missing, and exit non-zero.
if ! command -v flock >/dev/null 2>&1; then
  log "flock (util-linux) is missing from PATH — refusing to start, the timer cannot be served safely without it"
  printf 'shutdown-timer: flock (util-linux) is missing from PATH — the daemon cannot start\n' >&2
  exit 1
fi
# `command -v` proves the name resolves, not that the binary works: a broken or
# unexecutable flock fails the singleton lock below exactly like a held lock, and
# the daemon would exit 0 with "another instance holds the lock". Probe it on a
# private file — not on /dev/null, whose inode is shared by every process on the
# machine: two daemons starting at once would lock the same inode and one would
# report a working flock as broken.
probe_file=$(mktemp "${TMPDIR:-/tmp}/shutdown-timer-flock-probe.XXXXXX" 2>/dev/null || true)
if [[ -z "$probe_file" ]] || ! ( exec 9<"$probe_file"; flock -n 9 ) 2>/dev/null; then
  [[ -n "$probe_file" ]] && rm -f "$probe_file"
  log "flock is present at $(command -v flock) but does not work — refusing to start"
  printf 'shutdown-timer: flock at %s does not work — the daemon cannot start\n' "$(command -v flock)" >&2
  exit 1
fi
rm -f "$probe_file"

exec 200>"$LOCK_FILE"
if ! flock -n 200; then
  log "another instance holds the lock, exiting"
  exit 0
fi
echo $$ > "$PID_FILE"
printf '%s\n' "$(build_fingerprint)" > "$FINGERPRINT_FILE"
printf '%s\n' "$UI_MANAGED" > "$MODE_FILE"

# wake channel: read end must be RDWR so opening never blocks a writer
[[ -p "$FIFO" ]] || { rm -f "$FIFO"; mkfifo -m 600 "$FIFO"; }
exec 9<>"$FIFO"

# ---------- settings (re-read on every use — a setting can change live) ----------

ui_lang="en"
notify_early_secs=300
overlay_seconds=30
snooze_mins=5
snooze_limit=3
quiet=false

settings_field() {
  local key="$1" default="$2"
  [[ -f "$STATE_DIR/settings.json" ]] || { echo "$default"; return; }
  local raw
  raw=$(<"$STATE_DIR/settings.json")
  if [[ $raw =~ \"$key\":\ *\"([^\"]*)\" ]]; then echo "${BASH_REMATCH[1]}"; return; fi
  if [[ $raw =~ \"$key\":\ *(-?[0-9]+) ]]; then echo "${BASH_REMATCH[1]}"; return; fi
  if [[ $raw =~ \"$key\":\ *(true|false) ]]; then echo "${BASH_REMATCH[1]}"; return; fi
  echo "$default"
}

resolve_lang() {
  local configured
  configured=$(settings_field language auto)
  if [[ "$configured" == "auto" || "$configured" == "system" || -z "$configured" ]]; then
    case "${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}" in
      ru*|Russian*) ui_lang="ru" ;;
      *)            ui_lang="en" ;;
    esac
  else
    ui_lang="$configured"
  fi
}

# A numeric setting is still a string from a file anyone in the session can
# edit, and a bare name in arithmetic is fatal under `set -u`: a hand-written
# `"notifyEarlyMins": "abc"` killed the daemon on the next reload (`abc: unbound
# variable`), and the widget restarted it straight into the same crash. Values
# are validated and clamped here, mirroring the ranges the manifest and
# Service.qml already enforce on their side.
num_setting() { # key default min max
  local v; v=$(settings_field "$1" "$2")
  if [[ "$v" =~ ^-?[0-9]+$ ]]; then
    # 10#: a leading zero is decimal, and a negative value must still be
    # clamped by min (snoozeLimit -5 -> 0), not replaced by the default.
    if [[ "$v" == -* ]]; then v=$((-10#${v#-})); else v=$((10#$v)); fi
  else
    v="$2"
  fi
  (( v < $3 )) && v=$3
  (( v > $4 )) && v=$4
  printf '%s' "$v"
}

reload_settings() {
  notify_early_secs=$(( $(num_setting notifyEarlyMins 5 0 60) * 60 ))
  overlay_seconds=$(num_setting overlaySeconds 30 5 120)
  # shellcheck disable=SC2034  # advertised in README; the CLI owns the default
  snooze_mins=$(num_setting snoozeMins 5 1 60)
  snooze_limit=$(num_setting snoozeLimit 3 0 99)
  quiet=$(settings_field quiet false)
  resolve_lang
}

# ---------- localization (mirrors Model.js) ----------

format_time() {
  local s=$1 h m sec
  h=$((s / 3600)); m=$(((s % 3600) / 60)); sec=$((s % 60))
  if (( h > 0 )); then printf "%d:%02d:%02d" $h $m $sec
  else printf "%02d:%02d" $m $sec; fi
}

format_time_human() {
  local s=$1 h m sec parts="" hu mu su
  h=$((s / 3600)); m=$(((s % 3600) / 60)); sec=$((s % 60))
  if [[ "$ui_lang" == "ru" ]]; then hu="ч"; mu="м"; su="с"; else hu="h"; mu="m"; su="s"; fi
  (( h > 0 )) && parts="${h}${hu} "
  (( m > 0 )) && parts="${parts}${m}${mu} "
  printf '%s%s' "$parts" "${sec}${su}"
}

action_label() {
  if [[ "$ui_lang" == "ru" ]]; then
    case "$1" in
      poweroff) echo "Выключить" ;; reboot) echo "Перезагрузить" ;;
      suspend) echo "Сон" ;; hibernate) echo "Гибернация" ;; *) echo "$1" ;;
    esac
  else
    case "$1" in
      poweroff) echo "Power off" ;; reboot) echo "Reboot" ;;
      suspend) echo "Suspend" ;; hibernate) echo "Hibernate" ;; *) echo "$1" ;;
    esac
  fi
}

notify_title() { if [[ "$ui_lang" == "ru" ]]; then echo "Система"; else echo "System"; fi; }

# ---------- smart conditions: user processes, webhook, ambient fade ----------

# A process the user asked us to wait for (waitForProcesses, comma separated).
# Exact names only (pgrep -x): a substring match would find the daemon's own
# command line and wait forever.
processes_holding() {
  local list name
  list=$(settings_field waitForProcesses "")
  [[ -n "$list" ]] || return 1
  local IFS=','
  for name in $list; do
    name="${name#"${name%%[![:space:]]*}"}"
    name="${name%"${name##*[![:space:]]}"}"
    [[ -z "$name" ]] && continue
    local pid ppid
    for pid in $(pgrep -x "$name" 2>/dev/null); do
      # The daemon's own loop sleep has this exact name; it must never count
      # as "the user's process is still running".
      ppid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
      [[ "$ppid" == "$$" ]] && continue
      printf '%s' "$name"
      return 0
    done
  done
  return 1
}

# A webhook fired after the action, never blocking the timer: curl runs in the
# background with a five second cap.
#
# The URL usually carries the token of the service it posts to. Anything passed
# as an argument is world-readable through /proc/<pid>/cmdline (no hidepid on a
# stock Linux desktop), so the URL never becomes an argument: curl reads its
# whole request from a config on stdin (-K -). A URL that cannot be one config
# value — a newline or a control character would add directives of its own — is
# refused instead of being pasted in.
run_webhook() {
  local url
  url=$(settings_field webhookUrl "")
  [[ -n "$url" ]] || return 0
  case "$url" in
    http://*|https://*) ;;
    *) log "webhook skipped: not an http(s) URL"; return 0 ;;
  esac
  # One quoted config value: a quote or a backslash would end it, a newline or
  # a tab would start a directive of its own. Real webhook URLs carry none of
  # them (they are percent-encoded), so refusing is cheaper than escaping.
  case "$url" in
    *'"'*|*\\*|*$'\n'*|*$'\r'*|*$'\t'*)
      log "webhook skipped: URL has a character a curl config cannot hold"; return 0 ;;
  esac
  command -v curl >/dev/null || { log "webhook skipped: no curl"; return 0; }
  local body esc_body
  body=$(printf '{"plugin":"shutdown-timer","action":"%s","at":%s}' "$1" "$(date +%s)")
  # The body is built from a validated action name; escape the JSON quotes for
  # curl's config parser.
  esc_body=${body//\"/\\\"}
  {
    printf 'url = "%s"\n' "$url"
    printf 'data = "%s"\n' "$esc_body"
    printf 'header = "Content-Type: application/json"\n'
    printf 'request = "POST"\nmax-time = 5\nsilent\noutput = "/dev/null"\n'
  } | curl -K - >>"$LOG_FILE" 2>&1 200>&- &
  log "webhook sent for $1"
}

# Ambient fade: the last few minutes dim the screen and the sound, and a
# cancel puts both back. Values are saved first, so a crash mid-fade still
# leaves a file to restore from.
fade_saved() { [[ -s "$FADE_BRIGHTNESS" || -s "$FADE_VOLUME" ]]; }

start_fade() {
  [[ "$(settings_field ambientFade false)" == "true" ]] || return 0
  fade_saved && return 0
  local cur max vol scaled
  if command -v brightnessctl >/dev/null; then
    cur=$(brightnessctl get 2>/dev/null) || cur=""
    max=$(brightnessctl max 2>/dev/null) || max=""
    if [[ "$cur" =~ ^[0-9]+$ && "$max" =~ ^[0-9]+$ ]] && (( max > 0 )); then
      printf '%s' "$cur" >"$FADE_BRIGHTNESS"
      brightnessctl set "$(( cur * 55 / 100 ))" >/dev/null 2>&1 || true
    fi
  fi
  if command -v wpctl >/dev/null; then
    vol=$(wpctl get-volume @DEFAULT_AUDIO_SINK@ 2>/dev/null | awk '{print $2}')
    if [[ -n "$vol" ]]; then
      printf '%s' "$vol" >"$FADE_VOLUME"
      scaled=$(awk -v v="$vol" 'BEGIN { printf "%.2f", v * 0.6 }')
      wpctl set-volume @DEFAULT_AUDIO_SINK@ "$scaled" >/dev/null 2>&1 || true
    fi
  fi
  log "ambient fade started"
}

restore_fade() {
  fade_saved || return 0
  if [[ -s "$FADE_BRIGHTNESS" ]] && command -v brightnessctl >/dev/null; then
    brightnessctl set "$(<"$FADE_BRIGHTNESS")" >/dev/null 2>&1 || true
  fi
  if [[ -s "$FADE_VOLUME" ]] && command -v wpctl >/dev/null; then
    wpctl set-volume @DEFAULT_AUDIO_SINK@ "$(<"$FADE_VOLUME")" >/dev/null 2>&1 || true
  fi
  rm -f "$FADE_BRIGHTNESS" "$FADE_VOLUME"
  log "ambient fade restored"
}

notify_in()    { if [[ "$ui_lang" == "ru" ]]; then echo "через";   else echo "in";     fi; }

# ---------- state: pure-bash read/write, atomic ----------

status="IDLE"; action=""; time_left=0; target_time=0
persist_warned_at=0
pending_warned_at=0
lock_warned_at=0
mode=""; start_time=0; snooze_count=0; reason=""

read_state() {
  [[ -f "$STATE_FILE" ]] || return 0
  local raw
  raw=$(<"$STATE_FILE")
  [[ $raw =~ \"status\":\ *\"([A-Z_]+)\" ]]     && status="${BASH_REMATCH[1]}"     || status="IDLE"
  [[ $raw =~ \"action\":\ *\"([a-z]*)\" ]]      && action="${BASH_REMATCH[1]}"     || action=""
  [[ $raw =~ \"timeLeft\":\ *(-?[0-9]+) ]]      && time_left="${BASH_REMATCH[1]}"  || time_left=0
  [[ $raw =~ \"targetTime\":\ *(-?[0-9]+) ]]    && target_time="${BASH_REMATCH[1]}" || target_time=0
  [[ $raw =~ \"mode\":\ *\"([a-z]*)\" ]]        && mode="${BASH_REMATCH[1]}"       || mode=""
  [[ $raw =~ \"startTime\":\ *(-?[0-9]+) ]]     && start_time="${BASH_REMATCH[1]}" || start_time=0
  [[ $raw =~ \"snoozeCount\":\ *(-?[0-9]+) ]]   && snooze_count="${BASH_REMATCH[1]}" || snooze_count=0
  [[ $raw =~ \"reason\":\ *\"([^\"]*)\" ]]      && reason="${BASH_REMATCH[1]}"     || reason=""
}

# The daemon is the only writer of state.json in normal operation: every
# set_state call below runs in this process, one tick at a time. The single
# exception is `control.sh write_idle_state()` (the uninstall path, used when no
# daemon answers), and it takes the same directory lock exactly like
# `consume_one_shot()` does. A new write path must take that lock too, or it can
# erase a decision that is being taken and dispatch an action against a timer
# nobody consumed.
state_line=""
# When non-empty, write_state() resolves state.json through this directory (an
# open fd such as /proc/self/fd/7) instead of the pathname. consume_one_shot()
# sets it while it holds the lock: a directory moved out from under the daemon
# then cannot redirect the write into the replacement directory.
state_io_dir=""
write_state() {
  local line r dir="${state_io_dir:-$STATE_DIR}" file tmp
  file="$dir/state.json"
  tmp="$dir/state.json.tmp"
  # The figure the UI reads is never negative, even while a watched process
  # holds the timer past its deadline.
  (( time_left < 0 )) && time_left=0
  schedule_count          # sets SCHEDULE_N (no subshell)
  dnd_state               # sets DND_STATE
  # `reason` is free text from process/inhibitor names; without escaping one
  # double quote makes state.json unparseable and the widget freezes silently.
  r="$reason"
  r="${r//\\/\\\\}"; r="${r//\"/\\\"}"
  r="${r//$'\n'/ }"; r="${r//$'\r'/ }"; r="${r//$'\t'/ }"
  printf -v line '{"status":"%s","action":"%s","timeLeft":%d,"targetTime":%d,"mode":"%s","startTime":%d,"snoozeCount":%d,"reason":"%s","scheduleCount":%d,"dnd":%s,"pid":%d}' \
    "$status" "$action" "$time_left" "$target_time" "$mode" "$start_time" "$snooze_count" "$r" \
    "$SCHEDULE_N" "$DND_STATE" "$$"
  [[ "$line" == "$state_line" && -f "$STATE_FILE" ]] && return 0
  # The cache describes what is committed, not what was attempted: if the
  # temp write or the rename fails, a retry must write again instead of
  # matching state_line and reporting a success that never reached the disk.
  # A planted symlink at the fixed temp path must not redirect the write into
  # another file; `set -C` refuses to write through an existing path.
  [[ -d "$tmp" ]] && return 1
  rm -f "$tmp" 2>/dev/null
  if ! ( set -C; printf '%s\n' "$line" > "$tmp" ); then
    return 1
  fi
  if ! mv -fT "$tmp" "$file"; then
    return 1
  fi
  state_line="$line"
  return 0
}

set_state() {
  status="$1"; action="$2"; time_left="$3"; target_time="$4"
  mode="$5"; start_time="$6"; snooze_count="${7:-0}"; reason="${8:-}"
  write_state
}

# The identity of the timer on disk: status|action|targetTime, read fresh and
# without touching the in-memory view (read_state would overwrite it).
state_identity() {
  local raw="" s="IDLE" a="" t=0
  [[ -f "$STATE_FILE" ]] && raw=$(<"$STATE_FILE")
  [[ $raw =~ \"status\":\ *\"([A-Z_]+)\" ]]  && s="${BASH_REMATCH[1]}"
  [[ $raw =~ \"action\":\ *\"([a-z]*)\" ]]   && a="${BASH_REMATCH[1]}"
  [[ $raw =~ \"targetTime\":\ *(-?[0-9]+) ]] && t="${BASH_REMATCH[1]}"
  printf '%s|%s|%s' "$s" "$a" "$t"
}

# The state lock. A check-then-write is not a compare-and-swap: between the
# read and the write another writer — `control.sh uninstall` writing IDLE, a
# re-arming helper — can replace the timer, and the write then erases a timer
# nobody decided to consume while the action captured for the old one runs.
# Every writer of state.json takes this lock, so a decision that is taken and
# committed inside it cannot be overtaken. A hand edit with `vi` takes no lock;
# no file-based protocol can stop that, and the failing identity check still
# refuses most of it.
#
# Re-entrant on purpose: a second `exec 7>>` would reopen the same fd and drop
# the lock while the outer section is still inside it. The depth counter keeps
# one fd and one lock.
# The object we lock is the state directory; this verifies that the fd really is
# that object (owner, device, inode) and not a directory someone moved out of the
# way. Locking a directory cannot be split by replacing a pathname the way a lock
# file can; this check covers the remaining replacement: moving the directory.
state_lock_id_ok() {
  local held path_now
  held=$(stat -Lc '%u:%d:%i' /proc/self/fd/7 2>/dev/null) || return 1
  path_now=$(stat -Lc '%u:%d:%i' "$STATE_DIR" 2>/dev/null) || return 1
  [[ "$held" == "$path_now" && "$held" == "$EUID:"* ]]
}

state_lock_depth=0
state_lock() {
  if (( state_lock_depth > 0 )); then
    state_lock_depth=$(( state_lock_depth + 1 ))
    return 0
  fi
  if ! exec 7<"$STATE_DIR"; then
    return 1
  fi
  if ! flock -x -w 2 7; then
    exec 7>&-
    return 1
  fi
  if ! state_lock_id_ok; then
    exec 7>&-
    return 2
  fi
  state_lock_depth=1
  return 0
}
state_unlock() {
  (( state_lock_depth > 0 )) || return 0
  state_lock_depth=$(( state_lock_depth - 1 ))
  (( state_lock_depth == 0 )) && exec 7>&-
  return 0
}

# Consume the one-shot only once the state is actually on disk. If the temp
# write or the rename fails (disk full, read-only state dir), a power action
# must not run: the old timer would still be on disk and a restart would fire
# it again. The caller retries on the next tick; the failure is logged once a
# minute, not once a second.
#
# The timer must also still be the one the gate approved: between the gate and
# this write the disk can change under us, and writing IDLE would erase a timer
# nobody decided to consume (and dispatch an action against it). The check and
# the write therefore happen under the state lock, in one step.
#
# The plugin's own files are re-checked here as well: `final_gate()` runs a
# moment earlier, and a removal or a disable that lands after it must still
# stop the action. This is the last point that can refuse before the power
# action itself (which repeats the check once more).
consume_one_shot() { # action state_action state_target state_status
  local act="$1" snap_action="$2" snap_target="$3" snap_status="$4"
  local ident rc=1 lrc=0

  state_lock; lrc=$?
  if (( lrc != 0 )); then
    # A lock held by another writer, one that cannot be opened, or one whose
    # file was swapped under us turns into "the machine does not power off" if it
    # is silent. Say it, once a minute, not once a second: the log is bounded.
    if (( EPOCHSECONDS - lock_warned_at >= 60 )); then
      if (( lrc == 2 )); then
        log "NOT firing $act: the state lock ($STATE_DIR) is not the directory this process locked — refusing to treat another process's lock as ours"
      else
        log "NOT firing $act: the state lock ($STATE_DIR) could not be taken (busy or not readable) — retrying next tick"
      fi
      lock_warned_at=$EPOCHSECONDS
    fi
    return 1
  fi

  ident=$(state_identity)
  if [[ "$ident" != "$snap_status|$snap_action|$snap_target" ]]; then
    state_unlock
    log "NOT firing $act: the timer changed after the final checks ($snap_status|$snap_action|$snap_target -> $ident)"
    return 1
  fi
  if plugin_removed; then
    state_unlock
    log "plugin removed before the one-shot was consumed — not firing $act"
    return 1
  fi
  if plugin_disabled; then
    state_unlock
    log "plugin disabled before the one-shot was consumed — not firing $act"
    return 1
  fi

  # The path can still be swapped between taking the lock and the write, and the
  # write is the moment that matters: verify once more, immediately before it.
  if ! state_lock_id_ok; then
    state_unlock
    if (( EPOCHSECONDS - lock_warned_at >= 60 )); then
      log "NOT firing $act: the state lock ($STATE_DIR) changed between the lock and the write — refusing"
      lock_warned_at=$EPOCHSECONDS
    fi
    return 1
  fi

  # The write goes through the fd, not the pathname: if the state directory is
  # moved after this check, the consumed state still lands in the directory we
  # hold locked, instead of one another process may be writing under its own
  # lock. The check below catches the move itself and refuses the action.
  state_io_dir="/proc/self/fd/7"
  if set_state "IDLE" "$act" 0 "$snap_target" "" 0 0 ""; then
    rc=0
  fi
  state_io_dir=""
  if (( rc == 0 )) && ! state_lock_id_ok; then
    state_unlock
    if (( EPOCHSECONDS - lock_warned_at >= 60 )); then
      log "NOT firing $act: the state directory was moved under the lock — the decision was taken against a directory that is no longer at $STATE_DIR"
      lock_warned_at=$EPOCHSECONDS
    fi
    return 1
  fi
  state_unlock

  if (( rc == 0 )); then
    persist_warned_at=0
    return 0
  fi
  if (( EPOCHSECONDS - persist_warned_at >= 60 )); then
    log "NOT firing $act: could not persist the consumed state in $STATE_FILE"
    persist_warned_at=$EPOCHSECONDS
  fi
  return 1
}

# A user request (cancel, pause, snooze) whose state change has not reached the
# disk yet. While one is pending the daemon refuses to fire: the request must
# win over the timer. The visible effects (closing the overlay, restoring the
# fade) happen only after the new state is committed, so a failed write cannot
# look like a successful cancel.
pending_kind=""
pending_status=""; pending_action=""; pending_time_left=0; pending_target=0
pending_mode=""; pending_start=0; pending_snooze=0; pending_history=""
# The reqid of a CLI that waits for an answer (snooze). Empty for callers that
# do not wait, and for every other kind of request.
pending_reqid=""

write_pending() {
  local line sep=$'\x1f'
  # Unit separator, not a tab: tab is IFS whitespace, so `read` collapses a
  # run of them and an empty field (cancel has no action) would shift the rest.
  printf -v line "%s${sep}%s${sep}%s${sep}%s${sep}%s${sep}%s${sep}%s${sep}%s${sep}%s${sep}%s" \
    "$pending_kind" "$pending_status" "$pending_action" "$pending_time_left" "$pending_target" \
    "$pending_mode" "$pending_start" "$pending_snooze" "$pending_history" "$pending_reqid"
  [[ -d "$PENDING_FILE.tmp" ]] && return 1
  rm -f "$PENDING_FILE.tmp" 2>/dev/null
  if ! ( set -C; printf '%s\n' "$line" > "$PENDING_FILE.tmp" ); then return 1; fi
  mv -fT "$PENDING_FILE.tmp" "$PENDING_FILE"
}

clear_pending_file() {
  [[ -n "${PENDING_FILE:-}" ]] && rm -f "$PENDING_FILE" "$PENDING_FILE.tmp" 2>/dev/null
  return 0
}

load_pending() {
  [[ -f "$PENDING_FILE" ]] || return 0
  local kind pstatus paction pleft ptarget pmode pstart psnooze phist preqid
  IFS=$'\x1f' read -r kind pstatus paction pleft ptarget pmode pstart psnooze phist preqid \
    < "$PENDING_FILE" || return 0
  case "$kind" in
    set|reset|resume|cancel|pause|snooze) ;;
    *) log "ignoring corrupt pending request in $PENDING_FILE"; clear_pending_file; return 0 ;;
  esac
  if [[ ! "$pleft" =~ ^-?[0-9]+$ || ! "$ptarget" =~ ^-?[0-9]+$ \
        || ! "$pstart" =~ ^-?[0-9]+$ || ! "$psnooze" =~ ^-?[0-9]+$ ]]; then
    log "ignoring corrupt pending request in $PENDING_FILE"
    clear_pending_file
    return 0
  fi
  pending_kind="$kind"; pending_status="$pstatus"; pending_action="$paction"
  pending_time_left="$pleft"; pending_target="$ptarget"; pending_mode="$pmode"
  pending_start="$pstart"; pending_snooze="$psnooze"; pending_history="$phist"
  pending_reqid="${preqid:-}"
  log "restored pending $kind request from $PENDING_FILE"
  return 0
}

apply_pending_request() { # [retry]
  [[ -n "$pending_kind" ]] || return 0
  if ! set_state "$pending_status" "$pending_action" "$pending_time_left" "$pending_target" \
       "$pending_mode" "$pending_start" "$pending_snooze" ""; then
    return 1
  fi
  # A request that arrives with a deadline already in the past gets the same
  # visible window as an overdue ACTIVE restored at startup. Applying the raw
  # past target would fire ~1 s after a restart, with no overlay, no
  # notification and no state ever showing an armed timer.
  if [[ "$pending_status" == "ACTIVE" && "$pending_target" -le "$EPOCHSECONDS" ]]; then
    local wnow=$EPOCHSECONDS
    if ! set_state "COUNTDOWN" "$pending_action" "$overlay_seconds" \
         "$((wnow + overlay_seconds))" "$pending_mode" "$wnow" "$pending_snooze" ""; then
      # Keep the request: the hold stays and the window is retried next tick.
      return 1
    fi
    announced_countdown=true
    summon_overlay
    log "pending $pending_kind arrived overdue — ${overlay_seconds}s window"
  fi
  # The replacement state is committed; only now may the request be dropped.
  clear_pending_file
  local kind="$pending_kind" hist="$pending_history" reqid="$pending_reqid"
  pending_kind=""; pending_reqid=""
  # A CLI that waits for an answer learns about it here, after the write, not
  # when the command was queued: an overlay that closes on the queue and an
  # unwritable state would leave an armed timer behind a closed window.
  if [[ "$kind" == "snooze" && -n "$reqid" ]]; then
    request_result "$reqid" "ok $pending_target"
  fi
  case "$kind" in
    cancel) restore_fade; close_overlay; announced_early=false; announced_countdown=false ;;
    pause)  restore_fade; close_overlay ;;
    snooze) close_overlay; announced_early=false; announced_countdown=false ;;
    set|reset|resume) announced_early=false; announced_countdown=false ;;
  esac
  if [[ -n "$hist" ]]; then append_history "${hist%%|*}" "${hist#*|}"; fi
  [[ "${1:-}" == "retry" ]] && log "pending $kind persisted after a failed write"
  return 0
}

request_state() { # kind status action left target mode start snooze history [reqid]
  pending_kind="$1"; pending_status="$2"; pending_action="$3"; pending_time_left="$4"
  pending_target="$5"; pending_mode="$6"; pending_start="$7"; pending_snooze="$8"
  pending_history="${9:-}"; pending_reqid="${10:-}"
  if ! write_pending; then
    # The journal could not be written. If the state itself commits, the
    # request is still durable; only when BOTH writes fail is the command
    # unsaved. In that case the caller must keep the queued command until it
    # can be retried: a hold that exists only in this process dies with it,
    # and a replacement daemon would recover and fire the old timer.
    if apply_pending_request; then return 0; fi
    command_ok=0
    log "could not persist the pending '$1' request or the state — keeping the command for retry"
    return 1
  fi
  if apply_pending_request; then return 0; fi
  log "user request '$1' could not be persisted — the timer is inhibited until it can"
  return 0
}

# ---------- history ----------

append_history() { # outcome action
  printf '%s\t%s\t%s\n' "$(date +%s)" "$1" "$2" >> "$HISTORY_FILE"
  [[ -d "$HISTORY_FILE.tmp" ]] && return 0
  rm -f "$HISTORY_FILE.tmp" 2>/dev/null
  if ( set -C; tail -n 50 "$HISTORY_FILE" > "$HISTORY_FILE.tmp" ) 2>/dev/null; then
    mv -fT "$HISTORY_FILE.tmp" "$HISTORY_FILE"
  fi
}

# ---------- schedules ----------
# schedules.tsv: id<TAB>HH:MM<TAB>days (1-7, comma)<TAB>action<TAB>lastFired YYYY-MM-DD

schedule_count() {
  [[ -f "$SCHEDULES_FILE" ]] || { SCHEDULE_N=0; return 0; }
  local n=0 line
  while IFS= read -r line; do [[ -n "$line" ]] && n=$((n + 1)); done < "$SCHEDULES_FILE"
  SCHEDULE_N=$n
}

days_match() { # days-spec ; true if today matches
  local spec="$1" today
  [[ "$spec" == "once" ]] && return 0
  today=$(date +%u)   # 1=Mon .. 7=Sun
  local d
  for d in ${spec//,/ }; do [[ "$d" == "$today" ]] && return 0; done
  return 1
}

# A result file is consumed by the CLI that asked for it. When the daemon
# answers after the CLI's 2 s wait, nobody will read that file. Age, not
# "not the current reqid", is the safe test: a result being written right now
# has a fresh mtime, while an orphan is minutes old.
ensure_results_dir() {
  if [[ -L "$RESULTS_DIR" ]]; then log "refusing results: $RESULTS_DIR is a symlink"; return 1; fi
  if [[ -e "$RESULTS_DIR" && ! -d "$RESULTS_DIR" ]]; then log "refusing results: $RESULTS_DIR is not a directory"; return 1; fi
  if [[ ! -d "$RESULTS_DIR" ]]; then
    mkdir -m 700 "$RESULTS_DIR" || { log "cannot create $RESULTS_DIR"; return 1; }
  fi
  local owner mode
  owner=$(stat -c '%u' -- "$RESULTS_DIR" 2>/dev/null) || { log "cannot stat $RESULTS_DIR"; return 1; }
  [[ "$owner" == "$EUID" ]] || { log "refusing results: $RESULTS_DIR is owned by uid $owner"; return 1; }
  mode=$(stat -c '%a' -- "$RESULTS_DIR" 2>/dev/null) || { log "cannot stat $RESULTS_DIR"; return 1; }
  if [[ "$mode" != "700" ]]; then
    chmod 700 "$RESULTS_DIR" 2>/dev/null || { log "refusing results: $RESULTS_DIR has mode $mode"; return 1; }
  fi
}

prune_results() {
  [[ -d "$RESULTS_DIR" && ! -L "$RESULTS_DIR" ]] || return 0
  find "$RESULTS_DIR" -maxdepth 1 -type f -mmin +2 -delete 2>/dev/null || true
}

# A result file is the daemon's answer to one concrete CLI request. The CLI
# cannot infer success from the row disappearing: a one-shot row disappears
# when it fires too, and that arms a countdown. The name is the reqid the CLI
# generated; an empty reqid means an older caller that does not wait, so there
# is nobody to answer.
request_result() { # reqid word
  local reqid="${1:-}" word="${2:-}"
  [[ -n "$reqid" ]] || return 0
  # The reqid becomes a filename. The CLI only emits [0-9A-Za-z-], and a
  # command channel shared by the user's own processes must not be able to
  # traverse out of results/.
  [[ "$reqid" =~ ^[0-9A-Za-z-]+$ ]] || { log "refusing result for a bad reqid '$reqid'"; return 1; }
  ensure_results_dir || return 1
  prune_results
  local tmp
  tmp=$(mktemp "$RESULTS_DIR/.result.XXXXXX") || return 1
  if ! printf '%s\n' "$word" > "$tmp" || ! mv -fT "$tmp" "$RESULTS_DIR/$reqid"; then
    rm -f "$tmp"
    return 1
  fi
}

# fired.tsv is the durable trace of an occurrence:
# id<TAB>epoch<TAB>YYYY-MM-DD<TAB>HH:MM<TAB>action. It is what separates "this
# schedule fired and its row is gone" from "there never was such a schedule"
# after a once row removes itself. The file is append-only under its own lock
# (the daemon's main lock stays untouched) and trimmed so a daily schedule
# cannot grow it without bound.
#
# fired.tsv is internal state: a symlink or a directory there must never be
# followed or appended through. The file is rewritten with mktemp + mv -fT, so
# a failed write leaves the previous rows intact.
fired_file_ok() {
  if [[ -L "$FIRED_FILE" ]]; then log "refusing fired record: $FIRED_FILE is a symlink"; return 1; fi
  if [[ -e "$FIRED_FILE" && ! -f "$FIRED_FILE" ]]; then log "refusing fired record: $FIRED_FILE is not a regular file"; return 1; fi
  return 0
}

record_fired() { # id hm action
  local id="$1" hm="$2" act="${3:-}" tmp trim n
  fired_file_ok || return 1
  {
    flock -x -w 2 201 || return 1
    fired_file_ok || return 1
    tmp=$(mktemp "$STATE_DIR/.fired.XXXXXX") || return 1
    if [[ -f "$FIRED_FILE" ]] && ! cat "$FIRED_FILE" > "$tmp"; then
      rm -f "$tmp"; return 1
    fi
    if ! printf '%s\t%s\t%s\t%s\t%s\n' "$id" "$EPOCHSECONDS" "$(date +%F)" "$hm" "$act" >> "$tmp"; then
      rm -f "$tmp"; return 1
    fi
    n=$(wc -l < "$tmp" 2>/dev/null || printf '0')
    if (( n > 50 )); then
      trim=$(mktemp "$STATE_DIR/.fired.XXXXXX") || { rm -f "$tmp"; return 1; }
      if ! tail -n 50 "$tmp" > "$trim" || ! mv -fT "$trim" "$tmp"; then
        rm -f "$tmp" "$trim"; return 1
      fi
    fi
    if ! mv -fT "$tmp" "$FIRED_FILE"; then rm -f "$tmp"; return 1; fi
  } 201>"$STATE_DIR/fired.lock"
}

fired_record() { # id -> last matching row
  [[ -f "$FIRED_FILE" && ! -L "$FIRED_FILE" ]] || return 1
  awk -F'\t' -v id="$1" '$1==id {line=$0} END {if (line!="") print line; else exit 1}' "$FIRED_FILE"
}

# The state file is the only authority on whether a countdown is live. A row
# match in fired.tsv can be days old; without this check it would tell the
# user a countdown is running while the machine is IDLE.
schedule_is_armed() {
  [[ -f "$STATE_FILE" ]] || return 1
  local raw; raw=$(<"$STATE_FILE")
  [[ "$raw" =~ \"status\":[[:space:]]*\"(ACTIVE|COUNTDOWN|COUNTDOWN_SCHED)\" ]] || return 1
  [[ "$raw" =~ \"mode\":[[:space:]]*\"schedule\" ]]
}

# Every rewrite here reads schedules.tsv and writes its own .tmp sibling before
# `mv -fT`; the paths differ, so SC2094's "same file" guess does not apply.
# shellcheck disable=SC2094
check_schedules() {
  [[ -f "$SCHEDULES_FILE" ]] || return 0
  [[ "$status" == "IDLE" ]] || return 0
  local now today line id hm days act last fired_any=false target hh mm
  now=$EPOCHSECONDS
  today=$(date +%F)
  while IFS=$'\t' read -r id hm days act last; do
    [[ -n "$id" ]] || continue
    # Accept 8:30 as well as 08:30: older rows and hand edits may use a single
    # digit hour, which never matches the zero-padded `date +%H:%M`.
    [[ "$hm" =~ ^([0-9]{1,2}):([0-9]{1,2})$ ]] || continue
    hh=$((10#${BASH_REMATCH[1]})); mm=$((10#${BASH_REMATCH[2]}))
    (( hh <= 23 && mm <= 59 )) || continue
    target=$(date -d "today $(printf '%02d:%02d' "$hh" "$mm")" +%s 2>/dev/null) || continue
    # Catch up for two minutes after the minute: the first IDLE check after a
    # start, a disable or a countdown can be up to 30 s late, and a schedule
    # due in the first half-minute of a run used to be skipped for the day.
    (( now >= target && now - target <= 120 )) || continue
    [[ "$last" == "$today" ]] && continue
    # A once row is spent once it has a stamp, whatever the day. The stamp is a
    # date, so "not today" is not evidence that the row has not fired: a row
    # whose removal failed carries yesterday's stamp and would otherwise fire
    # again on the next day.
    if [[ "$days" == "once" && "$last" != "-" && -n "$last" ]]; then continue; fi
    days_match "$days" || continue
    fired_any=true
    # The stamp is the occurrence's only record. Arm the countdown only after
    # it is committed: a failed write would leave the occurrence unmarked and
    # the next IDLE tick would re-arm it after the first countdown is consumed.
    [[ -d "$SCHEDULES_FILE.tmp" ]] && { log "schedule $id not armed: could not write the last-fired stamp"; continue; }
    rm -f "$SCHEDULES_FILE.tmp" 2>/dev/null
    if ! ( set -C; awk -F'\t' -v id="$id" -v today="$today" 'BEGIN{OFS="\t"} $1==id{$5=today} {print}' \
         "$SCHEDULES_FILE" > "$SCHEDULES_FILE.tmp" ); then
      log "schedule $id not armed: could not write the last-fired stamp"
      continue
    fi
    if ! mv -fT "$SCHEDULES_FILE.tmp" "$SCHEDULES_FILE"; then
      log "schedule $id not armed: could not replace $SCHEDULES_FILE"
      continue
    fi
    now=$EPOCHSECONDS
    if set_state "COUNTDOWN_SCHED" "$act" "$overlay_seconds" "$((now + overlay_seconds))" "schedule" "$now" 0 ""; then
      append_history "scheduled" "$act"
      log "schedule $id fired ($hm $days $act)"
      # Durable proof that this occurrence fired, written before a once row is
      # removed: the row disappearing is then explainable, and `schedule
      # remove` can say "already fired" instead of "not found" or, worse,
      # "removed" while the countdown it armed is still running.
      local fired_ok=1
      if ! record_fired "$id" "$hm" "$act"; then
        fired_ok=0
        log "schedule $id fired but the fired record could not be written"
      fi
      # `once` is a single occurrence, not a weekly weekday: drop the row after
      # it has fired (the stamp already prevents a second fire if this fails).
      # If the fired record could not be written, keep the row: removing it
      # would make a later `schedule remove` answer not-found while the
      # countdown armed by this firing is still running.
      if [[ "$days" == "once" ]]; then
        if (( ! fired_ok )); then
          log "schedule $id fired but its once row was kept: no fired record"
        else
          [[ -d "$SCHEDULES_FILE.tmp" ]] || rm -f "$SCHEDULES_FILE.tmp" 2>/dev/null
          if [[ ! -d "$SCHEDULES_FILE.tmp" ]] \
             && ( set -C; awk -F'\t' -v id="$id" '$1 != id {print}' "$SCHEDULES_FILE" > "$SCHEDULES_FILE.tmp" ) \
             && mv -fT "$SCHEDULES_FILE.tmp" "$SCHEDULES_FILE"; then
            log "schedule $id removed (once)"
          else
            log "schedule $id fired but could not be removed"
          fi
        fi
      fi
    else
      # The stamp stands: the occurrence is consumed even if the countdown
      # could not be persisted. At-most-once beats a second firing.
      log "schedule $id stamped for $today, but the countdown could not be persisted"
    fi
    break
  done < "$SCHEDULES_FILE"
  $fired_any && return 0
  return 0
}

# ---------- conditions (TZ 9.4) ----------

dnd_state() {
  DND_STATE=false
  [[ -f "$NOTIFICATIONS_STATE" ]] || return 0
  local raw; raw=$(<"$NOTIFICATIONS_STATE")
  [[ $raw =~ \"dnd\":\ *true ]] && DND_STATE=true
}

battery_guard_should_swap() { # action → prints "suspend" if guard flips it
  [[ "$(settings_field batteryGuard false)" == "true" ]] || { echo "$1"; return; }
  local bat="/sys/class/power_supply/BAT0"
  [[ -d "$bat" ]] || { echo "$1"; return; }
  local st cap thresh
  st=$(<"$bat/status"); cap=$(<"$bat/capacity")
  thresh=$(num_setting batteryThreshold 20 5 50)
  if [[ "$st" == "Discharging" && "$cap" -lt "$thresh" && "$1" == "poweroff" ]]; then
    echo "suspend"
  else
    echo "$1"
  fi
}

inhibitors_holding() { # prints reason if another process blocks sleep:shutdown
  [[ "$(settings_field waitForInhibitors false)" == "true" ]] || return 1
  command -v systemd-inhibit >/dev/null || return 1
  local line i n what why
  local -a f
  while IFS= read -r line; do
    [[ "$line" == *"shutdown-timer"* || "$line" == *"daemon.sh"* ]] && continue
    # Columns: WHO UID USER PID COMM WHAT WHY MODE. WHAT is a colon-separated
    # verb list, WHY may contain spaces and MODE is the last word. A fixed
    # field index printed the USER column ("inhibited: root") instead.
    read -r -a f <<< "$line"
    n=${#f[@]}
    what=""; why=""
    for ((i = 5; i < n - 1; i++)); do
      if [[ "${f[i]}" =~ ^(sleep|shutdown|idle|delay)(:(sleep|shutdown|idle|delay))*$ ]]; then
        what="${f[i]}"
        why="${f[*]:i+1:n-i-2}"
        break
      fi
    done
    [[ -n "$what" ]] || continue
    [[ ":$what:" == *":sleep:"* || ":$what:" == *":shutdown:"* ]] || continue
    printf '%s' "${why:-inhibitor} ($what)" | cut -c1-60
    return 0
  done < <(systemd-inhibit --list --no-pager 2>/dev/null)
  return 1
}

# ---------- notification / action ----------

send_notification() { # urgency title body
  [[ "$quiet" == "true" ]] && return 0
  [[ "$(dnd_state)" == "true" && "$1" != "critical" ]] && return 0
  if [[ -x "$NOTIFY_SEND" ]]; then
    "$NOTIFY_SEND" -u "$1" "$2" "$3" >>"$LOG_FILE" 2>&1 200>&- || true
  elif command -v notify-send >/dev/null; then
    notify-send -u "$1" "$2" "$3" >>"$LOG_FILE" 2>&1 200>&- || true
  fi
}

do_action() {
  local act="$1" override="$ACTION_OVERRIDE"
  # The last moment a refusal is still possible. Removal and disable are
  # observed from the filesystem, so no check can be atomic with the exec of
  # the power action; this one sits immediately before it, after the state was
  # consumed, so the remaining gap is a few syscalls rather than the whole
  # history/webhook path.
  if plugin_removed || plugin_disabled; then
    log "plugin removed or disabled at the last moment — not running $act"
    return 1
  fi
  [[ -s "$OVERRIDE_FILE" ]] && override="$(<"$OVERRIDE_FILE")"
  if [[ -n "$override" ]]; then
    $override "$act" >>"$LOG_FILE" 2>&1 200>&- || true
    log "action $act executed via override: $override"
    return 0
  fi
  case "$act" in
    poweroff)  omarchy system shutdown 200>&- 2>/dev/null || systemctl poweroff 200>&- ;;
    reboot)    omarchy system reboot   200>&- 2>/dev/null || systemctl reboot 200>&- ;;
    # suspend/hibernate have a real failure mode (no resume device, no
    # logind seat): without a log line the timer just goes IDLE and nothing
    # appears to have happened at all.
    suspend)   systemctl suspend 200>&- 2>/dev/null || omarchy system suspend 200>&- 2>/dev/null \
                 || log "suspend failed (no method worked)" ;;
    hibernate) systemctl hibernate 200>&- 2>/dev/null || omarchy system hibernate 200>&- 2>/dev/null \
                 || log "hibernate failed (is a resume device configured?)" ;;
    lock)      omarchy system lock 200>&- 2>/dev/null || omarchy-lock-screen 200>&- 2>/dev/null || true ;;
  esac
}

summon_overlay() {
  if command -v omarchy-shell >/dev/null; then
    omarchy-shell honor.shutdown-timer:overlay show >>"$LOG_FILE" 2>&1 200>&- || true
  fi
}

close_overlay() {
  if command -v omarchy-shell >/dev/null; then
    omarchy-shell honor.shutdown-timer:overlay hide >>"$LOG_FILE" 2>&1 200>&- || true
  fi
}

# ---------- commands ----------

announced_early=false
announced_countdown=false

# Commands normally come from control.sh, which validates first. The control
# FILE is readable/writable by anyone in the session, though, so the daemon
# checks again: without this a hand-written `set:abc:poweroff` makes bash
# evaluate `$((abc * 60))`, which under `set -u` kills the daemon outright.
valid_action() { case "$1" in poweroff|reboot|suspend|hibernate|lock) return 0 ;; *) return 1 ;; esac; }
valid_minutes() { [[ "$1" =~ ^[0-9]+$ ]] && (( 10#$1 >= 1 && 10#$1 <= 1440 )); }

arm_timer() { # seconds action mode snoozeCount [history]
  local secs="$1" act="$2" m="$3" sc="${4:-0}" hist="${5:-}"
  local now; now=$EPOCHSECONDS
  request_state "set" "ACTIVE" "$act" "$secs" "$((now + secs))" "$m" "$now" "$sc" "$hist"
}

# The pending record is the newest intent. Derived commands (snooze, pause,
# reset, resume) must build on it, not on the state.json it supersedes;
# otherwise a pending set is silently replaced by arithmetic over the old
# deadline (a snooze computed from 120 s instead of the pending 30 s).
load_view() {
  read_state
  [[ -n "$pending_kind" ]] || return 0
  status="$pending_status"; action="$pending_action"; time_left="$pending_time_left"
  target_time="$pending_target"; mode="$pending_mode"; start_time="$pending_start"
  snooze_count="$pending_snooze"
}

process_command_impl() {
  local cmd="$1"
  load_view
  case "$cmd" in
    set:*)
      local rest="${cmd#set:}"
      local mins="${rest%%:*}" act="${rest#*:}"
      [[ "$act" == "$rest" ]] && act="poweroff"
      if ! valid_minutes "$mins"; then
        log "rejected set: minutes '$mins' out of range"
        return 0
      fi
      if ! valid_action "$act"; then
        log "rejected set: unknown action '$act'"
        return 0
      fi
      arm_timer $((10#$mins * 60)) "$act" "relative" 0 "set|$act"
      ;;
    set-secs:*)
      # Seconds exist for the short end of the range: 30 s, 1:30, 90 s. The
      # minutes command keeps its integer contract for scripts and tests.
      local rest="${cmd#set-secs:}"
      local secs="${rest%%:*}" act="${rest#*:}"
      [[ "$act" == "$rest" ]] && act="poweroff"
      if ! [[ "$secs" =~ ^[0-9]+$ ]] || (( 10#$secs < 5 || 10#$secs > 86400 )); then
        log "rejected set-secs: '$secs' is not 5..86400 seconds"
        return 0
      fi
      if ! valid_action "$act"; then
        log "rejected set-secs: unknown action '$act'"
        return 0
      fi
      arm_timer "$((10#$secs))" "$act" "relative" 0 "set|$act"
      ;;
    set-abs:*)
      # HH:MM carries its own colon, so split in two steps: the time is the
      # first two fields, everything after is the action.
      local rest="${cmd#set-abs:}"
      local hh="${rest%%:*}"
      rest="${rest#*:}"
      local mm="${rest%%:*}"
      local hm="${hh}:${mm}"
      local act="${rest#*:}"
      [[ "$act" == "$mm" || -z "$act" ]] && act="poweroff"
      if [[ ! "$hh" =~ ^[0-9]+$ ]] || [[ ! "$mm" =~ ^[0-9]+$ ]] \
         || (( 10#$hh > 23 || 10#$mm > 59 )); then
        log "rejected set-abs: invalid time '$hm'"
        return 0
      fi
      if ! valid_action "$act"; then
        log "rejected set-abs: unknown action '$act'"
        return 0
      fi
      printf -v hm '%02d:%02d' "$((10#$hh))" "$((10#$mm))"
      local now target
      now=$EPOCHSECONDS
      target=$(date -d "today $hm" +%s 2>/dev/null || echo $((now + 3600)))
      (( target <= now )) && target=$((target + 86400))
      arm_timer $((target - now)) "$act" "absolute" 0 "set-at|$act"
      ;;
    cancel)
      load_view
      if [[ "$status" == "IDLE" && -z "$pending_kind" ]]; then
        restore_fade
        close_overlay
        announced_early=false; announced_countdown=false
        return 0
      fi
      # Persist first: the overlay closes and the history records the cancel
      # only once the IDLE state is committed. A failed write leaves the
      # request pending, and the final gate refuses to fire while it is.
      request_state "cancel" "IDLE" "" 0 0 "" 0 0 "cancelled|$action"
      ;;
    reset)
      load_view
      local now orig
      now=$EPOCHSECONDS
      if [[ "$status" == "PAUSED" ]]; then
        # A paused timer carries targetTime 0 by design; the frozen remainder
        # is timeLeft, not targetTime - startTime.
        orig=$time_left
      elif [[ "$mode" == "absolute" ]]; then
        orig=$time_left
      else
        orig=$((target_time - start_time))
      fi
      (( orig <= 0 )) && orig=1800
      arm_timer "$orig" "${action:-poweroff}" "${mode:-relative}" 0 "reset|${action:-poweroff}"
      ;;
    snooze:*)
      # snooze:MINS[:REQID] — the reqid is optional: a caller that waits for an
      # answer (control.sh snooze, and through it the overlay) sends one, and
      # every refusal answers with it. Without a reqid nothing is answered and
      # the command behaves as before.
      load_view
      local rest="${cmd#snooze:}" mins reqid=""
      mins="${rest%%:*}"
      [[ "$rest" == *:* ]] && reqid="${rest#*:}"
      if [[ -n "$reqid" && ! "$reqid" =~ ^[0-9A-Za-z-]+$ ]]; then
        log "rejected snooze: bad reqid '$reqid'"
        reqid=""
      fi
      if [[ ! "$mins" =~ ^[0-9]+$ ]] || (( 10#$mins < 1 || 10#$mins > 1440 )); then
        log "rejected snooze: '$mins' is not a minute count"
        request_result "$reqid" "refused minutes"
        return 0
      fi
      mins=$((10#$mins))
      if [[ "$status" != "ACTIVE" && "$status" != "COUNTDOWN" && "$status" != "COUNTDOWN_SCHED" ]]; then
        log "snooze refused (no timer running)"
        request_result "$reqid" "refused no-timer"
        return 0
      fi
      if (( snooze_count >= snooze_limit )); then
        log "snooze refused (limit $snooze_limit)"
        request_result "$reqid" "refused limit"
        return 0
      fi
      local now new_target new_left
      now=$EPOCHSECONDS
      new_target=$((target_time + mins * 60))
      new_left=$((new_target - now))
      # The new deadline exists only once it is on disk; until then the request
      # is pending and the old timer must not fire. The answer is sent by
      # apply_pending_request after the commit, never here.
      request_state "snooze" "ACTIVE" "$action" "$new_left" "$new_target" "$mode" "$start_time" "$((snooze_count + 1))" "snoozed|$action" "$reqid"
      ;;
    pause)
      load_view
      if [[ "$status" == "ACTIVE" || "$status" == "COUNTDOWN" || "$status" == "COUNTDOWN_SCHED" ]]; then
        local now frozen
        now=$EPOCHSECONDS
        frozen=$((target_time - now)); (( frozen < 0 )) && frozen=0
        # The frozen remainder is captured now; the overlay closes only after
        # PAUSED is committed. A failed write leaves the pause pending and the
        # final gate refuses to fire.
        request_state "pause" "PAUSED" "$action" "$frozen" 0 "" "$start_time" "$snooze_count"
      fi
      ;;
    resume)
      load_view
      if [[ "$status" == "PAUSED" ]]; then
        local now; now=$EPOCHSECONDS
        # Resuming is a state change like any other: the old paused state may
        # not be left behind if the write fails, or a restart would resurrect
        # it. Until ACTIVE is committed the timer is not running and cannot
        # fire (PAUSED never fires).
        request_state "resume" "ACTIVE" "$action" "$time_left" "$((now + time_left))" "$mode" "$now" "$snooze_count"
      fi
      ;;
    schedule-add:*)
      # schedule-add:ID:HH:MM:DAYS:ACTION[:REQID] — HH:MM carries a colon of
      # its own, so the time is consumed as two fields before the rest. The
      # reqid is optional: the old form is still valid for callers that do not
      # wait for an answer.
      local rest="${cmd#schedule-add:}"
      local id="${rest%%:*}"
      rest="${rest#*:}"
      local hh="${rest%%:*}"
      rest="${rest#*:}"
      local mm="${rest%%:*}"
      rest="${rest#*:}"
      local days="${rest%%:*}"
      rest="${rest#*:}"
      local act="${rest%%:*}" reqid=""
      [[ "$rest" == *:* ]] && reqid="${rest#*:}"
      local hm="${hh}:${mm}"
      [[ -z "$act" || "$act" == "$days" ]] && act="poweroff"
      if [[ -n "$reqid" && ! "$reqid" =~ ^[0-9A-Za-z-]+$ ]]; then
        log "rejected schedule-add: bad reqid '$reqid'"
        return 0
      fi
      if [[ ! "$id" =~ ^[0-9A-Za-z]+$ ]] || [[ ! "$days" =~ ^[1-7](,[1-7])*$ ]]; then
        log "rejected schedule-add: bad id '$id' or days '$days'"
        request_result "$reqid" error
        return 0
      fi
      if [[ ! "$hh" =~ ^[0-9]+$ ]] || [[ ! "$mm" =~ ^[0-9]+$ ]] \
         || (( 10#$hh > 23 || 10#$mm > 59 )); then
        log "rejected schedule-add: invalid time '$hm'"
        request_result "$reqid" error
        return 0
      fi
      if ! valid_action "$act"; then
        log "rejected schedule-add: unknown action '$act'"
        request_result "$reqid" error
        return 0
      fi
      printf -v hm '%02d:%02d' "$((10#$hh))" "$((10#$mm))"
      # Append through a fresh private file and replace the destination with
      # mv -fT. `>> "$SCHEDULES_FILE"` had no error check (a full or read-only
      # state dir still logged "schedule added") and followed a symlink planted
      # at schedules.tsv into another file. A symlink is refused outright: the
      # row must live in this state directory, not wherever the link points.
      if [[ -L "$SCHEDULES_FILE" ]]; then
        log "schedule $id not added: $SCHEDULES_FILE is a symlink"
        request_result "$reqid" error
        return 0
      fi
      if [[ -e "$SCHEDULES_FILE" && ! -f "$SCHEDULES_FILE" ]]; then
        log "schedule $id not added: $SCHEDULES_FILE is not a regular file"
        request_result "$reqid" error
        return 0
      fi
      local tmp
      tmp=$(mktemp "$STATE_DIR/.schedules.XXXXXX") || {
        log "schedule $id not added: cannot create a staging file"
        request_result "$reqid" error
        return 0
      }
      if [[ -f "$SCHEDULES_FILE" ]] && ! cat "$SCHEDULES_FILE" > "$tmp"; then
        rm -f "$tmp"
        log "schedule $id not added: could not copy the existing file"
        request_result "$reqid" error
        return 0
      fi
      if ! printf '%s\t%s\t%s\t%s\t-\n' "$id" "$hm" "$days" "$act" >> "$tmp"; then
        rm -f "$tmp"
        log "schedule $id not added: could not stage the new row"
        request_result "$reqid" error
        return 0
      fi
      if ! mv -fT "$tmp" "$SCHEDULES_FILE"; then
        rm -f "$tmp"
        log "schedule $id not added: could not replace $SCHEDULES_FILE"
        request_result "$reqid" error
        return 0
      fi
      log "schedule added: $id $hm $days $act"
      request_result "$reqid" added
      ;;
    schedule-remove:*)
      # schedule-remove:ID[:REQID]. The reqid is optional: the old two-field
      # form is still valid for scripts that do not wait for an answer.
      local rest="${cmd#schedule-remove:}"
      local id="${rest%%:*}" reqid=""
      local fired_line="" fired_date="" fired_hm="" fired_act="" f3="" f4="" f5=""
      [[ "$rest" == *:* ]] && reqid="${rest#*:}"
      if [[ -n "$reqid" && ! "$reqid" =~ ^[0-9A-Za-z-]+$ ]]; then
        log "rejected schedule-remove: bad reqid '$reqid'"
        return 0
      fi
      # `grep -v "^$id<TAB>"` would read a hand-written id like `.*` as a
      # regular expression and delete every schedule, so the id must be plain.
      if [[ -n "$id" && ! "$id" =~ ^[0-9A-Za-z]+$ ]]; then
        log "rejected schedule-remove: bad id '$id'"
        request_result "$reqid" error
        return 0
      fi
      if [[ -z "$id" ]]; then
        log "rejected schedule-remove: empty id"
        request_result "$reqid" error
        return 0
      fi
      if [[ -f "$SCHEDULES_FILE" ]] && grep -q "^$id"$'	' "$SCHEDULES_FILE"; then
        : # present: go on to remove it
      elif fired_line=$(fired_record "$id"); then
        # The row is gone because this occurrence fired. A live scheduled
        # countdown is one answer; a firing from yesterday is another.
        IFS=$'\t' read -r _fired_id _fired_epoch f3 f4 f5 <<< "$fired_line"
        if [[ -n "$f5" ]]; then
          fired_date="$f3"; fired_hm="$f4"; fired_act="$f5"
        else
          fired_hm="$f3"; fired_act=""
        fi
        if schedule_is_armed; then
          log "schedule $id not removed: already fired, a scheduled countdown is armed"
          request_result "$reqid" "already-fired-armed $fired_hm $fired_act"
        else
          log "schedule $id not removed: already fired at $fired_date $fired_hm"
          request_result "$reqid" "already-fired $fired_hm $fired_act"
        fi
        return 0
      else
        log "schedule $id not removed: not in $SCHEDULES_FILE"
        request_result "$reqid" not-found
        return 0
      fi
      # A fresh private staging file. The old code wrote the fixed
      # `schedules.tsv.tmp` name: a symlink planted there was followed by `>`,
      # and a failed staging or replacement still logged "removed", leaving the
      # schedule armed. mktemp also fails loudly when the dir is unwritable.
      local tmp rc=0
      tmp=$(mktemp "$STATE_DIR/.schedules.XXXXXX") || {
        log "schedule $id not removed: cannot create a staging file"
        request_result "$reqid" error
        return 0
      }
      grep -v "^$id"$'	' "$SCHEDULES_FILE" > "$tmp" || rc=$?
      # grep exits 1 when nothing matched (the file becomes empty) — that is a
      # valid removal. 2 is a real error (a failed write, disk full).
      if (( rc > 1 )); then
        rm -f "$tmp"
        log "schedule $id not removed: could not stage the new file"
        request_result "$reqid" error
        return 0
      fi
      if ! mv -fT "$tmp" "$SCHEDULES_FILE"; then
        rm -f "$tmp"
        log "schedule $id not removed: could not replace $SCHEDULES_FILE"
        request_result "$reqid" error
        return 0
      fi
      log "schedule removed: $id"
      if schedule_is_armed; then
        log "schedule $id removed while a scheduled countdown is armed"
        request_result "$reqid" removed-armed
      else
        request_result "$reqid" removed
      fi
      ;;
    ping) : ;;
    *) log "unknown command: $cmd" ;;
  esac
}

run_control_file() { # file
  local cmd
  while IFS= read -r cmd || [[ -n "$cmd" ]]; do
    cmd="${cmd%$'\r'}"
    [[ -n "$cmd" ]] || continue
    # A command whose mutating request reached neither the pending journal nor
    # the state is NOT consumed: stop before the next line and let the caller
    # keep the file. process_command returns 1 only for that case; every other
    # outcome (a refused snooze, an unknown command) is final.
    if ! process_command "$cmd"; then
      log "keeping the control command for retry: $cmd"
      return 1
    fi
  done < "$1"
  return 0
}

# process_command_impl is the state machine; the wrapper turns a request that
# could not be persisted (command_ok=0) into a failed command even when the
# branch itself returned 0. The caller uses that to retain the queue file.
process_command() {
  command_ok=1
  process_command_impl "$@"
  local rc=$?
  (( command_ok )) || return 1
  return $rc
}

drain_control() {
  # Commands are published one-file-per-command in control.d (a unique name,
  # moved in atomically); the old single `control` path is still read for
  # external scripts. A single filename is one slot: two writers racing it lost
  # all but the last command. Claiming a file by rename and then reading it
  # means a command that lands mid-drain waits for the next tick.
  #
  # A file is removed only when its command was consumed (persisted journal or
  # committed state). If both writes failed, the file goes back to the queue:
  # the in-memory hold protects this process, and the retained command is what
  # protects a replacement daemon.
  local f batch="$CONTROL_FILE.processing"
  if [[ -f "$batch" ]]; then
    if run_control_file "$batch"; then
      rm -f "$batch"
    else
      log "control queue kept for retry: $batch"
      return 1
    fi
  fi
  if [[ ! -f "$batch" && -f "$CONTROL_FILE" ]] && mv -f "$CONTROL_FILE" "$batch" 2>/dev/null; then
    if run_control_file "$batch"; then
      rm -f "$batch"
    else
      log "control queue kept for retry: $batch"
      return 1
    fi
  fi
  [[ -d "$CONTROL_DIR" ]] || return 0
  for f in "$CONTROL_DIR"/*; do
    [[ -f "$f" ]] || continue
    mv -f "$f" "$f.processing" 2>/dev/null || continue
    if run_control_file "$f.processing"; then
      rm -f "$f.processing"
    else
      # A command whose request is not durable keeps its place: applying the
      # newer files behind it would let an older arm land after a newer cancel
      # (the queue is ordered, and the user's last intent must win). Return the
      # file and stop; the next tick retries it first.
      mv -f "$f.processing" "$f" 2>/dev/null || true
      log "control queue kept for retry: $f"
      return 1
    fi
  done
}

# The last thing between the guards and the power action. The guards above take
# real time (pgrep, systemd-inhibit, battery), and a command written while they
# ran has not been read yet — read the channel and the state once more, and let
# a cancel, a pause or a re-armed timer win over a firing that is already in
# flight. Returns 1 when the action must not happen.
#
# The decision is bound to a *snapshot* of the timer, not to the action alone:
# draining the channel can replace the timer — a new set, or a journaled request
# that lands overdue and is rewritten into a fresh COUNTDOWN window — and the
# action captured before the drain would then belong to a timer the user has
# already replaced, fired against a deadline they never agreed to. Any
# difference from the snapshot (status, action or deadline) restarts the
# evaluation on the next tick, with the new action and the new deadline.
final_gate() { # local_action state_action state_target state_status
  local act="$1" snap_action="$2" snap_target="$3" snap_status="$4"
  drain_control
  read_state
  # The plugin's files are the last thing to check: a removal that lands while
  # the guards above were running must not be outrun by the action either. The
  # same holds for a plugin disabled in the shell: its widget and overlay are
  # gone, so a fire would be invisible.
  if plugin_removed; then
    log "plugin removed during the final checks — not firing $act"
    return 1
  fi
  if plugin_disabled; then
    log "plugin disabled during the final checks — not firing $act"
    return 1
  fi
  if [[ -n "$pending_kind" ]]; then
    if (( EPOCHSECONDS - pending_warned_at >= 60 )); then
      log "a user request is still pending — not firing $act"
      pending_warned_at=$EPOCHSECONDS
    fi
    return 1
  fi
  if [[ "$status" == "IDLE" ]]; then
    log "cancel arrived during the final checks — not firing $act"
    return 1
  fi
  if [[ "$status" == "PAUSED" ]]; then
    log "pause arrived during the final checks — not firing $act"
    return 1
  fi
  if [[ "$status" != "$snap_status" || "$action" != "$snap_action" \
        || "$target_time" != "$snap_target" ]]; then
    log "timer changed during the final checks ($snap_status/$snap_action/$snap_target -> $status/$action/$target_time) — re-evaluating"
    return 1
  fi
  # The clock can step back (NTP after a suspend, a hand-set RTC), and a status
  # comparison alone never proves the deadline: an armed timer must not be
  # consumed before it is due.
  if (( target_time > EPOCHSECONDS )); then
    log "timer is still $((target_time - EPOCHSECONDS))s ahead — re-evaluating"
    return 1
  fi
  return 0
}

# ---------- startup ----------

reload_settings
read_state
log "daemon start (pid $$, status=$status)"

# Started after the files were already gone (a stale launcher, a removed copy),
# or after the plugin was disabled: there is nothing to arm and nothing that
# could tell the user why a machine powered off, so refuse to run. State files
# are removed by hand because the cleanup trap below is not installed yet.
if plugin_removed; then
  log "plugin directory is gone ($PLUGIN_DIR) — refusing to arm anything"
  disarm_now
  rm -f "$PID_FILE" "$FINGERPRINT_FILE" "$MODE_FILE" 2>/dev/null || true
  exit 0
fi
if plugin_disabled; then
  log "plugin $PLUGIN_ID is disabled in $SHELL_CONFIG — refusing to arm anything"
  disarm_now
  rm -f "$PID_FILE" "$FINGERPRINT_FILE" "$MODE_FILE" 2>/dev/null || true
  exit 0
fi

now=$EPOCHSECONDS
case "$status" in
  ACTIVE)
    if (( target_time > now )); then
      log "restored ACTIVE, $((target_time - now))s left"
    else
      # the deadline passed while the shell/machine was away: give a visible
      # window instead of firing instantly
      set_state "COUNTDOWN" "$action" "$overlay_seconds" "$((now + overlay_seconds))" "$mode" "$now" "$snooze_count" ""
      announced_early=true; announced_countdown=true
      log "restored overdue ACTIVE as COUNTDOWN (${overlay_seconds}s window)"
      summon_overlay
    fi
    ;;
  PAUSED)
    log "restored PAUSED"
    ;;
  COUNTDOWN|COUNTDOWN_SCHED)
    if (( target_time <= now )); then
      # The deadline passed while nothing was running: the same visible window
      # an expired ACTIVE gets. Firing 0.7 s after boot into a black screen is
      # exactly what the overlay exists to prevent.
      set_state "COUNTDOWN" "$action" "$overlay_seconds" "$((now + overlay_seconds))" "$mode" "$now" "$snooze_count" ""
      announced_countdown=true
      log "restored expired $status as COUNTDOWN (${overlay_seconds}s window)"
      summon_overlay
    else
      # A live countdown was running when the daemon died: put its overlay back
      # instead of counting down invisibly.
      announced_countdown=true
      log "restored $status, $((target_time - now))s left"
      summon_overlay
    fi
    ;;
  *) set_state "IDLE" "" 0 0 "" 0 0 "" ;;
esac

cleanup() {
  read_state
  if plugin_removed || plugin_disabled; then
    # Removal/disable must not leave an armed state behind even if the disarm
    # in the loop could not write; try again on the way out and say so.
    local i
    for i in $(seq 1 10); do
      set_state "IDLE" "" 0 0 "" 0 0 "" && { status="IDLE"; break; }
      sleep 0.2
    done
  elif [[ "$status" == "IDLE" ]]; then
    set_state "IDLE" "" 0 0 "" 0 0 ""
  fi
  rm -f "$PID_FILE" "$FINGERPRINT_FILE" "$MODE_FILE" 2>/dev/null || true
  log "daemon exit (state kept: $status)"
}
trap cleanup EXIT
# INT/TERM must EXIT: with `trap cleanup INT TERM` alone the handler runs and
# the main loop simply continues, so the process never dies on a plain kill.
trap 'exit 0' INT TERM

# The journal goes first: a request that reached pending.transition but not
# state.json is older than anything still in the queue, and its hold must be
# in place before the queue is replayed. Replaying the queue first let a later
# arm overwrite a journalled cancel.
load_pending
drain_control

# ---------- main loop ----------
#
# `last_tick` measures the gap between iterations. During suspend the process
# is frozen, so on resume the gap is seconds-to-hours instead of ~1 s — that
# is the signal that the machine just woke up, used below to give a visible
# countdown window instead of firing into a black screen.

# A request that could not reach state.json is still on disk. Restore the hold
# before the first tick so a restart cannot fire through a pending cancel.
last_tick=$EPOCHSECONDS

while true; do
  reload_settings
  read_state

  # The plugin can be removed at any moment, including between two ticks of a
  # running timer. Once its directory is gone the only safe state is IDLE; a
  # widget-managed daemon whose plugin was disabled in the shell is in the same
  # position — the widget and the overlay are gone, so nothing may fire unseen.
  if plugin_removed; then
    log "plugin removed while the daemon was running — disarming and exiting"
    disarm_now
    exit 0
  fi
  if plugin_disabled; then
    log "plugin $PLUGIN_ID disabled in the shell — disarming and exiting"
    disarm_now
    exit 0
  fi

  # A user request that could not be persisted is retried before anything else;
  # while it is pending the final gate refuses to fire.
  if [[ -n "$pending_kind" ]]; then
    if ! apply_pending_request retry; then
      # set_state overwrote the in-memory view; trust what is on disk.
      read_state
    fi
  fi

  # decide how long to sleep: to the next second while a timer runs, long in IDLE
  timeout=0.2
  if [[ "$status" == "ACTIVE" || "$status" == "COUNTDOWN" || "$status" == "COUNTDOWN_SCHED" ]]; then
    # EPOCHREALTIME is a builtin (no fork); its separator follows the locale,
    # so strip '.' or ',' and take the milliseconds.
    frac="${EPOCHREALTIME#*[.,]}"
    ms_total=$((1020 - 10#${frac:0:3}))
    if (( ms_total >= 1000 )); then
      printf -v timeout '1.%03d' $((ms_total - 1000))
    else
      printf -v timeout '0.%03d' "$ms_total"
    fi
  else
    schedule_count
    prune_results
    if (( SCHEDULE_N > 0 )); then timeout=30; else timeout=60; fi
  fi
  # A pending user request must be retried promptly, even from IDLE/PAUSED.
  [[ -n "$pending_kind" ]] && timeout=0.2

  # wait for a poke or the timeout; `read -t` is a builtin (no fork per tick)
  read -r -t "$timeout" -u 9 _poke || true
  drain_control
  read_state

  now=$EPOCHSECONDS
  loop_gap=$((now - last_tick)); last_tick=$now

  # Schedules are due by wall-clock, not by the daemon's sleep: check them on
  # every tick (they only arm from IDLE) so a due minute is not skipped because
  # the first IDLE check after a start happened 30 s late.
  check_schedules

  case "$status" in
    ACTIVE)
      time_left=$((target_time - now))
      # A watched process keeps the timer in ACTIVE instead of letting the
      # countdown window open: the overlay is a promise, and we are not ready
      # to keep it.
      if (( time_left <= overlay_seconds )) && held=$(processes_holding); then
        reason="waiting for: $held"
        if (( ${proc_since:-0} == 0 )); then proc_since=$now; fi
        if (( now - proc_since < 600 )); then
          write_state
          continue
        fi
        log "process $held still running after 10 min, acting anyway"
      fi
      if (( time_left <= 0 )); then
        if (( loop_gap >= 5 )); then
          # the deadline passed while the machine was asleep: show the
          # countdown window instead of firing into a just-woken screen
          set_state "COUNTDOWN" "$action" "$overlay_seconds" "$((now + overlay_seconds))" "$mode" "$now" "$snooze_count" ""
          announced_early=true; announced_countdown=true
          log "deadline passed during sleep (gap ${loop_gap}s) — ${overlay_seconds}s window"
          summon_overlay
          continue
        fi
        # conditions (TZ 9.4) — checked once, right before acting
        # The timer this tick decided to act on: the guards below take real
        # time, and the final gate re-reads the disk. Bind the decision to this
        # identity so a replacement that lands during the guards cannot be
        # dispatched with the action and deadline captured here.
        gate_status="$status"; gate_action="$action"; gate_target="$target_time"
        local_action=$(battery_guard_should_swap "$action")
        if [[ "$local_action" != "$action" ]]; then
          reason="battery"
          log "battery guard: $action -> $local_action"
        fi
        if held=$(processes_holding); then
          reason="waiting for: $held"
          if (( ${proc_since:-0} == 0 )); then proc_since=$now; fi
          if (( now - proc_since < 600 )); then
            write_state
            continue
          fi
          log "process $held still running after 10 min, acting anyway"
        else
          proc_since=0
        fi
        if held=$(inhibitors_holding); then
          reason="inhibited: $held"
          if (( ${held_since:-0} == 0 )); then held_since=$now; fi
          if (( now - held_since < 600 )); then
            write_state
            continue
          fi
          log "inhibitor waited 10 min, acting anyway"
        else
          held_since=0
        fi
        # The guards above take real time (pgrep, systemd-inhibit, battery). A
        # cancel written during them was previously read only on the next tick,
        # so it arrived after do_action had already fired. final_gate() reads
        # the channel and the state once more at the last moment.
        final_gate "$local_action" "$gate_action" "$gate_target" "$gate_status" || continue
        # Consume the one-shot before dispatching: a shutdown or reboot can
        # stop this process inside do_action, and an expired ACTIVE left on
        # disk would fire the same timer again on the next boot — a reboot
        # loop, for reboot. At-most-once is the right trade for a power action.
        # The helper returns non-zero if the state could not be persisted, and
        # then the action must not run. It also refuses when the timer on disk
        # is no longer the one the gate approved.
        consume_one_shot "$local_action" "$gate_action" "$gate_target" "$gate_status" || continue
        append_history "executed" "$local_action"
        log "firing $local_action"
        do_action "$local_action"
        run_webhook "$local_action"
        restore_fade
      elif [[ "$(settings_field ambientFade false)" == "true" ]] \
           && (( time_left <= $(num_setting fadeMinutes 5 1 30) * 60 )) \
           && (( time_left > overlay_seconds )); then
        start_fade
        write_state
      elif (( time_left <= overlay_seconds )); then
        status="COUNTDOWN"
        write_state
        summon_overlay
        if [[ "$announced_countdown" != "true" ]]; then
          send_notification "critical" "$(notify_title)" "$(action_label "$action") $(notify_in) $(format_time "$time_left")"
          announced_countdown=true
        fi
      else
        if (( time_left <= notify_early_secs )) && [[ "$announced_early" != "true" ]]; then
          send_notification "normal" "$(notify_title)" "$(action_label "$action") $(notify_in) $(format_time_human "$time_left")"
          announced_early=true
        fi
        write_state
      fi
      ;;
    COUNTDOWN|COUNTDOWN_SCHED)
      time_left=$((target_time - now))
      (( time_left < 0 )) && time_left=0
      if (( time_left <= 0 )); then
        if (( loop_gap >= 5 )); then
          set_state "$status" "$action" "$overlay_seconds" "$((now + overlay_seconds))" "$mode" "$now" "$snooze_count" ""
          log "countdown slept through (gap ${loop_gap}s) — ${overlay_seconds}s window"
          summon_overlay
          continue
        fi
        # The timer this tick decided to act on, taken before the process and
        # battery guards: those take real time, and the gate below re-reads the
        # disk. A replacement that lands meanwhile must not be dispatched with
        # the action and deadline captured here.
        gate_status="$status"; gate_action="$action"; gate_target="$target_time"
        if held=$(processes_holding); then
          reason="waiting for: $held"
          if (( ${proc_since:-0} == 0 )); then proc_since=$now; fi
          if (( now - proc_since < 600 )); then
            write_state
            continue
          fi
          log "process $held still running after 10 min, acting anyway"
        else
          proc_since=0
        fi
        local_action=$(battery_guard_should_swap "$action")
        # Same last-moment gate as the ACTIVE branch: a cancel, a pause or a
        # re-armed timer written while the process guard ran must not be outrun
        # by the power action.
        final_gate "$local_action" "$gate_action" "$gate_target" "$gate_status" || continue
        # Same at-most-once rule as the ACTIVE branch: the state says IDLE
        # before the action runs, so a shutdown in the middle of do_action
        # cannot leave an expired timer for the next boot to fire again. No
        # persisted state, no power action.
        from_status="$status"
        consume_one_shot "$local_action" "$gate_action" "$gate_target" "$gate_status" || continue
        append_history "executed" "$local_action"
        log "firing $local_action (from $from_status)"
        do_action "$local_action"
        run_webhook "$local_action"
        restore_fade
      else
        write_state
      fi
      ;;
    IDLE)
      write_state
      ;;
  esac
done
