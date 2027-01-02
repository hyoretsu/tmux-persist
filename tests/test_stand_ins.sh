#!/usr/bin/env bash
# The stand-ins in helpers/stand_ins.sh: they answer like the real tools, never reach
# each other, and si_check notices every fault.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/stand_ins.sh"
source "$(dirname "$0")/helpers/save_fixture.sh"   # for its guards only

# Little room for new processes, so that a stand-in that calls itself stops at once.
if [ -d /proc/self/task ]; then
	running="$(ls -d /proc/[0-9]*/task/[0-9]* 2>/dev/null | wc -l)"
else
	running="$(pgrep . | wc -l)"
fi
ulimit -u $((running + 300)) || { echo "can't limit the number of processes" >&2; exit 1; }

SOCKET=""
clean_up() {
	local pid
	for pid in $(jobs -rp); do end_process "$pid"; done
	[ -z "$SOCKET" ] || tmux -S "$SOCKET" kill-server 2>/dev/null
	if [ -n "$DIR" ]; then
		is_test_folder "$DIR" || stop_file "no folder of this test: '$DIR'"
		rm -r "$DIR"
		DIR=""
	fi
	trap - EXIT
}
trap_stops clean_up
make_test_folder persist-test
DIR="$made_folder"
SOCKET="$DIR/socket"
si_setup "$DIR/si"

call() { ( si_exec "$@" ); } # run command...
check() { checked="$(si_check check)"; } # in a subshell, so that its failures don't count
assert_check_fails() { # text label
	check && _ko "$2: si_check fails" || _ok "$2: si_check fails"
	assert_contains "$checked" "$1" "$2: says why"
}

# --- each alone: the exit code and output of the real tool, and one line in the log ---
echo text > "$DIR/file"
echo "4242 bash /x/restore.sh" > "$DIR/processes"
alone() { # tool arguments...
	local real="SI_REAL_$1" expected got tool="$1"
	si_reset
	expected="$("${!real}" "${@:2}" 2>&1; echo "exit $?")"
	got="$(call alone "$@" 2>&1; echo "exit $?")"
	assert_eq "${got//$DIR\/si\/common.sh: line [0-9]*: /}" "${expected//$0: line [0-9]*: /}" "$tool: same output and exit code"
	assert_eq "$(si_log alone)" "$*" "$tool: one line in the log"
	check && _ok "$tool: no fault" || _ko "$tool: no fault ($checked)"
}
alone touch "$DIR/file"
alone ln -fs file "$DIR/link"
alone readlink "$DIR/link"
alone readlink "$DIR/file"
alone mv "$DIR/missing" "$DIR/other"
alone rm "$DIR/missing"
alone find "$DIR/file" -name file
alone stat "$DIR/file"
alone tar tf "$DIR/file"
alone date -u +%Y
alone tmux -V
if "$SI_REAL_ps" -p $$ >/dev/null 2>&1; then
	alone ps -o args= -p $$
else
	call alone ps -p $$ >/dev/null 2>&1
	assert_eq "$?" "126" "ps: fails like the blocked tool"
fi
si_reset
call work mv "$DIR/file" "$DIR/moved"
call work ln "$DIR/moved" "$DIR/hard"
call work rm "$DIR/moved"
call work touch "$DIR/new file"
call work tar czf "$DIR/a.tgz" -C "$DIR" ./hard
assert_eq "$(tar xzOf "$DIR/a.tgz" ./hard) $(ls "$DIR/new file")" "text $DIR/new file" "the real tools did their work"
assert_eq "$(si_log work | wc -l | tr -d ' ')" "5" "the log has every call"

# --- a stand-in reached from a stand-in runs nothing ---
si_reset
SI_ACTIVE=1 "$DIR/si/bin/rm" "$DIR/hard"
assert_eq "$?" "97" "marker set: exit code"
assert_file "$DIR/hard" "marker set: nothing is removed"
assert_check_fails "nested call: rm $DIR/hard" "marker set"
si_reset
call work find "$DIR" -name hard -exec rm {} \;
assert_file "$DIR/hard" "find -exec: nothing is removed"
assert_check_fails "nested call" "find -exec"

( PATH="$DIR/si/bin:$PATH"; si_setup "$DIR/again" ) 2>/dev/null
assert_eq "$?" "1" "set up again with the folder in PATH: refused"
( PATH="$DIR/si/bin:$PATH"; si_setup "$DIR/si" ) 2>/dev/null
assert_eq "$?" "1" "set up again in the same folder: refused"
( si_setup relative ) 2>/dev/null
assert_eq "$?" "1" "relative folder: refused"

si_reset
codes="$(export SI_CAP=5; for i in 1 2 3 4 5 6; do call many touch "$DIR/file"; printf '%s ' $?; done)"
assert_eq "$codes" "0 0 0 0 0 98 " "more calls than allowed: the last one is refused"
assert_check_fails "too many calls" "more calls than allowed"
si_reset
call many touch "$DIR/file"
check && _ok "a reset clears the faults" || _ko "a reset clears the faults ($checked)"

# --- gates ---
si_reset
ln -fs file "$DIR/link"
printf '#!/usr/bin/env bash\nreadlink "$1"\ntouch "$2"\n' > "$DIR/two-calls"
chmod +x "$DIR/two-calls"
si_hold answer A after 'readlink *link'
( si_exec A "$DIR/two-calls" "$DIR/link" "$DIR/late" ) > "$DIR/out" &
si_wait answer
assert_eq "$(cat "$DIR/out")" "" "held after the call: the output is kept back"
si_next answer second A before 'touch *'
assert_eq "$(cat "$DIR/out")" "file" "released: the output arrives"
assert_no_file "$DIR/late" "held before the call: not run yet"
si_go second
wait
assert_file "$DIR/late" "released: the call is run"
call A readlink "$DIR/link" >/dev/null
check && _ok "a second matching call is not held" || _ko "a second matching call is not held ($checked)"

si_reset
si_hold early A before 'touch *'
( SI_WAIT_LIMIT=0 si_wait early ) >/dev/null
assert_eq "$?" "1" "waiting for a gate ends after the limit"
( si_wait early "$(sh -c 'echo $$')" ) >/dev/null
assert_eq "$?" "1" "waiting for a gate ends with the process"
( export SI_HOLD_LIMIT=0; call A touch "$DIR/file" )
assert_eq "$?" "0" "a call held too long goes on"
assert_check_fails "gate not released: early: touch $DIR/file" "a call held too long"

si_reset
si_hold third A before '#3'
( si_exec A bash -c 'touch "$1"; "$2" -V >/dev/null; touch "$1"; touch "$1.third"' - "$DIR/n" "$DIR/si/bin/tmux" ) &
si_wait third
assert_eq "$(cat "$DIR/si/control/hold.third/reached")" "touch $DIR/n.third" "held at the third call, tmux not counted"
si_go third
wait
si_hold unused A before 'mv *'
assert_check_fails "gate unused not reached" "gate that is not reached"
si_drop unused
check && _ok "a dropped gate is no fault" || _ko "a dropped gate is no fault ($checked)"

# --- the process that runs a held command is the command itself ---
si_reset
printf '#!/usr/bin/env bash\necho $$ > "$1.pid"\nreadlink "$1"\n' > "$DIR/script"
chmod +x "$DIR/script"
si_hold answer A before 'readlink *'
( si_exec A "$DIR/script" "$DIR/link" ) >/dev/null &
started=$!
si_wait answer
assert_eq "$(cat "$DIR/link.pid")" "$started" "the started process is the command"
_kill_job "$started"
si_go answer
check && _ok "the held call outlives its killed command" || _ko "the held call outlives its killed command ($checked)"

# --- actions ---
si_reset
echo 'echo "$*" >> "'"$DIR"'/acted"; "$SI_REAL_touch" "'"$DIR"'/by-action"' > "$DIR/action"
si_act A before 'touch *' "$DIR/action" 2
for i in 1 2 3; do call A touch "$DIR/file"; done
assert_eq "$(cat "$DIR/acted")" "$DIR/file"$'\n'"$DIR/file" "action: runs as often as asked, with the arguments"
assert_file "$DIR/by-action" "action: calls a tool by its real path"
echo 'rm "'"$DIR"'/hard"' > "$DIR/action"
si_act A after 'readlink *' "$DIR/action"
PATH="$DIR/si/bin:$PATH" call A readlink "$DIR/link" >/dev/null
assert_file "$DIR/hard" "action that calls a tool by name: nothing is removed"
assert_check_fails "nested call" "action that calls a tool by name"
assert_contains "$checked" "action failed" "action that fails: si_check says so"

# --- faults ---
si_reset
si_fail A 'tar czf*' partial once
si_fail A 'ln *' fail
si_fail A 'mv *' nothing
call A tar czf "$DIR/broken.tgz" -C "$DIR" ./hard 2>/dev/null
assert_eq "$? $(wc -c < "$DIR/broken.tgz" | tr -d ' ')" "1 10" "partial: ten bytes and an error"
call A tar czf "$DIR/broken.tgz" -C "$DIR" ./hard
assert_eq "$? $(tar xzOf "$DIR/broken.tgz" ./hard)" "0 text" "once: the second call works"
call A ln "$DIR/hard" "$DIR/hard2" 2>/dev/null
assert_eq "$?" "1" "fail: exit code"
call A ln "$DIR/hard" "$DIR/hard2" 2>/dev/null
assert_no_file "$DIR/hard2" "fail: every time, and nothing is made"
call A mv "$DIR/hard" "$DIR/hard2"
assert_eq "$? $(ls "$DIR/hard")" "0 $DIR/hard" "nothing: reports success and does nothing"
call B ln "$DIR/hard" "$DIR/hard2"
assert_file "$DIR/hard2" "another run has no fault"
check && _ok "a fault on purpose is no fault of the stand-ins" || _ko "a fault on purpose is no fault of the stand-ins ($checked)"

# --- clocks ---
si_reset
si_clock names -7200
assert_eq "$(call A date +%Y%m%dT%H%M)" "$(date +%Y%m%dT%H%M)" "clock for names: another format is not shifted"
shifted="$(call A date +%Y%m%dT%H%M%S)"
[[ "$shifted" < "$(date +%Y%m%dT%H%M%S)" ]] && [ "${#shifted}" = 15 ] && _ok "clock for names: shifted" || _ko "clock for names: shifted ($shifted)"
now="$(call A date +%s)"
[ $(( $(date +%s) - now )) -lt 5 ] && _ok "clock for names: leaves the epoch alone" || _ko "clock for names: leaves the epoch alone"
si_clock epoch 1234
assert_eq "$(call A date +%s)" "1234" "epoch: fixed"
si_clock epoch +1000
[ $(( $(call A date +%s) - $(date +%s) )) -ge 995 ] && _ok "epoch: offset" || _ko "epoch: offset"
si_clock epoch real
[ $(( $(call A date +%s) - $(date +%s) )) -lt 5 ] && _ok "epoch: real again" || _ko "epoch: real again"

# --- ps ---
si_reset
si_ps table "$DIR/processes"
assert_eq "$(call A ps -o args= -p 4242; echo $?)" "bash /x/restore.sh"$'\n'"0" "ps table: known process"
assert_eq "$(call A ps -p 4242 -o command= | tail -1)" "bash /x/restore.sh" "ps table: other order of arguments"
assert_eq "$(call A ps -p 99 -o args=; echo $?)" "1" "ps table: unknown process"
si_ps fail
assert_eq "$(call A ps -p 4242 -o args= 2>/dev/null; echo $?)" "126" "ps fail: fails like the blocked tool"
si_ps terminal "$DIR/processes"
call A ps -t ttys999 >/dev/null 2>&1
assert_eq "$?" "96" "ps terminal: other arguments are refused"
assert_check_fails "refused: A: ps -t ttys999" "ps terminal, other arguments"
columns="stat,pid,ppid,pgid,tpgid"
for arguments in "-o pid= -t /dev/ttys999" "-t ttys999 -wwo $columns" "-t /dev/ -wwo $columns" \
	"-t /dev/ttys999 -wwo $columns,command" "-a -t /dev/ttys999 -wwo $columns"; do
	si_reset
	si_ps terminal
	call A ps $arguments >/dev/null 2>&1
	assert_eq "$?" "96" "ps terminal: refused: ps $arguments"
done
si_reset
si_ps terminal "$DIR/processes"
assert_eq "$(call A ps -o args= -p 4242)" "bash /x/restore.sh" "ps terminal: processes come from the table"

# --- a server started with the folder in PATH: no marker in its jobs ---
si_reset
si_server -S "$SOCKET" -f /dev/null new-session -d -s one 'sleep 311 & sleep 312 </dev/null >/dev/null 2>&1 & exec sleep 313'
"$SI_REAL_tmux" -S "$SOCKET" run-shell "touch '$DIR/from-hook'; echo \$? > '$DIR/code'"
assert_eq "$(cat "$DIR/code")" "0" "server: a job can call a stand-in"
assert_eq "$(si_log -)" "touch $DIR/from-hook" "server: the call is logged without a run name"
check && _ok "server: no nested call" || _ko "server: no nested call ($checked)"
"$SI_REAL_tmux" -S "$SOCKET" new-session -d -s two 'exec cat'
si_hold unused - before '#99'
si_drop unused
assert_eq "$(call A tmux -u -S "$SOCKET" list-sessions -F '#{session_name}')" "one"$'\n'"two" "tmux with -u: passed on"
assert_eq "$(si_log A)" "tmux -S $SOCKET list-sessions -F #{session_name}" "tmux with -u: left out of the log"

pane_pid="$("$SI_REAL_tmux" -S "$SOCKET" display-message -p -t one: '#{pane_pid}')"
terminal="$("$SI_REAL_tmux" -S "$SOCKET" display-message -p -t one: '#{pane_tty}')"
si_ps terminal
on_terminal() { [ "$(call A ps -o pid= -t "${terminal#/dev/}" | wc -l)" -ge 3 ]; }
poll_until 5 on_terminal
found="$(call A ps -o pid= -t "${terminal#/dev/}" | tr -d ' ' | sort)"
expected="$( { echo "$pane_pid"; pgrep -P "$pane_pid"; } | sort)"
assert_eq "$found" "$expected" "ps terminal: the pane's process and both background jobs"
found="$(call A ps -o pid= -t "")"
assert_ne "$?" 0 "ps terminal: without a terminal it fails"
assert_eq "$found" "" "ps terminal: without a terminal it prints no process"
# What a save really asks, so that a change of it shows here, also where ps is blocked. 2
# means that ps gave no answer, 1 that no child of the pane's process is in the foreground.
expected=1
"$SI_REAL_ps" -p $$ >/dev/null 2>&1 || expected=2
for columns in "" args; do
	si_reset
	si_ps terminal
	call A bash -c 'source "$1"; foreground_child "$2" "$3" "$4"' - "$PLUGIN_DIR/scripts/foreground_helpers.sh" "$pane_pid" "$terminal" "$columns" >/dev/null
	assert_eq "$?" "$expected" "ps terminal: the save strategies' question${columns:+ with $columns} gets the answer of the real ps"
	check && _ok "ps terminal: the save strategies' question${columns:+ with $columns} is accepted" || _ko "ps terminal: the save strategies' question${columns:+ with $columns} is accepted ($checked)"
done

# --- the guard ---
si_reset
si_guard "$DIR"
mkdir "$DIR/inner"
refused() { # label command...
	si_reset
	( unset TMUX; call A "${@:2}" ) >/dev/null 2>&1
	assert_eq "$?" "96" "guard: $1"
	assert_check_fails "refused: A: tmux" "guard: $1"
}
refused "neither TMUX nor -S" tmux list-sessions
refused "empty TMUX" env TMUX= tmux list-sessions
refused "TMUX outside the folder" env TMUX=/tmp/elsewhere,1,0 tmux list-sessions
refused "-S outside the folder" tmux -S /tmp/elsewhere list-sessions
refused "-S outside the folder, with TMUX inside" env "TMUX=$SOCKET,1,0" tmux -S /tmp/elsewhere list-sessions
refused "-S with .." tmux -S "$DIR/../elsewhere" list-sessions
refused "-L" env "TMUX=$SOCKET,1,0" tmux -L elsewhere list-sessions
refused "-u and -S outside the folder" tmux -u -S/tmp/elsewhere list-sessions
si_reset
( unset TMUX; call A tmux -f /dev/null -S "$SOCKET" list-sessions ) >/dev/null
assert_eq "$?" "0" "guard: -S inside the folder"
( export TMUX="$SOCKET,1,0"; call A tmux -u list-sessions ) >/dev/null
assert_eq "$?" "0" "guard: TMUX inside the folder"
( unset TMUX; call A tmux -V ) >/dev/null
assert_eq "$?" "0" "guard: the version asks no server"
check && _ok "guard: allowed calls are no fault" || _ko "guard: allowed calls are no fault ($checked)"

# --- the audit of latest snapshots ---
si_reset
mkdir "$DIR/persist" "$DIR/content"
echo pane > "$DIR/content/layout"
tar czf "$DIR/persist/a_20260101T000000.tgz" -C "$DIR/content" ./layout
ln -s a_20260101T000000.tgz "$DIR/persist/a_last"
si_audit "$DIR/persist"
call A mv "$DIR/n" "$DIR/n2"
check && _ok "audit: a complete snapshot is right" || _ko "audit: a complete snapshot is right ($checked)"
call A rm "$DIR/persist/a_20260101T000000.tgz"
assert_check_fails "wrong last snapshot: A: after rm $DIR/persist/a_20260101T000000.tgz: a_last -> a_20260101T000000.tgz" "audit: a missing snapshot"
si_reset
si_audit "$DIR/persist"
echo junk > "$DIR/persist/a_20260101T000000.tgz"
call A touch "$DIR/n2"
check && _ok "audit: only after mv, ln and rm" || _ko "audit: only after mv, ln and rm ($checked)"
call A ln -fs x "$DIR/link"
assert_check_fails "a_last -> a_20260101T000000.tgz" "audit: a damaged snapshot"
si_reset
call A rm "$DIR/persist/a_last"
check && _ok "a reset ends the audit" || _ko "a reset ends the audit ($checked)"

clean_up
finish
