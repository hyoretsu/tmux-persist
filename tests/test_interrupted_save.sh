#!/usr/bin/env bash
# A save cut short, usually because the tmux server is shutting down, must keep the
# previous snapshots: an incomplete layout never replaces "last" or its hash.

source "$(dirname "$0")/helpers/test_helpers.sh"

# A stand-in for tmux, found first in $PATH by the plugin's scripts only. At the
# first call matching the pattern in "armed" it runs "action"; if that creates
# "dead", this call and all later ones fail like they do without a server.
BIN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/persist-test-bin.XXXXXX")"
REAL_TMUX="$(type -P tmux)"
cat > "$BIN_DIR/tmux" <<STUB
#!/usr/bin/env bash
if [ -e "$BIN_DIR/armed" ]; then
	pattern="\$(cat "$BIN_DIR/armed")"
	if [[ "\$*" == \$pattern ]]; then
		rm -f "$BIN_DIR/armed"
		tmux() { "$REAL_TMUX" "\$@"; }
		source "$BIN_DIR/action"
	fi
fi
if [ -e "$BIN_DIR/dead" ]; then
	echo "no server running" >&2
	exit 1
fi
exec "$REAL_TMUX" "\$@"
STUB
chmod +x "$BIN_DIR/tmux"

arm()   { printf '%s' "$1" > "$BIN_DIR/armed"; printf '%s\n' "$2" > "$BIN_DIR/action"; }
fired() { [ ! -e "$BIN_DIR/armed" ] && _ok "$1: interrupted as planned" || _ko "$1: interrupted as planned"; }
die='touch "'"$BIN_DIR"'/dead"'

old_path="$PATH"
export PATH="$BIN_DIR:$PATH"
setup
PATH="$old_path"
tmuxp set -g @persist-save-command-strategy pgrep
tmuxp set -g automatic-rename off

# Every file, link target and content in the persist dir.
state() {
	( cd "$TEST_PERSIST_DIR" && for f in *; do
		echo "$f $(readlink "$f") $([ -f "$f" ] && cksum < "$f")"
	done )
}
assert_unchanged() { # state-before label
	[ "$1" = "$(state)" ] && _ok "$2" || { _ko "$2"; diff <(echo "$1") <(state); }
}
layout()    { tar xzOf "$TEST_PERSIST_DIR/$1_last" ./layout 2>/dev/null; }
count()     { layout "$1" | \grep -c "^$2"; }
snapshots() { ls "$TEST_PERSIST_DIR" | \grep -c "^$1_.*tgz$"; }
has_text()  { pane_text "$1" | \grep -q "^$2"; }
show()      { tmuxp send-keys -t "$1" "echo $2" Enter; poll_until 10 has_text "$1" "$2"; }
# Snapshot names have a resolution of one second.
next_second() { local now="$(date +%s)"; while [ "$(date +%s)" = "$now" ]; do sleep 0.1; done; }

tmuxp new-session -d -s 2
tmuxp new-session -d -s work -x 100 -y 40
tmuxp split-window -d -t work:
tmuxp new-window -d -t work:
tmuxp new-window -d -t work:2
tmuxp split-window -d -t work:2
tmuxp new-session -d -s work-b -t work
tmuxp new-session -d -s zz
show work: BEFORE
show zz: BEFORE_ZZ
save all
assert_eq "$(count work pane) $(count work window)" "5 3" "first save: every pane and window"
assert_eq "$(count work-b grouped_session)" "1" "first save: grouped session"

# --- the server goes away at different points of "save all" ---
round=0
check_interrupted() { # label pattern action [save-argument]
	local before
	round=$((round + 1))
	show work: "CHANGED_$round"
	show zz: "CHANGED_ZZ_$round"
	before="$(state)"
	next_second
	arm "$2" "$3"
	save "${4:-all}"
	fired "$1"
	assert_unchanged "$before" "$1: nothing in the persist dir changed"
	rm -f "$BIN_DIR/dead"
}
check_interrupted "before the panes"          'list-panes -s -t work* -F pane*'    "$die"
check_interrupted "after some panes"          'list-panes -s -t work* -F pane*'    "tmux \"\$@\" | head -2; $die"
check_interrupted "between panes and windows" 'list-windows -t work* -F window*' "$die"
check_interrupted "after some windows"        'list-windows -t work* -F window*'   "tmux \"\$@\" | head -1; $die"
check_interrupted "in the pane contents"      'capture-pane -epJ * -t work:*'      "$die"
check_interrupted "in the grouped sessions"   'list-windows -t work-b* -F #*'      "$die" work-b

# --- the next save is not mistaken for an unchanged one ---
before="$(snapshots work)"
next_second
save all
assert_eq "$(snapshots work)" "$((before + 1))" "next save writes a snapshot"
assert_eq "$(count work pane) $(count work window)" "5 3" "next save is complete"
next_second
save all
assert_eq "$(snapshots work)" "$((before + 1))" "unchanged save after it writes none"

# --- the session itself closes while it is being saved ---
tmuxp new-session -d -s gone
save gone
before="$(state)"
show gone: CHANGED_GONE
next_second
arm 'list-windows -t gone* -F window*' "tmux kill-session -t gone"
save gone
fired "session closes"
assert_unchanged "$before" "session closes: nothing in the persist dir changed"

# --- fewer panes than before is not an interrupted save ---
tmuxp kill-window -t work:2
next_second
save work
assert_eq "$(count work pane) $(count work window)" "3 2" "closed panes and windows are saved as such"

# --- a pane that closes during the save: saved as it is afterwards ---
next_second
arm 'list-windows -t work* -F window*' "tmux kill-pane -t work:0.1"
save work
fired "pane closes"
assert_eq "$(count work pane) $(count work window)" "2 2" "pane closes: saved without it"

# --- names that mean something else as a target ---
next_second   # "recent" becomes the current session, the one a bare "2" is looked up in
tmuxp new-session -d -s recent
tmuxp new-window -d -t recent:2
save 2
assert_eq "$(count 2 pane) $(count 2 window)" "1 1" "session named like a window: saved with its own panes"
# Old versions reject the dot, others change it to "_".
if dotted="$(tmuxp new-session -d -P -F '#{session_name}' -s a.b 2>/dev/null)"; then
	save all
	assert_eq "$(count "$dotted" pane) $(count "$dotted" window)" "1 1" "session '$dotted' is saved with its pane"
fi

# --- retention: without a server the user's settings read as their defaults ---
tmuxp set -g @persist-delete-backup-after 365
old="$TEST_PERSIST_DIR/zz_20200101T000000.tgz"
: > "$old"
touch_days_ago 30 "$old"
arm 'show-option -gqv @persist-delete-backup-after' "$die"
save zz
fired "pruning"
assert_file "$old" "pruning: no snapshot is deleted without the user's setting"
rm -f "$BIN_DIR/dead"
save zz
assert_file "$old" "pruning: the user's setting keeps the snapshot"
tmuxp set -g @persist-delete-backup-after 7
save zz
assert_no_file "$old" "pruning: old snapshots are still deleted"

teardown
rm -f "$BIN_DIR"/*
rmdir "$BIN_DIR"
finish
