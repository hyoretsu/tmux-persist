#!/usr/bin/env bash
# Which sessions "all", the hook and a restore by name bring back: the age limit, and
# groups, whose original always comes first.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/stand_ins.sh"
source "$(dirname "$0")/helpers/save_fixture.sh"
source "$(dirname "$0")/helpers/restore_fixture.sh"

DAY=86400
# One pane with a program, and a latest snapshot with this file time.
timed_snapshot() { # session epoch
	lone_snapshot "$1"
	time_snapshot "$made" "$2"
}
restored() { assert_started_once "$2" "saved_$1"; } # session label
not_restored() { assert_started "saved_$1" 0 "$2: $1 is not restored"; } # session label

# --- the age limit ---
age_limit_of_all() {
	local label="the age limit" newest session
	newest=$(($(date +%s) - 100))
	timed_snapshot newest "$newest"
	timed_snapshot limit $((newest - 8 * DAY))
	timed_snapshot over $((newest - 8 * DAY - 1))
	timed_snapshot month $((newest - 30 * DAY))
	lone_snapshot both
	cp "$DIR/$made" "$DIR/both_20250101T000000.tgz"
	time_snapshot both_20250101T000000.tgz $((newest - 30 * DAY))
	time_snapshot "$made" "$newest"
	restore_run all quiet all
	for session in newest limit both; do restored "$session" "$label"; done
	for session in over month; do
		not_restored "$session" "$label"
		assert_says all "$session" "$label: $session is reported"
	done
	assert_only_sessions "$label" newest limit both
	assert_says_nothing_of all newest "$label: a restored session is not reported"
	restore_run name quiet over
	restored over "$label, by name"
	new_idle month
	start_client month
	restore_by_key "$label, by key"
	restored month "$label, by key"
	end_client
	end_case "$label"
}

limit_is_set_once() {
	local label="the limit of a server" month session
	month=$(($(date +%s) - 30 * DAY))
	for session in old1 old2; do timed_snapshot "$session" "$month"; done
	run load "$PLUGIN_DIR/persist.tmux"
	assert_eq "$(tmuxp show-options -gqv @persist-restore-cutoff)" "$((month - 8 * DAY))" "$label: set when the plugin is loaded"
	new_idle now
	run save "$SAVE" now
	assert_ne "$(last_of now)" "" "$label: a session is saved now"
	tmuxp kill-session -t now
	restore_run all quiet all
	restored old1 "$label"
	restored old2 "$label"
	assert_only_sessions "$label" now old1 old2
	assert_eq "$(tmuxp show-options -gqv @persist-restore-cutoff)" "$((month - 8 * DAY))" "$label: still the same"
	end_case "$label"
}

# The first computes it. Before it stores it, a session is saved, and the second computes
# and stores a later one.
limit_from_two() {
	local label="two set the limit at the same time" now limit
	now="$(date +%s)"
	timed_snapshot before $((now - 20 * DAY))
	si_hold limit first before 'tmux *set-option*@persist-restore-cutoff*'
	start_restore_run first quiet all
	if held_at limit; then
		timed_snapshot fresh "$now"
		restore_run second quiet all
		limit="$(tmuxp show-options -gqv @persist-restore-cutoff)"
		assert_eq "$limit" "$((now - 8 * DAY))" "$label: the second one's is stored"
		si_go limit
	fi
	finish_run first
	assert_eq "$(tmuxp show-options -gqv @persist-restore-cutoff)" "$limit" "$label: it stays the same"
	restored fresh "$label"
	not_restored before "$label"
	assert_says first before "$label: the first one follows it too"
	assert_only_sessions "$label" fresh
	end_case "$label"
}

limit_setting() {
	local newest=$(($(date +%s) - 100)) value days
	timed_snapshot newest "$newest"
	for value in 2:3 x:8 -1:8 1.5:8 :8 08:9; do
		days="${value#*:}" value="${value%%:*}"
		tmuxp set -g @persist-restore-cutoff ""
		tmuxp set -g @persist-delete-backup-after "$value"
		run "load$days" "$PLUGIN_DIR/persist.tmux"
		assert_eq "$(tmuxp show-options -gqv @persist-restore-cutoff)" "$((newest - days * DAY))" "the limit for the setting '$value'"
	done
	tmuxp set -g @persist-delete-backup-after 7
	end_case "the limit for a setting"
}

# Without waiting for prompts, because the hook may replace the pane.
create_numbered() { local session; for session in 77 old 78; do tmuxp new-session -d -s "$session" -x 80 -y 24; done; }
numbered_sessions() {
	local label runs now session
	now="$(date +%s)"
	new_idle home
	KEPT_SESSION=home
	start_client home
	for label in "numbered sessions, hook" "numbered sessions, first load"; do
		timed_snapshot 77 $((now - 30 * DAY))
		timed_snapshot old $((now - 30 * DAY))
		timed_snapshot 78 "$now"
		if [ "$label" = "numbered sessions, hook" ]; then
			load_with_hook
			create_numbered
			wait_hooks 3
			runs=-
		else
			create_numbered
			tmuxp set -g @persist-auto-restore on
			run load "$PLUGIN_DIR/persist.tmux"
			runs=load
		fi
		restored old "$label"
		restored 78 "$label"
		not_restored 77 "$label"
		assert_eq "$(run_messages "$runs" | grep -c 77)" 1 "$label: one message names it"
		unload_hook
		end_case "$label"
	done
	KEPT_SESSION=""
	end_client
	end_case "numbered sessions"
}

# --- groups ---
main_snapshot() { # session
	begin_snapshot "$1"
	add_window 0 first 1 '*'
	add_window 1 second
	add_pane 0 0 "prog $1_0" "" 1
	add_pane 1 0 "prog $1_1" "" 1
	end_snapshot
}
member_snapshot() { begin_snapshot "$1"; add_group_line "$2" 0 1; end_snapshot; } # session original
assert_group() { # label original member...
	local label="$1" original="$2" group member; shift 2
	group="$(session_value "$original" '#{session_group}')"
	assert_ne "$group" "" "$label: there is a group"
	for member in "$@"; do
		assert_eq "$(session_value "$member" '#{session_group}')" "$group" "$label: $member is in the group of $original"
		assert_eq "$(listing "$member" | tr '|' '\n' | cut -d ' ' -f 2 | tr '\n' ' ')" "first second " "$label: windows of $member"
	done
}

group_with_hook() {
	local label="a group, with the hook" session
	main_snapshot main
	member_snapshot aaa main
	member_snapshot zzz main
	load_with_hook
	set_counter_hook pre-restore-all "$WORK/group"
	restore_run all quiet all
	wait_hooks 3
	assert_group "$label" main aaa zzz
	assert_only_sessions "$label" main aaa zzz
	assert_started_once "$label" main_0 main_1
	assert_eq "$(hook_fire_count "$WORK/group")" 3 "$label: each session is restored once"
	for session in main aaa zzz; do assert_done_since "$(created_at main)" "$session" "$label, $session"; done
	tmuxp set -g @persist-hook-pre-restore-all ""
	end_case "$label"
	unload_hook
}

originals_of_members() {
	local label
	for label in "a member by name" "a member by name, its original is old"; do
		main_snapshot main
		[ "$label" = "a member by name" ] || age_snapshot "$made" $((30 * DAY))
		member_snapshot member main
		restore_run member quiet member
		assert_group "$label" main member
		assert_only_sessions "$label" main member
		assert_started_once "$label" main_0 main_1
		end_case "$label"
	done

	label="all, the original of a recent member is old"
	main_snapshot main
	age_snapshot "$made" $((30 * DAY))
	member_snapshot member main
	restore_run all quiet all
	assert_group "$label" main member
	assert_only_sessions "$label" main member
	assert_started_once "$label" main_0 main_1
	end_case "$label"

	label="a member by name, its original is live"
	main_snapshot main
	member_snapshot member main
	new_idle main
	tmuxp rename-window -t main:0 first
	tmuxp new-window -d -t main:1 -n second
	run_program "$pane" live
	note_pane main "$pane" "$job"
	restore_run member quiet member
	assert_group "$label" main member
	assert_survives main "$label: the original keeps its pane"
	assert_eq "$(starts_of main_0)$(starts_of main_1)" 00 "$label: nothing is started in it"
	end_case "$label"
}

groups_without_original() {
	local label="groups without an original" session
	member_snapshot circle1 circle2
	member_snapshot circle2 circle1
	member_snapshot lonely nowhere
	main_snapshot broken
	damage_snapshot "$made"
	member_snapshot ofbroken broken
	restore_run all quiet all
	assert_only_sessions "$label, all"
	for session in circle1 circle2 lonely ofbroken; do assert_says all "$session" "$label, all: $session is reported"; done
	for session in circle1 lonely ofbroken; do
		restore_run "$session" quiet "$session"
		assert_only_sessions "$label, $session"
		assert_says "$session" "$session" "$label, $session: it is reported"
	done
	end_case "$label"
}

# Only a new session can join a group. The messages of earlier restores are still there, so
# each member has a name of its own.
complete_messages() { tmuxp show-messages | grep -v ' command: ' | grep -c 'complete!'; }
live_member() {
	local label how state before said member number=0 complete
	for how in "by name" key; do
		for state in "" unfinished done "done-$(($(date +%s) - 20))"; do
			label="a live member, $how, state '$state'"
			number=$((number + 1))
			member="member$number"
			main_snapshot main
			member_snapshot "$member" main
			new_idle main
			tmuxp new-session -d -t main -s "$member"
			set_state main "done"
			[ -z "$state" ] || set_state "$member" "$state"
			[ "$how" = "by name" ] || start_client "$member"
			before="$(fingerprint)"
			if [ "$how" = key ]; then
				complete="$(complete_messages)"
				restore_by_key "$label"
				said="$(tmuxp show-messages | grep -v ' command: ')"
				assert_eq "$(complete_messages)" "$complete" "$label: it is not called complete"
			else
				restore_run member "$member"
				said="$(run_messages member)"
				assert_not_contains "$said" "complete!" "$label: it is not called complete"
			fi
			assert_contains "$said" "'$member' was not restored" "$label: the message says so"
			assert_eq "$(fingerprint)" "$before" "$label: nothing changes, nor the state"
			[ "$how" = "by name" ] || end_client
			end_case "$label"
		done
	done
}

restore_setup
run_cases age_limit_of_all limit_is_set_once limit_from_two limit_setting numbered_sessions \
	group_with_hook originals_of_members live_member groups_without_original
restore_teardown
finish
