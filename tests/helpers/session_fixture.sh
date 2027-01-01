#!/usr/bin/env bash
#
# Sessions whose snapshots can be told apart by what they contain, and exact checks
# of those snapshots. Sourced after test_helpers.sh.

new_test_folder RUN_DIR

# Runs a script of the plugin with exactly these arguments, and sets $status.
# Through a file, because run-shell would expand formats in the arguments.
run_script() { # script [args...]
	{
		printf '%s\n' "$RUN_SETUP"
		printf '%q ' "$PLUGIN_DIR/scripts/$1" "${@:2}"
		printf '>%q 2>&1\necho $? >%q\n' "$RUN_DIR/output" "$RUN_DIR/status"
	} > "$RUN_DIR/run"
	rm -f "$RUN_DIR/status"
	tmuxp run-shell "bash '$RUN_DIR/run'"
	status="$(cat "$RUN_DIR/status" 2>/dev/null || echo "none, the script did not run")"
}
RUN_SETUP=""   # shell code to run before the script

# Prints a program that shows the marker and then ignores what it is sent. A save
# drops the last line that looks like a prompt, which is why "end" follows.
show_and_wait() { printf "sh -c 'echo %s; echo end; exec cat'" "$1"; }

has_line() { # target line
	tmuxp capture-pane -p -t "$1" 2>/dev/null | sed 's/ *$//' | \grep -qxF -e "$2"
}
# Types a line into a pane that runs show_and_wait, and then "end". Each shows
# twice: typed, and repeated by cat. One after the other, or the two lines alternate
# and a save takes them for prompts.
type_line() { # target line
	local line before
	for line in "$2" end; do
		before="$(count_lines "$1" "$line")"
		# -l, because "end" is also the name of a key
		tmuxp send-keys -t "$1" -l "$line" \; send-keys -t "$1" Enter
		poll_until 10 more_lines "$1" "$line" "$((before + 2))"
	done
}
count_lines() { tmuxp capture-pane -p -t "$1" | sed 's/ *$//' | \grep -cxF -e "$2"; }
more_lines() { [ "$(count_lines "$1" "$2")" -ge "$3" ]; }

# The exact name that tmux reports for an id. Fails if the session is gone.
name_of() { # id
	local line
	while IFS= read -r line; do
		[ "${line%% *}" = "$1" ] && { printf '%s\n' "${line#* }"; return 0; }
	done < <(tmuxp list-sessions -F '#{session_id} #{session_name}')
	return 1
}
id_of() { # exact name
	local line
	while IFS= read -r line; do
		[ "${line#* }" = "$1" ] && { echo "${line%% *}"; return 0; }
	done < <(tmuxp list-sessions -F '#{session_id} #{session_name}')
	return 1
}

# Creates a session with one window "own-<nn>" that shows OWN_<nn>. Sets $id and
# $name, the name tmux gave it. Fails if tmux refuses the name.
new_own() { # name nn [more new-session arguments]
	local nn="$2"
	id="$(tmuxp new-session -d -P -F '#{session_id}' -x 80 -y 24 -n "own-$nn" -s "$1" \
		"${@:3}" "$(show_and_wait "OWN_$nn")" 2>/dev/null)"
	[ -n "$id" ] || return 1
	tmuxp set-window-option -t "$id:0" automatic-rename off > /dev/null
	name="$(name_of "$id")"
}
wait_for_own() { # id nn
	poll_until 10 has_line "$1:" "OWN_$2"
	poll_until 10 has_line "$1:" end
}

# The current session, with a client, and with windows that a wrong target would
# find: number 1, a last window (2), and one that can be given any name.
new_decoy() {
	local window
	decoy="$(tmuxp new-session -d -P -F '#{session_id}' -x 80 -y 24 -n first -s zdecoy "$(show_and_wait DECOY)")"
	for window in 1 2; do
		tmuxp new-window -d -t "$decoy:$window" -n "decoy-$window" "$(show_and_wait DECOY)"
	done
	tmuxp select-window -t "$decoy:2"
	tmuxp select-window -t "$decoy:0"
	for window in 0 1 2; do poll_until 10 has_line "$decoy:$window" end; done
	attach_control_client zdecoy
}
name_decoy_window() { tmuxp rename-window -t "$decoy:1" -- "$1"; }

# detach_all_control_clients ends its own background processes, but the clients stay
# attached. This detaches them through the server first.
detach_clients() {
	local id
	while read -r id; do
		tmuxp detach-client -s "$id:" 2>/dev/null
	done < <(tmuxp list-sessions -F '#{session_id}')
	poll_until 10 no_client || _ko "every client is detached"
	detach_all_control_clients
}
no_client() { [ -z "$(tmuxp list-clients)" ]; }

# Lines a client was shown. Depending on the tmux version they are in the log or in
# the output of the control client. The log also has the commands themselves.
shown() { # text
	{ tmuxp show-messages 2>/dev/null | \grep -v ' command: '; cat "$TEST_PERSIST_DIR"/.ctrl-out.* 2>/dev/null; } |
		\grep -F -- "$1"
}
messages() { shown "$1" | wc -l | tr -d ' '; }

# Every file, link target and content in the persist dir.
state() {
	local f
	( cd "$TEST_PERSIST_DIR" && for f in *; do
		[ -e "$f" ] || [ -L "$f" ] || continue
		echo "$f $(readlink "./$f") $([ -f "$f" ] && cksum < "./$f")"
	done )
}
assert_unchanged() { # state-before label
	local now="$(state)"
	[ "$1" = "$now" ] && _ok "$2" || { _ko "$2"; diff <(echo "$1") <(echo "$now"); }
}
# The same for the files of one session.
state_of() { state | \grep -F "$1_"; } # encoded-name
# Empties the persist dir. The files of control clients start with a dot.
empty_persist_dir() {
	[ -n "$TEST_PERSIST_DIR" ] && [ -d "$TEST_PERSIST_DIR" ] || { echo "no persist dir to empty" >&2; exit 1; }
	rm -f -- "$TEST_PERSIST_DIR"/*
}
# Snapshot names have a resolution of one second.
next_second() { local now="$(date +%s)"; while [ "$(date +%s)" = "$now" ]; do sleep 0.1; done; }

# Names of the files, one line, with the time of a snapshot replaced by "<time>".
files() {
	( cd "$TEST_PERSIST_DIR" && ls ) | LC_ALL=C sed 's/_[0-9]\{8\}T[0-9]\{6\}/_<time>/' |
		LC_ALL=C sort | tr '\n' ' '
}

# Unpacks the latest snapshot of a session into a new folder, $SNAPSHOT.
unpack_last() { # encoded-name
	SNAPSHOT="$(mktemp -d "$RUN_DIR/snapshot.XXXXXX")" && [ -n "$SNAPSHOT" ] || { echo "could not make a folder" >&2; exit 1; }
	tar xzf "$TEST_PERSIST_DIR/$1_last" -C "$SNAPSHOT" 2>/dev/null
}
fields() { # line-type field-list
	\grep "^$1	" "$SNAPSHOT/layout" 2>/dev/null | cut -f "$2"
}
markers() { # of all saved contents, one line
	cat "$SNAPSHOT"/pane_contents/* 2>/dev/null | sed 's/ *$//' | LC_ALL=C \grep -E '^(OWN_|DECOY|NEW)' | sort -u | tr '\n' ' '
}

saved_lines() { cat "$SNAPSHOT"/pane_contents/* 2>/dev/null | sed 's/ *$//' | \grep -cxF -e "$1"; } # line

# The latest snapshot of a session made by new_own holds that session and nothing
# else. The expected file name is given literally.
assert_own_snapshot() { # label name encoded-name nn [markers]
	local label="$1" name="$2" encoded="$3" nn="$4" link
	link="$(readlink "$TEST_PERSIST_DIR/${encoded}_last")"
	unpack_last "$encoded"
	if [ -z "$link" ]; then
		_ko "$label: saved (no ${encoded}_last; files: $(files))"
		return
	fi
	assert_eq "$(echo "$link" | LC_ALL=C sed 's/_[0-9]\{8\}T[0-9]\{6\}\.tgz$//')" "$encoded" "$label: the last link names its own snapshot"
	assert_eq "$(fields pane 2,3,6)" "$name"$'\t0\t0' "$label: its own pane"
	assert_eq "$(fields window 2,3,4,8)" "$name"$'\t0\t:own-'"$nn"$'\toff' "$label: its own window"
	assert_eq "$(ls "$SNAPSHOT/pane_contents" 2>/dev/null)" "pane-$encoded:0.0" "$label: one file of contents"
	assert_eq "$(markers)" "${5:-OWN_$nn }" "$label: its own text"
}
# The persist dir holds the files of these sessions and nothing else.
assert_only_saved() { # label encoded-name...
	local label="$1" encoded
	shift
	assert_eq "$(files)" "$(for encoded in "$@"; do
		printf '%s\n' "${encoded}_<time>.tgz" "${encoded}_last" "${encoded}_last.hash"
	done | LC_ALL=C sort | tr '\n' ' ')" "$label: no other files"
}

# A program that calls a function of the scripts in a shell of its own, with the
# files loaded as the scripts do. It writes "<output>|<exit code>" to $RUN_DIR/result.
write_call_program() {
	cat > "$RUN_DIR/call.sh" <<-EOF2
	CURRENT_DIR="$PLUGIN_DIR/scripts"
	source "\$CURRENT_DIR/target_helpers.sh"
	source "\$CURRENT_DIR/variables.sh"
	source "\$CURRENT_DIR/helpers.sh"
	output="\$("\$@")"
	printf '%s|%s\n' "\$output" "\$?" > "$RUN_DIR/result"
	EOF2
}
