#!/usr/bin/env bash
#
# Restores whose old pane comes into use while they run. Source this after
# restore_fixture.sh.

CREATES_PANE='^tmux .*\(new-window\|split-window\)'
REMOVES='^tmux .*kill-[pw]'

# --- a pane that comes into use during the restore ---
# The change is made right after the last pane that is created while the old one still
# exists. The run without a change comes first, and its log shows which call that is:
# the kind, and its number among the calls of that kind.
creating_kind="" creating_number=0

# Reads what the plugin did right before it removed the old pane.
find_creating_call() { # log file
	local before kind
	before="$(sed "/$REMOVES/,\$d" "$1" | grep "$CREATES_PANE")"
	[ -n "$before" ] || { _ko "unchanged: a pane is created before the old one is removed"; return 1; }
	kind="$(echo "$before" | tail -1 | grep -o 'new-window\|split-window' | head -1)"
	creating_kind="$kind"
	creating_number="$(echo "$before" | grep -c "$kind")"
}

# A call that changes nothing. The plugin may put several commands in one call.
_only_reads() { # line of the log
	case "$1" in
		"tmux list-"*|"tmux show-option"*|"tmux has-session"*|"date "*|"ps "*) ;;
		"tmux display-message "*"-p"*|"tmux display -p"*) ;;
		*) return 1 ;;
	esac
	case "$1" in *" ; "*|*";") return 1 ;; esac
}

assert_checked_last() { # log file
	local line last="" processes=0 clock=0 asked=0 after="" found=false
	while IFS= read -r line; do
		[[ "$line" != tmux*kill-[pw]* ]] || { found=true; break; }
		if ! _only_reads "$line"; then
			case "$line" in
				tmux*) processes=0 clock=0 asked=0 after="" ;;
				*) after="$line" ;;
			esac
			continue
		fi
		case "$line" in
			"ps -o pid= -t "*) processes=$((processes + 1)); after="" ;;
			"date +%s") clock=$((clock + 1)) ;;
			tmux*) asked=$((asked + 1)) ;;
		esac
	done < "$1"
	assert_eq "$found" true "unchanged: the old pane is removed"
	assert_ne "$processes" 0 "unchanged: the processes are read after the last change"
	assert_ne "$clock" 0 "unchanged: the time is read after the last change"
	assert_ne "$asked" 0 "unchanged: tmux is asked after the last change"
	assert_eq "$after" "" "unchanged: nothing else happens between the last ps and the removal"
}

# Sets $old to the pane that the restore may replace.
new_restorable() { # session
	new_idle "$1"
	old="$pane"
	three_pane_snapshot "$1" "saved_$1"
}
assert_programs_once() { assert_started_once "$2" "saved_$1_0_0" "saved_$1_0_1" "saved_$1_1_0"; } # session label

unchanged() {
	new_restorable unchanged
	note_pane old "$old"
	restore_run unchanged quiet unchanged
	assert_removed old "unchanged: the old pane is gone"
	assert_three_panes unchanged saved_unchanged "unchanged"
	si_log unchanged > "$WORK/unchanged.log"
	assert_checked_last "$WORK/unchanged.log"
	find_creating_call "$WORK/unchanged.log"
	end_case "unchanged"
}

# Holds a restore right after that call. Sets $gate. By name, or as the hook of a
# session that is 4 s old, when other processes in the pane do not count yet.
hold_after_creating() { # session [hook]
	local number arguments=(quiet "$1")
	if [ "$2" = hook ]; then
		freeze_aged "$1" 4
		arguments=(_hook "_session_id=$(id_of "$1")" quiet)
	fi
	si_hold created1 "$1" after "tmux *$creating_kind*"
	start_restore_run "$1" "${arguments[@]}"
	held_at created1 || return 1
	gate=created1
	for ((number = 2; number <= creating_number; number++)); do
		next_gate "$gate" "created$number" "$1" after "tmux *$creating_kind*" || return 1
		gate="created$number"
	done
}
assert_old_pane_is_there() { # label
	assert_eq "$(pane_value "$old" '#{pane_id}' | wc -l | tr -d ' ')$(tmuxp list-panes -a -F '#{pane_id}' | grep -cx "$old")" "11" "$1: the old pane exists when it changes"
}

changes_during_restore() { # session label change [hook]
	local session="$1" label="$2"
	[ -n "$creating_kind" ] || unchanged
	new_restorable "$session"
	job=""
	if hold_after_creating "$session" "$4"; then
		assert_old_pane_is_there "$label"
		watched="$old"
		"$3"
		note_pane "$session" "$watched" "$job"
		[ "$3" = age_passes ] || assert_young "$label" "$session"
		si_go "$gate"
	fi
	finish_run "$session"
	assert_survives "$session" "$label: the pane is kept"
	[ "$3" = age_passes ] || assert_young "$label, afterwards" "$session"
	assert_programs_once "$session" "$label"
	end_case "$label"
}

# Each sets $watched if another pane than the old one must survive, and $job.
start_program()  { run_program "$old" live; }
open_window()    { tmuxp new-window -d -t "$session:7"; }
late_job()       { run_background_job "$old"; freeze_aged "$session" 7; }
age_passes()     { appear_aged "$session" 60; }
replace_shell()  { type_line "$old" "exec sleep 600"; poll_until 10 _runs_sleep; }
_runs_sleep()    { [ "$(pane_value "$old" '#{pane_current_command}')" = sleep ]; }
link_window()    {
	tmuxp new-session -d -s elsewhere -x 80 -y 24 "exec sleep 600"
	tmuxp link-window -d -s "$(pane_value "$old" '#{window_id}')" -t elsewhere:5
}
join_group()     { tmuxp new-session -d -s member -t "$session"; }
move_to_new_window() {
	watched="$(tmuxp new-window -d -P -F '#{pane_id}' -t "$session:7")"
	wait_prompt "$watched"
	tmuxp kill-pane -t "$old"
}
