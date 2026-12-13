#!/usr/bin/env bash
#
# control.sh — CLI и лаунчер плагина shutdown-timer (TZ 9.7).
#
#   control.sh set <mins> [action]         поставить на N минут
#   control.sh at <HH:MM> [action]         поставить на время (завтра, если прошло)
#   control.sh cancel                      отменить
#   control.sh pause | resume              пауза / продолжить
#   control.sh snooze [mins]               отложить (по умолчанию из настроек)
#   control.sh reset                       перевзвести текущий таймер
#   control.sh status [--json]             состояние
#   control.sh schedule add <HH:MM> <days> [action]
#   control.sh schedule list | remove <id>
#   control.sh history [--json]            последние запуски
#   control.sh ensure | daemon-stop | uninstall
#   control.sh override [cmd|off]          сухой прогон: не выключать ПК
#   control.sh send <raw>                  произвольная команда демону
#   control.sh get-state                   сырой state.json
#
# Команды идут двумя путями: файл control (читается демоном и удаляется) и
# FIFO-пробуждение, чтобы демон не просыпался каждую секунду в покое.
#
umask 077   # state files are the user's business: settings may hold a webhook token

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/omarchy/plugins/shutdown-timer"
mkdir -p "$STATE_DIR"

STATE_FILE="$STATE_DIR/state.json"
OVERRIDE_FILE="$STATE_DIR/action-override"
CONTROL_DIR="$STATE_DIR/control.d"
FIFO="$STATE_DIR/wake"
PID_FILE="$STATE_DIR/daemon.pid"
FINGERPRINT_FILE="$STATE_DIR/daemon.fingerprint"
MODE_FILE="$STATE_DIR/daemon.mode"
# Замок — единственная надёжная улика жизни демона (pid-файл может устареть).
LOCK_FILE="$STATE_DIR/daemon.lock"
# The lock that makes "read the timer, commit the decision" one step for every
# writer of state.json: the state directory itself, the same object the daemon
# locks. A lock *file* could be swapped for a fresh inode between the open and
# the lock, and two writers would then hold two different locks.
SETTINGS_FILE="$STATE_DIR/settings.json"
HISTORY_FILE="$STATE_DIR/history.tsv"
SCHEDULES_FILE="$STATE_DIR/schedules.tsv"
RESULTS_DIR="$STATE_DIR/results"

WEEKDAYS_RU=(Пн Вт Ср Чт Пт Сб Вс)
WEEKDAYS_EN=(Mon Tue Wed Thu Fri Sat Sun)

# ---------- daemon lifecycle ----------

# Живость демона определяет блокировка, а не pid-файл.
#
# `kill -0` по pid из файла — недостаточная улика: демон, убитый SIGKILL, не
# успевает убрать файл, а ядро со временем отдаёт этот номер чужому процессу
# того же пользователя. Тогда `daemon-stop` убивал бы его — и чужие
# несохранённые данные. Замок так ошибиться не может: его держит только живой
# демон, и он единственный, кого можно убивать.
proc_is_daemon() {
  [[ -r "/proc/$1/cmdline" ]] || return 1
  local -a a=()
  mapfile -d '' -t a < "/proc/$1/cmdline" 2>/dev/null || return 1
  # The daemon is `bash /path/daemon.sh`. A substring match accepted
  # `tail -f .../daemon.sh` or a spoofed argv[0], and daemon-stop could kill a
  # stranger while leaving the real daemon alive.
  [[ "${a[0]##*/}" == "bash" || "${a[0]##*/}" == "sh" ]] || return 1
  [[ "${a[1]:-}" == */daemon.sh ]]
}

# pid процесса, который на самом деле держит замок (после падения демона
# pid-файл может пропасть — тогда настоящий хозяин замка и есть демон).
lock_holder() {
  local p
  for p in $(fuser "$LOCK_FILE" 2>/dev/null); do
    proc_is_daemon "$p" && { printf '%s\n' "$p"; return 0; }
  done
  return 1
}

# pid живого демона; rc=1, если его нет. Устаревший или потерянный pid-файл
# чинится здесь же, чтобы следующий вызов не спотыкался о ту же пустоту.
daemon_pid() {
  [[ -e "$LOCK_FILE" ]] || return 1
  # Замок свободен — демона нет, а pid в файле устарел.
  flock -n "$LOCK_FILE" -c true 2>/dev/null && return 1

  local pid
  pid=$(cat "$PID_FILE" 2>/dev/null || echo "")
  if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null && proc_is_daemon "$pid"; then
    printf '%s\n' "$pid"
    return 0
  fi
  pid=$(lock_holder) || return 1
  printf '%s\n' "$pid" > "$PID_FILE"
  printf '%s\n' "$pid"
}

is_running() { daemon_pid >/dev/null 2>&1; }

# Скрипт, из которого демон был запущен (аргумент после `bash`). Нужен, чтобы
# отличить своего демона от демона, пережившего удаление своей копии плагина:
# тот держит замок, но обслуживает уже несуществующие файлы.
daemon_script() { # pid
  tr '\0' '\n' < "/proc/$1/cmdline" 2>/dev/null | grep -m1 'daemon\.sh$' || true
}

# Отпечаток билда, который исполняет демон, и режим, в котором он запущен.
script_fingerprint() { stat -Lc '%d:%i:%s:%Y' -- "$SCRIPT_DIR/daemon.sh" 2>/dev/null || true; }
daemon_mode() { cat "$MODE_FILE" 2>/dev/null || true; }

ensure_daemon() {
  local want_ui=0
  [[ "${SHUTDOWN_TIMER_UI:-0}" == "1" ]] && want_ui=1
  if is_running; then
    local pid script restart=0
    pid=$(daemon_pid) || pid=""
    script=$(daemon_script "$pid")
    if [[ -n "$script" && "$script" == /* && ! -e "$script" ]]; then
      # Демон из удалённой копии: замок держит, этот экземпляр оставил бы без
      # демона навсегда.
      echo "replacing a daemon started from a removed copy (pid $pid)"
      restart=1
    elif [[ "$(cat "$FINGERPRINT_FILE" 2>/dev/null || true)" != "$(script_fingerprint)" ]]; then
      # Тот же путь, другой билд: `omarchy plugin update` меняет файлы, но не
      # работающий процесс. Старый код не знает новых проверок и не должен
      # оставаться у власти над взведённым таймером.
      echo "replacing a daemon that runs a different build (pid $pid)"
      restart=1
    elif (( want_ui )) && [[ "$(daemon_mode)" != "1" ]]; then
      # Демон из терминала не имеет виджета, исчезновение которого можно
      # заметить; виджет забирает его себе, чтобы видеть `disable`.
      echo "handing the daemon over to the widget (pid $pid)"
      restart=1
    fi
    if (( ! restart )); then
      return 0
    fi
    # Набор проверок виджета строже: обратно в CLI-режим не понижаем.
    if (( ! want_ui )) && [[ "$(daemon_mode)" == "1" ]]; then want_ui=1; fi
    daemon_stop >/dev/null 2>&1 || true
  fi
  if (( want_ui )); then
    SHUTDOWN_TIMER_UI=1 nohup bash "$SCRIPT_DIR/daemon.sh" >> "$STATE_DIR/daemon.log" 2>&1 &
  else
    nohup bash "$SCRIPT_DIR/daemon.sh" >> "$STATE_DIR/daemon.log" 2>&1 &
  fi
  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do
    sleep 0.2
    is_running && { echo "daemon started (pid $(cat "$PID_FILE"))"; return 0; }
  done
  echo "ERROR: daemon failed to start" >&2
  return 1
}

daemon_stop() {
  local pid i
  if pid=$(daemon_pid); then
    kill "$pid" 2>/dev/null || true
    # Остановку подтверждаем, а не предполагаем: следующий шаг пользователя —
    # удалить каталог плагина, и переживший вызов демон сохранил бы таймер.
    for i in $(seq 1 50); do   # до 5 с; ловушка cleanup срабатывает сразу
      proc_is_daemon "$pid" || break
      sleep 0.1
    done
    if proc_is_daemon "$pid"; then
      kill -KILL "$pid" 2>/dev/null || true
      for i in $(seq 1 20); do proc_is_daemon "$pid" || break; sleep 0.1; done
    fi
    rm -f "$PID_FILE" "$FINGERPRINT_FILE" "$MODE_FILE" 2>/dev/null || true
    if is_running; then
      echo "ERROR: daemon $pid is still running" >&2
      return 1
    fi
    echo "daemon stopped (pid $pid)"
  else
    # Устаревший номер не должен пережить демона: иначе он же станет уликой
    # против чужого процесса при следующей проверке.
    rm -f "$PID_FILE" "$FINGERPRINT_FILE" "$MODE_FILE" 2>/dev/null || true
    echo "daemon not running"
  fi
}

# ---------- dry run ----------

cmd_override() { # [cmd|off|status]
  local want="${1:-status}"
  case "$want" in
    status|"")
      [[ -s "$OVERRIDE_FILE" ]] && echo "override: $(<"$OVERRIDE_FILE") <action>" || echo "override: off (real power actions)"
      ;;
    off|none|real)
      rm -f "$OVERRIDE_FILE"; echo "override off — power actions will really run"
      ;;
    *)
      local tmp
      tmp=$(mktemp "$OVERRIDE_FILE.XXXXXX") || { echo "ERROR: cannot write the override" >&2; exit 1; }
      if ! printf '%s\n' "$want" > "$tmp" || ! mv -f "$tmp" "$OVERRIDE_FILE"; then
        rm -f "$tmp"; echo "ERROR: cannot write the override" >&2; exit 1
      fi
      echo "override on — power actions will run as: $want <action>"
      ;;
  esac
}

# ---------- state ----------

state_field() { # key default — pure bash, no fork
  local key="$1" default="${2:-}"
  [[ -f "$STATE_FILE" ]] || { echo "$default"; return; }
  local raw; raw=$(<"$STATE_FILE")
  if [[ $raw =~ \"$key\":\ *\"([^\"]*)\" ]]; then echo "${BASH_REMATCH[1]}"; return; fi
  if [[ $raw =~ \"$key\":\ *(-?[0-9]+) ]]; then echo "${BASH_REMATCH[1]}"; return; fi
  echo "$default"
}

send_command() {
  # One file per command in control.d: unique temp, written fully, then moved
  # in with its timestamped name. Two senders cannot overwrite each other, and
  # a half-written file is never visible to the daemon.
  local dir="$CONTROL_DIR" tmp name
  mkdir -p "$dir" || return 1
  tmp=$(mktemp "$STATE_DIR/.control.XXXXXX") || return 1
  if ! printf '%s\n' "$1" > "$tmp"; then rm -f "$tmp"; return 1; fi
  name="${EPOCHREALTIME//[.,]/}-$$-${RANDOM}"
  if ! mv -f "$tmp" "$dir/$name"; then rm -f "$tmp"; return 1; fi
  # Poke the daemon so an idle sleep ends immediately. Two details matter:
  #  - the newline, because the daemon's `read` returns on a full LINE;
  #  - opening the FIFO RDWR, because a plain `>` redirect BLOCKS while no
  #    reader exists (daemon restarting or dead) — `exec 3<>` never blocks.
  if [[ -p "$FIFO" ]]; then
    exec 3<>"$FIFO"
    printf '\n' >&3
    exec 3>&-
  fi
  return 0
}

# A command is submitted only when the queue file is really on disk. Callers
# must not print "Timer set"/"cancelled" when this fails: the state directory
# being unwritable is the one case the user can fix, and a false success hides
# it until the timer does not fire.
submit() { # command
  if send_command "$1"; then return 0; fi
  echo "ERROR: could not submit the command — $STATE_DIR is not writable" >&2
  return 1
}

# A result file is consumed by the CLI that asked for it. A daemon that answers
# after the CLI's timeout leaves an orphan, and no future command would ever
# read it. Two minutes is far beyond the 2 s wait and safely behind any result
# still being written. The daemon runs the same cleanup.
prune_results() {
  [[ -d "$RESULTS_DIR" && ! -L "$RESULTS_DIR" ]] || return 0
  find "$RESULTS_DIR" -maxdepth 1 -type f -mmin +2 -delete 2>/dev/null || true
}

# results/ is a directory this plugin owns. Following a symlink there (or
# inheriting an unsafe mode) would let another path receive result files.
ensure_results_dir() {
  if [[ -L "$RESULTS_DIR" ]]; then
    echo "ERROR: $RESULTS_DIR is a symlink; refusing to write results" >&2
    return 1
  fi
  if [[ -e "$RESULTS_DIR" && ! -d "$RESULTS_DIR" ]]; then
    echo "ERROR: $RESULTS_DIR is not a directory" >&2
    return 1
  fi
  if [[ ! -d "$RESULTS_DIR" ]]; then
    mkdir -m 700 "$RESULTS_DIR" || { echo "ERROR: cannot create $RESULTS_DIR" >&2; return 1; }
  fi
  local owner mode
  owner=$(stat -c '%u' -- "$RESULTS_DIR" 2>/dev/null) || { echo "ERROR: cannot stat $RESULTS_DIR" >&2; return 1; }
  [[ "$owner" == "$EUID" ]] || { echo "ERROR: $RESULTS_DIR is owned by uid $owner" >&2; return 1; }
  mode=$(stat -c '%a' -- "$RESULTS_DIR" 2>/dev/null) || { echo "ERROR: cannot stat $RESULTS_DIR" >&2; return 1; }
  [[ "$mode" == "700" ]] || chmod 700 "$RESULTS_DIR" 2>/dev/null \
    || { echo "ERROR: $RESULTS_DIR has mode $mode" >&2; return 1; }
}

get_state() { [[ -f "$STATE_FILE" ]] && cat "$STATE_FILE" || echo '{"status":"IDLE"}'; }

# ---------- language ----------

CLI_LANG=""
resolve_cli_lang() {
  [[ -n "$CLI_LANG" ]] && return
  local configured="auto"
  if [[ -f "$SETTINGS_FILE" ]]; then
    local raw; raw=$(<"$SETTINGS_FILE")
    [[ $raw =~ \"language\":\ *\"([^\"]*)\" ]] && configured="${BASH_REMATCH[1]}"
  fi
  if [[ "$configured" == "auto" || "$configured" == "system" || -z "$configured" ]]; then
    case "${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}" in
      ru*|Russian*) configured="ru" ;;
      *)            configured="en" ;;
    esac
  fi
  CLI_LANG="$configured"
}

action_label() {
  resolve_cli_lang
  if [[ "$CLI_LANG" == "ru" ]]; then
    case "$1" in
      poweroff) echo "Выключить" ;; reboot) echo "Перезагрузить" ;;
      suspend) echo "Сон" ;; hibernate) echo "Гибернация" ;; lock) echo "Блокировка" ;;
      *) echo "$1" ;;
    esac
  else
    case "$1" in
      poweroff) echo "Power off" ;; reboot) echo "Reboot" ;;
      suspend) echo "Suspend" ;; hibernate) echo "Hibernate" ;; lock) echo "Lock" ;;
      *) echo "$1" ;;
    esac
  fi
}

in_minutes() {
  resolve_cli_lang
  if [[ "$CLI_LANG" == "ru" ]]; then echo "через $1 минут"; else echo "in $1 min"; fi
}

at_time() {
  resolve_cli_lang
  if [[ "$CLI_LANG" == "ru" ]]; then echo "в $1"; else echo "at $1"; fi
}

format_time() {
  local s=$1 h m sec
  h=$((s / 3600)); m=$(((s % 3600) / 60)); sec=$((s % 60))
  if (( h > 0 )); then printf "%d:%02d:%02d" $h $m $sec; else printf "%02d:%02d" $m $sec; fi
}

# ---------- validation ----------

valid_action() { case "$1" in poweroff|reboot|suspend|hibernate|lock) return 0 ;; *) return 1 ;; esac; }

valid_time() { [[ "$1" =~ ^([01]?[0-9]|2[0-3]):[0-5][0-9]$ ]]; }

# days spec: "daily" | "weekdays" | "weekends" | comma list 1-7 (1=Mon)
normalize_days() {
  case "${1,,}" in
    daily|everyday|all|ежедневно) echo "1,2,3,4,5,6,7" ;;
    weekdays|будни)               echo "1,2,3,4,5" ;;
    weekends|выходные)            echo "6,7" ;;
    *)
      local d out=""
      for d in ${1//,/ }; do
        [[ "$d" =~ ^[1-7]$ ]] || { echo ""; return 1; }
        out="${out:+$out,}$d"
      done
      echo "$out"
      ;;
  esac
}

days_label() { # 1,2,3 -> "Пн Ср" / "Mon Wed"
  resolve_cli_lang
  local d out="" names idx
  if [[ "$CLI_LANG" == "ru" ]]; then names=("${WEEKDAYS_RU[@]}"); else names=("${WEEKDAYS_EN[@]}"); fi
  for d in ${1//,/ }; do
    [[ "$d" =~ ^[1-7]$ ]] || continue
    idx=$((d - 1))
    out="${out:+$out }${names[$idx]}"
  done
  echo "$out"
}

# ---------- commands ----------

cmd_set_seconds() {
  local secs="${1:? set-seconds <seconds>}" action="${2:-poweroff}"
  [[ "$secs" =~ ^[0-9]+$ ]] || { echo "ERROR: seconds must be 5..86400" >&2; exit 1; }
  secs=$((10#$secs))
  (( secs >= 5 && secs <= 86400 )) || { echo "ERROR: seconds must be 5..86400" >&2; exit 1; }
  valid_action "$action" || { echo "ERROR: action must be poweroff|reboot|suspend|hibernate|lock" >&2; exit 1; }
  ensure_daemon || return 1
  submit "set-secs:${secs}:${action}" || return 1
  echo "Timer set: $(action_label "$action") in ${secs}s"
}

cmd_set() {
  local mins="${1:? set <mins>}" action="${2:-poweroff}"
  [[ "$mins" =~ ^[0-9]+$ ]] || { echo "ERROR: mins must be 1..1440" >&2; exit 1; }
  mins=$((10#$mins))
  (( mins >= 1 && mins <= 1440 )) || { echo "ERROR: mins must be 1..1440" >&2; exit 1; }
  valid_action "$action" || { echo "ERROR: action must be poweroff|reboot|suspend|hibernate|lock" >&2; exit 1; }
  ensure_daemon || return 1
  submit "set:${mins}:${action}" || return 1
  echo "Timer set: $(action_label "$action") $(in_minutes "$mins")"
}

cmd_at() {
  local time="${1:? at <HH:MM>}" action="${2:-poweroff}"
  valid_time "$time" || { echo "ERROR: time must be HH:MM" >&2; exit 1; }
  valid_action "$action" || { echo "ERROR: bad action" >&2; exit 1; }
  ensure_daemon || return 1
  submit "set-abs:${time}:${action}" || return 1
  echo "Timer set: $(action_label "$action") $(at_time "$time")"
}

cmd_cancel()    { ensure_daemon || return 1; submit cancel || return 1; echo "Timer cancelled"; }
# The daemon refuses a snooze past the limit without a word on the wire, so the
# CLI verifies the deadline actually moved: a silent refusal that still printed
# "snoozed" is how the overlay used to close on a timer that never moved.
state_target() {
  local raw; raw=$(get_state)
  if [[ $raw =~ \"targetTime\":([0-9]+) ]]; then echo "${BASH_REMATCH[1]}"; else echo ""; fi
}

cmd_snooze() {
  ensure_daemon || return 1
  local mins="${1:-5}" before after reqid result="" i
  [[ "$mins" =~ ^[0-9]+$ ]] || { echo "ERROR: snooze minutes must be 1..1440" >&2; return 1; }
  mins=$((10#$mins))
  (( mins >= 1 && mins <= 1440 )) || { echo "ERROR: snooze minutes must be 1..1440" >&2; return 1; }
  before=$(state_target)
  # The daemon answers this request by name, and only after the new deadline is
  # on disk. A fixed sleep and a comparison of targetTime were a guess: they
  # reported a refusal that had not happened yet, or a success that never
  # landed, and an overlay that closed on it took the Cancel button away while
  # the timer kept running.
  reqid="$$-${EPOCHSECONDS}-${RANDOM}"
  ensure_results_dir || return 1
  prune_results
  submit "snooze:${mins}:${reqid}" || return 1
  for ((i = 0; i < 40; i++)); do
    if [[ -f "$RESULTS_DIR/$reqid" ]]; then result=$(<"$RESULTS_DIR/$reqid"); break; fi
    sleep 0.05
  done
  rm -f "$RESULTS_DIR/$reqid"
  case "$result" in
    ok*)
      after=$(state_target)
      if [[ -n "$before" && -n "$after" ]] && (( after > before )); then
        echo "Timer snoozed by $mins min"
        return 0
      fi
      echo "Snooze refused: the daemon confirmed the request but the deadline did not move — the timer is still armed" >&2
      return 1
      ;;
    "refused limit")
      echo "Snooze refused: the snooze limit is reached — the timer is still armed; cancel it to stop it" >&2
      return 1
      ;;
    "refused no-timer")
      echo "Snooze refused: no timer is running" >&2
      return 1
      ;;
    "refused minutes")
      echo "Snooze refused: the daemon rejected the minute count" >&2
      return 1
      ;;
    *)
      echo "ERROR: the daemon did not answer — the timer may still be armed" >&2
      return 1
      ;;
  esac
}
cmd_pause()     { ensure_daemon || return 1; submit pause || return 1; echo "Timer paused"; }
cmd_resume()    { ensure_daemon || return 1; submit resume || return 1; echo "Timer resumed"; }
cmd_reset()     { ensure_daemon || return 1; submit reset || return 1; echo "Timer reset"; }

cmd_status() {
  local json=false
  [[ "${1:-}" == "--json" ]] && json=true
  if $json; then get_state; return; fi
  local status action left target
  status=$(state_field status IDLE)
  action=$(state_field action "")
  left=$(state_field timeLeft 0)
  target=$(state_field targetTime 0)
  echo "Status: $status"
  echo "Action: $(action_label "${action:-none}")"
  if [[ "$status" != "IDLE" ]]; then
    echo "Time left: $(format_time "$left")"
    (( target > 0 )) && echo "Target: $(date -d "@$target" '+%H:%M:%S' 2>/dev/null || echo "-")"
    local sc; sc=$(state_field snoozeCount 0)
    (( sc > 0 )) && echo "Snoozed: $sc"
  fi
  local scount; scount=$(state_field scheduleCount 0)
  (( scount > 0 )) && echo "Schedules: $scount"
  return 0
}

cmd_schedule() {
  local sub="${1:-list}"; shift || true
  case "$sub" in
    add)
      local time="${1:? schedule add <HH:MM> <days> [action]}" days="${2:? days}" action="${3:-poweroff}"
      valid_time "$time" || { echo "ERROR: time must be HH:MM" >&2; exit 1; }
      valid_action "$action" || { echo "ERROR: bad action" >&2; exit 1; }
      local norm; norm=$(normalize_days "$days") || { echo "ERROR: days must be daily|weekdays|weekends|1-7 list" >&2; exit 1; }
      [[ -n "$norm" ]] || { echo "ERROR: empty days" >&2; exit 1; }
      ensure_daemon || return 1
      local id; id=$(date +%s%N | tail -c 8)
      local reqid="$$-${EPOCHSECONDS}-${RANDOM}" result="" i
      ensure_results_dir || return 1
      prune_results
      # The daemon must confirm the row reached disk. A `>>` append could fail
      # on a full or read-only state dir and still leave the CLI printing
      # "Schedule added"; the reply names this request, not "a row exists".
      submit "schedule-add:${id}:${time}:${norm}:${action}:${reqid}" || return 1
      for ((i = 0; i < 40; i++)); do
        if [[ -f "$RESULTS_DIR/$reqid" ]]; then result=$(<"$RESULTS_DIR/$reqid"); break; fi
        sleep 0.05
      done
      rm -f "$RESULTS_DIR/$reqid"
      case "$result" in
        added)
          echo "Schedule added: #$id $(at_time "$time") $(days_label "$norm") — $(action_label "$action")"
          ;;
        error)
          echo "ERROR: schedule #$id was not added (the daemon could not write $SCHEDULES_FILE)" >&2
          return 1
          ;;
        *)
          echo "ERROR: the daemon did not answer — schedule #$id may not have been added; run \`schedule list\` to check" >&2
          return 1
          ;;
      esac
      ;;
    list)
      [[ -f "$SCHEDULES_FILE" ]] || { echo "No schedules"; return; }
      local id time days action last
      while IFS=$'\t' read -r id time days action last; do
        [[ -n "$id" ]] || continue
        echo "#$id  $(at_time "$time")  $(days_label "$days")  $(action_label "$action")  (last: $last)"
      done < "$SCHEDULES_FILE"
      ;;
    remove)
      local id="${1:? schedule remove <id>}"; id="${id#\#}"
      # The daemon owns schedules.tsv: the row disappearing is not proof of a
      # removal. A one-shot row also disappears when it fires, and that leaves
      # a countdown armed. Ask for a result specific to this request.
      if [[ ! "$id" =~ ^[0-9A-Za-z]+$ ]]; then
        echo "ERROR: bad schedule id" >&2
        return 1
      fi
      ensure_daemon || return 1
      local reqid="$$-${EPOCHSECONDS}-${RANDOM}" result="" i
      ensure_results_dir || return 1
      prune_results
      submit "schedule-remove:${id}:${reqid}" || return 1
      # 40 * 0.05 s: long enough for a busy daemon to drain the queue, short
      # enough that a dead one does not turn the CLI into a hang. No answer is
      # a failure, never a success.
      for ((i = 0; i < 40; i++)); do
        if [[ -f "$RESULTS_DIR/$reqid" ]]; then result=$(<"$RESULTS_DIR/$reqid"); break; fi
        sleep 0.05
      done
      rm -f "$RESULTS_DIR/$reqid"
      local result_word="$result" rtime="" raction="" rest=""
      if [[ "$result" == *" "* ]]; then
        result_word="${result%% *}"
        rest="${result#* }"
        rtime="${rest%% *}"
        [[ "$rest" == *" "* ]] && raction="${rest#* }"
      fi
      case "$result_word" in
        removed)
          echo "Schedule #$id removed"
          ;;
        removed-armed)
          echo "Schedule #$id removed"
          echo "WARNING: a scheduled countdown is already running — removing the schedule does not cancel it; run \`cancel\` to stop it" >&2
          ;;
        not-found)
          echo "ERROR: no schedule #$id" >&2
          return 1
          ;;
        already-fired-armed)
          echo "ERROR: schedule #$id already fired at ${rtime:-?}${raction:+ ($raction)} — a countdown is running; run \`cancel\` to stop it" >&2
          echo "ERROR: the shutdown is still armed" >&2
          return 1
          ;;
        already-fired)
          echo "ERROR: schedule #$id already fired earlier at ${rtime:-?}${raction:+ ($raction)} — nothing is armed" >&2
          return 1
          ;;
        error)
          echo "ERROR: schedule #$id was not removed (the daemon could not rewrite the file)" >&2
          return 1
          ;;
        *)
          echo "ERROR: the daemon did not answer — schedule #$id may still be armed; run \`cancel\` if a countdown is running" >&2
          return 1
          ;;
      esac
      ;;
    *) echo "Usage: $0 schedule {add <HH:MM> <days> [action]|list|remove <id>}" >&2; exit 1 ;;
  esac
}

cmd_history() {
  local json=false
  [[ "${1:-}" == "--json" ]] && json=true
  [[ -f "$HISTORY_FILE" ]] || { $json && echo '[]' || echo "No history"; return; }
  if $json; then
    printf '['
    local first=true ts outcome action
    while IFS=$'\t' read -r ts outcome action; do
      [[ -n "$ts" ]] || continue
      $first || printf ','
      first=false
      printf '{"ts":%s,"outcome":"%s","action":"%s"}' "$ts" "$outcome" "$action"
    done < "$HISTORY_FILE"
    printf ']\n'
    return
  fi
  local ts outcome action
  while IFS=$'\t' read -r ts outcome action; do
    [[ -n "$ts" ]] || continue
    printf '%s  %-10s %s\n' "$(date -d "@$ts" '+%m-%d %H:%M:%S' 2>/dev/null || echo "$ts")" "$outcome" "$(action_label "$action")"
  done < "$HISTORY_FILE"
}

# ---------- removal ----------
#
# `omarchy plugin remove` deletes the directory and has no hook into the
# plugin. The daemon refuses to fire once its files are gone, so removal alone
# is already safe — this is the clean path the README tells people to run: the
# timer is cancelled through the daemon, the daemon is stopped, and both facts
# are verified before the caller deletes anything.
#
# The state file is written directly only when no daemon can acknowledge the
# cancel; `daemon_pid` has just said there is none, so nothing can race it.
write_idle_state() {
  local sc=0 tmp
  [[ -f "$SCHEDULES_FILE" ]] && sc=$(grep -c . "$SCHEDULES_FILE" 2>/dev/null || true)
  # Take the state lock even though no daemon is running: the daemon may start
  # (or a fire may already be committing) between the liveness check above and
  # this write, and the two writers must not interleave.
  exec 8<"$STATE_DIR" || return 1
  # Non-blocking on purpose: this runs right before the caller deletes files, and
  # a wait that ends in success is worse than a precise refusal — the caller must
  # know now whether the timer is disarmed. A busy lock is reported as such.
  if ! flock -n 8; then exec 8>&-; return 1; fi
  # The directory we locked must still be the directory at the path, and it must
  # still be ours, or another process can be inside its own critical section
  # while we write. Same criterion as daemon.sh state_lock_id_ok().
  local held now
  held=$(stat -Lc '%u:%d:%i' /proc/self/fd/8 2>/dev/null || true)
  now=$(stat -Lc '%u:%d:%i' "$STATE_DIR" 2>/dev/null || true)
  if [[ -z "$held" || "$held" != "$now" || "$held" != "$EUID:"* ]]; then
    exec 8>&-; return 1
  fi
  # Write through the fd, not the pathname: the directory we locked is the one we
  # write into, even if the path was moved to something else in the meantime.
  tmp=$(mktemp "/proc/self/fd/8/state.json.XXXXXX") || { exec 8>&-; return 1; }
  if ! printf '{"status":"IDLE","action":"","timeLeft":0,"targetTime":0,"mode":"","startTime":0,"snoozeCount":0,"reason":"","scheduleCount":%s,"dnd":false,"pid":0}\n' "${sc:-0}" > "$tmp"; then
    rm -f "$tmp"; exec 8>&-; return 1
  fi
  if ! mv -fT "$tmp" "/proc/self/fd/8/state.json"; then rm -f "$tmp"; exec 8>&-; return 1; fi
  exec 8>&-
}

cmd_uninstall() {
  local pid wrc=0 st
  # One uninstall at a time. Two calls would each stop the daemon and each
  # print a success line, and the second could claim "disarmed" while the first
  # is still inside its critical section. A file lock here serializes the whole
  # operation; a busy one is a refusal, not a wait, because the caller is about
  # to delete files and must know whether the timer is really gone.
  if ! exec 9>>"$STATE_DIR/uninstall.lock"; then
    printf 'ERROR: could not disarm the timer (state lock busy / state directory not writable) — the timer may still be armed and will be restored if the plugin is reinstalled\n' >&2
    return 1
  fi
  if ! flock -n 9; then
    exec 9>&-
    printf 'ERROR: another uninstall is already running — not touching the timer\n' >&2
    return 1
  fi

  if pid=$(daemon_pid); then
    # A command that cannot be published (read-only state dir) must not abort
    # the removal before daemon_stop: stopping the process is the part that
    # keeps a later fire from happening.
    send_command "cancel" || true
    local i
    for i in $(seq 1 30); do
      [[ "$(state_field status IDLE)" == "IDLE" ]] && break
      sleep 0.1
    done
    # `daemon_stop` returns non-zero if the process survived; the caller must
    # not delete the plugin in that case.
    if ! daemon_stop; then exec 9>&-; return 1; fi
  else
    write_idle_state || wrc=1
    daemon_stop || true
  fi
  # A daemon that wrote its in-memory ACTIVE one last time before dying must
  # not leave an armed state behind the disarm. And a daemon can start between
  # the liveness check above and the write: it then holds ACTIVE in memory and
  # writes it back over our IDLE on its next tick. Stop it again and re-read,
  # a few times; success needs both "no daemon" and "IDLE on disk".
  local round
  for ((round = 0; round < 3; round++)); do
    [[ "$(state_field status "")" == "IDLE" ]] && ! is_running && break
    if is_running; then daemon_stop >/dev/null 2>&1 || true; fi
    [[ "$(state_field status "")" != "IDLE" ]] && { write_idle_state || wrc=1; }
  done

  # The sentence below is a promise about state.json, not about what we tried:
  # it is printed only when the last read of the disk says IDLE. A busy or
  # unwritable state lock leaves the timer armed, and a daemon restores an
  # ACTIVE timer on the next start — that is exactly the failure a caller must
  # not be told did not happen.
  st=$(state_field status "")
  if (( wrc != 0 )) || [[ "$st" != "IDLE" ]] || is_running; then
    exec 9>&-
    printf 'ERROR: could not disarm the timer (state lock busy / state directory not writable) — the timer may still be armed and will be restored if the plugin is reinstalled\n' >&2
    return 1
  fi
  exec 9>&-
  echo "timer disarmed — nothing will fire after the plugin is removed"
}

# ---------- main ----------

main() {
  local subcmd="${1:-}"
  shift || true
  case "$subcmd" in
    ensure)      ensure_daemon ;;
    daemon-stop) daemon_stop ;;
    uninstall|disarm) cmd_uninstall ;;
    override)    cmd_override "${1:-status}" ;;
    send)        ensure_daemon >/dev/null 2>&1 || { echo "ERROR: daemon is not running" >&2; exit 1; }; submit "${1:? send <cmd>}" || exit 1 ;;
    get-state)   get_state ;;
    set)         cmd_set "$@" ;;
    set-seconds) cmd_set_seconds "$@" ;;
    set-abs|at)  cmd_at "$@" ;;
    cancel)      cmd_cancel ;;
    snooze)      cmd_snooze "${1:-5}" ;;
    pause)       cmd_pause ;;
    resume)      cmd_resume ;;
    reset)       cmd_reset ;;
    status)      cmd_status "${1:-}" ;;
    schedule)    cmd_schedule "$@" ;;
    history)     cmd_history "${1:-}" ;;
    *)
      sed -n '3,17p' "$0" | sed 's/^# \{0,1\}//' >&2
      exit 1
      ;;
  esac
}

main "$@"
