#!/bin/zsh
# Tests always-on.sh against fake pmset and bclm. Touches no real setting.
emulate -L zsh
cd "${0:A:h}"
SCRIPT=$PWD/always-on.sh
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
pass=0; fail=0

check() { # check NAME "output" PATTERN
  if [[ $2 == *$3* ]]; then (( pass++ )); else (( fail++ )); print "FAIL $1: expected *$3*\n--- got:\n$2\n---"; fi
}

# Fake pmset: remembers AC sleep/displaysleep in $T/ac, records calls.
cat >"$T/pmset" <<EOF
#!/bin/zsh
print -r -- "\$*" >>"$T/pmset.calls"
[[ -f "$T/pmset.hang" ]] && sleep 60
[[ -f "$T/pmset.fail" ]] && { print "pmset: broken"; exit 1 }
if [[ \$1 == -g && \$2 == custom ]]; then
  print "Battery Power:\n sleep                1\n displaysleep         2"
  print "AC Power:\n sleep                \$(sed -n 1p "$T/ac")\n displaysleep         \$(sed -n 2p "$T/ac")"
elif [[ \$1 == -g && \$2 == batt ]]; then
  print "Now drawing from 'AC Power'\n -InternalBattery-0 (id=1)\t81%; charging; 0:30 remaining present: true"
elif [[ \$1 == -c ]]; then
  print "\$3\n\$5" >"$T/ac"
fi
EOF
# daemon_plist PROGRAM VALUE: a startup file shaped like the one bclm persist writes.
daemon_plist() {
  print -r -- "<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">
<plist version=\"1.0\"><dict>
<key>Label</key><string>com.zackelia.bclm.plist</string>
<key>ProgramArguments</key><array><string>$1</string><string>write</string><string>$2</string></array>
<key>RunAtLoad</key><true/>
</dict></plist>"
}
# Fake bclm, behaving like the real 0.1.0: value in $T/limit, persist writes
# the startup file, and like the real one it exits 0 on most errors.
#   bclm.fail     write refuses (exit 1, like the root check)
#   bclm.silent   write prints an SMC error, changes nothing, exits 0
#   bclm.noremove unpersist says "Already not persisting!", leaves the file, exits 0
cat >"$T/bclm" <<EOF
#!/bin/zsh
$(typeset -f daemon_plist)
case \$1 in
  read) cat "$T/limit" ;;
  write) [[ -f "$T/bclm.fail" ]] && { print "Must run as root."; exit 1 }
         [[ -f "$T/bclm.silent" ]] && { print "SMCError: keyNotFound"; exit 0 }
         print \$2 >"$T/limit" ;;
  persist) [[ -f "$T/daemon" ]] && { print "Already persisting!"; exit 0 }
           daemon_plist "$T/bclm" "\$(cat "$T/limit")" >"$T/daemon" ;;
  unpersist) [[ -f "$T/bclm.noremove" || ! -f "$T/daemon" ]] && { print "Already not persisting!"; exit 0 }
             rm "$T/daemon" ;;
esac
EOF
chmod +x "$T/pmset" "$T/bclm"
reset() { print "10\n0" >"$T/ac"; print 100 >"$T/limit"; rm -f "$T/daemon" "$T"/*.fail(N) "$T"/*.silent(N) "$T"/*.noremove(N) "$T"/*.hang(N) }

export ALWAYSON_NO_SUDO=1 ALWAYSON_PMSET=$T/pmset ALWAYSON_DAEMON=$T/daemon
run() { "$SCRIPT" "$@" --log "$T/log" 2>&1 }

# 1. On: everything set
reset; export ALWAYSON_BCLM=$T/bclm
out=$(run on)
check on-awake "$out" "RESULT awake OK"
check on-limit "$out" "RESULT limit OK"
check on-persist "$out" "RESULT persist OK"
check on-values "$(cat $T/ac $T/limit)" $'0\n5\n80'
check on-daemon "$(cat $T/daemon)" "<string>80</string>"
check status-on "$(run status --machine)" $'sleep=0\ndisplay=5\nbclm=1\nlimit=80\npersisted=1\nstartup=ok:80\nbattery=81%; charging'

# 2. On twice: no "Already persisting!" failure
out=$(run on)
check on-twice "$out" "RESULT persist OK already kept after restart"

# 3. Off: everything back
out=$(run off)
check off-awake "$out" "RESULT awake OK"
check off-limit "$out" "RESULT limit OK"
check off-persist "$out" "RESULT persist OK"
check off-values "$(cat $T/ac $T/limit)" $'10\n10\n100'
check off-daemon "$([[ -f $T/daemon ]] && print yes || print no)" "no"

# 4. Off twice: no "Already not persisting!" failure
out=$(run off)
check off-twice "$out" "RESULT persist OK nothing to remove"

# 5. bclm missing: sleep still set, battery steps reported
reset; export ALWAYSON_BCLM=none
out=$(run on)
check nobclm-awake "$out" "RESULT awake OK"
check nobclm-limit "$out" "RESULT limit FAIL battery tool (bclm) not installed"
check nobclm-persist "$out" "RESULT persist SKIP"
check nobclm-values "$(cat $T/ac)" $'0\n5'
check nobclm-status "$(run status --machine)" "bclm=0"

# 6. pmset fails: battery steps still run
reset; export ALWAYSON_BCLM=$T/bclm; touch $T/pmset.fail
out=$(run on)
check pmsetfail-awake "$out" "RESULT awake FAIL pmset: broken"
check pmsetfail-limit "$out" "RESULT limit OK"
check pmsetfail-persist "$out" "RESULT persist OK"

# 7. bclm write fails: persist skipped, sleep still set
reset; touch $T/bclm.fail
out=$(run on)
check bclmfail-awake "$out" "RESULT awake OK"
check bclmfail-limit "$out" "RESULT limit FAIL Must run as root."
check bclmfail-persist "$out" "RESULT persist SKIP"

# 8. A hanging pmset is killed by the timeout and the rest still run
reset; touch $T/pmset.hang
sed 's/step awake 30/step awake 2/' "$SCRIPT" >"$T/fast.sh"
start=$SECONDS
out=$(/bin/zsh "$T/fast.sh" on --log "$T/log" 2>&1)
check hang-awake "$out" "RESULT awake FAIL timed out after 2s"
check hang-limit "$out" "RESULT limit OK"
check hang-quick "$(( SECONDS - start < 10 ))" "1"

# 9. Persisted at another value: replaced with 80
reset; daemon_plist $T/bclm 90 >$T/daemon
out=$(run on)
check repersist "$out" "RESULT persist OK replaced a startup file set to 90%"
check repersist-value "$(cat $T/daemon)" "<string>80</string>"

# 12. Check 1: bclm says done but the limit didn't change -> reported, not OK
reset; touch $T/bclm.silent
out=$(run on)
check silent-awake "$out" "RESULT awake OK"
check silent-limit "$out" "RESULT limit FAIL bclm said done, but the limit is still 100% (SMCError: keyNotFound)"
check silent-persist "$out" "RESULT persist SKIP"
check silent-nodaemon "$([[ -f $T/daemon ]] && print yes || print no)" "no"
rm $T/bclm.silent; run on >/dev/null; touch $T/bclm.silent
out=$(run off)
check silent-off-limit "$out" "RESULT limit FAIL bclm said done, but the limit is still 80%"
check silent-off-persist "$out" "RESULT persist OK"

# 13. Check 2: unpersist leaves the file -> the script removes it
reset; run on >/dev/null; touch $T/bclm.noremove
out=$(run off)
check noremove "$out" "RESULT persist OK bclm left its startup file; removed it"
check noremove-gone "$([[ -f $T/daemon ]] && print yes || print no)" "no"
check noremove-status "$(run status --machine)" "persisted=0"

# 14. Check 3: startup file points to a bclm that's gone (Homebrew upgrade)
reset; print 80 >$T/limit; daemon_plist /usr/local/Cellar/bclm/0.0.9/bin/bclm 80 >$T/daemon
st=$(run status --machine)
check stale-status "$st" "persisted=0"
check stale-status2 "$st" "startup=stale"
check stale-human "$(run status)" "Warning: bclm's startup file points to a bclm that no longer exists"
out=$(run on)
check stale-on "$out" "RESULT persist OK replaced a startup file that pointed to a missing bclm"
check stale-fixed "$(run status --machine)" "startup=ok:80"

# 15. Check 3, failing: persist doesn't fix the file -> reported, not OK
reset; daemon_plist /nonexistent/bclm 80 >$T/daemon; touch $T/bclm.noremove
out=$(run on)
check stale-stuck "$out" "RESULT persist FAIL startup file is stale after bclm persist"

# 10. Every step logged
check log "$(cat $T/log)" "[on] awake OK"

# 16. Log labels: bclm's own command and the check are told apart
reset; : >$T/log; run on >/dev/null; run off >/dev/null; L=$(cat $T/log)
check log-limit-on "$L" "[on] limit OK checked: limit reads back 80%"
check log-bclm-persist "$L" "[on] bclm-persist OK"
check log-persist-on "$L" "[on] persist OK checked: startup file sets 80%"
check log-limit-off "$L" "[off] limit OK checked: limit reads back 100%"
check log-bclm-unpersist "$L" "[off] bclm-unpersist OK"
check log-persist-off "$L" "[off] persist OK checked: startup file removed"
check log-no-double "$(grep -c '\] persist OK' $T/log)" "2"

# 11. Bad arguments
check usage "$("$SCRIPT" bogus 2>&1)" "usage: always-on"

print "$pass passed, $fail failed"
(( fail == 0 ))
