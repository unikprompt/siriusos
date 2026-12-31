#!/bin/bash
# Silence watchdog for the SiriusOS orchestrator (or any single agent).
#
# WHY: alerts Mario DIRECTLY when the target agent stops updating its heartbeat
# for too long. The in-fleet escalation path is not enough on its own: during
# the 2026-08-29 -> 08-31 incident the orchestrator was down ~2 days, and the
# other agents dutifully escalated every ~4h... TO the orchestrator, which was
# the thing that was down. An escalation channel that passes through the
# component that can fail is not a channel. This runs via launchd (OS level),
# independent of the siriusos daemon AND of the agent process, so it survives
# both being dead.
#
# TWO SIGNALS, two failure modes:
#  1. DEAD — last_heartbeat age. The heartbeat is written on every cycle
#     (src/bus/heartbeat.ts). Outbound messages are NOT a good signal (some
#     cycles are legitimately silent). If NOTHING writes the heartbeat for N
#     hours — not even the daemon's 50-min filler — the process/daemon is down.
#  2. WEDGED (alive but stuck) — session-status age. heartbeat.json:status is
#     written by two sources: the daemon fast-checker ("[watchdog] <agent> alive
#     …", every 50 min) and the agent's own session. A wedged session (emitting
#     tool-calls as text, not advancing) keeps a LIVE process, so the daemon
#     keeps last_heartbeat fresh and the DEAD signal never fires — but the
#     session stops writing its own status. Tracking "how long since a
#     session-written status" catches it. For the operator, a wedge costs the
#     same as a crash, and the two need DIFFERENT fixes (start vs restart --fresh),
#     which the alert messages spell out.
#
# A THIRD, FLEET-WIDE CHECK runs first and independently of the target's state:
#  3. LOGIN — the Claude CLI login has an end date. When it passes, every Claude
#     agent stays alive and dies on each turn. `claude auth status` reports that
#     date, so this warns days BEFORE it ends and again the moment it has.
#
# Runs every ~30 min via launchd. See README.md for install.
#
# DRY RUN: set ORQ_WATCHDOG_DRY_RUN=1 to PRINT the alert instead of sending it.
# Every knob below is overridable via env, which is also how the test drives it.

set -u

INSTANCE="${CTX_INSTANCE_ID:-default}"
TARGET="${ORQ_WATCHDOG_TARGET:-orquestador}"
ROOT="$HOME/.siriusos/$INSTANCE"
FRAMEWORK_ROOT="${FRAMEWORK_ROOT:-$HOME/siriusos}"

# THRESHOLD. The target's heartbeat cron fires every 4h. A single missed cycle
# can leave the heartbeat up to ~8h old and still be a healthy agent that will
# self-recover on the next tick. 9h = one full missed cycle (8h) + ~1h of cron
# injection / processing jitter, so a single miss NEVER false-positives, while a
# real outage is caught within 9h — vs the ~2-day outage that motivated this.
# Override with ORQ_WATCHDOG_STALE_HOURS.
STALE_HOURS="${ORQ_WATCHDOG_STALE_HOURS:-9}"
STALE_SECONDS=$(( STALE_HOURS * 3600 ))

# RE-ALERT cooldown. Once alerted, don't re-send on every launchd tick. Remind
# Mario every REALERT_HOURS while still stale (mirrors the fleet's ~4h cadence,
# but pointed at Mario instead of the dead component).
REALERT_HOURS="${ORQ_WATCHDOG_REALERT_HOURS:-4}"
REALERT_SECONDS=$(( REALERT_HOURS * 3600 ))

# CEILING for intentional silence. If .user-stop is present we normally stay
# quiet — but .user-stop can be ORPHANED (it persists across some restarts, a
# documented behavior of this system), and an orphaned marker during a real
# outage would silence the watchdog in exactly the case it exists for. So past
# this much staleness we do NOT stay quiet: we ASK (a question, not a false
# alarm) whether the stop is still intentional or the marker was left orphaned.
# A full day stopped on purpose deserves a confirmation anyway.
USERSTOP_CEIL_HOURS="${ORQ_WATCHDOG_USERSTOP_CEILING_HOURS:-24}"
USERSTOP_CEIL_SECONDS=$(( USERSTOP_CEIL_HOURS * 3600 ))

# WEDGE threshold (alive-but-stuck). heartbeat.json:status is written by TWO
# sources: the daemon's fast-checker (status="[watchdog] <agent> alive — idle
# session <ts>", every 50 min) and the agent's own session (any other text, on
# its heartbeat cycle). If the process is alive but the session is wedged
# (emitting tool-calls as text and not advancing — documented in
# reference_wedged_toolcall_loop_fresh_restart), the daemon keeps last_heartbeat
# fresh so the death signal never fires, but the session never writes its own
# status. So "how long since a SESSION-written status" is the wedge signal. Same
# 9h default/reasoning as the death threshold: the session writes at least every
# 4h (and every manual update-heartbeat), so a 9h gap of only daemon fillers is
# unambiguous. For Mario a wedge costs the same as a crash.
WEDGE_HOURS="${ORQ_WATCHDOG_WEDGE_HOURS:-$STALE_HOURS}"
WEDGE_SECONDS=$(( WEDGE_HOURS * 3600 ))

# Paths (all overridable for tests).
HB_FILE="${ORQ_WATCHDOG_HEARTBEAT_FILE:-$ROOT/state/$TARGET/heartbeat.json}"
USER_STOP_FILE="${ORQ_WATCHDOG_USER_STOP_FILE:-$ROOT/state/$TARGET/.user-stop}"
STATE_FILE="${ORQ_WATCHDOG_STATE_FILE:-$ROOT/silence-watchdog-$TARGET.state}"
# Remembers, across runs, the epoch of the last SESSION-written status — the
# history a single heartbeat.json snapshot cannot give us.
SESSION_SEEN_FILE="${ORQ_WATCHDOG_SESSION_SEEN_FILE:-$ROOT/silence-watchdog-$TARGET.session-seen}"
LOG_FILE="${ORQ_WATCHDOG_LOG_FILE:-$ROOT/logs/silence-watchdog.log}"
ALERT_ENV="${ORQ_WATCHDOG_ALERT_ENV:-$FRAMEWORK_ROOT/orgs/unikprompt/agents/$TARGET/.env}"
DRY_RUN="${ORQ_WATCHDOG_DRY_RUN:-0}"

# "now" is overridable so tests are deterministic (no dependence on wall clock).
NOW="${ORQ_WATCHDOG_NOW_EPOCH:-$(date -u +%s)}"

mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
# log() writes to the log file AND stdout, so launchd captures it and the test
# can assert on it.
log() {
  local line="[$(date -u '+%Y-%m-%dT%H:%M:%SZ')] $*"
  echo "$line" >> "$LOG_FILE" 2>/dev/null || true
  echo "$*"
}

# Portable date conversions. macOS ships BSD date (date -j -u -f / date -r);
# Linux and the CI runner ship GNU date (date -u -d). Try the BSD form first,
# fall back to GNU, so the same script — and its test suite — runs on both.
# Only the SCHEDULING of this watchdog is macOS-only (launchd); its logic is
# not, and the CI that guards that logic runs on Linux.
iso_to_epoch() {  # ISO-8601 UTC (2026-01-01T00:00:00Z) -> epoch seconds
  date -j -u -f "%Y-%m-%dT%H:%M:%SZ" "$1" +%s 2>/dev/null \
    || date -u -d "$1" +%s 2>/dev/null
}
epoch_to_iso() {  # epoch seconds -> ISO-8601 UTC
  date -u -r "$1" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null \
    || date -u -d "@$1" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null
}

# --- Alert transport (shared by the login check and the silence alarm). ---
send_alert() {  # $1 = message text
  local msg="$1"
  if [ "$DRY_RUN" = "1" ]; then
    log "DRY-RUN: would send Telegram alert (bot/chat from $ALERT_ENV):"
    log "DRY-RUN: text: $msg"
    return 0
  fi
  local bot chat jq_bin payload
  bot=$(grep -E "^BOT_TOKEN=" "$ALERT_ENV" 2>/dev/null | head -1 | cut -d= -f2- | tr -d '"' | tr -d "'")
  chat=$(grep -E "^CHAT_ID=" "$ALERT_ENV" 2>/dev/null | head -1 | cut -d= -f2- | tr -d '"' | tr -d "'")
  if [ -z "$bot" ] || [ -z "$chat" ]; then
    log "ERROR: no BOT_TOKEN/CHAT_ID in $ALERT_ENV — cannot alert."
    return 1
  fi
  jq_bin="$(command -v jq)"
  if [ -n "$jq_bin" ]; then
    payload=$(printf '{"chat_id": %s, "text": %s}' "$chat" "$(printf '%s' "$msg" | "$jq_bin" -Rs .)")
  else
    payload=$(TEXT="$msg" CHAT="$chat" python3 -c 'import json,os; print(json.dumps({"chat_id": int(os.environ["CHAT"]), "text": os.environ["TEXT"]}))')
  fi
  curl -sS --max-time 10 "https://api.telegram.org/bot${bot}/sendMessage" \
    -H "Content-Type: application/json" -d "$payload" >> "$LOG_FILE" 2>&1
}

# --- Claude CLI login: warn BEFORE it ends, and say so the moment it has. ---
# The subscription login has an end date and using Claude Code does not extend
# it. It ended on 2026-11-27 (fleet down 4 days) and again on 2026-12-29, ~28
# days after the re-login. Both times the first notice was a dead fleet: the
# wedge signal below needs WEDGE_HOURS of silence before it speaks, and it only
# watches $TARGET. `claude auth status` exposes the end date (loginExpiresAt,
# "latest expected end date", CLI >= 2.1.318), so read it and warn ahead.
# This runs BEFORE the heartbeat guards on purpose: it is about the whole fleet,
# not $TARGET, so a missing heartbeat or a .user-stop must not silence it.
LOGIN_CHECK="${ORQ_WATCHDOG_LOGIN_CHECK:-1}"
# loginExpiresAt is the LATEST expected end. `claude auth status --text` shows
# the real window ("Sign-in ends: between 2027-01-25 and 2027-01-28"): it can
# end up to ~3 days earlier. 7 days before the latest date is therefore at
# least ~4 days before the earliest one.
LOGIN_WARN_DAYS="${ORQ_WATCHDOG_LOGIN_WARN_DAYS:-7}"
LOGIN_WARN_SECONDS=$(( LOGIN_WARN_DAYS * 86400 ))
# While "expiring", remind once a day. While "expired", use REALERT_HOURS.
LOGIN_REALERT_HOURS="${ORQ_WATCHDOG_LOGIN_REALERT_HOURS:-24}"
LOGIN_REALERT_SECONDS=$(( LOGIN_REALERT_HOURS * 3600 ))
# "<verdict> <epoch of last alert>" — the throttle, and the previous verdict.
LOGIN_STATE_FILE="${ORQ_WATCHDOG_LOGIN_STATE_FILE:-$ROOT/silence-watchdog-login.state}"
LOGIN_CLI_TIMEOUT="${ORQ_WATCHDOG_LOGIN_CLI_TIMEOUT:-20}"
# launchd's PATH does not include ~/.local/bin, where the native installer puts
# the CLI, so fall back to it explicitly.
CLAUDE_BIN="${ORQ_WATCHDOG_CLAUDE_BIN:-}"
LOGIN_VERDICT="skipped"   # skipped | ok | expiring | expired | unknown

login_exp_to_epoch() {  # loginExpiresAt as printed (quoted ISO, or a number) -> epoch seconds
  local v="$1" n
  v="${v#\"}"; v="${v%\"}"
  case "$v" in
    ''|*[!0-9.]*) ;;                        # not a bare number -> parse as a date
    *) n="${v%%.*}"
       [ "${#n}" -ge 12 ] && n="${n%???}"   # epoch milliseconds -> seconds
       echo "$n"; return 0 ;;
  esac
  # ISO-8601: drop fractional seconds, normalise a +00:00 offset to Z. A bare
  # date is read as the START of that UTC day (the conservative end).
  v=$(printf '%s' "$v" | sed -E 's/\.[0-9]+//; s/\+00:?00$/Z/')
  case "$v" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) v="${v}T00:00:00Z" ;;
  esac
  # Accept ONLY the strict UTC shape. GNU `date -d` (the fallback inside
  # iso_to_epoch on Linux) happily parses free text such as "next Tuesday", so
  # without this guard an unexpected value would be read as a healthy login
  # there, while BSD date rejects it: same input, opposite verdicts.
  case "$v" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z) ;;
    *) return 1 ;;
  esac
  iso_to_epoch "$v"
}

check_login() {
  [ "$LOGIN_CHECK" = "1" ] || return 0
  local bin="$CLAUDE_BIN"
  if [ -z "$bin" ]; then
    bin=$(command -v claude 2>/dev/null || true)
    [ -n "$bin" ] || bin="$HOME/.local/bin/claude"
  fi
  if [ ! -x "$bin" ]; then
    log "LOGIN-CHECK SKIP: claude CLI not found ($bin) — set ORQ_WATCHDOG_CLAUDE_BIN to enable the login check."
    return 0
  fi

  # The exit code is not the signal (a logged-out CLI may exit non-zero and still
  # print the JSON). perl's alarm bounds a hung CLI; macOS ships no `timeout`.
  local json
  if command -v perl >/dev/null 2>&1; then
    json=$(perl -e 'alarm shift; exec @ARGV' "$LOGIN_CLI_TIMEOUT" "$bin" auth status --json 2>/dev/null)
  else
    json=$("$bin" auth status --json 2>/dev/null)
  fi

  local logged exp_raw exp_epoch="" exp_iso left verdict msg
  logged=$(printf '%s' "$json" | sed -n -E 's/.*"loggedIn"[[:space:]]*:[[:space:]]*(true|false).*/\1/p' | head -1)
  exp_raw=$(printf '%s' "$json" | sed -n -E 's/.*"loginExpiresAt"[[:space:]]*:[[:space:]]*("[^"]*"|[0-9][0-9.]*|null).*/\1/p' | head -1)

  if [ -z "$logged" ]; then
    verdict="unknown"
    msg="⚠️ Watchdog: no pude leer el estado del login de Claude CLI ('claude auth status' no devolvió el campo loggedIn). El aviso previo al vencimiento del login NO está funcionando. Revisá scripts/self-healing/orq-silence-watchdog.sh."
  elif [ "$logged" = "false" ]; then
    verdict="expired"
    msg="⚠️ Watchdog: el LOGIN de Claude CLI está vencido ('claude auth status' dice loggedIn=false). Todos los agentes Claude fallan en cada turno hasta que se renueve; un restart sin hacer el login NO lo arregla. Acción: en la terminal de esta Mac corré 'claude auth login' y después verificá que los agentes respondan (si siguen mudos: siriusos restart <agente>)."
  else
    case "$exp_raw" in
      ''|null)
        log "LOGIN-CHECK OK: logged in, the CLI reports no end date (token/API-key auth, or a CLI older than 2.1.318)."
        rm -f "$LOGIN_STATE_FILE" 2>/dev/null || true
        LOGIN_VERDICT="ok"
        return 0 ;;
    esac
    exp_epoch=$(login_exp_to_epoch "$exp_raw" || true)
    case "$exp_epoch" in ''|*[!0-9]*) exp_epoch="" ;; esac
    if [ -z "$exp_epoch" ]; then
      verdict="unknown"
      msg="⚠️ Watchdog: no pude interpretar la fecha de vencimiento del login de Claude CLI (loginExpiresAt=$(printf '%s' "$exp_raw" | cut -c1-60)). El aviso previo al vencimiento NO está funcionando. Revisá login_exp_to_epoch en scripts/self-healing/orq-silence-watchdog.sh."
    else
      left=$(( exp_epoch - NOW ))
      exp_iso=$(epoch_to_iso "$exp_epoch" || echo "?")
      if [ "$left" -gt "$LOGIN_WARN_SECONDS" ]; then
        log "LOGIN-CHECK OK: Claude CLI login ends $exp_iso at the latest ($(( left / 86400 ))d left, warning at ${LOGIN_WARN_DAYS}d)."
        rm -f "$LOGIN_STATE_FILE" 2>/dev/null || true
        LOGIN_VERDICT="ok"
        return 0
      fi
      verdict="expiring"
      if [ "$left" -gt 0 ]; then
        msg="⏳ Watchdog: el login de Claude CLI vence en $(( left / 86400 ))d $(( (left % 86400) / 3600 ))h (a más tardar $exp_iso). Cuando venza, TODOS los agentes Claude dejan de responder. Acción: renovalo antes con 'claude auth login' en la terminal de esta Mac."
      else
        msg="⏳ Watchdog: el login de Claude CLI puede vencer en cualquier momento (la fecha esperada, $exp_iso, ya pasó). Cuando venza, TODOS los agentes Claude dejan de responder. Acción: renovalo ya con 'claude auth login' en la terminal de esta Mac."
      fi
    fi
  fi
  LOGIN_VERDICT="$verdict"

  local prev prev_verdict prev_alert realert since
  prev=$(cat "$LOGIN_STATE_FILE" 2>/dev/null || echo "")
  prev_verdict="${prev%% *}"
  prev_alert="${prev##* }"
  case "$prev_alert" in ''|*[!0-9]*) prev_alert=0 ;; esac

  # One unreadable answer can be a hiccup (CLI mid-update, a timeout). Only a
  # SECOND consecutive one is a broken monitor worth an alert.
  if [ "$verdict" = "unknown" ] && [ "$prev_verdict" != "unknown" ]; then
    echo "unknown 0" > "$LOGIN_STATE_FILE" 2>/dev/null || true
    log "LOGIN-CHECK: could not read the login state (first time) — alerting if it repeats on the next run."
    return 0
  fi

  realert="$LOGIN_REALERT_SECONDS"
  [ "$verdict" = "expired" ] && realert="$REALERT_SECONDS"
  since=$(( NOW - prev_alert ))
  # A CHANGE of verdict (expiring -> expired) always alerts; the cooldown only
  # throttles repeats of the same one.
  if [ "$prev_verdict" = "$verdict" ] && [ "$prev_alert" -gt 0 ] && [ "$since" -lt "$realert" ]; then
    log "LOGIN-ALARM ($verdict) but within re-alert cooldown ($(( realert / 3600 ))h) — not re-sending."
    return 0
  fi
  log "LOGIN-ALARM: Claude CLI login is $verdict. Alerting Mario (dry_run=$DRY_RUN)."
  if send_alert "$msg"; then
    echo "$verdict $NOW" > "$LOGIN_STATE_FILE" 2>/dev/null || true
  fi
  return 0
}
check_login

# --- Guard: no heartbeat file. Ambiguous (never started / fresh) -> quiet. ---
if [ ! -f "$HB_FILE" ]; then
  log "SKIP: heartbeat file missing ($HB_FILE) — cannot assess, not alarming."
  exit 0
fi

# --- Extract last_heartbeat (ISO 8601 UTC). No jq/python needed to READ it. ---
LAST_HB=$(sed -n 's/.*"last_heartbeat"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$HB_FILE" | head -1)
if [ -z "$LAST_HB" ]; then
  log "SKIP: could not parse last_heartbeat from $HB_FILE — not alarming."
  exit 0
fi

# ISO UTC -> epoch. Portable across BSD (macOS) and GNU (Linux/CI) date.
HB_EPOCH=$(iso_to_epoch "$LAST_HB" || true)
if [ -z "$HB_EPOCH" ]; then
  log "SKIP: could not convert last_heartbeat '$LAST_HB' to epoch — not alarming."
  exit 0
fi

STALE=$(( NOW - HB_EPOCH ))
STALE_H=$(( STALE / 3600 ))

# --- Wedge signal: was the last status written by the daemon or the session? ---
STATUS=$(sed -n 's/.*"status"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$HB_FILE" | head -1)
case "$STATUS" in
  '[watchdog]'*) SESSION_WROTE=0 ;;   # daemon filler
  *)             SESSION_WROTE=1 ;;   # the session itself (a real cycle)
esac

SESSION_SEEN=$(cat "$SESSION_SEEN_FILE" 2>/dev/null || echo "")
case "$SESSION_SEEN" in ''|*[!0-9]*) SESSION_SEEN="" ;; esac
if [ "$SESSION_WROTE" -eq 1 ]; then
  # The session just wrote its own status -> it is running its cycles. Record it.
  SESSION_SEEN="$HB_EPOCH"
  echo "$SESSION_SEEN" > "$SESSION_SEEN_FILE" 2>/dev/null || true
elif [ -z "$SESSION_SEEN" ]; then
  # First run and the status is daemon-written: a single snapshot cannot tell us
  # how long the session has been quiet. Bootstrap to now and START tracking.
  # If the session is ALREADY wedged at this moment, this makes it look healthy
  # and the first wedge window is lost — hence the VISIBLE log line so it is
  # diagnosable from the log rather than guessed.
  SESSION_SEEN="$HB_EPOCH"
  echo "$SESSION_SEEN" > "$SESSION_SEEN_FILE" 2>/dev/null || true
  eff=$(epoch_to_iso "$(( HB_EPOCH + WEDGE_SECONDS ))" || echo "+${WEDGE_HOURS}h")
  log "BOOTSTRAP: first run, no session-seen history for $TARGET. Assuming session alive as of $LAST_HB; wedge detection effective from $eff. (If it is already wedged now, this first window is lost.)"
fi

# --- Durable session-activity signal (fixes the 2026-09-14 sampling race). ---
# heartbeat.json:status is a MUTABLE, last-writer-wins field. The daemon's
# fast-checker filler overwrites it with "[watchdog] … idle session …" between
# launchd samples (src/daemon/fast-checker.ts), and the session writes its own
# status a few seconds AFTER its cron fires — i.e. after the :16/:46 sample. So
# the session-written status is almost never the one sampled above, and
# SESSION_SEEN can stall for hours on a perfectly healthy agent. On 2026-09-14
# that stalled at a post-restart write and false-alarmed Mario at 9h.
# The agent's own memory notes are a DURABLE, append-only signal the filler never
# touches: heartbeat-respond appends to memory/<date>.md on every cycle. So the
# newest memory-note mtime is "when the session last did real work". A wedged
# session (tool-calls as text, not advancing) writes no memory, so its newest
# note freezes and the wedge is STILL caught. Take the most recent of the two;
# this can only make SESSION_SEEN fresher, never staler, so it cannot mask a real
# wedge (memory advancing ⇒ session advancing ⇒ not wedged).
MEM_DIR="${ORQ_WATCHDOG_MEM_DIR:-$FRAMEWORK_ROOT/orgs/unikprompt/agents/$TARGET/memory}"
MEM_SEEN=0
if [ -d "$MEM_DIR" ]; then
  for f in "$MEM_DIR"/*.md; do
    [ -e "$f" ] || continue   # unmatched glob stays literal -> skip
    # GNU first, then BSD. The order matters: on GNU, `stat -f` means
    # "filesystem status", so `stat -f %m FILE` prints filesystem info for FILE
    # to stdout AND fails — chaining it first pollutes the captured value.
    # BSD stat rejects `-c` outright with nothing on stdout, so GNU-first is clean.
    m=$(stat -c %Y "$f" 2>/dev/null) || m=$(stat -f %m "$f" 2>/dev/null) || m=0
    case "$m" in ''|*[!0-9]*) m=0 ;; esac
    [ "$m" -gt "$MEM_SEEN" ] && MEM_SEEN="$m"
  done
fi
if [ "$MEM_SEEN" -gt "${SESSION_SEEN:-0}" ]; then
  SESSION_SEEN="$MEM_SEEN"
  echo "$SESSION_SEEN" > "$SESSION_SEEN_FILE" 2>/dev/null || true
fi

WEDGE_STALE=$(( NOW - SESSION_SEEN ))
WEDGE_STALE_H=$(( WEDGE_STALE / 3600 ))

# --- Expired Claude CLI login: looks like a wedge, needs a different fix. ---
# On 2026-11-27 -> 12-01 the CLI login expired. The process stayed alive, the
# crons kept firing, and every turn died with "Login reached its time limit ·
# Please run /login" / "Not logged in · run /login". That is indistinguishable
# from a wedge by heartbeat alone, so this watchdog told Mario to
# `restart --fresh` — which cannot help — and the fleet stayed down 4 days.
# The agent's PTY stdout is the only place the cause is visible. It is a TUI
# stream: the text is interleaved with cursor-movement escapes that can replace
# the spaces, so strip the escapes AND all whitespace before matching.
STDOUT_FILE="${ORQ_WATCHDOG_STDOUT_FILE:-$ROOT/logs/$TARGET/stdout.log}"
LOGIN_TAIL_BYTES="${ORQ_WATCHDOG_LOGIN_TAIL_BYTES:-32768}"
login_expired() {
  [ -f "$STDOUT_FILE" ] || return 1
  local esc
  esc=$(printf '\033')
  tail -c "$LOGIN_TAIL_BYTES" "$STDOUT_FILE" 2>/dev/null \
    | LC_ALL=C sed "s/${esc}\[[0-9;?]*[a-zA-Z]//g" \
    | LC_ALL=C tr -d ' \t\r\n' \
    | LC_ALL=C grep -a -q -E 'Notloggedin|Loginreacheditstimelimit|Pleaserun/login'
}

# --- Decide: alarm or not, and with which message. ---
MSG=""
if [ -f "$USER_STOP_FILE" ]; then
  # Intentional stop -> stay quiet, UNLESS it has been stopped far longer than a
  # normal check-in would take. Past the ceiling, ask whether the marker is
  # orphaned (it can persist across restarts) rather than silently trusting it.
  if [ "$STALE" -gt "$USERSTOP_CEIL_SECONDS" ]; then
    MSG="⚠️ Watchdog: el agente $TARGET lleva ${STALE_H}h parado con .user-stop presente (techo ${USERSTOP_CEIL_HOURS}h). ¿Es intencional, o quedó un marcador huérfano? Si es real: borrá el .user-stop y levantalo con siriusos start $TARGET. Si es a propósito, ignorá este aviso."
  else
    log "SKIP: $TARGET has .user-stop and is ${STALE_H}h stale (<= ${USERSTOP_CEIL_HOURS}h ceiling) — intentional silence, not alarming."
    rm -f "$STATE_FILE" 2>/dev/null || true
    exit 0
  fi
elif [ "$STALE" -gt "$STALE_SECONDS" ]; then
  # DEAD: nothing writes the heartbeat, not even the daemon's 50-min filler.
  MSG="⚠️ Watchdog: el agente $TARGET lleva ${STALE_H}h sin actualizar su heartbeat (umbral ${STALE_HOURS}h). Última señal: $LAST_HB. El proceso o el daemon están caídos. Acción: siriusos start $TARGET (restart NO sirve en un agente caído, hay que ARRANCARLO)."
elif [ "$WEDGE_STALE" -gt "$WEDGE_SECONDS" ]; then
  # WEDGED: the daemon keeps the heartbeat fresh, but the session has not run a
  # cycle in a long time (only [watchdog] fillers). Alive but stuck.
  SESSION_SEEN_ISO=$(epoch_to_iso "$SESSION_SEEN" || echo "?")
  if login_expired && [ "$LOGIN_VERDICT" = "expired" ]; then
    # The login check above already alerted this exact cause from the CLI itself.
    # A second, differently-worded message every few hours adds nothing.
    log "SKIP: $TARGET session is ${WEDGE_STALE_H}h stale because the Claude CLI login expired — already alerted by the login check."
    exit 0
  elif login_expired; then
    # Same symptom, different cause and a different fix: every turn dies at the
    # login prompt, so a restart (fresh or not) changes nothing until the operator
    # logs in again. And it is fleet-wide, not specific to $TARGET.
    MSG="⚠️ Watchdog: el agente $TARGET está VIVO pero su SESIÓN no corre un ciclo hace ${WEDGE_STALE_H}h (umbral ${WEDGE_HOURS}h; último ciclo propio: $SESSION_SEEN_ISO). Causa: el LOGIN de Claude CLI venció (su stdout muestra 'Not logged in'). Afecta a TODOS los agentes Claude, no solo a este. Acción: en la terminal corré 'claude auth login' y DESPUÉS siriusos restart $TARGET (y los demás agentes Claude). Un restart sin hacer el login NO lo arregla."
  else
  MSG="⚠️ Watchdog: el agente $TARGET está VIVO (el daemon actualiza su heartbeat) pero su SESIÓN no corre un ciclo hace ${WEDGE_STALE_H}h (umbral ${WEDGE_HOURS}h; último ciclo propio: $SESSION_SEEN_ISO). Probable traba (emite tool-calls como texto sin avanzar); el costo es igual a una caída. Acción: siriusos restart $TARGET --fresh (el proceso está VIVO, hay que reiniciarlo con sesión limpia; 'start' no alcanza acá)."
  fi
else
  log "OK: $TARGET heartbeat ${STALE_H}h old, last self-written status ${WEDGE_STALE_H}h old (umbrales ${STALE_HOURS}h / ${WEDGE_HOURS}h). last=$LAST_HB"
  rm -f "$STATE_FILE" 2>/dev/null || true   # healthy/recovered -> clear alert state
  exit 0
fi

# --- ALARM (either a real silence, or a .user-stop past the ceiling). Throttle. ---
LAST_ALERT=$(cat "$STATE_FILE" 2>/dev/null || echo 0)
case "$LAST_ALERT" in ''|*[!0-9]*) LAST_ALERT=0 ;; esac
SINCE_ALERT=$(( NOW - LAST_ALERT ))
if [ "$LAST_ALERT" -gt 0 ] && [ "$SINCE_ALERT" -lt "$REALERT_SECONDS" ]; then
  log "ALARM for $TARGET but within re-alert cooldown (${REALERT_HOURS}h) — not re-sending."
  exit 0
fi

log "ALARM: $TARGET (heartbeat ${STALE_H}h / last self-written status ${WEDGE_STALE_H}h). Alerting Mario (dry_run=$DRY_RUN)."
if send_alert "$MSG"; then
  echo "$NOW" > "$STATE_FILE" 2>/dev/null || true
fi
exit 0
