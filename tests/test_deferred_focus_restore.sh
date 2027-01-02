#!/usr/bin/env bash
# The saved focus: active window, last window, active pane and zoom are right as soon as
# a session is restored, with or without a client. No client is moved, the focus of
# sessions that exist is left alone, and so is the user's own client-attached hook.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/stand_ins.sh"
source "$(dirname "$0")/helpers/save_fixture.sh"
source "$(dirname "$0")/helpers/restore_fixture.sh"

# focusA: window 2 and its pane 1 are active, window 1 was before. focusB: window 1.
# grpmain: window 0. grpsecond, in its group: window 2, and window 1 before.
focus_snapshots() {
	begin_snapshot focusA
	add_window 0 w0
	add_window 1 w1 0 -
	add_window 2 w2 1 '*Z'
	add_pane 0 0 "" "" 1
	add_pane 1 0 "" "" 1
	add_pane 2 0 "" "" 0 saved '*Z'
	add_pane 2 1 "" "" 1 saved '*Z'
	end_snapshot
	begin_snapshot focusB
	add_window 0 w0 0 -
	add_window 1 w1 1 '*'
	add_pane 0 0 "" "" 1
	add_pane 0 1 ""
	add_pane 1 0 "" "" 1
	end_snapshot
	begin_snapshot grpmain
	add_window 0 w0 1 '*'
	add_window 1 w1
	add_window 2 w2
	for window in 0 1 2; do add_pane "$window" 0 "" "" 1; done
	end_snapshot
	begin_snapshot grpsecond
	add_group_line grpmain 1 2
	end_snapshot
}
focus_of() { # session: active window, last window, active pane of each window, zoomed windows
	echo "$(active_window_index "$1") $(alternate_window_index "$1") $(tmuxp list-panes -s -t "$1:" -F '#{pane_active} #{window_index}.#{pane_index} #{window_zoomed_flag}' | awk '$1 == 1 { printf "%s%s ", $2, ($3 == 1 ? "Z" : "") }')"
}
assert_focus() { # label
	assert_eq "$(focus_of focusA)" "2 1 0.0 1.0 2.1Z " "$1: focusA"
	assert_eq "$(focus_of focusB)" "1 0 0.0 1.0 " "$1: focusB"
	assert_eq "$(active_window_index grpmain)" 0 "$1: grpmain"
	assert_eq "$(active_window_index grpsecond) $(alternate_window_index grpsecond)" "2 1" "$1: grpsecond has its own"
}

without_client() {
	local label="no client"
	assert_eq "$(tmuxp list-clients)" "" "$label: sanity: nobody is attached"
	focus_snapshots
	restore_run all quiet all
	assert_focus "$label"
	assert_not_contains "$(tmuxp show-hooks -g)" "client-attached[" "$label: no client-attached hook is set"

	tmuxp select-window -t focusA:1
	attach_control_client focusB
	assert_eq "$(active_window_index focusA)" 1 "$label: a change of the user stays when a client attaches"
	assert_eq "$(active_window_index focusB)" 1 "$label: the client finds the saved focus"
	detach_all_control_clients
	end_case "$label"
}

client_stays() {
	local request label client
	for request in focusA all; do
		label="with a client, restore $request"
		new_idle home
		tmuxp split-window -d -t home:0
		focus_snapshots
		start_client home
		client="$(tmuxp list-clients -F '#{client_session} #{client_last_session}') $(focus_of home)"
		restore_run "$request" quiet "$request"
		assert_eq "$(tmuxp list-clients -F '#{client_session} #{client_last_session}') $(focus_of home)" "$client" "$label: the client stays where it was"
		if [ "$request" = all ]; then assert_focus "$label"; else assert_eq "$(focus_of focusA)" "2 1 0.0 1.0 2.1Z " "$label: focusA"; fi
		end_client
		end_case "$label"
	done
}

second_all_changes_nothing() {
	local label client
	for client in "" focusB; do
		label="a second all, ${client:-no} client"
		focus_snapshots
		restore_run first quiet all
		tmuxp resize-pane -Z -t focusA:2
		tmuxp select-pane -t focusA:2.0
		tmuxp select-window -t focusA:0
		tmuxp select-pane -t focusB:0.1
		tmuxp resize-pane -Z -t focusB:0.1
		tmuxp select-window -t focusB:0
		[ -z "$client" ] || start_client "$client"
		fingerprint > "$WORK/before"
		restore_run second quiet all
		assert_eq "$(fingerprint > "$WORK/after"; diff "$WORK/before" "$WORK/after" 2>&1)" "" "$label: nothing changes"
		[ -z "$client" ] || end_client
		end_case "$label"
	done
}

# An older version set its own hook, which calls restore.sh _deferred_focus_restore.
hooks_of_others() {
	local label="a client-attached hook of the user"
	focus_snapshots
	tmuxp set-hook -g client-attached 'display-message mine'
	restore_run all quiet all
	assert_contains "$(tmuxp show-hooks -g | grep client-attached)" "display-message mine" "$label: kept by a restore"
	fingerprint > "$WORK/before"
	restore_run deferred _deferred_focus_restore quiet
	assert_eq "$(fingerprint > "$WORK/after"; diff "$WORK/before" "$WORK/after" 2>&1)" "" "$label: kept by the call of an older version"

	label="the client-attached hook of an older version"
	tmuxp set-hook -gu client-attached
	fingerprint > "$WORK/before"
	tmuxp set-hook -g client-attached "run-shell \"$RESTORE _deferred_focus_restore quiet\""
	restore_run deferred _deferred_focus_restore quiet
	assert_not_contains "$(tmuxp show-hooks -g)" "client-attached[" "$label: removed"
	assert_eq "$(fingerprint > "$WORK/after"; diff "$WORK/before" "$WORK/after" 2>&1)" "" "$label: nothing else changes"
	end_case "$label"
}

restore_setup
run_cases without_client client_stays second_all_changes_nothing hooks_of_others
restore_teardown
finish
