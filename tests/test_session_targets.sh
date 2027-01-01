#!/usr/bin/env bash
# A save stores the session it was asked for and no other: whatever the name looks
# like, and also when the session is closed, replaced or renamed during the save.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/session_fixture.sh"
source "$(dirname "$0")/helpers/stand_ins.sh"

si_setup "$RUN_DIR/stand-ins"
setup
tmuxp set -g @persist-save-on-exit off
tmuxp set -g @persist-save-command-strategy pgrep
new_decoy
new_own foobar 99; foobar="$id"
wait_for_own "$foobar" 99

encoded_name() { [ "$1" = %pc ] && echo %25pc || printf '%s\n' "$1"; }

# Creates a session per name, numbered from $2, and sets $names and $ids.
new_batch() { # first-number names...
	local nn="$1" wanted
	shift
	first="$nn" names=() ids=()
	for wanted in "$@"; do
		if new_own "$wanted" "$nn"; then
			case "$wanted:$name" in
				"$wanted:$wanted"|a.b:a_b|a:b:a_b|'$x:\$x'|'back\slash:back\\slash') ;;
				*) _ko "tmux keeps the name $wanted (got $name)" ;;
			esac
		else
			_ko "session $wanted is created"
		fi
		names+=("$name") ids+=("$id")
		nn=$((nn + 1))
	done
	for nn in "${!ids[@]}"; do wait_for_own "${ids[$nn]}" $((first + nn)); done
}
close_batch() {
	local id
	for id in "${ids[@]}"; do tmuxp kill-session -t "$id:"; done
}

# --- one session at a time. The current session has a window with the same name or
# number, or one that the name is the beginning of ---
save_each() { # first-number names...
	local i name encoded
	new_batch "$@"
	for i in "${!names[@]}"; do
		name="${names[$i]}"
		encoded="$(encoded_name "$name")"
		[ "$name" = edit ] && name_decoy_window editor || name_decoy_window "$name"
		empty_persist_dir
		run_script save.sh quiet "$name"
		assert_only_saved "save $name" "$encoded"
		assert_own_snapshot "save $name" "$name" "$encoded" $((first + i))
	done
	close_batch
}
save_each 10 1 edit foo '$x' =x
save_each 20 -x -n 'back\slash' %pc a:b

# --- all at once ---
new_batch 30 a.b +1 'my proj' '{last}' @at '$x' -n 'back\slash'
name_decoy_window '{last}'
empty_persist_dir
run_script save.sh quiet all
for i in "${!names[@]}"; do
	assert_own_snapshot "save all, ${names[$i]}" "${names[$i]}" "${names[$i]}" $((30 + i))
done
assert_only_saved "save all" "${names[@]}" foobar zdecoy _bootstrap
close_batch

# --- the same for a group: windows are stored once, under the first session ---
new_own 'back\slash' 40; original="$id" original_name="$name"
for window in 1 2; do tmuxp new-window -d -t "$original:$window" -n "own-4$window" "$(show_and_wait "OWN_4$window")"; done
member="$(tmuxp new-session -d -P -F '#{session_id}' -s =g -t "$original")"
for window in 1 0; do tmuxp select-window -t "$original:$window"; done
for window in 2 1; do tmuxp select-window -t "$member:$window"; done
for window in 0 1 2; do poll_until 10 has_line "$original:$window" end; done
empty_persist_dir
run_script save.sh quiet all
unpack_last =g
assert_eq "$(cat "$SNAPSHOT/layout" 2>/dev/null)" "grouped_session	=g	$original_name	:2	:1" "group member: its group and its own windows"
assert_eq "$(ls "$SNAPSHOT/pane_contents" 2>/dev/null)" "" "group member: no contents"
unpack_last "$original_name"
assert_eq "$(fields pane 2,3,6)" "$original_name	0	0
$original_name	1	0
$original_name	2	0" "first session of the group: all panes"
assert_eq "$(markers)" "OWN_40 OWN_41 OWN_42 " "first session of the group: all texts"
tmuxp kill-session -t "$member:"
tmuxp kill-session -t "$original:"

# --- no argument: the session of the client ---
new_own '$x' 50; wait_for_own "$id" 50
detach_clients
attach_control_client "$id:"
assert_eq "$(tmuxp list-clients -F '#{session_id}')" "$id" "no argument: a client is attached"
empty_persist_dir
run_script save.sh
assert_only_saved "no argument" "$name"
assert_own_snapshot "no argument" "$name" "$name" 50
detach_clients
tmuxp kill-session -t "$id:"
attach_control_client "$decoy:"

# --- a name that no session has any more changes no file, old snapshots included ---
new_own foo 51; wait_for_own "$id" 51
empty_persist_dir
run_script save.sh quiet foo
run_script save.sh quiet foobar
assert_only_saved "before foo closes" foo foobar
tmuxp kill-session -t "$id:"
expired="$TEST_PERSIST_DIR/foobar_20200101T000000.tgz"
cp "$TEST_PERSIST_DIR/foobar_last" "$expired"
touch_days_ago 30 "$expired"
before="$(state)"
run_script save.sh quiet foo
assert_unchanged "$before" "closed session, similar name live: no file changed"
run_script save.sh quiet foobar
assert_no_file "$expired" "closed session, similar name live: a save that stores something does prune"

# --- what a save tells its hooks ---
REPORT="$RUN_DIR/report"
new_own foo 52; foo="$id"
tmuxp set -g @persist-hook-post-save-layout \
	"report() { printf '%s %s\\n' \"\$SAVE_TARGET\" \"\$(head -1 \"\$1\" | cut -f 2)\" >> '$REPORT'; }; report"
run_script save.sh quiet foo
assert_eq "$(cat "$REPORT")" "$foo: foo" "target of a named save"
rm -f "$REPORT"
run_script save.sh quiet all
assert_eq "$(sort "$REPORT")" "$(tmuxp list-sessions -F '#{session_id}: #{session_name}' | sort)" "targets of a save of all sessions"
tmuxp set -g @persist-hook-post-save-layout ""
tmuxp kill-session -t "$foo:"

# --- changes during a save. It is held at its first call like <pattern>, the change
# is made, and it goes on. With hold_second=yes it is held at the second such call ---
PANES='tmux list-panes *-F pane*'
WINDOWS='tmux list-windows *-F window*'
CONTENTS='tmux capture-pane -epJ*'
LIVE_PANES='tmux list-panes *#{window_index}*'   # before each staging and after it
hold_second=""
during_save() { # label pattern change save-arguments...
	local label="$1" pattern="$2" change="$3" gate=change reached save
	shift 3
	si_hold change save before "$pattern"
	printf -v RUN_SETUP 'umask 027; export PATH=%q:$PATH SI_RUN=save' "$SI_DIR/bin"
	run_script save.sh "$@" &
	save=$!
	RUN_SETUP=""
	si_wait change && reached=yes || reached=""
	if [ -n "$reached" ] && [ -n "$hold_second" ]; then
		gate=second
		si_next change second save before "$pattern" || reached=""
	fi
	[ -z "$reached" ] || "$change"
	si_go "$gate"
	wait "$save"
	si_check "$label"
	si_reset
}

tmuxp rename-window -t "$foobar:0" own-60
empty_persist_dir
new_foo() { new_own foo 60; foo="$id"; wait_for_own "$foo" 60; }
close_foo() { tmuxp kill-session -t "$foo:"; }
round=0
check_closed() { # label pattern change
	local before
	new_foo
	run_script save.sh quiet foo
	round=$((round + 1))
	type_line "$foo:" "CHANGED_$round"
	before="$(state)"
	assert_contains "$before" "foo_last" "$1: has a snapshot"
	next_second
	during_save "$1" "$2" "$3" quiet foo
	assert_unchanged "$before" "$1: no file changed"
}
check_closed "closed before the panes are listed" "$PANES" close_foo
check_closed "closed before the windows are listed" "$WINDOWS" close_foo
check_closed "closed before the contents are read" "$CONTENTS" close_foo
replace_foo() {
	close_foo
	foo="$(tmuxp new-session -d -P -F '#{session_id}' -x 80 -y 24 -n own-60 -s foo "$(show_and_wait NEW)")"
	wait_for_new "$foo"
}
wait_for_new() { poll_until 10 has_line "$1:" end; }
check_closed "replaced by a new session of the same name" "$CONTENTS" replace_foo
close_foo

# --- renamed during the save: stored under the new name, and only there ---
new_work() {
	empty_persist_dir
	new_own work 70; work="$id"
	wait_for_own "$work" 70
	run_script save.sh quiet all
	type_line "$work:" MORE
	before="$(state_of work)"
	assert_contains "$before" "work_last" "$1: has a snapshot"
	next_second
}
rename_work() { tmuxp rename-session -t "$work:" renamed; }
assert_renamed() { # label
	assert_own_snapshot "$1" renamed renamed 70
	assert_eq "$(saved_lines MORE)" "2" "$1: with the new text"
	assert_eq "$(files | tr ' ' '\n' | \grep -c '^renamed_<time>')" "1" "$1: one snapshot"
	assert_eq "$(state_of work)" "$before" "$1: the files of the old name stay"
}
label="renamed before the contents are read"
new_work "$label"
cat > "$RUN_DIR/hook.sh" <<'HOOK'
echo "$(umask) $(grep '^pane' "$2" | cut -f 2 | sort -u)" >> "$1"
HOOK
tmuxp set -g @persist-hook-post-save-layout "bash '$RUN_DIR/hook.sh' '$RUN_DIR/hook.log'"
during_save "$label" "$CONTENTS" rename_work quiet work
tmuxp set -g @persist-hook-post-save-layout ""
assert_renamed "$label"
assert_eq "$(cat "$RUN_DIR/hook.log")" "0027 renamed" "$label: the hook of the second attempt runs with the user's umask"
tmuxp kill-session -t "$work:"

label="renamed during a save of all, before its turn"
new_work "$label"
assert_ne "$(tmuxp list-sessions -F '#{session_id}' | head -1)" "$work" "$label: another session comes first"
during_save "$label" "$PANES" rename_work quiet all
assert_renamed "$label"
tmuxp kill-session -t "$work:"

label="renamed after the last check"
new_work "$label"
tmuxp set -g @persist-hook-post-save-layout "tmux rename-session -t '$work:' renamed; :"
run_script save.sh quiet work
tmuxp set -g @persist-hook-post-save-layout ""
assert_eq "$(name_of "$work")" "renamed" "$label: was renamed"
assert_own_snapshot "$label" work work 70
assert_eq "$(saved_lines MORE)" "2" "$label: with the new text"
assert_eq "$(state_of renamed)" "" "$label: nothing under the new name"
tmuxp kill-session -t "$work:"

label="group member renamed after staging, before the last check"
member="$(tmuxp new-session -d -P -F '#{session_id}' -s member -t "$foobar")"
empty_persist_dir
run_script save.sh quiet member
before="$(state_of member)"
assert_contains "$before" "member_last" "$label: has a snapshot"
next_second
rename_member() { tmuxp rename-session -t "$member:" member2; }
hold_second=yes
during_save "$label" "$LIVE_PANES" rename_member quiet member
hold_second=""
unpack_last member2
assert_eq "$(cut -f 1-3 "$SNAPSHOT/layout" 2>/dev/null)" "grouped_session	member2	foobar" "$label: its group line, with the new name"
assert_eq "$(files | tr ' ' '\n' | \grep -c '^member2_<time>')" "1" "$label: one snapshot"
assert_eq "$(state_of member)" "$before" "$label: the files of the old name stay"

detach_clients
teardown
remove_test_folder "$RUN_DIR"
finish
