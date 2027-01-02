#!/usr/bin/env bash
# The state of a session (@persist-session): who may change it, what it means for an
# automatic and for a manual save, and the private work folders.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/stand_ins.sh"
source "$(dirname "$0")/helpers/save_fixture.sh"
fixture_setup
fixture_session alpha
fixture_session beta
assert_fixture_is_saved alpha

# Runs a function of state_helpers.sh, or a few lines of shell, and prints
# "<output>|<exit code>".
state_call() { run call "$WORK/call-state" "$@"; echo "$(run_output call)|$RUN_STATUS"; }
session_id() { tmuxp list-sessions -F '#{session_name} #{session_id}' | awk -v s="$1" '$1 == s { print $2 }'; }

# --- reading and setting ---
new_case
alpha="$(session_id alpha):"
tmuxp new-session -d -s closed 'exec cat'
closed="$(session_id closed):"
assert_eq "$(state_call session_state "$closed")" "|0" "no state: empty"
tmuxp set -g @persist-session "done"
assert_eq "$(state_call session_state "$closed")" "|0" "no state, but a global value: empty"
set_state closed unfinished
assert_eq "$(state_call session_state "$closed")" "unfinished|0" "a state and a global value: the state"
tmuxp set -gu @persist-session
tmuxp kill-session -t closed
set_state alpha unfinished
assert_eq "$(state_call session_state "$alpha")" "unfinished|0" "state by id"
assert_eq "$(state_call session_state alpha:)" "unfinished|0" "state by name"
assert_eq "$(state_call session_state "$closed")" "|1" "state of a closed session"
si_check "reading the state"

new_case alpha beta
set_state beta untouched
assert_set() { # expected-argument new exit state-afterwards label
	assert_eq "$(state_call session_state_set "$alpha" "$1" "$2"); $(state_of alpha)" "|$3; $4" "$5"
}
assert_set "" first 0 first "set: expected unset, and it is"
set_state alpha done
assert_set "" second 1 done "set: expected unset, but it is not"
assert_set done third 0 third "set: as expected"
assert_set done fourth 1 third "set: something else than expected"
assert_eq "$(state_call session_state_set "$closed" "" x)" "|1" "set: closed session"
assert_eq "$(state_of beta)" "untouched" "set: another session keeps its state"
# A restore of another server, whose session has the same id.
of_server() { state_call eval "SERVER_PID=$1; $2 #" "$alpha"; } # pid command, with the session as "$3"
server="$(tmuxp display-message -p '#{pid}')"
assert_eq "$(of_server "$server" 'session_state "$3"')" "third|0" "state, the caller's server"
assert_eq "$(of_server 1 'session_state "$3"')" "|1" "state, another server: the session counts as gone"
assert_eq "$(of_server 1 'session_state_set "$3" third other'); $(state_of alpha)" "|1; third" "set, another server: nothing changes"
assert_eq "$(of_server "$server" 'session_state_set "$3" third fifth'); $(state_of alpha)" "|0; fifth" "set, the caller's server"
set_state alpha ""
before=""
for state in "restoring-123-1700000000" unfinished "done-1700000000" "done"; do
	assert_set "$before" "$state" 0 "$state" "set: from '$before' to '$state'"
	before="$state"
done
# Someone can set a state by hand. As an expected one, its text is not a format.
server="$(tmuxp display-message -p '#{pid}')"
set_state alpha "$server"
assert_set '#{pid}' new 1 "$server" "set: expected a format that gives the state"
set_state alpha '#{pid}'
assert_set '#{pid}' new 1 '#{pid}' "set: expected a format, and it is the state"
command="#(touch '$WORK/command-ran')"
set_state alpha ""
assert_set "$command" new 1 "" "set: expected a command, but there is no state"
set_state alpha "$command"
assert_set "$command" new 1 "$command" "set: expected a command, and it is the state"
# A command of a format runs in the background.
sleep 1
assert_eq "$(ls "$WORK/command-ran" 2>/dev/null)" "" "set: the command did not run"
si_check "setting the state"

# --- simultaneous changes ---
single=0
for round in 1 2 3 4 5 6 7 8 9 10; do
	new_case alpha
	rm -f "$WORK/start" "$WORK"/won.*
	pids=""
	for i in 1 2 3 4 5 6; do
		TMUX="$PLUGIN_TMUX" "$WORK/call-state" eval "
			: > '$WORK/waiting.$i'
			while [ ! -e '$WORK/start' ]; do kill -0 $$ 2>/dev/null || exit; done
			session_state_set '$alpha' '' value-$i && echo value-$i > '$WORK/won.$i'" 2>/dev/null &
		pids="$pids $!"
	done
	for i in 1 2 3 4 5 6; do poll_until 10 test -e "$WORK/waiting.$i"; done
	: > "$WORK/start"
	for pid in $pids; do finish_process "$pid" "one of six processes"; done
	rm -f "$WORK"/waiting.*
	[ "$(cat "$WORK"/won.* 2>/dev/null)" = "$(state_of alpha)" ] && [ -n "$(state_of alpha)" ] && single=$((single + 1))
done
assert_eq "$single" "10" "six processes at once: exactly one wins, in each of 10 rounds"

# The first is held after it looked at the state, and the second runs in full.
new_case alpha
si_hold looked first after 'tmux *@persist-session*'
start_run first "$WORK/call-state" session_state_set "$alpha" "" value-first
winners=""
if held_at looked; then
	run second "$WORK/call-state" session_state_set "$alpha" "" value-second
	[ "$RUN_STATUS" != 0 ] || winners="value-second"
	si_go looked
	finish_run first
	[ "$RUN_STATUS" != 0 ] || winners="value-first$winners"
else
	finish_run first
fi
assert_eq "${winners:-nobody}" "$(state_of alpha)" "a change in the middle of another: exactly one wins"
si_check "a change in the middle of another"

# --- the owner of a restore ---
new_case alpha
start_restore alpha
sleep 60 &
other=$!
printf '%s\n' "$RESTORE_PID bash $WORK/restore.sh alpha" "$other sleep 60" > "$WORK/processes"
owner() { state_call restore_owner_alive "$1"; }
ended="$(ended_process)"
si_ps table "$WORK/processes"
assert_eq "$(owner "restoring-$RESTORE_PID-1000")" "|0" "owner: a running restore"
assert_eq "$(owner "restoring-$other-1000")" "|1" "owner: the number belongs to another program"
assert_eq "$(owner "restoring-$ended-1000")" "|1" "owner: has ended"
assert_eq "$(owner restoring-)" "|0" "owner: no number, can't be checked"
assert_eq "$(owner restoring-x-1)" "|0" "owner: not a number, can't be checked"
si_ps fail
assert_eq "$(owner "restoring-$other-1000")" "|0" "owner: running, but ps does not work"
si_ps real
if ps -p $$ >/dev/null 2>&1; then
	assert_eq "$(owner "restoring-$RESTORE_PID-1000")" "|0" "owner: a running restore, real ps"
	assert_eq "$(owner "restoring-$other-1000")" "|1" "owner: another program, real ps"
else
	echo "  skip - the real ps is blocked here"
fi
si_check "owner"

# --- may an automatic save go ahead? ---
tmuxp new-session -d -s fresh 'exec cat'
created="$(tmuxp list-sessions -F '#{session_name} #{session_created}' | awk '$1 == "fresh" { print $2 }')"
now=$((created + 10000))
may_save() { # exit-code label
	si_clock epoch "$now"
	assert_eq "$(state_call autosave_allowed fresh: fresh)" "|$1" "automatic save, $2"
}
si_reset
printf '0.0\tOWN_fresh_0_0\t\n' > "$WORK/expected/fresh.panes"
printf '0\twin0\n' > "$WORK/expected/fresh.windows"
may_save 0 "no state"
tmuxp set-hook -g session-created "run-shell 'true restore.sh'"
may_save 0 "hook restore due, but no snapshot"
make_snapshot fresh 20200101T000000 text
point_last fresh "$made"
tmuxp set-hook -g session-created "run-shell 'true something-else'"
may_save 0 "another hook"
tmuxp set-hook -g session-created "run-shell 'true restore.sh'"
now=$((created + 59)); may_save 1 "hook restore due, session 59 s old"
now=$((created + 60)); may_save 0 "hook restore due, session 60 s old"
tmuxp set -g @persist-marks 1
now=$((created + 10000)); may_save 1 "hook restore due, old session, marks are used"
tmuxp set -g @persist-marks ""
tmuxp set-hook -g session-created "run-shell true"
with_state() { set_state fresh "$1"; may_save "$2" "state ${3:-$1}"; } # state exit [label]
with_state unfinished 1
with_state "restoring-$RESTORE_PID-$now" 1 "restoring, by a running process"
with_state "restoring-$ended-$now" 1 "restoring, by a process that has ended"
with_state restoring- 1
with_state restoring-x-1 1
with_state "done-$now" 1 "done just now"
with_state "done-$((now - 59))" 1 "done 59 s ago"
with_state "done-$((now - 60))" 0 "done 60 s ago"
with_state "done-$((now + 10))" 0 "done in the future"
with_state done 0
with_state garbage 0
with_state done-abc 0
tmuxp kill-session -t fresh
may_save 1 "session closed"
si_check "automatic save allowed"
end_restore
_kill_job "$other"

# --- work folders ---
new_case
state_call eval 'for kind in save save restore; do
	staging_create $kind || exit 9
	bash -c "echo \"\$PERSIST_STAGING\""
	ls -ld "$PERSIST_STAGING" | cut -c1-10
done' > "$WORK/made-folders"
folders="$(grep '^/' "$WORK/made-folders")"
assert_eq "$(echo "$folders" | sed "s,^$DIR/,,; s/\.[^.]*\$//" | tr '\n' ' ')" ".save .save .restore " "work folders: in the persist dir, named by kind, exported"
assert_eq "$(echo "$folders" | sort -u | wc -l | tr -d ' ')" "3" "work folders: all different"
assert_eq "$(grep -c '^drwx------' "$WORK/made-folders")" "3" "work folders: private"
assert_eq "$(state_call eval 'staging_create save || exit 9
	mkdir "$PERSIST_STAGING/sub"; echo x > "$PERSIST_STAGING/sub/file"; echo x > "$PERSIST_STAGING/.hidden"; echo x > "$PERSIST_STAGING/file"
	staging_empty; [ -d "$PERSIST_STAGING" ] && ls -A "$PERSIST_STAGING"')" "|0" "emptied work folder: there, and empty"
if [ "$(id -u)" = 0 ]; then
	echo "  skip - root can write everywhere"
else
	chmod 500 "$DIR"
	assert_eq "$(state_call staging_create save)" "|1" "work folder that can't be made: fails"
	chmod 700 "$DIR"
fi
si_check "work folders"

# --- automatic saves ---
state_and_files() { echo "$(last_of alpha) $(cat "$DIR/alpha_last.hash") $(state_of alpha) $(session_snapshots alpha)"; }
blocked_save() { # label state
	new_case alpha beta
	set_state beta done
	make_snapshot alpha 20200101T000000 old; point_last alpha "$made"
	make_snapshot beta 20200101T000000 old; point_last beta "$made"
	set_state alpha "$2"
	new_word new
	say alpha:0.0 "$word"
	say beta:0.0 "$word"
	local before="$(state_and_files)"
	run A "$SAVE" quiet all
	assert_eq "$(state_and_files)" "$before" "automatic save, $1: snapshot, hash and state stay, no new file"
	assert_contains "$(last_text beta)" "$word" "automatic save, $1: the other session is saved"
	assert_eq "$RUN_STATUS" "0" "automatic save, $1: exit code"
	assert_not_contains "$(run_errors A)" "alpha" "automatic save, $1: not reported as a failure"
	si_check "automatic save, $1"
}
blocked_save "unfinished" unfinished
start_restore beta
owned="restoring-$RESTORE_PID-$(date +%s)"
blocked_save "being restored" "$owned"
end_restore
blocked_save "just restored" "done-$(date +%s)"
tmuxp set-hook -g session-created "run-shell 'true restore.sh'"
tmuxp set -g @persist-marks 1
blocked_save "hook restore due" ""
new_case alpha
run A "$SAVE" quiet all
assert_last_complete alpha "automatic save, hook restore due, first snapshot: saved, and its own file is not taken for an older one"
si_check "automatic save, hook restore due, first snapshot"
tmuxp set -g @persist-marks ""

new_case
tmuxp new-session -d -s due 'exec cat'
printf '0.0\tOWN_due_0_0\t\n' > "$WORK/expected/due.panes"
printf '0\twin0\n' > "$WORK/expected/due.windows"
make_snapshot due 20200101T000000 old; point_last due "$made"
si_clock epoch "$(($(tmuxp display-message -p -t due: '#{session_created}') + 10))"
tmuxp set -g @persist-session "done"
run A "$SAVE" quiet due
assert_eq "$(last_of due) $(session_snapshots due | tr '\n' ' ')" "due_20200101T000000.tgz due_20200101T000000.tgz " "automatic save, hook restore due, global value: the snapshot stays, no new file"
assert_eq "$(state_of due)" "" "automatic save, hook restore due, global value: the state stays unset"
tmuxp set -gu @persist-session
tmuxp kill-session -t due
si_check "automatic save, hook restore due, global value"
tmuxp set-hook -g session-created "run-shell true"

new_case alpha
run A "$SAVE" quiet alpha
assert_last_complete alpha "automatic save, no state: saved"
assert_eq "$(state_of alpha)" "" "automatic save, no state: the state stays unset"
run A "$SAVE" quiet alpha
assert_eq "$(state_of alpha)" "" "automatic save, no state, nothing changed: the state stays unset"
si_check "automatic save, no state"

# --- an interrupted restore ---
# What the client was shown is in the log or in its output, depending on the version.
shown() { { tmuxp show-messages | grep -v ' command: '; cat "$DIR"/.ctrl-out.* 2>/dev/null; } | grep -F -- "$1"; }
# Restoring again ends the pause only if that restore completes. The save key always does.
INTERRUPTED_TEXT="tmux-persist: restore of 'alpha' interrupted. Autosave paused until fully restored or saved by key."
interrupted_session() {
	new_case alpha
	make_snapshot alpha 20200101T000000 old; point_last alpha "$made"
	interrupted="restoring-$(ended_process)-$(date +%s)"
	set_state alpha "$interrupted"
}
assert_client_is_told() { # label
	new_word new
	say alpha:0.0 "$word"
	run A "$SAVE" quiet all
	local messages="$(run_messages A | grep alpha)"
	assert_eq "$(echo "$messages" | grep interrupted | grep -c paused)" "1" "$1: one message with the name, interrupted and paused"
	assert_contains "$messages" "$INTERRUPTED_TEXT" "$1: the message says what ends the pause"
	assert_contains "$(shown interrupted)" "alpha" "$1: the client was shown it"
	assert_eq "$(state_of alpha)" "unfinished" "$1: the state is unfinished"
	run B "$SAVE" quiet all
	assert_eq "$(run_messages B | grep alpha)" "" "$1: the next save says nothing"
	assert_eq "$(last_of alpha) $(state_of alpha)" "alpha_20200101T000000.tgz unfinished" "$1: the snapshot stays"
	si_check "$1"
}
interrupted_session
si_fail A 'tmux show-messages*' nothing
run A "$SAVE" quiet all
assert_eq "$(state_of alpha)" "$interrupted" "interrupted restore, no client: the state stays"
assert_contains "$(run_errors A | grep alpha)" "interrupted" "interrupted restore, no client: stderr has the text"
assert_contains "$(run_errors A)" "$INTERRUPTED_TEXT" "interrupted restore, no client: it says what ends the pause"
assert_eq "$(last_of alpha)" "alpha_20200101T000000.tgz" "interrupted restore, no client: the snapshot stays"
si_check "interrupted restore, no client"
attach_control_client beta
si_reset
assert_client_is_told "interrupted restore, client attached later"
interrupted_session
assert_client_is_told "interrupted restore"

interrupted_session
si_hold told A after 'tmux display-message *interrupted*'
start_run A "$SAVE" quiet all
if held_at told; then
	start_restore alpha
	owned="$(state_of alpha)"
	si_go told
	finish_run A
	assert_eq "$(state_of alpha)" "$owned" "restored again right after the message: the restore keeps the session"
	assert_eq "$(last_of alpha)" "alpha_20200101T000000.tgz" "restored again right after the message: the snapshot stays"
	end_restore
else
	finish_run A
fi
si_check "restored again right after the message"

# --- manual saves ---
manual_save() { # label state
	new_case alpha
	make_snapshot alpha 20200101T000000 old; point_last alpha "$made"
	set_state alpha "$2"
	new_word new
	say alpha:0.0 "$word"
	run A "$SAVE" alpha
	assert_contains "$(last_text alpha)" "$word" "manual save, $1: saved"
	assert_eq "$(state_of alpha)" "done" "manual save, $1: the state is done"
	set_state alpha "$2"
	local before="$(session_snapshots alpha)"
	run B "$SAVE" alpha
	assert_eq "$(session_snapshots alpha)|$(state_of alpha)" "$before|done" "manual save, $1, nothing changed: no new file, state done"
	si_check "manual save, $1"
}
manual_save "unfinished" unfinished
manual_save "interrupted restore" "restoring-$(ended_process)-$(date +%s)"
manual_save "just restored" "done-$(date +%s)"
tmuxp set-hook -g session-created "run-shell 'true restore.sh'"
tmuxp set -g @persist-marks 1
manual_save "hook restore due" ""
tmuxp set -g @persist-marks ""
tmuxp set-hook -g session-created "run-shell true"

new_case alpha
make_snapshot alpha 20200101T000000 old; point_last alpha "$made"
new_word new
say alpha:0.0 "$word"
start_restore alpha
owned="$(state_of alpha)"
run A "$SAVE" alpha
assert_eq "$(last_of alpha) $(state_of alpha)" "alpha_20200101T000000.tgz $owned" "manual save during a restore: snapshot and state stay"
messages="$(run_messages A)"
assert_contains "$(echo "$messages" | grep alpha)" "restor" "manual save during a restore: the message says why"
assert_not_contains "$messages" "saved!" "manual save during a restore: does not say saved"
si_check "manual save during a restore"
end_restore

set_state alpha ""
plain_run A "$SAVE" quiet alpha
saved="$(last_of alpha)"
start_restore alpha
owned="$(state_of alpha)"
run B "$SAVE" alpha
assert_eq "$(last_of alpha) $(state_of alpha)" "$saved $owned" "manual save during a restore, nothing changed: snapshot and state stay"
assert_not_contains "$(run_messages B)" "saved!" "manual save during a restore, nothing changed: does not say saved"
si_check "manual save during a restore, nothing changed"
end_restore

# --- a session that closes while an automatic save checks its age ---
# Last, because tmux 3.2a can end its server here.
label="a session closes during the check of its age"
tmuxp set-hook -g session-created "run-shell 'true restore.sh'"
tmuxp new-session -d -s aa 'exec cat'
new_case aa alpha beta
set_state alpha "done"
set_state beta "done"
printf '0.0\tOWN_aa_0_0\t\n' > "$WORK/expected/aa.panes"
printf '0\twin0\n' > "$WORK/expected/aa.windows"
make_snapshot aa 20200101T000000 old; point_last aa "$made"
server="$(tmuxp display-message -p '#{pid}')"
printf '"$SI_REAL_tmux" kill-session -t aa: && : > %q\n' "$WORK/closed" > "$WORK/close"
si_act A before 'tmux *@persist-marks*' "$WORK/close" 1
new_word new
say alpha:0.0 "$word"
run A "$SAVE" quiet all
assert_eq "$(ls "$WORK/closed" 2>/dev/null)" "$WORK/closed" "$label: it was closed right before the check"
assert_eq "$(tmuxp display-message -p '#{pid}' 2>&1)" "$server" "$label: the server goes on"
assert_eq "$(tmuxp list-sessions -F '#{session_name}' 2>/dev/null | tr '\n' ' ')" "alpha beta " "$label: the other sessions are still there"
assert_contains "$(last_text alpha)" "$word" "$label: another session is saved"
assert_eq "$(last_of aa) $(session_snapshots aa)" "aa_20200101T000000.tgz aa_20200101T000000.tgz" "$label: its snapshot stays"
si_check "$label"

detach_all_control_clients
fixture_teardown
finish
