#!/usr/bin/env bash
# What the arguments of save.sh and restore.sh mean. After "--" comes a session
# name, whatever it says. Without "--" everything means what it always did, because
# a running server keeps the hooks of the release that installed them.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/session_fixture.sh"

setup
tmuxp set -g @persist-save-on-exit off
tmuxp set -g @persist-save-command-strategy pgrep
tmuxp set -g message-limit 10000

new_own work 10; work="$id"
new_own all 11
new_own quiet 12
new_own -- 13; dashes="$id"
new_own _hook 14
new_own foo 15; foo="$id"
wait_for_own "$foo" 15
for name in work all quiet -- _hook; do poll_until 10 has_line "$(id_of "$name"):" end; done
attach_control_client work

# --- save: only the session named after "--" ---
quoted() { local all; printf -v all ' %q' "$@"; echo "${all# }"; }
check_named_save() { # name nn args...
	local name="$1" nn="$2" label said
	shift 2
	label="save.sh $(quoted "$@")"
	empty_persist_dir
	said="$(messages 'saved!')"
	run_script save.sh "$@"
	[[ " $* " != *" quiet "* ]] || assert_eq "$(messages 'saved!')" "$said" "$label: no message"
	assert_only_saved "$label" "$name"
	assert_own_snapshot "$label" "$name" "$name" "$nn"
	assert_eq "$status" "0" "$label: exit code"
}
check_named_save all   11 quiet -- all
check_named_save all   11 -- all quiet
check_named_save quiet 12 quiet -- quiet
check_named_save --    13 quiet -- --
check_named_save _hook 14 quiet -- _hook

# --- save: the meaning without "--" ---
everything=(-- _bootstrap _hook all foo quiet work)
check_named_save foo 15 foo quiet
empty_persist_dir
run_script save.sh foo all
assert_only_saved "save.sh foo all" "${everything[@]}"
assert_own_snapshot "save.sh foo all" quiet quiet 12
empty_persist_dir
run_script save.sh all quiet
assert_only_saved "save.sh all quiet" "${everything[@]}"
assert_own_snapshot "save.sh all quiet" quiet quiet 12
check_named_save work 10 ""

# --- a missing or empty name: nothing is saved or restored ---
panes() { tmuxp list-panes -a -F '#{session_id} #{session_name} #{pane_id}'; }
RESTORES="$RUN_DIR/restores"
set_counter_hook pre-restore-all "$RESTORES"
check_nothing_done() { # script args...
	local label="$(quoted "$@")" before live named said
	before="$(state)"
	live="$(panes)"
	named="$(messages 'no session named')"
	said="$(messages 'saved')$(messages 'complete!')"
	rm -f "$RESTORES"
	run_script "$@"
	assert_unchanged "$before" "$label: no file changed"
	assert_eq "$(panes)" "$live" "$label: same sessions and panes"
	assert_eq "$(hook_fire_count "$RESTORES")" "0" "$label: no restore started"
	assert_eq "$(messages 'saved')$(messages 'complete!')" "$said" "$label: does not claim success"
	if [[ " $* " == *" quiet "* ]]; then
		assert_eq "$(messages 'no session named')" "$named" "$label: no message"
	else
		assert_ne "$(messages 'no session named')" "$named" "$label: says that there is no such session"
	fi
	assert_eq "$status" "0" "$label: exit code"
}
empty_persist_dir
run_script save.sh all quiet
line=0
change_sessions() { # so that a save would write a new snapshot
	line=$((line + 1))
	type_line "$work:" "CHANGED_$line"
	type_line "$dashes:" "CHANGED_$line"
	next_second
}
change_sessions; check_nothing_done save.sh quiet -- ""
change_sessions; check_nothing_done save.sh quiet --
change_sessions; check_nothing_done save.sh -- ""
change_sessions; check_nothing_done save.sh --
check_nothing_done restore.sh quiet -- ""
check_nothing_done restore.sh quiet --
check_nothing_done restore.sh -- ""
check_nothing_done restore.sh --

# --- restore: only the session named after "--" ---
new_own _deferred_focus_restore 16; wait_for_own "$id" 16
new_own "_session_id=$work" 17; wait_for_own "$id" 17
with_id="$name"
new_own _server_pid=1 18; wait_for_own "$id" 18
check_named_save _server_pid=1 18 quiet -- _server_pid=1
empty_persist_dir
run_script save.sh quiet all
tmuxp set -g @persist-hook-pre-restore-all ""
close_all_but_work() {
	local id name
	while read -r id name; do
		case "$name" in work|_bootstrap) ;; *) tmuxp kill-session -t "$id:" ;; esac
	done < <(tmuxp list-sessions -F '#{session_id} #{session_name}')
}
# A restored session is recognised by its window. Its text can be missing: a restore may
# delete the saved contents before the new pane has read them.
window_names() { tmuxp list-windows -t "$1:" -F '#{window_name}'; } # id
live() { tmuxp list-sessions -F '#{session_name}' | LC_ALL=C sort | tr '\n' ' '; }
check_named_restore() { # name nn args...
	local label="restore.sh $(quoted "${@:3}")" id work_panes said
	close_all_but_work
	assert_file "$TEST_PERSIST_DIR/$1_last" "$label: has a snapshot"
	work_panes="$(tmuxp list-panes -t "$work:" -F '#{pane_id}')"
	# A restore takes the client to its session, and the client ends with that one.
	detach_clients
	attach_control_client work
	assert_ne "$(tmuxp list-clients)" "" "$label: a client is attached"
	said="$(messages 'complete!')"
	run_script restore.sh "${@:3}"
	assert_eq "$(messages 'complete!')" "$said" "$label: no message"
	assert_eq "$(live)" "$(printf '%s\n' _bootstrap work "$1" | LC_ALL=C sort | tr '\n' ' ')" "$label: only this session came back"
	id="$(id_of "$1")"
	assert_eq "$([ -z "$id" ] || window_names "$id")" "own-$2" "$label: from its own snapshot"
	assert_eq "$(tmuxp list-panes -t "$work:" -F '#{pane_id}')" "$work_panes" "$label: another session keeps its pane"
}
check_named_restore all 11 quiet -- all
check_named_restore all 11 -- all quiet
check_named_restore quiet 12 quiet -- quiet
check_named_restore -- 13 quiet -- --
check_named_restore _hook 14 quiet -- _hook
check_named_restore _deferred_focus_restore 16 quiet -- _deferred_focus_restore
check_named_restore "$with_id" 17 quiet -- "$with_id"
check_named_restore _server_pid=1 18 quiet -- _server_pid=1

# --- what a restore tells its hooks ---
REPORT="$RUN_DIR/report"
tmuxp set -g @persist-hook-pre-restore-all \
	"printf '%s,%s,%s\\n' \"\$RESTORE_SESSION\" \"\$RESTORE_SESSION_ID\" \"\$RESTORE_ORIGIN\" >> '$REPORT'"
check_report() { # label expected args... ("<id>" stands for the id of foo)
	local label="$1" expected="$2"
	shift 2
	rm -f "$REPORT"
	run_script restore.sh "${@//<id>/$foo}"
	assert_eq "$(cat "$REPORT" 2>/dev/null)" "${expected//<id>/$foo}" "$label"
}
new_foo() {
	close_all_but_work
	foo="$(tmuxp new-session -d -P -F '#{session_id}' -s foo cat)"
}
server="$(tmuxp display-message -p '#{pid}')"
new_foo; check_report "hook of this release" "foo,<id>,hook" _hook "_server_pid=$server" "_session_id=<id>" quiet
new_foo; check_report "hook without the server" "foo,<id>,hook" _hook "_session_id=<id>" quiet
new_foo; check_report "hook of another server" "" _hook "_server_pid=1" "_session_id=<id>" quiet
new_foo; check_report "hook of an older release" "foo,<id>," "_session_id=<id>" quiet
new_foo; check_report "name" "foo,<id>," foo quiet
new_foo; check_report "name after --" "foo,<id>," -- foo
detach_clients
new_foo
attach_control_client foo
check_report "no argument: the client's session" "foo,<id>," 
detach_clients
close_all_but_work
tmuxp new-session -d -s foobar cat
check_report "name that is not live, next to a similar one" "foo,," foo quiet
tmuxp set -g @persist-hook-pre-restore-all ""
close_all_but_work

# --- hooks installed by the current release, as literal copies: a running server
# keeps the text it was given, whatever the plugin installs now ---
DONE="$RUN_DIR/done"
done_count() { [ "$(hook_fire_count "$DONE")" -ge "$1" ]; }
wait_done() { poll_until 15 done_count "$1" || _ko "hook number $1 has run"; }

set_counter_hook post-restore-all "$DONE"
tmuxp set-hook -g session-created \
	"run-shell \"$PLUGIN_DIR/scripts/restore.sh '_session_id=#{hook_session}' quiet\""
check_created() { # name nn hook-number
	local id
	id="$(tmuxp new-session -d -P -F '#{session_id}' -s "$1")"
	wait_done "$3"
	assert_eq "$(window_names "$id")" "own-$2" "session-created hook: $1 is restored"
}
check_created foo 15 1
check_created all 11 2
assert_eq "$(live)" "_bootstrap all foo work " "session-created hook: no other session came back"
tmuxp set-hook -gu session-created
tmuxp set -g @persist-hook-post-restore-all ""

# A restore pauses the automatic saves of its session for a minute.
for session in all foo work; do tmuxp set -t "$(id_of "$session"):" @persist-session "done"; done

rm -f "$DONE"
set_counter_hook post-save-all "$DONE"
attach_control_client work
empty_persist_dir
tmuxp set-hook -g client-detached "run-shell \"$PLUGIN_DIR/scripts/save.sh quiet all\""
detach_clients
wait_done 1
tmuxp set-hook -gu client-detached
assert_only_saved "client-detached hook" _bootstrap all foo work

rm -f "$DONE"
empty_persist_dir
tmuxp set-hook -g session-closed "run-shell \"$PLUGIN_DIR/scripts/save.sh quiet all\""
tmuxp kill-session -t "$(id_of foo):"
wait_done 1
tmuxp set-hook -gu session-closed
assert_only_saved "session-closed hook" _bootstrap all work

# --- a save or restore that nobody is there to read the message of: still exit code 0,
# or run-shell reports an error ---
tmuxp set -g @persist-hook-post-save-all ""
detach_clients
assert_eq "$(tmuxp list-clients)" "" "no client: nobody is attached"
empty_persist_dir
run_script save.sh work
assert_only_saved "no client, save.sh work" work
assert_eq "$status" "0" "no client, save.sh work: exit code"
run_script save.sh all
assert_only_saved "no client, save.sh all" _bootstrap all work
assert_eq "$status" "0" "no client, save.sh all: exit code"
run_script save.sh missing
assert_eq "$status" "0" "no client, no such session: exit code"
tmuxp set -g @persist-save-unnamed off
unnamed="$(tmuxp new-session -d -P -F '#{session_name}' cat)"
run_script save.sh "$unnamed"
assert_eq "$(state_of "$unnamed")" "" "no client, session not saved: nothing is stored"
assert_eq "$status" "0" "no client, session not saved: exit code"

new_own foo 18; wait_for_own "$id" 18
run_script save.sh quiet foo
tmuxp kill-session -t "$id:"
assert_file "$TEST_PERSIST_DIR/foo_last" "no client, restore.sh foo: has a snapshot"
run_script restore.sh foo
assert_eq "$status" "0" "no client, restore.sh foo: exit code"
assert_no_file "$TEST_PERSIST_DIR/missing_last" "no client, restore.sh missing: has no snapshot"
run_script restore.sh missing
assert_eq "$status" "0" "no client, restore.sh missing: exit code"
run_script restore.sh all
assert_eq "$status" "0" "no client, restore.sh all: exit code"
assert_eq "$(tmuxp list-clients)" "" "no client: still nobody is attached"

teardown
remove_test_folder "$RUN_DIR"
finish
