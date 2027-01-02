#!/usr/bin/env bash
# The message after a manual save must be true: a session that was not saved is
# named, and "saved!" is only shown when everything requested was saved.

source "$(dirname "$0")/helpers/test_helpers.sh"

# A stand-in for tmux, found first in $PATH by the plugin's scripts only.
#   - Right before the windows of the session "closing", whose id is in "close", are
#     listed, that session is killed, so its save is dropped.
#   - With "no-list", the sessions can't be listed, or only the first if it is not empty.
#   - The session in "only" is listed as if it were all.
#   - With "slow", the spinner's messages take a while, and "order" gets every message.
#   - With "end-spinner", the spinner that calls it is killed. Only processes of this
#     test find this stand-in, so it can be no other run's spinner.
#   - tmux kills a "#()" job when the client that started it exits, so clients that
#     show a "not saved" or "no session named" message are held.
# A leading -u is not counted. It calls everything by full path, and never another
# stand-in.
new_test_folder BIN_DIR
cat > "$BIN_DIR/tmux" <<STUB
#!/bin/bash
[ -z "\$SI_ACTIVE" ] || { echo "\$*" >> "$BIN_DIR/recursion"; exit 97; }
export SI_ACTIVE=1
call="\$*"
[ "\$1" = -u ] && call="\${call#-u }"
if [ -e "$BIN_DIR/end-spinner" ] && [[ "\$call" == display-message*Saving...* ]]; then
	# asks again for the parent: if it is gone, that is another process
	exec /usr/bin/perl -e 'kill "KILL", \$ARGV[0] if \$ARGV[0] > 1 && getppid() == \$ARGV[0]' "\$PPID"
fi
if [ -e "$BIN_DIR/close" ]; then
	id="\$(<"$BIN_DIR/close")"
	if [[ "\$call" == "list-windows -t closing: -F window"* || "\$call" == "list-windows -t \$id: -F window"* ]]; then
		/bin/rm -f "$BIN_DIR/close"
		"$TEST_TMUX" kill-session -t "\$id:"
	fi
fi
lists_sessions() { [[ "\$call" == list-sessions* && "\$call" != *session_grouped* ]]; }
if [ -e "$BIN_DIR/no-list" ] && lists_sessions; then
	[ ! -s "$BIN_DIR/no-list" ] || "$TEST_TMUX" "\$@" | /usr/bin/head -1
	exit 1
fi
if [ -e "$BIN_DIR/only" ] && lists_sessions; then
	exec "$TEST_TMUX" "\$@" -f "#{==:#{session_name},\$(<"$BIN_DIR/only")}"
fi
if [[ "\$call" == display-message* ]] && [ -e "$BIN_DIR/slow" ]; then
	[[ "\$call" != *Saving...* ]] || /bin/sleep 0.6
	"$TEST_TMUX" "\$@"
	echo "\$*" >> "$BIN_DIR/order"
	exit
fi
if [[ "\$call" == display-message*"not saved"* || "\$call" == display-message*"no session named"* ]]; then
	exec "$TEST_TMUX" "\$@" \; run-shell "sleep 0.5"
fi
exec "$TEST_TMUX" "\$@"
STUB
printf '#!/bin/sh\necho "$1" >> "%s"\n' "$BIN_DIR/log" > "$BIN_DIR/pwned"
chmod +x "$BIN_DIR/tmux" "$BIN_DIR/pwned"
: > "$BIN_DIR/log"

old_path="$PATH"
export PATH="$BIN_DIR:$PATH"
setup
PATH="$old_path"
tmuxp set -g @persist-save-command-strategy pgrep
tmuxp set -g @persist-save-on-exit off
tmuxp set -g message-limit 10000
tmuxp new-session -d -s work
tmuxp new-session -d -s zz
tmuxp new-session -d -s foobar
attach_control_client work

pwned()    { \grep -qx "$1" "$BIN_DIR/log"; }
# Lines the client was shown. Depending on the tmux version they are in the log or
# in the control client's output. The log also has the commands, before expansion.
shown() { { tmuxp show-messages | \grep -v ' command: '; cat "$TEST_PERSIST_DIR"/.ctrl-out.*; } | \grep -F -- "$1"; }
messages() { shown "$1" | wc -l | tr -d ' '; }

job_done() { ! kill -0 "$1" 2>/dev/null; }

# A spinner that is never stopped would hold run-shell, and this test, forever. This
# ends it. If that does not help, it ends the test server.
hung=""
end_spinner() { # condition that shows that save.sh is free...
	hung=1
	: > "$BIN_DIR/end-spinner"
	poll_until 5 "$@" && rm -f "$BIN_DIR/end-spinner" && return
	tmuxp kill-server
}
# Every later save would hang as well.
stop_if_hung() {
	[ -n "$hung" ] || return
	_ko "the rest was not run, because a save hung"
	detach_all_control_clients
	teardown
	# A spinner that still runs needs the stand-in to end.
	[ -e "$BIN_DIR/end-spinner" ] && echo "  Kept: $BIN_DIR" || remove_test_folder "$BIN_DIR"
	finish
	exit 1
}

# Runs save.sh with exactly these arguments and sets $status, $saved (new "saved!"
# messages), $dropped (the new "not saved" message) and $missing (the number of new
# "no session named" messages).
run_save() { # [args...]
	stop_if_hung
	local before="$(messages 'environment saved!')" dropped_before="$(messages 'not saved')"
	local missing_before="$(messages 'no session named')"
	# Through a file: run-shell would expand formats in the arguments.
	{
		printf '%q ' "$PLUGIN_DIR/scripts/save.sh" "$@"
		printf '2> %q\necho $? > %q\n' "$BIN_DIR/stderr" "$BIN_DIR/status"
	} > "$BIN_DIR/run"
	rm -f "$BIN_DIR/status"
	tmuxp run-shell "bash '$BIN_DIR/run'" &
	local job=$!
	if ! poll_until 30 job_done "$job"; then
		end_spinner job_done "$job"
		jobs -rp | \grep -qx "$job" && kill "$job" 2>/dev/null
	fi
	wait "$job" 2>/dev/null
	status="$([ -z "$hung" ] && cat "$BIN_DIR/status" 2>/dev/null || echo "none, save.sh did not finish")"
	saved=$(( $(messages 'environment saved!') - before ))
	missing=$(( $(messages 'no session named') - missing_before ))
	dropped=""
	# Newest first or last, depending on the tmux version: compare by count.
	[ "$(messages 'not saved')" -gt "$dropped_before" ] && dropped="$(shown 'not saved')"
}
assert_saved() { # label
	[ "$saved" -gt 0 ] && _ok "$1: says saved" || _ko "$1: says saved"
	assert_eq "$dropped" "" "$1: names no session"
	assert_eq "$status" "0" "$1: exit code"
}
assert_dropped() { # label name...
	local label="$1" name; shift
	assert_eq "$saved" "0" "$label: does not say saved"
	for name in "$@"; do
		assert_contains "$dropped" "'$name'" "$label: names the session"
	done
	assert_eq "$status" "0" "$label: exit code"
}

assert_missing() { # label name
	assert_eq "$saved" "0" "$1: does not say saved"
	[ "$missing" -gt 0 ] && _ok "$1: shows a message about it" || _ko "$1: shows a message about it"
	# at the end of the message, so that the name is exactly this one
	shown "no session named $2" | sed 's/[[:space:]]*$//' | \grep -q "$(printf '%s' "$2" | sed 's/[][*^$.\]/\\&/g')\$" &&
		_ok "$1: says that there is no session of this name" || _ko "$1: says that there is no session of this name"
	assert_eq "$status" "0" "$1: exit code"
}

# --- saved, and saved again without changes ---
for format in together separate; do
	tmuxp set -g @persist-snapshot-format "$format"
	run_save work
	assert_saved "saved ($format)"
	run_save work
	assert_saved "unchanged ($format)"
done
tmuxp set -gu @persist-snapshot-format
run_save
assert_saved "the client's own session"
run_save all
assert_saved "all"

# --- dropped: a session that does not exist, or that closes during the save ---
run_save missing
assert_missing "missing session" missing
run_save foo
assert_missing "missing session, similar name live" foo
assert_eq "$missing" "1" "missing session, similar name live: one message"
assert_eq "$(ls "$TEST_PERSIST_DIR" | \grep -c '^foo_')" "0" "missing session, similar name live: nothing is stored"
tmuxp new-session -d -P -F '#{session_id}' -s closing > "$BIN_DIR/close"
run_save all
assert_dropped "one of all closes" closing
assert_not_contains "$dropped" "'zz'" "one of all closes: does not name the saved ones"
assert_file "$TEST_PERSIST_DIR/zz_last" "one of all closes: the others are saved"

# --- the snapshot can't be written ---
if [ "$(id -u)" != 0 ]; then
	tmuxp send-keys -t work: "echo CHANGED" Enter
	tmuxp set -g @persist-skip-unchanged off
	mkdir "$TEST_PERSIST_DIR/save"
	chmod 500 "$TEST_PERSIST_DIR"
	run_save work
	chmod 700 "$TEST_PERSIST_DIR"
	tmuxp set -gu @persist-skip-unchanged
	assert_dropped "unwritable folder" work
fi

# --- a snapshot that can't be written or published completely ---
# Stand-ins that fail after doing part of the work. They reach run-shell jobs like tmux.
stand_in() { printf '#!/bin/sh\n%s\n' "$2" > "$BIN_DIR/$1"; chmod +x "$BIN_DIR/$1"; }
tmuxp set -g @persist-skip-unchanged off
next_second() { local now="$(date +%s)"; while [ "$(date +%s)" = "$now" ]; do sleep 0.1; done; }
check_not_published() { # label format command body
	tmuxp set -g @persist-snapshot-format "$2"
	run_save work
	assert_saved "$1: before"
	local before="$(ls -l "$TEST_PERSIST_DIR")"
	next_second
	stand_in "$3" "$4"
	run_save work
	rm -f "$BIN_DIR/$3"
	assert_dropped "$1" work
	assert_eq "$(ls -l "$TEST_PERSIST_DIR")" "$before" "$1: the previous snapshot stays, and nothing else"
	next_second
}
check_not_published "tar fails"                "together" tar 'echo partial > "$2"; exit 1'
check_not_published "tar fails, separate"      "separate" tar 'echo partial > "$2"; exit 1'
check_not_published "the link fails"           "together" ln  'exit 1'
check_not_published "the link fails, separate" "separate" ln  'exit 1'
tmuxp set -gu @persist-snapshot-format
# The last snapshot then has the name that this save would use, and must not pass for it.
stand_in date 'echo 20200101T000000'
run_save work
assert_saved "tar fails in the second of the last save: before"
before="$(cksum "$TEST_PERSIST_DIR"/work_2020*)"
stand_in tar 'echo partial > "$2"; exit 1'
run_save work
rm -f "$BIN_DIR/tar" "$BIN_DIR/date"
assert_dropped "tar fails in the second of the last save" work
assert_eq "$(cksum "$TEST_PERSIST_DIR"/work_2020*)" "$before" "tar fails in the second of the last save: that snapshot stays"

# --- a name that looks like an option ---
tmuxp new-session -d -s -dash
run_save all
assert_saved "name with a dash"
assert_file "$TEST_PERSIST_DIR/-dash_last" "name with a dash: has a last pointer"
tmuxp kill-session -t =-dash

# --- a user hook that exits ends only that session's save ---
for status_of_hook in 0 1 42 43; do
	tmuxp set -g @persist-hook-post-save-layout "f() { \\grep -q \"\$(printf 'window\\tzz\\t')\" \"\$1\" && echo \"\$1\" > '$BIN_DIR/staged' && exit $status_of_hook; }; f"
	before="$(readlink "$TEST_PERSIST_DIR/work_last") $(readlink "$TEST_PERSIST_DIR/zz_last")"
	next_second
	run_save all
	assert_dropped "hook exits with $status_of_hook, all" zz
	assert_eq "$(readlink "$TEST_PERSIST_DIR/zz_last")" "${before#* }" "hook exits with $status_of_hook, all: previous snapshot stays"
	assert_ne "$(readlink "$TEST_PERSIST_DIR/work_last")" "${before% *}" "hook exits with $status_of_hook, all: the others are saved"
	run_save zz
	assert_dropped "hook exits with $status_of_hook, single" zz
	assert_contains "$(cat "$BIN_DIR/staged")" "/.save." "hook exits with $status_of_hook: it ran in the save's work folder"
	assert_eq "$(find "$TEST_PERSIST_DIR" -name '.save.*')" "" "hook exits with $status_of_hook: no work folder is left"
done
tmuxp set -g @persist-hook-post-save-layout 'f() { cat >/dev/null; }; f'
before="$(readlink "$TEST_PERSIST_DIR/work_last") $(readlink "$TEST_PERSIST_DIR/zz_last")"
next_second
run_save all
assert_saved "hook reads its input"
assert_ne "$(readlink "$TEST_PERSIST_DIR/work_last")" "${before% *}" "hook reads its input: the first session is saved"
assert_ne "$(readlink "$TEST_PERSIST_DIR/zz_last")" "${before#* }" "hook reads its input: the last session is saved"
tmuxp set -g @persist-hook-post-save-layout 'f() { : > "$1"; }; f'
before="$(readlink "$TEST_PERSIST_DIR/work_last")"
run_save work
assert_dropped "hook empties the layout" work
assert_eq "$(readlink "$TEST_PERSIST_DIR/work_last")" "$before" "hook empties the layout: previous snapshot stays"
tmuxp set -gu @persist-hook-post-save-layout
tmuxp set -g @persist-hook-post-save-all 'exit 0'
run_save work
assert_saved "post-save-all hook exits"
tmuxp set -gu @persist-hook-post-save-all
tmuxp set -gu @persist-skip-unchanged

# --- the sessions can't be listed ---
: > "$BIN_DIR/no-list"
run_save all
rm -f "$BIN_DIR/no-list"
assert_eq "$saved" "0" "sessions can't be listed: does not say saved"
assert_contains "$dropped" "not saved" "sessions can't be listed: says not saved"
echo first > "$BIN_DIR/no-list"
run_save all
rm -f "$BIN_DIR/no-list"
assert_eq "$saved" "0" "only some sessions can be listed: does not say saved"
assert_contains "$dropped" "not saved" "only some sessions can be listed: says not saved"

# --- the spinner ---
: > "$BIN_DIR/slow"
for i in 1 2 3; do   # a message is almost always, but not certainly, under way at the end
	run_save missing
	assert_contains "$(tail -1 "$BIN_DIR/order")" "no session named missing" "the spinner's last message comes before the result ($i)"
done
rm -f "$BIN_DIR/slow"
stop_if_hung
# TERM may be ignored, and then the spinner ignores it too
printf '%q work; : > %q\n' "$PLUGIN_DIR/scripts/save.sh" "$BIN_DIR/returned" > "$BIN_DIR/run"
tmuxp run-shell -b "trap '' TERM; bash '$BIN_DIR/run'"
returned() { [ -e "$BIN_DIR/returned" ]; }
poll_until 15 returned
returned && _ok "TERM ignored: save.sh returns" || { _ko "TERM ignored: save.sh returns"; end_spinner returned; }

# --- names reach display-message, which expands formats: they are shown as they are ---
poll_payload() { tmuxp display-message -p "#('$BIN_DIR/pwned' $1)" \; run-shell "sleep 0.5" >/dev/null; poll_until 10 pwned "$1"; }
poll_payload control
pwned control && _ok "control: payload runs from a format" || _ko "control: payload runs from a format"
for name in 'a#(pwned job)' 'a##(pwned job)' 'a#{session_id}' '100%H' "it's"; do
	run_save "$name"
	assert_missing "name $name" "$name"
done
poll_payload after   # jobs run in the background: once this one is done, so is the payload
pwned job && _ko "name is not executed (payload ran)" || _ok "name is not executed"

# --- quiet stays quiet ---
run_save quiet missing-quietly
assert_eq "$saved$dropped$missing$status" "000" "quiet: no message, exit code 0"
assert_contains "$(cat "$BIN_DIR/stderr")" "no session named missing-quietly" "quiet: says on stderr that there is no such session"

# --- skipped on request of the user's own setting ---
tmuxp set -g @persist-save-unnamed off
unnamed="$(tmuxp new-session -dP -F '#{session_name}')"
run_save "$unnamed"
assert_dropped "unnamed session, opted out" "$unnamed"
run_save all
assert_saved "all, with an unnamed session opted out"
assert_ne "$(messages "Skipped unnamed: '$unnamed'")" "0" "all, with an unnamed session opted out: names it"
before="$(messages persist)$(messages nnamed)$(messages environment)"
run_save quiet all
run_save quiet "$unnamed"
assert_eq "$(messages persist)$(messages nnamed)$(messages environment)" "$before" "quiet, unnamed session opted out: no message"

# ... and that is all there is: nothing was saved, and no old snapshot is deleted
old="$TEST_PERSIST_DIR/${unnamed}_20200101T000000.tgz"
: > "$old"
ln -fs "${old##*/}" "$TEST_PERSIST_DIR/${unnamed}_last"
touch_days_ago 30 "$old"
run_save all
assert_file "$old" "all, with an unnamed session opted out: its old snapshot stays"
echo "$unnamed" > "$BIN_DIR/only"
run_save all
rm -f "$BIN_DIR/only"
assert_dropped "only unnamed sessions, opted out" "$unnamed"
assert_contains "$dropped" "@persist-save-unnamed is off" "only unnamed sessions, opted out: says why"

assert_no_file "$BIN_DIR/recursion" "the stand-in was never nested"
detach_all_control_clients
teardown
remove_test_folder "$BIN_DIR"
finish
