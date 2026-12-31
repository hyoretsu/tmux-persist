#!/usr/bin/env bash
# The message after a manual save must be true: a session that was not saved is
# named, and "saved!" is only shown when everything requested was saved.

source "$(dirname "$0")/helpers/test_helpers.sh"

# A stand-in for tmux, found first in $PATH by the plugin's scripts only.
#   - Right before the windows of the session in "close" are listed, that session is
#     killed, so its save is dropped.
#   - tmux kills a "#()" job when the client that started it exits, so clients that
#     show a "not saved" message are held.
BIN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/persist-test-bin.XXXXXX")"
REAL_TMUX="$(type -P tmux)"
cat > "$BIN_DIR/tmux" <<STUB
#!/usr/bin/env bash
if [ -e "$BIN_DIR/close" ]; then
	name="\$(cat "$BIN_DIR/close")"
	if [[ "\$*" == "list-windows -t \$name: -F window"* ]]; then
		rm -f "$BIN_DIR/close"
		"$REAL_TMUX" kill-session -t "\$name"
	fi
fi
if [[ "\$1" == display-message && "\$*" == *"not saved"* ]]; then
	exec "$REAL_TMUX" "\$@" \; run-shell "sleep 0.5"
fi
exec "$REAL_TMUX" "\$@"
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
attach_control_client work

pwned()    { \grep -qx "$1" "$BIN_DIR/log"; }
# Lines the client was shown. Depending on the tmux version they are in the log or
# in the control client's output. The log also has the commands, before expansion.
shown() { { tmuxp show-messages | \grep -v ' command: '; cat "$TEST_PERSIST_DIR"/.ctrl-out.*; } | \grep -F -- "$1"; }
messages() { shown "$1" | wc -l | tr -d ' '; }

# Runs save.sh with exactly these arguments and sets $status, $saved (new "saved!"
# messages) and $dropped (the new "not saved" message).
run_save() { # [args...]
	local before="$(messages 'environment saved!')" dropped_before="$(messages 'not saved')"
	# Through a file: run-shell would expand formats in the arguments.
	{
		printf '%q ' "$PLUGIN_DIR/scripts/save.sh" "$@"
		printf '\necho $? > %q\n' "$BIN_DIR/status"
	} > "$BIN_DIR/run"
	tmuxp run-shell "bash '$BIN_DIR/run'"
	status="$(cat "$BIN_DIR/status")"
	saved=$(( $(messages 'environment saved!') - before ))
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
assert_dropped "missing session" missing
tmuxp new-session -d -s closing
echo closing > "$BIN_DIR/close"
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

# --- names reach display-message, which expands formats: they are shown as they are ---
poll_payload() { tmuxp display-message -p "#('$BIN_DIR/pwned' $1)" \; run-shell "sleep 0.5" >/dev/null; poll_until 10 pwned "$1"; }
poll_payload control
pwned control && _ok "control: payload runs from a format" || _ko "control: payload runs from a format"
for name in 'a#(pwned job)' 'a##(pwned job)' 'a#{session_id}' '100%H' "it's"; do
	run_save "$name"
	assert_dropped "name $name" "$name"
done
poll_payload after   # jobs run in the background: once this one is done, so is the payload
pwned job && _ko "name is not executed (payload ran)" || _ok "name is not executed"

# --- quiet stays quiet ---
run_save quiet missing-quietly
assert_eq "$saved$dropped$status" "00" "quiet: no message, exit code 0"

# --- skipped on request of the user's own setting ---
tmuxp set -g @persist-save-unnamed off
unnamed="$(tmuxp new-session -dP -F '#{session_name}')"
run_save "$unnamed"
assert_dropped "unnamed session, opted out" "$unnamed"
run_save all
assert_saved "all, with an unnamed session opted out"

detach_all_control_clients
teardown
rm -f "$BIN_DIR"/*
rmdir "$BIN_DIR"
finish
