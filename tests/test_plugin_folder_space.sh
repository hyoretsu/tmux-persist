#!/usr/bin/env bash
# The plugin works from a folder with spaces in its path as from any other: keys, hooks,
# the restore at startup, and the script paths that it offers in options.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/stand_ins.sh"
source "$(dirname "$0")/helpers/save_fixture.sh"
source "$(dirname "$0")/helpers/restore_fixture.sh"
source "$(dirname "$0")/helpers/startup_fixture.sh"

SOURCE_DIR="$PLUGIN_DIR"
export SI_CAP=5000   # all keys and hooks of a server count as one run
startup_setup

install_plugin() { # folder
	PLUGIN_DIR="$WORK/$1"
	mkdir -p "$PLUGIN_DIR" || stop_file "cannot make $PLUGIN_DIR"
	cp -R "$SOURCE_DIR/persist.tmux" "$SOURCE_DIR/scripts" "$SOURCE_DIR/strategies" \
		"$SOURCE_DIR/save_command_strategies" "$PLUGIN_DIR" || stop_file "cannot copy the plugin"
	SAVE="$PLUGIN_DIR/scripts/save.sh"
	RESTORE="$PLUGIN_DIR/scripts/restore.sh"
}
# A server whose config loads the plugin. The hooks are off unless a line turns them on.
new_plugin_server() { # [config line...]
	end_client
	end_server
	remove_case_files
	start_with_plugin "$@"
	[ -n "$(tmuxp show-option -gqv @persist-save-script-path)" ] || _ko "setup: the plugin is loaded"
}
attach_client() { # session
	outer -f /dev/null new-session -d -s outer -x 100 -y 25 "TMUX= exec '$(type -P tmux)' ${TEST_SERVER[*]} attach-session -t '$1'"
	poll_until 10 _client_is_on "$1" || _ko "setup: no client on $1"
}
client_shows() { outer capture-pane -p -t outer | grep -qF -- "$1"; }
press() { outer send-keys -t outer C-b "$1"; }
assert_no_error_shown() { # label
	assert_eq "$(tmuxp list-panes -a -F '#{pane_in_mode}' | sort -u)" 0 "$1: tmux shows no error"
}
text_is_saved() { last_text "$1" | grep -qx "$2"; } # session text
assert_saves_text() { # session text label
	poll_until 10 text_is_saved "$1" "$2"
	assert_contains "$(last_text "$1")" "$2" "$3"
}
new_text() { # session; sets $word
	new_word "$1"
	tmuxp send-keys -t "$1:0.0" "echo $word" Enter
	poll_until 10 _shows "$1:0.0" "$word" || _ko "setup: $1 does not show $word"
}

keys() {
	local label="$1, the keys" text
	new_plugin_server
	new_idle work
	tmuxp split-window -d -t work:0
	wait_prompt "$(live_panes work | tail -1)"
	run_program "$(live_panes work | tail -1)" "$2_key"
	new_text work
	text="$word"
	tmuxp set -g @persist-hook-post-save-layout "sleep 1; :"   # or the spinner is too short to be seen
	attach_client work
	press C-s
	poll_until 10 client_shows "Saving..." && _ok "$label: the client sees that it saves" || _ko "$label: the client sees that it saves"
	poll_until 10 client_shows "environment saved" && _ok "$label: the client sees that it is saved" || _ko "$label: the client sees that it is saved"
	assert_no_error_shown "$label, save"
	assert_saves_text work "$text" "$label: the text is saved"
	assert_contains "$(last_layout work)" "prog $2_key" "$label: the program is saved"
	end_client

	# From a snapshot made by hand, so that it does not depend on the save.
	tmuxp kill-session -t work
	three_pane_snapshot work "$2_restored"
	new_idle work
	attach_client work
	press C-r
	assert_three_panes work "$2_restored" "$label: restored"
	assert_no_error_shown "$label, restore"
	end_client
	end_startup_case "$label"
}

command_line() {
	local label="$1, from a command line"
	new_plugin_server
	new_idle work
	new_text work
	run save "$SAVE" work
	assert_saves_text work "$word" "$label: the text is saved"
	assert_contains "$(run_messages save)" "environment saved" "$label: the save says so"
	assert_eq "$(run_output save)$(run_errors save)" "" "$label: the save prints nothing else"
	lone_snapshot "$2_by_name"
	restore_run all all
	assert_started_once "$label, all" "saved_$2_by_name"
	assert_eq "$(run_output all)$(run_errors all)" "" "$label: the restore prints nothing else"
	end_startup_case "$label"
}

new_session_hook() {
	local label="$1, a new session"
	new_plugin_server "set -g @persist-auto-restore on"
	three_pane_snapshot saved "$2_hook"
	tmuxp new-session -d -s saved -x 80 -y 24
	assert_three_panes saved "$2_hook" "$label: restored"
	assert_no_error_shown "$label"
	end_startup_case "$label"
}

exit_hooks() {
	local label="$1, a client detaches" first
	new_plugin_server "set -g @persist-save-on-exit on"
	new_idle one two
	new_text one
	first="$word"
	new_text two
	attach_client one
	outer kill-server
	assert_saves_text one "$first" "$label: its session is saved"
	assert_saves_text two "$word" "$label: the other session is saved"
	label="$1, a session closes"
	new_text one
	next_second
	tmuxp kill-session -t two
	assert_saves_text one "$word" "$label: the other session is saved"
	assert_no_error_shown "$label"
	end_startup_case "$label"
}

# tmux-continuum and the snippets in docs/auto_save_and_restore.md run the value of an option
# as the name of a program: "$value" quiet. So it must be the plain path.
paths_in_options() {
	local label="$1, the paths in options" value
	new_plugin_server
	new_idle work
	new_text work
	value="$(tmuxp show-option -gqv @persist-save-script-path)"
	run snippet "$value" quiet -- work
	assert_saves_text work "$word" "$label: the one for saving"
	new_text work
	next_second
	value="$(tmuxp show-option -gqv @resurrect-save-script-path)"
	run continuum "$value" quiet
	assert_saves_text work "$word" "$label: the one for saving by tmux-continuum"
	lone_snapshot "$2_path" "$2_continuum"
	value="$(tmuxp show-option -gqv @persist-restore-script-path)"
	run path "$value" quiet -- "$2_path"
	assert_started_once "$label: the one for restoring" "saved_$2_path"
	value="$(tmuxp show-option -gqv @resurrect-restore-script-path)"
	run boot "$value"
	assert_started_once "$label: the one for restoring by tmux-continuum" "saved_$2_continuum"
	end_startup_case "$label"
}

at_startup() {
	local label="$1, at the start of the server"
	end_client
	end_server
	remove_case_files
	lone_snapshot "$2_start"
	start_with_plugin "set -g $OPTION on"
	assert_eq "$(marker)" "done" "$label: the restore was started"
	assert_restored "$label" "$2_start"
	assert_no_error_shown "$label"
	end_startup_case "$label"
}

check_folder() { # label id folder
	local case
	install_plugin "$3"
	for case in ${ONLY:-keys command_line new_session_hook exit_hooks paths_in_options at_startup}; do
		"$case" "$1" "$2"
	done
}
check_folder "a plain folder" plain "plugins/tmux-persist"
check_folder "a folder with spaces" spaces "my  plugins/tmux persist"

restore_teardown
finish
