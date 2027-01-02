#!/usr/bin/env bash
# Loading the plugin with @persist-startup-restore: the time limit, and that only one load
# of each server restores, while that server is new.

source "$(dirname "$0")/helpers/test_helpers.sh"
source "$(dirname "$0")/helpers/stand_ins.sh"
source "$(dirname "$0")/helpers/save_fixture.sh"
source "$(dirname "$0")/helpers/restore_fixture.sh"
source "$(dirname "$0")/helpers/startup_fixture.sh"

# After its first client is killed, tmux can hold every call until the config has ended.
no_call_is_answered() {
	local label value
	cat > "$WORK/wait_open" <<-EOF
		for ((i = 0; i < 1200; i++)); do [ -e '$WORK/open' ] && exit; /bin/sleep 0.05; done
	EOF
	for value in on off; do
		label="no tmux call is answered, option $value"
		new_server "$value"
		lone_snapshot one two
		si_act load before 'tmux *' "$WORK/wait_open"
		start_run load "$PLUGIN_DIR/persist.tmux"
		poll_until 10 _has_called || _ko "$label: the load's child calls tmux"
		if poll_until 5 limit_started; then
			_ok "$label: a time limit is started"
			# As many polls as in 70 s: only the sleep may end the wait.
			echo "$started" > "$WORK/fast"
			poll_until 30 _has_polled 700 || _ko "$label: the load has looked 700 times"
			_ended "$started" && _ko "$label: the load waits" || _ok "$label: the load waits"
			rm -f "$WORK/fast"
			end_limit
			_wait_for_end "$started" 5 && _ok "$label: the load ends at the limit" || _ko "$label: the load ends at the limit"
		else
			_ko "$label: a time limit is started"
		fi
		assert_eq "$(si_log load | grep -c '^tmux')" 1 "$label: only the load's child calls tmux"
		: > "$WORK/open"
		finish_run load
		finish_children load
		assert_limit "$label"
		assert_prints_nothing "$label"
		assert_eq "$(tmuxp list-keys | grep -c 'scripts/restore.sh')" 1 "$label: loading goes on behind it"
		if [ "$value" = on ]; then assert_restored "$label" one two; else assert_not_restored "$label"; fi
		end_startup_case "$label"
	done
}

_has_polled() { _ended "$started" || { [ -e "$WORK/polls" ] && [ "$(grep -c "" "$WORK/polls")" -ge "$1" ]; }; }
_has_called() { [ -n "$(si_log load | grep '^tmux')" ]; }

# Killing the first client makes tmux read the config again, and lets the held calls of
# both loads go at the same moment. Here each has asked for the marker before one may go on.
# Then the second load waits for the end of the first: at the same time, the states of the
# sessions would hide that both restore.
two_loads() {
	local label="two loads of one server" run pattern
	cat > "$WORK/meet" <<-EOF
		wait_for() { for ((i = 0; i < 1200; i++)); do "\$@" && return; /bin/sleep 0.05; done; echo "no \$*"; exit 1; }
		asked() { [ -e '$WORK/asked.first' ] && [ -e '$WORK/asked.second' ]; }
		: > '$WORK/asked.'"\$SI_RUN"
		wait_for asked
		[ "\$SI_RUN" = first ] || wait_for [ -e '$WORK/first.ended' ]
	EOF
	new_server
	lone_snapshot one two
	count_restores
	for run in first second; do
		for pattern in 'tmux *@persist-startup' 'tmux *@persist-startup[!-]*'; do
			si_act "$run" after "$pattern" "$WORK/meet"
		done
	done
	start_run first "$PLUGIN_DIR/persist.tmux"
	start_run second "$PLUGIN_DIR/persist.tmux"
	finish_run first
	: > "$WORK/first.ended"
	finish_run second
	for run in first second; do
		assert_file "$WORK/asked.$run" "$label: the $run one asks for the marker"
		rm -f "$WORK/asked.$run"
	done
	rm -f "$WORK/first.ended"
	assert_eq "$(restores_begun)" 2 "$label: only one of them restores"
	assert_restored "$label" one two
	assert_eq "$(marker)" "done" "$label: the marker says that it is done"
	end_startup_case "$label"
}

# The new server has its own load, which is still to come.
server_replaced() {
	local label when
	for when in before after; do
		label="the server is replaced $when the marker is set"
		new_server
		lone_snapshot one
		si_hold claim load "$when" "$CLAIM"
		start_run load "$PLUGIN_DIR/persist.tmux"
		if held_at claim; then
			end_server
			start_server
			tmuxp set -g "$OPTION" on
			si_go claim
		fi
		finish_run load
		assert_not_restored "$label"
		load again
		assert_restored "$label, and then loads" one
		end_startup_case "$label"
	done
}

age_limit() {
	local label age clock
	for age in 60 59; do
		label="the server is $age s old"
		new_server
		lone_snapshot one
		si_clock epoch $(($(start_time) + age))
		load
		if [ "$age" = 59 ]; then assert_restored "$label" one; else assert_not_restored "$label"; fi
		end_startup_case "$label"
	done

	for clock in works fails; do
		label="the server is 2 minutes old, date $clock"
		new_server
		lone_snapshot one
		# tmux is made to say that it started earlier.
		cat > "$WORK/earlier" <<-EOF
			file='$WORK/si/control/out.'\$PPID
			/usr/bin/sed 's/$(start_time)/$(($(start_time) - 120))/g' "\$file" > "\$file.new" && /bin/mv "\$file.new" "\$file"
		EOF
		si_act load after 'tmux *start_time*' "$WORK/earlier"
		[ "$clock" = works ] || si_fail load 'date*' fail
		load
		assert_not_restored "$label"
		end_startup_case "$label"
	done

	label="the first call is answered late"
	new_server
	lone_snapshot one
	si_hold call load before 'tmux *'
	start_run load "$PLUGIN_DIR/persist.tmux"
	if held_at call; then
		si_clock epoch +90
		si_go call
	fi
	finish_run load
	assert_restored "$label" one
	end_startup_case "$label"
}

# The option is turned on while the server runs.
turned_on_later() {
	local label="turned on later" run
	new_server off
	lone_snapshot one
	attach_control_client _bootstrap
	load
	tmuxp set -g "$OPTION" on
	assert_not_restored "$label, not loaded again"
	si_clock epoch +90
	load late
	assert_not_restored "$label"
	assert_eq "$(late_messages late)" 1 "$label: a message says when it applies"
	assert_eq "$(run_messages late | wc -l | tr -d ' ')" 1 "$label: there is no other message"
	load later
	tmuxp set -g "$OPTION" off
	load off
	tmuxp set -g "$OPTION" on
	load on
	assert_not_restored "$label, loaded again"
	assert_eq "$(late_messages later)$(run_messages off)$(late_messages on)" 00 "$label: the message comes once"
	detach_all_control_clients
	end_startup_case "$label"

	# Both loads get the answer to their first call at the same time, then to their second,
	# and so on. So both have looked before one can note that the message was shown.
	label="turned on later, two loads at once"
	new_server off
	lone_snapshot one
	attach_control_client _bootstrap
	load
	tmuxp set -g "$OPTION" on
	si_clock epoch +90
	mkdir "$WORK/steps"
	cat > "$WORK/step" <<-EOF
		[ "\$SI_RUN" = first ] && other=second || other=first
		until [ -e '$WORK/steps/both' ]; do /bin/sleep 0.02; done
		n=1; while ! /bin/mkdir "$WORK/steps/\$SI_RUN.\$n" 2>/dev/null; do n=\$((n + 1)); done
		for ((i = 0; i < 250; i++)); do
			[ -e "$WORK/steps/\$other.\$n" ] && { : > "$WORK/steps/met.\$n"; exit; }
			kill -0 "\$(cat "$WORK/runs/\$other.pid" 2>/dev/null)" 2>/dev/null || exit 0
			/bin/sleep 0.02
		done
	EOF
	for run in first second; do
		si_act "$run" after 'tmux *' "$WORK/step"
		start_run "$run" "$PLUGIN_DIR/persist.tmux"
	done
	: > "$WORK/steps/both"
	finish_run first
	finish_run second
	assert_ne "$(ls "$WORK/steps" | grep -c met)" 0 "$label: they go side by side"
	remove_own "$WORK/steps"
	assert_eq $(($(late_messages first) + $(late_messages second))) 1 "$label: the message comes once"
	assert_not_restored "$label"
	detach_all_control_clients
	end_startup_case "$label"

	label="turned on later, without a client"
	new_server off
	lone_snapshot one
	load
	tmuxp set -g "$OPTION" on
	si_clock epoch +90
	load late
	assert_eq "$(late_messages late)" 1 "$label: a message says when it applies"
	end_startup_case "$label"

	# Within a minute. Once it has restored, nothing makes it restore again.
	label="turned on soon"
	new_server off
	lone_snapshot one
	load
	tmuxp set -g "$OPTION" on
	load soon
	assert_restored "$label" one
	tmuxp kill-session -t "$(id_of one):"
	tmuxp set -g "$OPTION" off
	load off
	tmuxp set -g "$OPTION" on
	load on
	assert_only_sessions "$label, off and on again: the closed session stays closed"
	assert_eq "$(run_messages soon)$(run_messages off)$(run_messages on)" "" "$label: there is no message"
	end_startup_case "$label"

	label="turned on from the start"
	new_server
	lone_snapshot one
	attach_control_client _bootstrap
	load
	tmuxp kill-session -t "$(id_of one):"
	load soon
	assert_only_sessions "$label, loaded again soon: the closed session stays closed"
	si_clock epoch +90
	load late
	assert_only_sessions "$label, loaded again after a minute: the closed session stays closed"
	assert_eq "$(restores_of_one)" 1 "$label: it was restored once"
	assert_eq "$(run_messages load)$(run_messages soon)$(run_messages late)" "" "$label: there is no message"
	detach_all_control_clients
	end_startup_case "$label"
}
restores_of_one() { starts_of saved_one; }

# The load is ended after it has set the marker, and before its restore has begun.
ended_before_restore() {
	local label when signal
	for when in "right after the marker is set" "as the restore starts" "right after the marker is set, by HUP"; do
		label="the load is ended $when"
		case "$when" in *HUP) signal=HUP ;; *) signal=TERM ;; esac
		new_server
		lone_snapshot one two
		case "$when" in
			right*) si_hold point load after "$CLAIM" ;;
			*) si_hold point load before 'tmux display-message -p #{pid}*' ;;
		esac
		start_group load "$PLUGIN_DIR/persist.tmux"
		if held_at point; then
			assert_eq "$(marker)" 1 "$label: the marker is set by then"
			kill_group "$started" "$signal"
			finish_children load
		fi
		finish_run load
		assert_eq "$(marker)" "done" "$label: the marker says that it is done"
		load again
		assert_only_sessions "$label, loaded again"
		assert_eq "$(marker)" "done" "$label, loaded again: the marker stays as it was"
		new_idle one
		assert_saves "$label" one
		restore_run all quiet all
		assert_started_once "$label, restore.sh all" saved_two
		end_startup_case "$label"
	done
}

# Only the load is ended by TERM, and its restore goes on.
ended_without_restore() {
	local label="the load is ended, its restore goes on" child
	new_server
	lone_snapshot a_first m_later
	si_hold first load before 'tmux *new-session*'
	start_run load "$PLUGIN_DIR/persist.tmux"
	if held_at first; then
		child="$(pgrep -P "$started" -f 'persist\.tmux _load')"
		assert_eq "$(echo "$child" | grep -c '^[0-9][0-9]*$')" 1 "setup: the process that loads"
		[ -z "$child" ] || kill -TERM $child
		new_idle m_later
		assert_skips "$label" m_later
		assert_eq "$(marker)" 1 "$label: the marker stays until the restore ends"
		si_go first
	fi
	finish_run load
	finish_children load
	assert_restored "$label" a_first m_later
	assert_eq "$(marker)" "done" "$label: the marker says that it is done"
	end_startup_case "$label"
}

# Only restore.sh is ended, before it can do anything about the marker itself. After KILL,
# nobody knows how far it came, so automatic saves stay paused.
restore_ended_alone() {
	local label signal child
	for signal in TERM KILL; do
		label="only restore.sh is ended by $signal as it starts"
		new_server
		lone_snapshot a_first m_later
		si_hold point load before 'tmux display-message -p #{pid}*'
		start_run load "$PLUGIN_DIR/persist.tmux"
		if held_at point; then
			child="$(pgrep -P "$(pgrep -P "$started" -f 'persist\.tmux _load')" -f 'restore\.sh')"
			assert_eq "$(echo "$child" | grep -c '^[0-9][0-9]*$')" 1 "$label: setup: the process that restores"
			[ -z "$child" ] || kill "-$signal" $child
			si_go point
		fi
		finish_run load
		finish_children load
		assert_only_sessions "$label"
		new_idle m_later
		if [ "$signal" = TERM ]; then
			assert_eq "$(marker)" "done" "$label: the marker says that it is done"
			assert_saves "$label" m_later
		else
			assert_eq "$(marker)" 1 "$label: the marker stays"
			assert_skips "$label" m_later
		fi
		end_startup_case "$label"
	done
}

# The second load is ended by TERM right after it has asked for the marker, which the first
# one holds. That must not end the first one's claim.
second_load_ended() {
	local label="a second load is ended while the first one restores"
	new_server
	lone_snapshot a_first m_later
	si_hold first load before 'tmux *new-session*'
	si_hold second other after "$CLAIM"
	start_run load "$PLUGIN_DIR/persist.tmux"
	if held_at first; then
		start_group other "$PLUGIN_DIR/persist.tmux"
		if held_at second; then
			kill_group "$started" TERM
			finish_children other
		fi
		finish_run other
		assert_eq "$(marker)" 1 "$label: the marker stays until the restore ends"
		new_idle m_later
		assert_skips "$label" m_later
		si_go first
	fi
	finish_run load
	assert_restored "$label" a_first m_later
	assert_eq "$(marker)" "done" "$label: the marker says that it is done"
	end_startup_case "$label"
}

# The first load takes longer than a minute, here for a session that is live already.
loaded_again_meanwhile() {
	local label="loaded again while the first load still works"
	new_server
	tmuxp set -g @persist-auto-restore on
	attach_control_client _bootstrap
	new_idle one
	lone_snapshot one two
	si_hold live load before 'tmux *split-window*'
	start_run load "$PLUGIN_DIR/persist.tmux"
	if held_at live; then
		si_clock epoch +90
		load late
		assert_eq "$(run_messages late)" "" "$label: there is no message"
		assert_started saved_two 0 "$label: the second load does not restore"
		si_clock epoch real
		si_go live
	fi
	finish_run load
	assert_restored "$label" one two
	assert_eq "$(marker)" "done" "$label: the marker says that it is done"
	si_clock epoch +90
	load later
	assert_eq "$(run_messages load)$(run_messages later)" "" "$label: there is no message afterwards"
	detach_all_control_clients
	end_startup_case "$label"
}

startup_setup
run_cases no_call_is_answered two_loads server_replaced ended_before_restore ended_without_restore \
	restore_ended_alone second_load_ended age_limit turned_on_later loaded_again_meanwhile
restore_teardown
finish
