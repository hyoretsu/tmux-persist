#!/usr/bin/env bash
# Something else happens while a save is between two of its steps: another save, a
# restore, a script that moves the link, a deleted file. The latest snapshot is then
# never an older capture, and never one that a restore did not expect.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/stand_ins.sh"
source "$(dirname "$0")/helpers/save_fixture.sh"
fixture_setup
fixture_session alpha
assert_fixture_is_saved alpha
tmuxp set -g @persist-max-snapshots 1

# Runs a save until it is held, then the event, then lets the save go on. Returns 1 if
# the save did not get there.
held_while() { # place event label [save arguments...]
	local place="$1" event="$2"
	label="$3, save held at: $place ($FORMAT)"; shift 3
	own=""
	watch_switches
	if hold_save "$place" "$@"; then
		own="$(own_snapshot)"
		"$event"
		release_save
		return 0
	fi
	finish_run A
	si_check "$label"
	return 1
}
assert_has_second() { assert_contains "$(last_text alpha)" "$second" "$label: the latest snapshot has the newest text"; }
assert_never_own() {
	[ -n "$own" ] || return
	switched_to "$own" && _ko "$label: the link never named the overtaken file" || _ok "$label: the link never named the overtaken file"
}

# --- another save runs in full ---
other_save() { say_second; plain_run B "$SAVE" quiet alpha; }
overtaken() { # place
	old_snapshot_case
	held_while "$1" other_save "another save" || return
	assert_has_second
	assert_never_own
	si_check "$label"
}
overtaken_first_save() { # place
	new_case alpha
	old=none
	new_word first
	say alpha:0.0 "$word"
	held_while "$1" other_save "another save, none before" || return
	assert_has_second
	assert_never_own
	si_check "$label"
}

# --- a restore claims the session ---
restore_claims() { start_restore alpha; claimed="$(state_of alpha)"; }
claimed_by_restore() { # place
	old_snapshot_case
	held_while "$1" restore_claims "a restore starts" || return
	assert_eq "$(last_of alpha)" "$old" "$label: the link names the old snapshot"
	assert_eq "$(state_of alpha)" "$claimed" "$label: the state is the restore's"
	assert_eq "$RUN_STATUS $(run_errors A | grep alpha)" "0 " "$label: not a failure"
	si_check "$label"
	kill_restore
}

# --- a user's script moves the link ---
script_moves_link() { say_second; point_last alpha "$moved"; }
moved_by_script() { # place
	old_snapshot_case
	make_snapshot alpha 20200102T000000 moved; moved="$made"
	held_while "$1" script_moves_link "the link is moved" || return
	assert_has_second
	si_check "$label"
}

# --- the state changes to another one that allows saving ---
state_changes() { say_second; set_state alpha garbage; }
changed_state() { # place
	old_snapshot_case
	set_state alpha done
	held_while "$1" state_changes "the state changes" || return
	assert_has_second
	si_check "$label"
}

# --- files disappear ---
own_disappears() {
	say_second
	if [ "$FORMAT" = separate ]; then rm "$DIR/$(contents_file "$own")"; else rm "$DIR/$own"; fi
}
own_deleted() {
	old_snapshot_case
	held_while refresh own_disappears "its own file is deleted" || return
	assert_has_second
	assert_last_complete alpha "$label: the latest snapshot is complete"
	si_check "$label"
}
own_deleted_late() {
	old_snapshot_case
	held_while switched own_disappears "its own file is deleted" || return
	assert_last_complete alpha "$label: the latest snapshot is complete"
	si_check "$label"
}
old_disappears() { delete_snapshot "$old"; }
old_deleted() {
	old_snapshot_case
	held_while refresh old_disappears "the old snapshot is deleted" alpha || return
	assert_eq "$(find "$DIR" -name "${old%.*}*" -size 0)" "" "$label: no empty file in its place"
	if [ ! -e "$DIR/alpha_last" ]; then
		assert_not_contains "$(run_messages A)" "saved!" "$label: does not say saved"
	fi
	plain_run B "$SAVE" quiet alpha
	assert_last_complete alpha "$label: complete after the next save"
	si_check "$label"
}

# --- right before the switch any result is fine, as long as nothing is lost ---
anything_before_switch() { # event label
	old_snapshot_case
	make_snapshot alpha 20200102T000000 moved; moved="$made"
	held_while switch "$1" "$2" || return
	assert_last_complete alpha "$label: the latest snapshot is complete"
	assert_complete "$DIR/$old" alpha "$label: the old snapshot is there"
	assert_complete "$DIR/$moved" alpha "$label: the other snapshot is there"
	si_check "$label"
	[ "$1" != restore_claims ] || kill_restore
}

use_format together
overtaken captured
overtaken refresh
overtaken state
overtaken_first_save captured
overtaken_first_save linked
claimed_by_restore captured
claimed_by_restore refresh
claimed_by_restore state
moved_by_script captured
moved_by_script refresh
moved_by_script state
moved_by_script answer
changed_state captured
changed_state state
own_deleted
own_deleted_late
old_deleted
anything_before_switch other_save "another save"
anything_before_switch restore_claims "a restore starts"
anything_before_switch script_moves_link "the link is moved"

use_format separate
overtaken refresh
claimed_by_restore refresh
moved_by_script refresh
own_deleted
old_deleted
anything_before_switch other_save "another save"
anything_before_switch restore_claims "a restore starts"
anything_before_switch script_moves_link "the link is moved"

fixture_teardown
finish
