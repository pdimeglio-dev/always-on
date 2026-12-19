#!/bin/zsh
# Always On: keep this Mac awake on the charger (screen off after 5 min) and hold
# the battery at 80%. One script, used by the menu bar app and the terminal.
#
#   always-on on            turn it all on (asks for your password)
#   always-on off           back to normal: sleep and screen after 10 min, limit 100%
#   always-on status        what is set right now
#   always-on install-tool  install bclm (the battery limit tool) with Homebrew
#
# Every step runs on its own, with a timeout. A failing step is reported as
# "RESULT <step> FAIL <why>" and the next steps still run. Only the charger
# settings are changed (pmset -c); on-battery settings are never touched.

emulate -L zsh
setopt pipe_fail

export PATH=/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin
export HOMEBREW_NO_AUTO_UPDATE=1

ON_SLEEP=0;   ON_DISPLAY=5;   ON_LIMIT=80
OFF_SLEEP=10; OFF_DISPLAY=10; OFF_LIMIT=100
FORMULA=zackelia/formulae/bclm

# Test hooks: point at fake tools and skip the password, never used by the app.
DAEMON=${ALWAYSON_DAEMON:-/Library/LaunchDaemons/com.zackelia.bclm.plist}
PMSET=${ALWAYSON_PMSET:-/usr/bin/pmset}
BCLM=${ALWAYSON_BCLM:-$(command -v bclm 2>/dev/null)}
[[ $BCLM == none ]] && BCLM=""

ACTION=${1:-status}
shift 2>/dev/null
LOG=$HOME/Library/Logs/AlwaysOn.log
MACHINE=0
while (( $# )); do
  case $1 in
    --log) LOG=$2; shift 2 ;;
    --machine) MACHINE=1; shift ;;
    *) print -u2 "unknown option: $1"; exit 2 ;;
  esac
done

log() { print -r -- "$(date '+%F %T') [$ACTION] $*" >>"$LOG" 2>/dev/null }

# run_timed SECONDS CMD...: run CMD, kill it after SECONDS (exit 124).
run_timed() {
  local secs=$1; shift
  /usr/bin/perl -e '
    my $t = shift;
    my $pid = fork() // exit 127;
    if ($pid == 0) { setpgrp(0, 0); exec { $ARGV[0] } @ARGV or exit 127 }
    # Kill the whole group, so nothing the command started keeps running.
    local $SIG{ALRM} = sub { kill "TERM", -$pid; sleep 2; kill "KILL", -$pid; exit 124 };
    alarm $t;
    waitpid($pid, 0);
    exit($? >> 8);
  ' "$secs" "$@"
}

result() { print -r -- "RESULT $1 $2 ${3:-}"; log "$1 $2 ${3:-}" }

# step NAME SECONDS CMD...: run one step, report it, return its exit code.
step() {
  local name=$1 secs=$2; shift 2
  local out rc
  out=$(run_timed "$secs" "$@" 2>&1); rc=$?
  log "\$ $* -> exit $rc${out:+: ${out//$'\n'/ | }}"
  if (( rc == 0 )); then
    result "$name" OK
  elif (( rc == 124 )); then
    result "$name" FAIL "timed out after ${secs}s"
  else
    result "$name" FAIL "${${out%%$'\n'*}:-exit $rc}"
  fi
  return $rc
}

# bclm prints errors but still exits 0, so its word is never enough.
# write_limit NAME VALUE: set the limit, then read it back to check it took.
write_limit() {
  local name=$1 want=$2 out rc got
  out=$(run_timed 30 "$BCLM" write "$want" 2>&1); rc=$?
  log "\$ bclm write $want -> exit $rc${out:+: ${out//$'\n'/ | }}"
  if (( rc == 124 )); then result "$name" FAIL "timed out after 30s"; return 1; fi
  if (( rc != 0 )); then result "$name" FAIL "${${out%%$'\n'*}:-exit $rc}"; return 1; fi
  got=$(run_timed 10 "$BCLM" read 2>/dev/null)
  if [[ $got == $want ]]; then
    result "$name" OK "checked: limit reads back $got%"
  else
    result "$name" FAIL "bclm said done, but the limit is still ${got:-unknown}%${out:+ (${out%%$'\n'*})}"
    return 1
  fi
}

# The startup file bclm persist writes runs [bclm path, "write", value] at boot.
# startup_state: none, stale (points to a bclm that no longer exists, e.g.
# after a Homebrew upgrade), or ok:<value>.
startup_state() {
  [[ -f $DAEMON ]] || { print none; return }
  local prog val
  prog=$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:0' "$DAEMON" 2>/dev/null)
  val=$(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:2' "$DAEMON" 2>/dev/null)
  if [[ -n $prog && -x $prog ]]; then print "ok:$val"; else print stale; fi
}

need_root() {
  (( EUID == 0 )) && return 0
  [[ -n ${ALWAYSON_NO_SUDO:-} ]] && return 0
  print "Changing power settings needs your admin password."
  exec sudo /bin/zsh "$0" "$ACTION" --log "$LOG"
}

ac_value() {
  "$PMSET" -g custom 2>/dev/null |
    awk -v k="$1" '/^AC Power/{ac=1;next} /^[A-Za-z]/{ac=0} ac && $1==k {print $2; exit}'
}

install_tool() {
  if [[ -n $BCLM ]]; then result tool OK "already installed"; return 0; fi
  if (( EUID == 0 )); then result tool FAIL "Homebrew can't run as admin; run: always-on install-tool"; return 1; fi
  if ! command -v brew >/dev/null; then result tool FAIL "Homebrew not found"; return 1; fi
  step tool 300 brew install "$FORMULA" || return 1
  BCLM=$(command -v bclm 2>/dev/null)
}

do_on() {
  step awake 30 "$PMSET" -c sleep $ON_SLEEP displaysleep $ON_DISPLAY

  if [[ -z $BCLM ]]; then
    result limit FAIL "battery tool (bclm) not installed"
    result persist SKIP "needs the battery tool"
    return
  fi
  if ! write_limit limit $ON_LIMIT; then
    result persist SKIP "limit was not set"
    return
  fi
  local before; before=$(startup_state)
  if [[ $before == ok:$ON_LIMIT ]]; then
    result persist OK "already kept after restart"
    return
  fi
  # Missing, stale or another value: (re)create it, then check what was written.
  [[ $before != none ]] && run_timed 30 "$BCLM" unpersist >/dev/null 2>&1
  step bclm-persist 30 "$BCLM" persist >/dev/null
  local after; after=$(startup_state)
  if [[ $after == ok:$ON_LIMIT ]]; then
    case $before in
      stale) result persist OK "replaced a startup file that pointed to a missing bclm" ;;
      ok:*)  result persist OK "replaced a startup file set to ${before#ok:}%" ;;
      *)     result persist OK "checked: startup file sets $ON_LIMIT%" ;;
    esac
  else
    result persist FAIL "startup file is $after after bclm persist"
  fi
}

do_off() {
  step awake 30 "$PMSET" -c sleep $OFF_SLEEP displaysleep $OFF_DISPLAY

  if [[ -z $BCLM ]]; then
    result limit SKIP "battery tool not installed"
    if [[ -f $DAEMON ]]; then
      result persist FAIL "bclm's startup item is still there; reinstall bclm and turn off again"
    else
      result persist SKIP "battery tool not installed"
    fi
    return
  fi
  write_limit limit $OFF_LIMIT
  if [[ ! -f $DAEMON ]]; then
    result persist OK "nothing to remove"
    return
  fi
  step bclm-unpersist 30 "$BCLM" unpersist >/dev/null
  # bclm skips the delete when the file isn't loaded ("Already not persisting!")
  # and still exits 0, so check the file is gone and remove it ourselves if not.
  if [[ -f $DAEMON ]]; then
    run_timed 15 /bin/launchctl unload "$DAEMON" >/dev/null 2>&1
    if rm -f "$DAEMON" 2>/dev/null && [[ ! -f $DAEMON ]]; then
      result persist OK "bclm left its startup file; removed it"
    else
      result persist FAIL "could not remove $DAEMON"
    fi
  else
    result persist OK "checked: startup file removed"
  fi
}

do_status() {
  local sleep display limit persisted batt
  sleep=$(ac_value sleep); display=$(ac_value displaysleep)
  limit=""; [[ -n $BCLM ]] && limit=$(run_timed 10 "$BCLM" read 2>/dev/null)
  local startup; startup=$(startup_state)
  persisted=0; [[ $startup == ok:* ]] && persisted=1
  batt=$(run_timed 10 "$PMSET" -g batt 2>/dev/null | awk -F'\t' 'NR==2 {split($2, a, ";"); print a[1] ";" a[2]}')
  if (( MACHINE )); then
    print -r -- "sleep=$sleep"
    print -r -- "display=$display"
    print -r -- "bclm=$([[ -n $BCLM ]] && print 1 || print 0)"
    print -r -- "limit=$limit"
    print -r -- "persisted=$persisted"
    print -r -- "startup=$startup"
    print -r -- "battery=${batt## }"
    return
  fi
  print "On the charger: Mac sleeps after ${sleep:-?} min (0 = never), screen off after ${display:-?} min (0 = never)"
  if [[ -z $BCLM ]]; then
    print "Battery limit: bclm not installed"
  else
    print "Battery limit: ${limit:-?}%$( (( persisted )) && print ', kept after restart')"
  fi
  [[ $startup == stale ]] && print "Warning: bclm's startup file points to a bclm that no longer exists. Run: always-on on"
  print "Battery: ${batt## }"
}

case $ACTION in
  on)
    if (( EUID != 0 )) && [[ -z $BCLM ]] && [[ -z ${ALWAYSON_NO_SUDO:-} ]]; then install_tool; fi
    need_root
    log "--- turning on"
    do_on
    ;;
  off)
    need_root
    log "--- turning off"
    do_off
    ;;
  status) do_status ;;
  install-tool) install_tool ;;
  *) print -u2 "usage: always-on [on|off|status|install-tool]"; exit 2 ;;
esac
exit 0
