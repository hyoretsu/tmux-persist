#!/usr/bin/env bash
# Loading the plugin again, while sessions are created, after a load that was killed, and
# with the hook of an older version.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/stand_ins.sh"
source "$(dirname "$0")/helpers/save_fixture.sh"
source "$(dirname "$0")/helpers/restore_fixture.sh"

_without_own_hook() { grep -v '^session-created'; }
turned_off_and_reloaded() {
	local label="loaded again" before text
	new_idle plain
	tmuxp set -g @persist-auto-restore on
	load
	before="$(fingerprint)" text="$(hook_text)"
	assert_contains "$text" "restore.sh _hook" "$label: the hook says that it is the hook"
	tmuxp set-hook -g session-created "run-shell \"$RESTORE '_session_id=#{hook_session}' quiet\""
	load again
	assert_eq "$(hook_text)" "$text" "$label: the text of the hook is refreshed"
	assert_eq "$(fingerprint)" "$before" "$label: nothing else changes"

	label="turned off"
	tmuxp set -g @persist-auto-restore off
	load off
	assert_eq "$(hook_text)" "" "$label: the hook is gone"
	assert_eq "$(marks)" "" "$label: the marks are gone"
	assert_eq "$(fingerprint | _without_own_hook)" "$(echo "$before" | _without_own_hook)" "$label: nothing else changes"
	unload_hook
	end_case "$label"
}

created_during_load() {
	local label last
	for label in "first load" "off and on again"; do
		tmuxp set -g @persist-auto-restore on
		if [ "$label" = "off and on again" ]; then
			load on
			tmuxp set -g @persist-auto-restore off
			load off
			tmuxp set -g @persist-auto-restore on
		fi
		label="a session created during the load, $label"
		new_idle young
		lone_snapshot young late
		last="$(last_of late)"
		si_hold loading load before 'tmux *split-window*'
		start_run load "$PLUGIN_DIR/persist.tmux"
		if held_at loading; then
			assert_eq "$(marks)" "" "$label: no marks yet"
			is_hook_installed && _ok "$label: the hook is installed" || _ko "$label: the hook is installed"
			log_hook
			# its own hook is as slow: it goes on only after the load
			si_hold late - before 'tmux *if-shell*@persist-session*'
			tmuxp new-session -d -s late -x 80 -y 24
			si_wait late
			assert_ne "$(state_of late)" "done" "$label: its state does not say that it is done"
			run save "$SAVE" quiet late
			assert_eq "$(last_of late)" "$last" "$label: it is not saved"
			si_go loading
			finish_run load
			assert_ne "$(state_of late)" "done" "$label: nor after the load"
			run save "$SAVE" quiet late
			assert_eq "$(last_of late)" "$last" "$label: it is still not saved"
			si_go late
		fi
		finish_run load
		wait_hooks 1
		assert_started_once "$label" saved_young saved_late
		assert_contains "$(state_of late)" "done-" "$label: it is restored"
		run save "$SAVE" quiet late
		assert_eq "$(last_of late)" "$last" "$label: it is not saved afterwards"
		assert_eq "$(marks)" 1 "$label: the marks are set"
		assert_all_have_states "$label"
		unload_hook
		end_case "$label"
	done
}

# Runs the load in a process group of its own, so that it can be killed as a whole.
start_group() { set -m; start_run "$@"; set +m; } # run command...
kill_group() { # pid of a job of this shell
	jobs -rp | grep -qx "$1" || { _ko "setup: $1 is not a running job"; return; }
	kill -KILL -- "-$1"
}
load_killed() {
	local label="a load is killed"
	new_idle program young
	run_program "$(live_panes program)" live
	note_pane program "$(live_panes program)" "$job"
	lone_snapshot young program
	tmuxp set -g @persist-auto-restore on
	si_hold loading first before 'tmux *split-window*'
	start_group first "$PLUGIN_DIR/persist.tmux"
	if held_at loading; then
		kill_group "$started"
		finish_children first
		assert_ne "$(marks)" 1 "$label: the marks are not set"
	fi
	load
	assert_all_have_states "$label"
	assert_eq "$(marks)" 1 "$label: the marks are set by the next load"
	assert_survives program "$label: a running program still runs"
	assert_started saved_program 0 "$label: nothing is started in its place"
	[ "$(starts_of saved_young)" -le 1 ] && _ok "$label: no program is started twice" || _ko "$label: no program is started twice"
	unload_hook
	end_case "$label"
}

# The scripts are new, but the config was not loaded again.
old_hook() {
	local label="the hook of an older version" last
	tmuxp set-hook -g session-created "run-shell \"$RESTORE '_session_id=#{hook_session}' quiet\""
	log_hook
	lone_snapshot fresh
	tmuxp new-session -d -s fresh -x 80 -y 24
	wait_hooks 1
	assert_started_once "$label" saved_fresh

	new_idle background
	wait_hooks 2
	run_background_job "$pane"
	note_pane background "$pane" "$job"
	lone_snapshot background
	last="$(last_of background)"
	set_state background ""
	run save "$SAVE" quiet background
	assert_eq "$(last_of background)" "$last" "$label: a new session is not saved"
	restore_run old "_session_id=$(id_of background)" quiet
	assert_survives background "$label: a used pane is kept"
	assert_started saved_background 0 "$label: nothing is started in its place"
	set_state background ""
	appear_aged background 60
	run save "$SAVE" quiet background
	assert_ne "$(last_of background)" "$last" "$label: it is saved after a minute"
	unload_hook
	end_case "$label"
}

restore_setup
assert_ps_works
run_cases turned_off_and_reloaded created_during_load load_killed old_hook
restore_teardown
finish
