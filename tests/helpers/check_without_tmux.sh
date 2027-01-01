#!/usr/bin/env bash
# Proves that without_tmux stops before a command could reach the user's own tmux
# server. Every file that uses without_tmux runs this first, and stops if it fails.
#
# Each row is a small test file of its own, with one condition broken. Its command
# only writes the file "ran", so a guard that fails to stop reaches no server.

HELPERS="$(cd "$(dirname "$0")" && pwd)/test_helpers.sh"
source "$HELPERS"

new_test_folder CHECK_DIR

start_row() { # row; the code to run before the call is read from stdin
	row="$CHECK_DIR/$1"
	mkdir "$row" "$row/other"
	printf '#!/bin/sh\necho ran > "%s/ran"\n' "$row" > "$row/command"
	printf '#!/bin/bash\n[ -z "$SI_ACTIVE" ] || exit 97\nexport SI_ACTIVE=1\necho "$*" >> "%s/other.log"\n' "$row" > "$row/other/tmux"
	chmod +x "$row/command" "$row/other/tmux"
	{
		printf 'ROW=%q\n' "$row"
		printf 'source %q\n' "$HELPERS"
		echo 'setup_without_tmux'
		echo 'echo "$WT_DIR" > "$ROW/folder"; echo "$WT_TOKEN" > "$ROW/token"'
		cat
	} > "$row/test.sh"
}
run_row() { # row
	row="$CHECK_DIR/$1"
	"$BASH" "$row/test.sh" > "$row/out" 2>&1
	echo $? > "$row/exit"
}
# The usual end of a row: one call, a later line, and the regular cleanup.
CALL='without_tmux "$ROW/command"
echo reached > "$ROW/reached"
teardown_without_tmux
finish'

load_row() { # row
	row="$CHECK_DIR/$1"
	folder="$(cat "$row/folder" 2>/dev/null)"
	log="$(cat "$folder/log" 2>/dev/null)"
}
remove_row_folder() {
	is_test_folder "$folder" || return   # the row removed it, which its assertions show
	"$TEST_TMUX" -S "$folder/s" kill-server 2>/dev/null
	remove_test_folder "$folder"
}
assert_stopped() { # label reason
	assert_ne "$(cat "$row/exit")" "0" "$1: the test file fails"
	assert_contains "$(cat "$row/out")" "without_tmux stopped: $2" "$1: says why"
	assert_no_file "$row/ran" "$1: the command did not run"
	assert_no_file "$row/reached" "$1: no later line ran"
	assert_file "$folder" "$1: the folder is kept"
}
check_refused() { # row reason logged-calls; the broken condition is read from stdin
	{ cat; echo "$CALL"; } | start_row "$1"
	run_row "$1"
	load_row "$1"
	assert_stopped "$1" "$2"
	assert_eq "$(printf '%s' "$log" | \grep -c '')" "$3" "$1: logged calls of tmux"
	assert_no_file "$row/other.log" "$1: no other tmux was called"
	remove_row_folder
}

# Takes longest, so it runs while the other rows do.
start_row timeout <<'EOF2'
WT_LIMIT=1
trap '[ -e "$WT_DIR/end.1" ] && echo ended > "$ROW/ended"' EXIT
cat > "$ROW/command" <<'EOF3'
#!/bin/sh
( sleep 3; tmux show-option -gqv @persist-test-token > "$0.answer" ) &
EOF3
without_tmux "$ROW/command"
echo reached > "$ROW/reached"
EOF2
run_row timeout &

echo "$CALL" | start_row nothing-broken
run_row nothing-broken
load_row nothing-broken
assert_eq "$(cat "$row/exit")" "0" "nothing broken: the test file passes"
assert_file "$row/ran" "nothing broken: the command ran"
assert_file "$row/reached" "nothing broken: the next line ran"
assert_no_file "$folder" "nothing broken: the folder is deleted"

check_refused other-tmux "tmux is not the stand-in" 0 <<< 'WT_PATH="$ROW/other:$WT_PATH"'
check_refused empty-socket "the socket is not in the test folder" 0 <<< 'WT_SOCKET=""'
check_refused socket-outside "the socket is not in the test folder" 0 <<< 'ln -s "$WT_SOCKET" "$ROW/s"; WT_SOCKET="$ROW/s"'
check_refused no-socket "the socket is not a socket" 0 <<< 'WT_SOCKET="$WT_DIR/log"'
check_refused no-tmux-tmpdir "TMUX_TMPDIR is not in the test folder" 0 <<< 'rmdir "$WT_TMUX_TMPDIR"'
check_refused home-outside "HOME is not in the test folder" 0 <<< 'WT_HOME="$ROW"'
check_refused empty-tokens "no token" 0 <<< 'tmuxp set -g @persist-test-token ""; WT_TOKEN=""'
check_refused other-token "the test server does not have the token" 1 <<< 'tmuxp set -g @persist-test-token other'
check_refused missing-token "the test server does not have the token" 1 <<< 'tmuxp set -g @persist-test-token ""'
check_refused subshell-then-call "no test folder, or an earlier call failed" 0 <<< 'x="$(without_tmux "$ROW/command")"'

start_row subshell-then-finish <<'EOF2'
x="$(without_tmux "$ROW/command")"
finish
EOF2
run_row subshell-then-finish
load_row subshell-then-finish
assert_stopped "subshell, then finish" "an earlier call failed"
assert_eq "$log" "" "subshell, then finish: no call of tmux"
remove_row_folder

start_row child <<'EOF2'
cat > "$ROW/command" <<'EOF3'
#!/bin/sh
( sleep 1; echo ended > "$0.child" ) &
EOF3
without_tmux "$ROW/command"
[ -e "$ROW/command.child" ] && echo reached > "$ROW/reached"
teardown_without_tmux
finish
EOF2
run_row child
load_row child
assert_eq "$(cat "$row/exit")" "0" "child left behind: the test file passes"
assert_file "$row/reached" "child left behind: returned only after the child had ended"

start_row reader-cannot-start <<'EOF2'
WT_LIMIT=1
WT_READER="$ROW/no-such-program"
without_tmux "$ROW/command"
echo reached > "$ROW/reached"
EOF2
run_row reader-cannot-start
load_row reader-cannot-start
assert_ne "$(cat "$row/exit")" "0" "reader cannot start: the test file fails"
assert_contains "$(cat "$row/out")" "without_tmux stopped: timeout" "reader cannot start: reported as a timeout"
assert_no_file "$row/reached" "reader cannot start: no later line ran"
assert_file "$folder" "reader cannot start: the folder is kept"
assert_no_file "$folder/end.1" "reader cannot start: no end marker"
remove_row_folder

start_row nested <<'EOF2'
write_guard_stand_in "$ROW/command" "$WT_DIR/bin/tmux" "$WT_SOCKET" "$WT_LOG"
cat > "$ROW/outer" <<'EOF3'
#!/bin/sh
"${0%/*}/command" list-sessions
echo $? > "$0.exit"
EOF3
chmod +x "$ROW/outer"
without_tmux "$ROW/outer"
echo reached > "$ROW/reached"
EOF2
run_row nested
load_row nested
assert_ne "$(cat "$row/exit")" "0" "stand-in calls a stand-in: the test file fails"
assert_contains "$(cat "$row/out")" "without_tmux stopped: a stand-in called a stand-in" "stand-in calls a stand-in: says why"
assert_eq "$(cat "$row/outer.exit")" "97" "stand-in calls a stand-in: exit code"
assert_eq "$(echo "$log" | \grep -c '^recursion')" "1" "stand-in calls a stand-in: logged once"
assert_no_file "$row/reached" "stand-in calls a stand-in: no later line ran"
remove_row_folder

# The stand-in by itself, with a program behind it that only logs.
row="$CHECK_DIR/stand-in"
mkdir "$row"
printf '#!/bin/sh\necho "$*" >> "%s/behind.log"\n' "$row" > "$row/behind"
chmod +x "$row/behind"
"$TEST_TMUX" -S "$row/s" -f /dev/null new-session -d -s socket
write_guard_stand_in "$row/no-socket" "$row/behind" "" "$row/log"
write_guard_stand_in "$row/tmux" "$row/behind" "$row/s" "$row/log"
: > "$row/log"
assert_refuses() { # label command...
	local label="$1"; shift
	: > "$row/behind.log"
	"$@" > /dev/null 2>&1
	assert_ne "$?" "0" "stand-in, $label: refused"
	assert_eq "$(cat "$row/behind.log")" "" "stand-in, $label: tmux is not called"
}
assert_refuses "no socket written in" "$row/no-socket" list-sessions
assert_refuses "-S ''"        "$row/tmux" -S "" list-sessions
assert_refuses "-2 -L x"      "$row/tmux" -2 -L x list-sessions
assert_refuses "-f file -L x" "$row/tmux" -f file -L x list-sessions
assert_eq "$(\grep -c '^refused' "$row/log")" "4" "stand-in: every refusal is logged"
"$row/tmux" -u capture-pane -S -5
assert_eq "$(cat "$row/behind.log")" "-u -S $row/s capture-pane -S -5" "stand-in: other calls get the test socket"
"$TEST_TMUX" -S "$row/s" kill-server

# The real tmux is looked up while the folder of a stand-in is first in $PATH.
mkdir "$CHECK_DIR/lookup"
printf 'PATH=%q:$PATH\nsource %q\necho reached\n' "$CHECK_DIR/stand-in" "$HELPERS" > "$CHECK_DIR/lookup/test.sh"
assert_eq "$("$BASH" "$CHECK_DIR/lookup/test.sh" 2>/dev/null; echo "exit $?")" "exit 1" "lookup finds a stand-in's folder: the file stops"

# The process of the timeout row goes on without the test file.
answered() { [ -s "$CHECK_DIR/timeout/command.answer" ]; }
wait
load_row timeout
assert_ne "$(cat "$row/exit")" "0" "timeout: the test file fails"
assert_contains "$(cat "$row/out")" "without_tmux stopped: timeout" "timeout: reported"
assert_contains "$(cat "$row/out")" "check that no process from it still runs" "timeout: warns about the folder"
assert_no_file "$row/reached" "timeout: no later line ran"
assert_file "$folder" "timeout: the folder is kept"
assert_no_file "$row/ended" "timeout: no end marker while the child ran"
poll_until 10 answered
assert_eq "$(cat "$row/command.answer")" "$(cat "$row/token")" "timeout: the late call reached the test server"
assert_contains "$(cat "$folder/log")" "call -- show-option" "timeout: the late call went through the stand-in"
timeout_child_ended() { [ -e "$folder/end.1" ]; }
poll_until 10 timeout_child_ended && remove_row_folder || _ko "timeout: the child has ended"

[ "$TESTS_FAILED" -eq 0 ] && remove_test_folder "$CHECK_DIR" || echo "  Kept: $CHECK_DIR"
finish
