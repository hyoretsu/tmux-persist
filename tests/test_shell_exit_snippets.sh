#!/usr/bin/env bash
# The snippets in docs/auto_save_and_restore.md that save from a shell right before
# it exits. They must save the shell's own session, whatever client is attached where.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/session_fixture.sh"

# Writes each indented block of the docs that defines <function> to <file>.
extract() { # function file
	awk -v name="$1" '
		function flush() { if (index(block, name)) printf "%s", block; block = "" }
		/^    / { block = block substr($0, 5) "\n"; next }
		{ flush() }
		END { flush() }' "$PLUGIN_DIR/docs/auto_save_and_restore.md" > "$2"
}
mkdir "$RUN_DIR/zsh"
extract '_persist_save_on_exit() {' "$RUN_DIR/sh"
extract 'zshexit() {' "$RUN_DIR/zsh/.zshrc"
extract 'function __persist_save_on_exit' "$RUN_DIR/fish"
check_text() { # label file
	local text="$(cat "$2")"
	assert_eq "$(\grep -c '@persist-save-script-path' "$2")" "1" "$1 snippet: found in the docs"
	assert_contains "$text" 'quiet -- ' "$1 snippet: the name comes after --"
	assert_contains "$text" '-t "$TMUX_PANE"' "$1 snippet: asks for the shell's own pane"
	assert_contains "$text" '#{session_name}' "$1 snippet: asks for its session"
	assert_not_contains "$text" 'client_session' "$1 snippet: does not depend on a client"
}
check_text sh "$RUN_DIR/sh"
check_text zsh "$RUN_DIR/zsh/.zshrc"
check_text fish "$RUN_DIR/fish"

# The sh snippet of the current release, as a literal copy: people keep it in their
# rc files.
cat > "$RUN_DIR/old" <<'EOF2'
if [ -n "$TMUX" ]; then
  _persist_save_on_exit() {
    script="$(tmux show-option -gqv @persist-save-script-path)"
    [ -n "$script" ] && "$script" quiet "$(tmux display-message -p '#{client_session}')" >/dev/null 2>&1
  }
  trap _persist_save_on_exit EXIT
fi
EOF2

setup
tmuxp set -g @persist-save-on-exit off
tmuxp set -g @persist-save-command-strategy pgrep
tmuxp set -g @persist-save-script-path "$PLUGIN_DIR/scripts/save.sh"
new_own other 80; other="$id"
wait_for_own "$other" 80

closed() { ! name_of "$1" > /dev/null; }
shows_something() { tmuxp capture-pane -p -t "$1:" | \grep -q '[^[:space:]]'; }
# Starts an interactive shell with a snippet in session <name>, leaves it, and expects
# that only this session is saved.
check_exit() { # label session shell-command client-session|none exit|C-d
	local label="$1" name="$2" id
	empty_persist_dir
	id="$(tmuxp new-session -d -P -F '#{session_id}' -x 80 -y 24 -s "$name" "exec $3")"
	[ "$4" = none ] || attach_control_client "$4"
	# What is typed before the prompt is there leaves a blank line. The save then takes all
	# above the last prompt for more prompts, which the numbers prevent as well.
	poll_until 10 shows_something "$id"
	tmuxp send-keys -t "$id:" "seq 1 5; echo OWN_81" Enter
	poll_until 10 has_line "$id:" OWN_81
	if [ "$5" = exit ]; then
		tmuxp send-keys -t "$id:" exit Enter
	else
		tmuxp send-keys -t "$id:" C-d
	fi
	poll_until 15 closed "$id" || _ko "$label: the shell exits"
	assert_only_saved "$label" "$name"
	unpack_last "$name"
	assert_eq "$(fields pane 2,3,6)" "$name	0	0" "$label: its own pane"
	assert_eq "$(markers)" "OWN_81 " "$label: its own text"
	[ "$4" = none ] || detach_clients
}
# Without a history file: bash would cut the one of the person who runs this to 500 lines.
bash_with() { echo "env PS1='> ' HISTFILE= bash --rcfile '$1' -i"; }
check_exit "bash, exit, client elsewhere" all "$(bash_with "$RUN_DIR/sh")" other exit
check_exit "bash, Ctrl-d, no client"      all "$(bash_with "$RUN_DIR/sh")" none C-d
# -d: without the global startup files, which can ask a question
zsh_with="env ZDOTDIR='$RUN_DIR/zsh' HISTFILE= zsh -d -i"
if type -P zsh > /dev/null; then
	check_exit "zsh, exit, client elsewhere" all "$zsh_with" other exit
	check_exit "zsh, Ctrl-d, no client"      all "$zsh_with" none C-d
elif [ -n "$CI" ]; then
	_ko "zsh is installed"
else
	echo "  skip - zsh is not installed"
fi
check_exit "older snippet, its own client" 'my proj' "$(bash_with "$RUN_DIR/old")" 'my proj' exit

detach_clients
teardown
remove_test_folder "$RUN_DIR"
finish
