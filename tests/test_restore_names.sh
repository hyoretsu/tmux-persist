#!/usr/bin/env bash
# A restored session has exactly the name that tmux showed when it was saved, whatever
# characters it has, and no other session appears.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/stand_ins.sh"
source "$(dirname "$0")/helpers/save_fixture.sh"
source "$(dirname "$0")/helpers/restore_fixture.sh"

state_by_name() { # session
	local id="$(id_of "$1")"
	[ -z "$id" ] || tmuxp show-options -qv -t "$id:" @persist-session
}
# Two windows with the programs "<prefix>_0" and "_1".
named_snapshot() { # session program-prefix
	begin_snapshot "$1"
	add_window 0 first 1 '*'
	add_window 1 second
	add_pane 0 0 "prog $2_0" "" 1
	add_pane 1 0 "prog $2_1" "" 1
	end_snapshot
}
assert_named() { # session program-prefix label
	assert_started_once "$3" "$2_0" "$2_1"
	assert_eq "$(listing "$1")" "0.0 first 11|1.0 second 01|" "$3: windows and panes as saved"
	assert_contains "$(state_by_name "$1")" "done-" "$3: the state is done"
}
exact_names() {
	local batch number names name
	load_with_hook
	for batch in 1 2; do
		if [ "$batch" = 1 ]; then set -- '$x' 'a:b' 'my proj' 'a#{pid}' 'b##c'; else set -- 'c#S' 'e#[x]' 'end;' 'back\slash' '$x\y;'; fi
		names=()
		for name in "$@"; do reported_name "$name"; names[${#names[@]}]="$reported"; done
		wait_hooks 5
		: > "$WORK/hooks"
		for number in 0 1 2 3 4; do named_snapshot "${names[$number]}" "name$batch$number"; done
		restore_run all quiet all
		wait_hooks 5
		for number in 0 1 2 3 4; do assert_named "${names[$number]}" "name$batch$number" "${names[$number]}"; done
		assert_only_sessions "names, batch $batch" "${names[@]}"
		end_case "names, batch $batch"
	done
	unload_hook
}

from_inside_a_pane() {
	local label="from inside a pane" options
	new_idle home
	named_snapshot plain plain
	named_snapshot 'a#{pid}' format
	options="$(tmuxp show-options -t home:)"
	type_line "$pane" "[ -n \"\$TMUX\" ] && PATH='$SI_DIR/bin':\$PATH $RESTORE quiet all; echo ended > $WORK/ended"
	poll_until 30 test -e "$WORK/ended" || _ko "$label: the restore ends"
	assert_named plain plain "$label, plain"
	assert_named 'a#{pid}' format "$label, a#{pid}"
	assert_only_sessions "$label" home plain 'a#{pid}'
	assert_eq "$(state_of home)" "" "$label: the state of the pane's own session"
	assert_eq "$(tmuxp show-options -t home:)" "$options" "$label: the options of the pane's own session"
	end_case "$label"
}

# The files of ".save.x" are hidden. As a target, "a.b" also means pane b of a.
names_with_dots() {
	local label="names with dots" name
	reported_name a.b
	if [ "$reported" != a.b ]; then
		echo "  skip - this tmux changes the dots in session names"
		end_case "$label"
		return
	fi
	named_snapshot .save.x hidden
	named_snapshot a.b dot
	named_snapshot plain plain
	restore_run all quiet all
	assert_named .save.x hidden "$label, .save.x"
	assert_named a.b dot "$label, a.b"
	assert_named plain plain "$label, plain"
	assert_only_sessions "$label" .save.x a.b plain
	end_case "$label"
}

impossible_name() {
	local label="a name that tmux changes"
	named_snapshot 'q\z' changed
	named_snapshot plain plain
	restore_run all quiet all
	assert_only_sessions "$label" plain
	assert_named plain plain "$label, plain"
	assert_eq "$(starts_of changed_0)$(starts_of changed_1)" 00 "$label: nothing is started"
	assert_says all 'q\z' "$label: it is reported"
	end_case "$label"
}

# The user is faster: the name is taken right before the restore creates the session.
name_taken() {
	local label="a name that is taken meanwhile"
	named_snapshot taken saved
	printf '"$SI_REAL_tmux" -S %q new-session -d -s taken -x 80 -y 24 "prog live"\n' "${PLUGIN_TMUX%%,*}" > "$WORK/take"
	si_act taken before 'tmux *new-session*' "$WORK/take" 1
	restore_run taken quiet taken
	wait_started live
	assert_only_sessions "$label" taken
	assert_eq "$(pane_value "$(live_panes taken | head -1)" '#{pane_pid}')" "$(process_of live)" "$label: the program of the user still runs"
	assert_eq "$(starts_of live)$(lines_read_by live)" 10 "$label: nothing is typed into it"
	assert_started saved_0 0 "$label: nothing is started in its place"
	end_case "$label"
}

group_names() {
	local label="names of a group" original member
	reported_name '$x'; original="$reported"
	reported_name 'back\slash'; member="$reported"
	named_snapshot "$original" group
	begin_snapshot "$member"
	add_group_line "$original" 0 1
	end_snapshot
	restore_run all quiet all
	assert_named "$original" group "$label"
	assert_only_sessions "$label" "$original" "$member"
	assert_ne "$(session_value "$member" '#{session_group}')" "" "$label: there is a group"
	assert_eq "$(session_value "$member" '#{session_group}')" "$(session_value "$original" '#{session_group}')" "$label: both are in it"
	assert_eq "$(listing "$member")" "0.0 first 01|1.0 second 11|" "$label: the member has its own active window"
	end_case "$label"
}

restore_setup
run_cases exact_names from_inside_a_pane names_with_dots impossible_name name_taken group_names
restore_teardown
finish
