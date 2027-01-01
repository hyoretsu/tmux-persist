#!/usr/bin/env bash
# An unsupported tmux gets a message, and nothing is saved, restored or deleted.

source "$(dirname "$0")/helpers/test_helpers.sh"

# A stand-in for tmux, found first in $PATH by the plugin's scripts only. Its version
# is the content of "version", and "messages" gets every message.
BIN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/persist-test-bin.XXXXXX")"
REAL_TMUX="$(type -P tmux)"
cat > "$BIN_DIR/tmux" <<STUB
#!/usr/bin/env bash
[ "\$1" != "-V" ] || exec cat "$BIN_DIR/version"
[ "\$1" != "display-message" ] || echo "\$*" >> "$BIN_DIR/messages"
exec "$REAL_TMUX" "\$@"
STUB
chmod +x "$BIN_DIR/tmux"

old_path="$PATH"
export PATH="$BIN_DIR:$PATH"
setup
PATH="$old_path"
tmuxp set -g @persist-save-command-strategy pgrep

supported() { # version
	echo "tmux $1" > "$BIN_DIR/version"
	: > "$BIN_DIR/messages"
	tmuxp run-shell "'$PLUGIN_DIR/scripts/check_tmux_version.sh' 3.2; echo \$? > '$BIN_DIR/status'"
	[ "$(cat "$BIN_DIR/status")" = 0 ]
}
for version in 3.2 3.2a 3.9-rc 3.10 4.0 next-3.8 openbsd-7.6 master; do
	supported "$version" && _ok "$version is supported" || _ko "$version is supported"
	assert_eq "$(cat "$BIN_DIR/messages")" "" "$version: no message"
done
for version in 1.9a 2.9a 3.1c 3.1-rc2 next-3.1; do
	supported "$version" && _ko "$version is not supported" || _ok "$version is not supported"
	assert_contains "$(cat "$BIN_DIR/messages")" "version 3.2 or greater" "$version: the message names the required version"
done

# --- with 3.1c nothing happens, and then, with 3.2, all of it does ---
state() { ls -A "$TEST_PERSIST_DIR"; }
echo "tmux 3.2" > "$BIN_DIR/version"
tmuxp new-session -d -s kept
tmuxp split-window -d -t kept:
save kept
tmuxp kill-session -t kept
tmuxp new-session -d -s kept      # one pane: a restore brings the second one back
: > "$TEST_PERSIST_DIR/kept_20200101T000000.tgz"
touch_days_ago 30 "$TEST_PERSIST_DIR/kept_20200101T000000.tgz"
tmuxp new-session -d -s new
before="$(state)"

echo "tmux 3.1c" > "$BIN_DIR/version"
: > "$BIN_DIR/messages"
load_plugin
assert_contains "$(cat "$BIN_DIR/messages")" "version 3.2 or greater" "loading on 3.1c: message"
assert_eq "$(tmuxp show-hooks -g | \grep -c "$PLUGIN_DIR")" "0" "loading on 3.1c: no hooks"
for script in save restore; do
	assert_contains "$(tmuxp list-keys | \grep "scripts/$script.sh")" "$script.sh" "loading on 3.1c: the $script key is bound"
	: > "$BIN_DIR/messages"
	"$script" all
	assert_contains "$(cat "$BIN_DIR/messages")" "version 3.2 or greater" "$script on 3.1c: message"
done
assert_eq "$(state)" "$before" "3.1c: nothing is saved or deleted"
assert_eq "$(live_pane_count kept)" "1" "3.1c: nothing is restored"

echo "tmux 3.2" > "$BIN_DIR/version"
load_plugin
both_panes() { [ "$(live_pane_count kept)" = 2 ]; }
poll_until 10 both_panes
assert_eq "$(live_pane_count kept)" "2" "3.2: the session is restored"
assert_no_file "$TEST_PERSIST_DIR/kept_20200101T000000.tgz" "3.2: the old snapshot is deleted"
save new
assert_file "$TEST_PERSIST_DIR/new_last" "3.2: a session is saved"

teardown
rm -f "$BIN_DIR"/*
rmdir "$BIN_DIR"
finish
