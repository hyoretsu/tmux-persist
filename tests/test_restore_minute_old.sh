#!/usr/bin/env bash
# A shell that is a minute old stays, and so does a session whose name only begins with
# the name that is restored.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/stand_ins.sh"
source "$(dirname "$0")/helpers/save_fixture.sh"
source "$(dirname "$0")/helpers/restore_fixture.sh"

# --- a session with a longer name ---
longer_name() {
	local request
	for request in foo all; do
		new_idle foobar
		run_program "$pane" live_foobar
		note_pane foobar "$pane" "$job"
		three_pane_snapshot foo saved_foo
		restore_run foo quiet "$request"
		assert_survives foobar "only foobar is live, restore $request: foobar is kept"
		assert_eq "$(live_panes foobar | wc -l | tr -d ' ')" 1 "only foobar is live, restore $request: foobar gets no pane"
		assert_three_panes foo saved_foo "only foobar is live, restore $request"
		end_case "only foobar is live, restore $request"
	done
}

# --- a minute old ---
new_old_panes() {
	new_idle idle unsent busy
	note_pane idle "$(live_panes idle)"
	pane="$(live_panes unsent)"
	tmuxp send-keys -t "$pane" -l "unsent text"
	poll_until 10 _shows_unsent
	note_pane unsent "$pane"
	pane="$(live_panes busy)"
	run_background_job "$pane"
	note_pane busy "$pane" "$job"
	lone_snapshot idle unsent busy
	appear_aged busy 60
}
_shows_unsent() { [[ "$(screen "$pane")" == *"unsent text"* ]]; }
assert_old_panes_survive() { # label
	local session
	for session in idle unsent busy; do
		assert_survives "$session" "$1: the pane is kept ($session)"
		assert_started "saved_$session" 0 "$1: its saved program is not started ($session)"
	done
}
minute_old() {
	local session
	new_old_panes
	restore_side_by_side "quiet @" idle unsent busy
	assert_old_panes_survive "60 s old, by name"
	end_case "60 s old, by name"

	new_old_panes
	restore_run all quiet all
	assert_old_panes_survive "60 s old, all"
	end_case "60 s old, all"

	new_old_panes
	start_client idle
	for session in idle unsent; do
		tmuxp switch-client -t "$session"
		poll_until 10 _client_is_on "$session"
		restore_by_key "60 s old, key ($session)"
	done
	assert_old_panes_survive "60 s old, key"
	end_client
	end_case "60 s old, key"
}

# --- really a minute old, with the real clock. Created first, looked at last. ---
_is_a_minute_old() { [ $(($(date +%s) - $(created_at really_old))) -ge 61 ]; }
really_minute_old() {
	note_pane really_old "$(live_panes really_old)"
	lone_snapshot really_old
	poll_until 70 _is_a_minute_old || _ko "setup: the session is not a minute old"
	restore_run old quiet really_old
	assert_survives really_old "really a minute old: the pane is kept"
	assert_started saved_really_old 0 "really a minute old: its saved program is not started"
	end_case "really a minute old"
}

restore_setup
new_idle really_old
KEPT_SESSION=really_old
assert_ps_works
run_cases longer_name minute_old
KEPT_SESSION=""
run_cases really_minute_old
restore_teardown
finish
