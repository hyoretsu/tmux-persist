#!/usr/bin/env bash
# The disk fills up while a save writes down the panes and windows of a session. What was
# written until then must not become the latest snapshot, and the save must say so.

source "$(dirname "$0")/helpers/test_helpers.sh"

new_test_folder BIN_DIR
mkdir "$BIN_DIR/bin" || exit 1

# A limit for the size of a file gives the same as a full disk: the write stops in the
# middle, and every later one fails. Here it is 1024 bytes, for everything the save starts.
# An archive of these layouts is smaller, because their long names repeat one letter.
cat > "$BIN_DIR/limited" <<'STUB'
#!/usr/bin/env bash
trap '' XFSZ
ulimit -f 1 || exit 1
exec "$@"
STUB

# For a disk that is full only for a moment: while the file "full" exists, each echo and
# printf of a script gets a real write error if it writes to a file. So does each that
# writes the text in the file "line". If there is a file "closing" with a number, that is the
# window whose line fails. It closes at that moment, and the one before it is next.
cat > "$BIN_DIR/env" <<ENV
full() {
	[ -e "$BIN_DIR/full" ] || { [ -s "$BIN_DIR/line" ] && [[ "\$*" == *"\$(<"$BIN_DIR/line")"* ]]; } ||
		{ builtin "\$@"; return; }
	( trap '' XFSZ; ulimit -f 0; builtin "\$@" ) 2>/dev/null && return
	: > "$BIN_DIR/hit"
	if [ -s "$BIN_DIR/closing" ]; then
		local window="\$(<"$BIN_DIR/closing")"
		"$TEST_TMUX" ${TEST_SERVER[*]} kill-window -t "closing:\$window"
		builtin echo "\$((window - 1))" > "$BIN_DIR/closing"
		builtin printf 'window\tclosing\t%s\t' "\$((window - 1))" > "$BIN_DIR/line"
	fi
	return 1
}
echo() { full echo "\$@"; }
printf() { full printf "\$@"; }
ENV
# The save asks for the program of each pane in turn. The disk is full from the question
# about the process in "victim" to the one about another process, in the first attempt or
# in every one.
cat > "$BIN_DIR/bin/pgrep" <<STUB
#!/bin/bash
if [ -s "$BIN_DIR/victim" ]; then
	read -r victim times < "$BIN_DIR/victim"
	if [ "\${@: -1}" = "\$victim" ]; then
		: > "$BIN_DIR/full"
	elif [ -e "$BIN_DIR/full" ]; then
		/bin/rm -f "$BIN_DIR/full"
		[ "\$times" = always ] || /bin/rm -f "$BIN_DIR/victim"
	fi
fi
exec "$(type -P pgrep)" "\$@"
STUB
chmod +x "$BIN_DIR/limited" "$BIN_DIR/bin/pgrep"

old_path="$PATH"
export PATH="$BIN_DIR/bin:$PATH"
setup
PATH="$old_path"
tmuxp set -g @persist-save-command-strategy pgrep
tmuxp set -g @persist-capture-pane-contents off
tmuxp set -g automatic-rename off
tmuxp set -g message-limit 10000
attach_control_client _bootstrap

# Every file, link target and content in the persist dir.
state() {
	( cd "$TEST_PERSIST_DIR" && for f in *; do
		echo "$f $(readlink "$f") $([ -f "$f" ] && cksum < "$f")"
	done )
}
layout() { tar xzOf "$TEST_PERSIST_DIR/$1_last" ./layout 2>/dev/null; }
# "<window>:<length of its name>:<has a tmux layout>" for each window, then the panes.
saved_shape() {
	layout "$1" | awk -F'\t' '
		$1 == "window" { printf "%s:%d:%s ", $3, length($4) - 1, ($7 != "" && NF == 8 ? "yes" : "no") }
		$1 == "pane" { panes = panes " " $3 "." $6 (NF == 11 ? "" : "?") }
		END { print "panes" panes }
	'
}
# Snapshot names have a resolution of one second.
next_second() { local now="$(date +%s)"; while [ "$(date +%s)" = "$now" ]; do sleep 0.1; done; }
letters() { printf "%$2s" '' | tr ' ' "$1"; } # letter, number

# Runs a save and sets $said to what it reports: a manual one by a message to the client, a
# quiet one on stderr. Depending on the tmux version, messages are in the log or in the
# control client's output. The log also has the commands, before expansion.
messages() { { tmuxp show-messages | \grep -v ' command: '; cat "$TEST_PERSIST_DIR"/.ctrl-out.*; } | \grep -acF -- "$1"; }
run_save() { # limited|free quiet|manual session
	local arguments="$3" prefix="" saved not_saved
	[ "$1" = free ] || prefix="'$BIN_DIR/limited' "
	[ "$2" = manual ] || arguments="quiet $3"
	next_second
	saved="$(messages 'environment saved')" not_saved="$(messages "not saved: '$3'")"
	# Through a pipe, or the limit would count for this file as well.
	tmuxp run-shell "$prefix'$PLUGIN_DIR/scripts/save.sh' $arguments 2>&1 | cat > '$BIN_DIR/said'"
	said="$(cat "$BIN_DIR/said")"
	[ "$2" = manual ] || return
	said=""
	[ "$(messages 'environment saved')" = "$saved" ] || said="environment saved"
	[ "$(messages "not saved: '$3'")" = "$not_saved" ] || said="$said not saved: '$3'"
}
assert_not_saved() { # state-before session label
	local now="$(state)"
	[ "$1" = "$now" ] && _ok "$3: the previous snapshot stays" ||
		_ko "$3: the previous snapshot stays (the latest has: $(layout "$2" | cut -c 1-60 | tr '\t\n' ' |'))"
	assert_contains "$said" "not saved: '$2'" "$3: the save names the session"
	assert_eq "$(find "$TEST_PERSIST_DIR" -name '.save.*')" "" "$3: no work folder is left"
}

# --- it fills up while the windows are written ---
tmuxp new-session -d -s short -n one
tmuxp new-window -d -t short: -n two
run_save limited quiet short
assert_eq "$(saved_shape short)" "0:3:yes 1:3:yes panes 0.0 1.0" "a layout that still fits is saved completely"
assert_eq "$said" "" "a layout that still fits: the save says nothing"

check_windows() { # label session quiet|manual complete-shape
	local label="$1, $3 save" before
	tmuxp rename-window -t "$2:0" "$(letters b 400)"
	before="$(state)"
	run_save limited "$3" "$2"
	assert_not_saved "$before" "$2" "$label"
	[ "$3" = quiet ] || assert_not_contains "$said" "environment saved" "$label: the save does not say that it is saved"
	run_save free "$3" "$2"
	assert_eq "$(saved_shape "$2")" "$4" "$label: with space again, the next save is complete"
	[ "$3" = quiet ] || assert_contains "$said" "environment saved" "$label: with space again, the save says so"
	tmuxp rename-window -t "$2:0" "$(letters a 400)"
	run_save free quiet "$2"
}
tmuxp new-session -d -s windows -n "$(letters a 400)"
for i in 1 2 3; do tmuxp new-window -d -t windows: -n "$(letters a 400)"; done
run_save free quiet windows
shape="0:400:yes 1:400:yes 2:400:yes 3:400:yes panes 0.0 1.0 2.0 3.0"
assert_eq "$(saved_shape windows)" "$shape" "four windows: saved completely before"
for how in quiet manual; do check_windows "full before the last window" windows "$how" "$shape"; done

# Only the end of the last line is missing, so every pane and window is still listed.
tmuxp new-session -d -s cut -n "$(letters a 1000)"
run_save free quiet cut
before="$(state)"
tmuxp rename-window -t cut:0 "$(letters b 1000)"
run_save limited quiet cut
assert_not_saved "$before" cut "full within the last line"
run_save free quiet cut
assert_eq "$(saved_shape cut)" "0:1000:yes panes 0.0" "full within the last line: with space again, the next save is complete"

# --- it fills up within the line of a grouped session ---
# The line ends in the number of the active window, 12. The name of the original session is
# so long that only ":1" fits, which is a window as well.
original="$(letters o $((1024 - $(printf 'grouped_session\tgroup\t\t:0\t:1' | wc -c))))"
tmuxp new-session -d -s "$original" -n w0
for i in 1 2 3; do tmuxp new-window -d -t "$original:$i" -n "w$i"; done
tmuxp new-window -d -t "$original:12" -n w12
tmuxp new-session -d -s group -t "$original"
tmuxp select-window -t group:0
tmuxp select-window -t group:3
tmuxp select-window -t group:0
run_save free quiet group
line() { layout group | awk -F'\t' '{ print $1, length($3), $4, $5 }'; }
assert_eq "$(line)" "grouped_session ${#original} :3 :0" "a grouped session: saved completely before"
before="$(state)"
tmuxp select-window -t group:12
run_save limited quiet group
assert_not_saved "$before" group "full within the line of a grouped session"
run_save free quiet group
assert_eq "$(line)" "grouped_session ${#original} :0 :12" "full within the line of a grouped session: with space again, the next save is complete"

# --- it is full for a moment, while one of three panes is written ---
tmuxp new-session -d -s panes -n w -x 80 -y 40
for i in 1 2; do tmuxp split-window -d -t panes:0; done
tmuxp set-environment -g BASH_ENV "$BIN_DIR/env"
fill_at_second_pane() { # once|always
	rm -f "$BIN_DIR/hit"
	echo "$(tmuxp display-message -p -t panes:0.1 '#{pane_pid}') $1" > "$BIN_DIR/victim"
}
run_save free quiet panes
assert_eq "$(saved_shape panes)$said" "0:1:yes panes 0.0 0.1 0.2" "three panes: saved completely before"
before="$(state)"
tmuxp rename-window -t panes:0 always
fill_at_second_pane always
run_save free quiet panes
assert_file "$BIN_DIR/hit" "full at the second pane, in every attempt: a write failed as planned"
assert_not_saved "$before" panes "full at the second pane, in every attempt"
tmuxp rename-window -t panes:0 once
fill_at_second_pane once
run_save free quiet panes
assert_file "$BIN_DIR/hit" "full at the second pane, once: a write failed as planned"
assert_eq "$(saved_shape panes)" "0:4:yes panes 0.0 0.1 0.2" "full at the second pane, once: saved completely"
assert_eq "$said" "" "full at the second pane, once: the save says nothing"

# --- the same for the first of two windows: the write of the last one works ---
tmuxp new-window -d -t panes:1 -n last
run_save free quiet panes
assert_eq "$(saved_shape panes)$said" "0:4:yes 1:4:yes panes 0.0 0.1 0.2 1.0" "two windows: saved completely before"
before="$(state)"
tmuxp rename-window -t panes:0 first
rm -f "$BIN_DIR/hit"
printf 'window\tpanes\t0\t' > "$BIN_DIR/line"
run_save free quiet panes
rm -f "$BIN_DIR/line"
assert_file "$BIN_DIR/hit" "full at the first window, in every attempt: a write failed as planned"
assert_not_saved "$before" panes "full at the first window, in every attempt"
run_save free quiet panes
assert_eq "$(saved_shape panes)" "0:5:yes 1:4:yes panes 0.0 0.1 0.2 1.0" "full at the first window: with space again, the next save is complete"

# --- the same for a window that closes right after that, another one in each attempt ---
# Failed calls for a window that is gone don't count, but a line that was not written does:
# the panes of the window are in the layout already.
tmuxp new-session -d -s closing -n w
for i in 1 2 3; do tmuxp new-window -d -t "closing:$i" -n w; done
run_save free quiet closing
assert_eq "$(saved_shape closing)$said" "0:1:yes 1:1:yes 2:1:yes 3:1:yes panes 0.0 1.0 2.0 3.0" "windows that close: saved completely before"
before="$(state)"
echo 2 > "$BIN_DIR/closing"
printf 'window\tclosing\t2\t' > "$BIN_DIR/line"
run_save free quiet closing
rm -f "$BIN_DIR/line" "$BIN_DIR/closing"
assert_eq "$(tmuxp list-windows -t closing -F '#{window_index}')" 3 "windows that close: one in each of the three attempts"
assert_not_saved "$before" closing "full at a window that closes, in every attempt"
run_save free quiet closing
assert_eq "$(saved_shape closing)" "3:1:yes panes 3.0" "full at a window that closes: with space again, the next save is complete"

detach_all_control_clients
teardown
remove_test_folder "$BIN_DIR"
finish
