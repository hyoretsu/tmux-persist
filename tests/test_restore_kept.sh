#!/usr/bin/env bash
# A shell that was kept in the place of a saved program: following the printed steps
# brings the program back, with the hooks and the shell snippet of the documentation.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/stand_ins.sh"
source "$(dirname "$0")/helpers/save_fixture.sh"
source "$(dirname "$0")/helpers/restore_fixture.sh"

# The indented block of the docs that defines <function>.
snippet() { # function
	awk -v name="$1" '
		function flush() { if (index(block, name)) printf "%s", block; block = "" }
		/^    / { block = block substr($0, 5) "\n"; next }
		{ flush() }
		END { flush() }' "$PLUGIN_DIR/docs/auto_save_and_restore.md"
}
_is_closed() { [ -z "$(id_of kept)" ]; }
steps_work() {
	local auto label command
	snippet '_persist_save_on_exit() {' > "$WORK/snippet"
	assert_contains "$(cat "$WORK/snippet")" "@persist-save-script-path" "the snippet is found in the docs"
	{ echo PS1=RDY HISTFILE=; cat "$WORK/snippet"; } > "$WORK/rc"
	tmuxp set -g @persist-processes '"~prog->prog *"'
	tmuxp set -g @persist-save-on-exit on
	for auto in on off; do
		label="auto-restore $auto"
		tmuxp set -g default-command "/bin/bash --rcfile $WORK/rc"
		tmuxp set -g @persist-auto-restore "$auto"
		run load "$PLUGIN_DIR/persist.tmux"
		[ "$auto" = off ] || log_hook
		new_idle kept
		[ "$auto" = off ] || wait_hooks 1   # or it could restore the snapshot itself
		lone_snapshot kept
		set_state kept ""
		start_client kept
		appear_aged kept 60
		restore_run kept quiet kept
		si_clock epoch real
		command="$(run_errors kept | grep -o 'tmux kill-session\( -t [^ ,;]*\)\{0,1\}' | head -1)"
		assert_ne "$command" "" "$label: a command is printed"
		type_line "$pane" "$command"
		poll_until 10 _is_closed && _ok "$label: the command closes the session" || _ko "$label: the command closes the session"
		end_client
		tmuxp new-session -d -s kept -x 80 -y 24
		if [ "$auto" = off ]; then
			wait_prompt "$(live_panes kept)"
			start_client kept
			restore_by_key "$label"
			end_client
		fi
		assert_started_once "$label" saved_kept
		assert_contains "$(last_layout kept)" "prog saved_kept" "$label: the snapshot still has the program"
		end_case "$label"
	done
	tmuxp set -g @persist-save-on-exit off
	tmuxp set -g @persist-auto-restore off
	run load "$PLUGIN_DIR/persist.tmux"
	tmuxp set -g @persist-processes prog
}

restore_setup
assert_ps_works
run_cases steps_work
restore_teardown
finish
