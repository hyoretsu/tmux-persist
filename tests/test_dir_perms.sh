#!/usr/bin/env bash
# Saved sessions can contain sensitive scrollback, so nothing the plugin writes
# may be readable by group or others, whatever the persist dir's own mode. The
# dir's mode is only changed when the plugin created it or it is a default
# location - never on an existing folder set by the user. (tmux-resurrect#561)

source "$(dirname "$0")/helpers/test_helpers.sh"
umask 022   # inherited by the test server: a permissive, typical default
setup

mode() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }

# Everything inside a dir that group or others can read (symlinks have no mode).
exposed() { find "$1/" -mindepth 1 ! -type l \( -perm -040 -o -perm -004 \); }

# A throwaway HOME, so the default locations are never the user's real ones.
WORK="$(mktemp -d "${TMPDIR:-/tmp}/persist-perms.XXXXXX")"
mkdir "$WORK/home"
tmuxp set-environment -g HOME "$WORK/home"
tmuxp set-environment -gr XDG_DATA_HOME

make_session sec SEC_MARK

# --- default location: private, whether created by the plugin or not --------
tmuxp set -gu @persist-dir
default="$WORK/home/.local/share/tmux/persist"
save sec
assert_file "$default/sec_last" "default dir: snapshot created"
assert_eq "$(mode "$default")" "700" "default dir is created private"
assert_eq "$(exposed "$default")" "" "default dir: snapshot files are private"

default="$WORK/home/.tmux/persist"
mkdir -p "$default"
chmod 0755 "$default"
save sec
assert_file "$default/sec_last" "existing default dir: snapshot created"
assert_eq "$(mode "$default")" "700" "existing default dir is made private"
assert_eq "$(exposed "$default")" "" "existing default dir: snapshot files are private"

# --- custom dir created by the plugin ---------------------------------------
tmuxp set -g @persist-dir "$WORK/new"
save sec
assert_eq "$(mode "$WORK/new")" "700" "custom dir created by the plugin is private"
assert_eq "$(exposed "$WORK/new")" "" "created custom dir: snapshot files are private"

# --- existing custom dir: mode untouched, files still private ---------------
# The hooks run while the staging files exist, and must see the user's umask.
cat > "$WORK/hook.sh" <<'HOOK'
umask >> "$1/umasks"
find "$1/shared/" -mindepth 1 ! -type l \( -perm -040 -o -perm -004 \) >> "$1/exposed"
HOOK
for hook in post-save-layout post-save-all pre-restore-all pre-restore-pane-processes post-restore-all; do
	tmuxp set -g "@persist-hook-$hook" "bash '$WORK/hook.sh' '$WORK'"
done
mkdir "$WORK/shared"
chmod 0755 "$WORK/shared"
tmuxp set -g @persist-dir "$WORK/shared"
save sec
assert_file "$WORK/shared/sec_last" "custom dir: snapshot created"
assert_eq "$(mode "$WORK/shared")" "755" "existing custom dir keeps its mode"
assert_eq "$(exposed "$WORK/shared")" "" "custom dir: snapshot files are private"

tmuxp set -g @persist-snapshot-format separate
make_session sep SEP_MARK
save sep
assert_contains "$(ls "$WORK/shared")" "_pane_contents.tgz" "custom dir: separate-format snapshot created"
assert_eq "$(exposed "$WORK/shared")" "" "custom dir: separate-format files are private"

tmuxp kill-session -t sec
tmuxp new-session -d -s sec
restore sec
assert_contains "$(pane_text sec)" "SEC_MARK" "restore works from a custom dir"
assert_eq "$(sort -u "$WORK/umasks")" "0022" "hooks run with the user's umask"
assert_eq "$(wc -l < "$WORK/umasks" | tr -d ' ')" "7" "every save and restore hook ran"
assert_eq "$(cat "$WORK/exposed")" "" "staging files are private while hooks run"
pane_umask() {
	tmuxp send-keys -t sec 'echo "UMASK=$(umask)"' Enter
	pane_text sec | \grep -q '^UMASK=0*22$'
}
poll_until 10 pane_umask && _ok "restored pane has the user's umask" ||
	_ko "restored pane has the user's umask"

# A restore pauses the automatic saves of its session for a minute.
tmuxp set -t sec: @persist-session "done"

# Snapshots written by an older version are unchanged, so not rewritten.
chmod 0644 "$WORK/shared/sep_"*
save sep
assert_eq "$(exposed "$WORK/shared")" "" "custom dir: older snapshot files are made private"

# --- symlinked custom dir, and the legacy option ----------------------------
mkdir "$WORK/target"
chmod 0755 "$WORK/target"
ln -s "$WORK/target" "$WORK/link"
tmuxp set -g @persist-dir "$WORK/link"
save sec
assert_file "$WORK/target/sec_last" "symlinked dir: snapshot created"
assert_eq "$(mode "$WORK/target")" "755" "symlinked dir's target keeps its mode"
assert_eq "$(exposed "$WORK/target")" "" "symlinked dir: snapshot files are private"

mkdir "$WORK/legacy"
chmod 0755 "$WORK/legacy"
tmuxp set -gu @persist-dir
tmuxp set -g @resurrect-dir "$WORK/legacy"
save sec
assert_file "$WORK/legacy/sec_last" "@resurrect-dir: snapshot created"
assert_eq "$(mode "$WORK/legacy")" "755" "existing @resurrect-dir keeps its mode"
assert_eq "$(exposed "$WORK/legacy")" "" "@resurrect-dir: snapshot files are private"

# --- migration of a tmux-resurrect snapshot ---------------------------------
rm -f "$WORK/legacy/"*
printf 'pane\told\t0\t1\t:*\t0\tbash\t:/tmp\t1\tbash\t:\n' > "$WORK/legacy/tmux_resurrect_20260101T000000.txt"
chmod 0600 "$WORK/legacy/"*
tmuxp run-shell "bash -c 'CURRENT_DIR=\"$PLUGIN_DIR/scripts\"; \
	source \"$PLUGIN_DIR/scripts/variables.sh\"; \
	source \"$PLUGIN_DIR/scripts/helpers.sh\"; migrate_legacy_snapshots'"
assert_file "$WORK/legacy/old_last" "migration: snapshot created"
assert_eq "$(exposed "$WORK/legacy")" "" "migration: files are private"

teardown
rm -rf "$WORK"
finish
