#!/usr/bin/env bash

# The same file does the work as a child. tmux waits for this process before it runs the
# first client's command, so it ends after 55 s at the latest. It must not call tmux: if
# the first client dies, tmux can hold a call until this process has ended.
if [ "$1" != "_load" ]; then
	"$BASH" "${BASH_SOURCE[0]}" _load "$(date +%s)" < /dev/null > /dev/null 2>&1 &
	child=$!
	sleep 55 < /dev/null > /dev/null 2>&1 &
	limit=$!
	# Without "wait", bash 3.2 prints that the sleep was terminated.
	trap '{ kill "$limit"; wait "$limit"; } 2>/dev/null' EXIT
	while kill -0 "$child" && kill -0 "$limit"; do
		sleep 0.1
	done 2>/dev/null
	exit 0
fi
LOAD_TIME="$2"

CURRENT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"

source "$CURRENT_DIR/scripts/target_helpers.sh"
source "$CURRENT_DIR/scripts/variables.sh"
source "$CURRENT_DIR/scripts/helpers.sh"
source "$CURRENT_DIR/scripts/state_helpers.sh"

# The commands of keys and hooks are run by sh. The quotes are for a space in the path.
set_save_bindings() {
	local key_bindings=$(get_tmux_option "$save_option" "$default_save_key")
	local key
	for key in $key_bindings; do
		tmux bind-key "$key" run-shell "'$CURRENT_DIR/scripts/save.sh'"
	done
}

set_restore_bindings() {
	local key_bindings=$(get_tmux_option "$restore_option" "$default_restore_key")
	local key
	for key in $key_bindings; do
		tmux bind-key "$key" run-shell "'$CURRENT_DIR/scripts/restore.sh'"
	done
}

set_default_strategies() {
	tmux set-option -gq "${restore_process_strategy_option}irb" "default_strategy"
	tmux set-option -gq "${restore_process_strategy_option}mosh-client" "default_strategy"
	tmux set-option -gq "${restore_process_strategy_option}claude" "session"
	tmux set-option -gq "${restore_process_strategy_option}codex" "session"
	tmux set-option -gq "${restore_process_strategy_option}copilot" "session"
	tmux set-option -gq "${restore_process_strategy_option}cursor-agent" "session"
	tmux set-option -gq "${restore_process_strategy_option}agy" "session"
	tmux set-option -gq "${restore_process_strategy_option}gemini" "session"
	tmux set-option -gq "${restore_process_strategy_option}opencode" "session"
}

set_script_path_options() {
	tmux set-option -gq "$save_path_option" "$CURRENT_DIR/scripts/save.sh"
	tmux set-option -gq "$restore_path_option" "$CURRENT_DIR/scripts/restore.sh"
	# Cross-compat with tmux-continuum's periodic autosave, which only knows
	# this legacy option name and only ever invokes it with a bare "quiet".
	# Points at a wrapper, not save.sh directly - see
	# scripts/continuum_save_compat.sh.
	tmux set-option -gq "$continuum_save_path_option" "$CURRENT_DIR/scripts/continuum_save_compat.sh"
	# Same idea for continuum's boot-time restore, which invokes this legacy
	# option name with no arguments at all - see
	# scripts/continuum_restore_compat.sh and docs/continuum_compat.md.
	tmux set-option -gq "$continuum_restore_path_option" "$CURRENT_DIR/scripts/continuum_restore_compat.sh"
}

set_save_on_exit_hooks() {
	local hook
	if [ "$(get_tmux_option "$save_on_exit_option" "$default_save_on_exit")" = "on" ]; then
		# Save every session: on detach/close tmux exposes no "current session"
		# to target, so "all" is the only reliable choice here.
		local save_command="run-shell \"'$CURRENT_DIR/scripts/save.sh' quiet all\""
		# Replace (not append) so re-sourcing the config does not stack duplicate
		# hooks.
		for hook in client-detached session-closed; do
			tmux set-hook -g "$hook" "$save_command"
		done
	else
		# Disabled: remove our hooks so toggling off actually takes effect.
		for hook in client-detached session-closed; do
			tmux set-hook -gu "$hook" 2>/dev/null
		done
	fi
}

# Installs the hook that restores a new session. If it was not installed yet, or the marks
# are not set, the sessions that exist already need a look too.
LOOK_AT_EXISTING="false"
set_auto_restore_hook() {
	if [ "$(get_tmux_option "$auto_restore_option" "$default_auto_restore")" = "on" ]; then
		if [ "$(tmux show-option -gqv "$marks_option")" != "1" ] ||
			! tmux show-hooks -g session-created 2>/dev/null | \grep -qF "restore.sh"; then
			LOOK_AT_EXISTING="true"
			tmux set-option -g "$marks_option" ""
		fi
		# When a session is created, restore its saved contents (quietly: most new
		# sessions have no snapshot). tmux pastes the value into a string that sh
		# runs, so pass the session's id ("$12"), never its name. Replace, not
		# append, to stay idempotent across config reloads.
		tmux set-hook -g session-created \
			"run-shell \"'$CURRENT_DIR/scripts/restore.sh' _hook '_server_pid=#{pid}' '_session_id=#{hook_session}' quiet\"" 2>/dev/null
	else
		tmux set-hook -gu session-created 2>/dev/null
		tmux set-option -g "$marks_option" ""
	fi
}

# The session that starts the server is created before the hook can be installed.
# Restores the sessions that are as new as that. Every other one gets a state that says
# that nothing is pending. A session created after the list was made has its own hook.
restore_existing_sessions_once() {
	[ "$LOOK_AT_EXISTING" = "true" ] || return
	local sessions now id created state
	SERVER_PID="$(tmux display-message -p "#{pid}" 2>/dev/null)"   # see state_helpers.sh
	sessions="$(tmux list-sessions -F "#{session_id} #{session_created}" 2>/dev/null)"
	now="$(date +%s)"
	while read -r id created; do
		[ -n "$id" ] && [ $((now - created)) -lt 60 ] || continue
		if ! state="$(session_state "$id:")"; then
			# Only the session is gone, or the server.
			[ "$(tmux display-message -p "#{pid}" 2>/dev/null)" = "$SERVER_PID" ] || return
			continue
		fi
		[ -n "$state" ] ||
			"$CURRENT_DIR/scripts/restore.sh" "_server_pid=$SERVER_PID" "_session_id=$id" quiet < /dev/null
	done <<< "$sessions"
	while read -r id created; do
		[ -z "$id" ] || session_state_set "$id:" "" "done"
	done <<< "$sessions"
	on_server set-option -g "$marks_option" 1
}

# If the user still has any old @resurrect-* options set, they keep working
# (see get_tmux_option), but advise migrating - once per server.
#
# Excludes $continuum_save_path_option/$continuum_restore_path_option:
# neither is a user-set legacy config option, they're tmux-continuum's own
# integration points, which set_script_path_options sets itself on every
# load (see there). Without this exclusion, those self-set options would
# match "^@resurrect-" starting on the plugin's *second* load onward (the
# first load runs this check before set_script_path_options sets them) and
# fire a false "you have legacy options" warning for every user, continuum
# or not - and since this is a one-shot warning gated by
# @persist-legacy-warned, it would also permanently suppress the real
# warning for anyone who later sets an actual legacy option, since the
# one-shot flag would already be burned.
warn_legacy_options() {
	[ "$(tmux show-option -gqv @persist-legacy-warned)" = "1" ] && return
	if tmux show-options -g 2>/dev/null |
		\grep -v "^${continuum_save_path_option} " |
		\grep -v "^${continuum_restore_path_option} " |
		\grep -q '^@resurrect-'; then
		tmux set-option -g @persist-legacy-warned 1
		tmux display-message "tmux-persist: '@resurrect-*' options are deprecated - rename them to '@persist-*'."
	fi
}

# Sets a marker if the condition is empty. Fails if it is not, or on another server. tmux
# checks and sets in one step, because two loads of one server can be here at once: if the
# first client dies, tmux reads the config again.
set_marker_once() { # option condition [other option] [its value]
	local condition="#{&&:#{==:#{pid},$SERVER_PID},#{==:$2,}}"
	call_printed marked "$(tmux if-shell -F "$condition" \
		"set-option -g $1 1 ;${3:+ set-option -g $3 $4 ;} display-message -p persist-marked-$$" 2>/dev/null)"
}

# With @persist-startup-restore on, restores every saved session, once per server. Only a
# new server whose socket is called "default" does that. It is claimed early and done last:
# until then automatic saves wait, and another load sees that this server has its restore.
STARTUP_SERVER=""   # the server, if this load got the claim
claim_startup_restore() {
	local start
	[[ "${TMUX%,*,*}" == */default ]] || return
	[ "$(get_tmux_option "$startup_restore_option" "$default_startup_restore")" = "on" ] || return
	# The server that loaded the config. Another one on this socket loads its own.
	local SERVER_PID="${TMUX%,*}"
	SERVER_PID="${SERVER_PID##*,}"
	start="$(tmux display-message -p "#{start_time}" 2>/dev/null)"
	[ -n "$start" ] && [ -n "$LOAD_TIME" ] || return   # the age is not known
	if [ $((LOAD_TIME - start)) -ge 60 ]; then
		set_marker_once "$startup_late_option" "#{$startup_option}#{$startup_late_option}" &&
			display_message "tmux-persist: $startup_restore_option applies from the next server start."
		return
	fi
	# bash runs this only after the command that is running then, also after a restore.sh.
	trap 'end_own_claim; exit' TERM HUP
	set_marker_once "$startup_option" "#{$startup_option}" "$startup_owner_option" "$$" &&
		STARTUP_SERVER="$SERVER_PID"
}

restore_at_startup() {
	[ -n "$STARTUP_SERVER" ] || return
	"$CURRENT_DIR/scripts/restore.sh" "_server_pid=$STARTUP_SERVER" quiet all
	# It has done this itself, unless it ended very early. After KILL the saves stay paused.
	[ $? -eq 137 ] || end_own_claim
}

# Only tmux knows whether this load got the claim: a signal can come before the answer.
# Another load can hold it, and its restore can still be running.
end_own_claim() {
	tmux if-shell -F "#{==:#{$startup_option} #{$startup_owner_option},1 $$}" "set-option -g $startup_option done" 2>/dev/null
}

main() {
	warn_legacy_options
	# On an unsupported tmux too: the keys then show why nothing is saved or restored.
	set_save_bindings
	set_restore_bindings
	"$CURRENT_DIR/scripts/check_tmux_version.sh" "$SUPPORTED_VERSION" || return 0
	claim_startup_restore
	set_default_strategies
	set_script_path_options
	set_save_on_exit_hooks
	set_auto_restore_hook
	migrate_legacy_snapshots
	read_retention && prune_all_old_backups
	restore_cutoff >/dev/null
	restore_existing_sessions_once
	restore_at_startup
	return 0
}
main
