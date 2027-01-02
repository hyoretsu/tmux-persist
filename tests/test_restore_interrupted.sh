#!/usr/bin/env bash
# A restore is killed halfway and then run again. Nothing starts twice, also when a
# child of the killed restore goes on, and automatic saves do not replace the snapshot.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/stand_ins.sh"
source "$(dirname "$0")/helpers/save_fixture.sh"
source "$(dirname "$0")/helpers/restore_fixture.sh"

# Two windows with a program each, without text.
two_programs() { # session
	begin_snapshot "$1"
	add_window 0 first 1 '*'
	add_window 1 second
	add_pane 0 0 "prog $1_0" "" 1
	add_pane 1 0 "prog $1_1" "" 1
	end_snapshot
}
pane_at() { tmuxp list-panes -s -t "$1:" -F '#{window_index}.#{pane_index} #{pane_id}' | sed -n "s/^$2 //p"; } # session position
# Holds a restore at a call and kills it. The call goes on later.
kill_at() { # pattern|typing-<n> [restore arguments...]
	local pattern="$1"; shift
	case "$pattern" in
		typing-*) hold_typing point first "${pattern#*-}" ;;
		*) si_hold point first before "$pattern" ;;
	esac
	start_restore_run first "$@"
	held_at point || return 1
	kill_run first
	return 0
}
release_child() { si_go point; finish_children first; }
# The held call fails, so that it types nothing.
drop_child() { si_fail first "$1" fail; release_child; } # pattern
restore_again() { # label [restore arguments...]
	local label="$1"; shift
	restore_run again "$@"
	_ended "$(cat "$WORK/runs/first.reader")" && _ko "$label: the child is still held during the second restore" || _ok "$label: the child is still held during the second restore"
}
assert_last_stays() { # session label
	local last="$(last_of "$1")"
	run save "$SAVE" quiet "$1"
	assert_eq "$(last_of "$1")" "$last" "$2: an automatic save changes nothing"
}
assert_at_most_once() { [ "$(starts_of "$1")" -le 1 ] && _ok "$2: $1 is not started twice" || _ko "$2: $1 is not started twice"; } # program label

killed_before_second_pane() {
	local label="killed before the second pane"
	two_programs k
	if kill_at 'tmux *new-window*' quiet k; then
		pane="$(pane_at k 0.0)"
		wait_prompt "$pane"
		note_pane first "$pane"
		assert_last_stays k "$label"
		restore_again "$label" quiet k
		for when in "" ", child ended"; do
			assert_survives first "$label$when: the first pane is kept"
			assert_started k_0 0 "$label$when: nothing is started in it"
			assert_started_once "$label$when" k_1
			assert_eq "$(listing k | cut -c1-3)$(listing k | tr '|' '\n' | wc -l | tr -d ' ')" "0.02" "$label$when: two panes"
			assert_eq "$(state_of k)" unfinished "$label$when: the state is unfinished"
			[ -n "$when" ] || release_child
		done
		assert_says again "prog k_0" "$label: the program is reported"
		assert_says_nothing_of again "prog k_1" "$label: the other one is not"
		assert_last_stays k "$label, afterwards"
	fi
	end_case "$label"
}

# Right after the only saved pane is created, for a new session and next to an old pane.
# It has no program, so the next restore finds nothing to do.
killed_after_creation() {
	local label call old restored
	for call in new-session split-window; do
		label="killed after $call"
		begin_snapshot k
		add_window 0 saved 1 '*'
		add_pane 0 0 "" "" 1
		end_snapshot
		old=""
		[ "$call" = new-session ] || { new_idle k; old="$pane"; }
		si_hold point first after "tmux *$call*"
		start_restore_run first quiet k
		if held_at point; then
			kill_run first
			release_child
			restored="$(live_panes k | grep -vx "${old:-none}")"
			wait_prompt "$restored"
			note_pane restored "$restored"
			restore_run second quiet k
			[ -z "$old" ] || tmuxp kill-pane -t "$old"
			restore_run third quiet k
			assert_young "$label" k
			assert_eq "$(live_panes k)" "$restored" "$label: the restored pane is not replaced"
			assert_eq "$(pane_value "$restored" '#{pane_pid}')" "$(sed -n 2p "$WORK/panes/restored")" "$label: its shell still runs"
		fi
		end_case "$label"
	done
}

killed_before_typing() {
	local label number panes
	for number in 0 1; do
		label="killed before typing program $((number + 1))"
		two_programs k
		if kill_at "typing-$((number + 1))" quiet k; then
			[ "$number" = 0 ] || wait_started k_0
			panes="$(live_panes k)"
			for place in 0 1; do
				pane="$(pane_at k $place.0)"
				[ "$place" -lt "$number" ] || wait_prompt "$pane"
				note_pane "$place" "$pane" "$(process_of "k_$place")"
			done
			assert_last_stays k "$label"
			restore_again "$label" quiet k
			assert_eq "$(live_panes k)" "$panes" "$label: the same panes"
			assert_survives 0 "$label: the first pane is unchanged"
			assert_survives 1 "$label: the second pane is unchanged"
			assert_eq "$(starts_of k_0)$(starts_of k_1)" "${number}0" "$label: nothing is started"
			[ "$number" = 1 ] || assert_says again "prog k_0" "$label: the first program is reported"
			[ "$number" = 0 ] || assert_says_nothing_of again "prog k_0" "$label: the first program is not reported"
			assert_says again "prog k_1" "$label: the second program is reported"
			assert_eq "$(state_of k)" unfinished "$label: the state is unfinished"
			assert_last_stays k "$label, afterwards"
			release_child
			# What the child typed has arrived once the shell shows a later line.
			for place in 0 1; do poll_until 2 runs "k_$place"; done
			if [ "$number" = 0 ]; then
				assert_at_most_once k_0 "$label, child ended"
				assert_started k_1 0 "$label, child ended: the second program is never started"
			else
				assert_started_once "$label, child ended" k_0
				assert_at_most_once k_1 "$label, child ended"
			fi
			assert_eq "$(state_of k)" unfinished "$label, child ended: the state is unfinished"
		fi
		end_case "$label"
	done
}

killed_before_removal() {
	local label="killed before the old pane is removed" others
	new_idle k
	note_pane old "$pane"
	three_pane_snapshot k saved
	if kill_at 'tmux *kill-[pw]*' quiet k; then
		_others() { tmuxp list-panes -s -t k: -F '#{pane_id} #{pane_pid}' | grep -v "^$(head -1 "$WORK/panes/old") "; }
		others="$(_others)"
		assert_survives old "$label: the old pane is still there"
		assert_last_stays k "$label"
		restore_again "$label" quiet k
		assert_survives old "$label: the second restore keeps the old pane"
		assert_eq "$(_others | grep -xF "$others")" "$others" "$label: the second restore keeps the others"
		release_child
		assert_eq "$(_others | grep -xF "$others")" "$others" "$label, child ended: the others are kept"
		for id in 0_0 0_1 1_0; do assert_at_most_once "saved_$id" "$label"; done
	fi
	end_case "$label"
}

# --- how the user ends it ---
user_goes_on() {
	local label last
	tmuxp set -g @persist-processes '"~prog->prog *"'
	for label in "the user starts the program" "the user saves"; do
		two_programs k
		if kill_at typing-2 quiet k; then
			drop_child "$TYPING"
			wait_started k_0
			last="$(last_of k)"
			assert_last_stays k "$label, before"
			pane="$(pane_at k 1.0)"
			wait_prompt "$pane"
			run_program "$pane" k_1
			if [ "$label" = "the user saves" ]; then
				run manual "$SAVE" k
				assert_ne "$(last_of k)" "$last" "$label: it is stored"
			else
				restore_run again quiet k
				assert_eq "$(last_of k)" "$last" "$label: the snapshot is the same"
				assert_started_once "$label" k_0 k_1
			fi
			assert_eq "$(state_of k)" "done" "$label: the state is done"
			last="$(last_of k)"
			new_word change
			type_line "$pane" "$word"
			next_second
			run save "$SAVE" quiet k
			assert_ne "$(last_of k)" "$last" "$label: the next automatic save is stored"
		fi
		end_case "$label"
	done
	tmuxp set -g @persist-processes prog
}

# --- commands that a restore would not type ---
commands_that_are_not_typed() {
	local label="commands that are not typed"
	begin_snapshot k
	add_window 0 first 1 '*'
	add_window 1 second
	add_pane 0 0 "other x" "" 1
	add_pane 1 0 "prog bad$(printf '\001')x" "" 1
	end_snapshot
	if kill_at 'tmux *new-window*' quiet k; then
		wait_prompt "$(pane_at k 0.0)"
		restore_again "$label" quiet k
		assert_contains "$(state_of k)" "done" "$label: the state is done"
		assert_says again "prog bad" "$label: the refused command is reported"
		assert_says_nothing_of again "other" "$label: a command that is not on the list is not"
		assert_eq "$(cat "$WORK/starts")" "" "$label: nothing is started"
		release_child
	fi
	end_case "$label"
}

killed_in_all() {
	local label="all, killed in the second session" session
	two_programs k1
	two_programs k2
	two_programs k3
	if kill_at typing-4 quiet all; then
		wait_started k1_1
		wait_started k2_0
		for pane in k1:0 k1:1 k2:0 k2:1; do
			session="${pane%:*}"
			note_pane "$pane" "$(pane_at "$session" "${pane#*:}.0")" "$(process_of "${pane/:/_}")"
		done
		restore_again "$label" quiet all
		for pane in k1:0 k1:1 k2:0 k2:1; do assert_survives "$pane" "$label: $pane is unchanged"; done
		assert_started_once "$label" k1_0 k1_1 k2_0 k3_0 k3_1
		assert_started k2_1 0 "$label: an uncertain program is not started"
		assert_says again "prog k2_1" "$label: it is reported"
		assert_eq "$(state_of k2)" unfinished "$label: the state is unfinished"
		assert_contains "$(state_of k1) $(state_of k3)" "done-" "$label: the others are done"
		release_child
		poll_until 2 runs k2_1
		assert_at_most_once k2_1 "$label, child ended"
	fi
	end_case "$label"
}

restore_setup
assert_ps_works
run_cases killed_before_second_pane killed_after_creation killed_before_typing killed_before_removal \
	user_goes_on commands_that_are_not_typed killed_in_all
restore_teardown
finish
