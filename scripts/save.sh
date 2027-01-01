#!/usr/bin/env bash

CURRENT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"

source "$CURRENT_DIR/target_helpers.sh"
source "$CURRENT_DIR/variables.sh"
source "$CURRENT_DIR/helpers.sh"
source "$CURRENT_DIR/spinner_helpers.sh"
source "$CURRENT_DIR/state_helpers.sh"

# delimiters
d=$'\t'
delimiter=$'\t'

# Arguments (any order):
#   quiet         - produce no output (used by hooks)
#   all           - save every session (used by the auto-save-on-exit hooks,
#                   which fire without a "current session" to target)
#   <session>     - save this session instead of the current one
#   -- <session>  - the same, whatever the name says (it may be "all" or "quiet")
# Without "all" or a session argument the session the client is attached to is
# saved.
SCRIPT_OUTPUT=""
SAVE_SESSION=""
SAVE_TARGET=""        # "<id>:" of the session being saved, empty if there is none
SAVE_ALL="false"
NAME_REQUIRED="false" # after "--", an empty name does not mean the current session
while [ "$#" -gt 0 ]; do
	case "$1" in
		quiet) SCRIPT_OUTPUT="quiet" ;;
		all) SAVE_ALL="true" ;;
		--) NAME_REQUIRED="true"; SAVE_SESSION="$2"; shift ;;
		*) SAVE_SESSION="$1" ;;
	esac
	shift
done
# Before any session is looked up: on another server, its id is another session's.
SERVER_PID="$(tmux display-message -p "#{pid}")"
if [ "$SAVE_ALL" != "true" ]; then
	if [ -z "$SAVE_SESSION" ] && [ "$NAME_REQUIRED" != "true" ]; then
		SAVE_SESSION="$(tmux display-message -p "#{client_session}")"
	fi
	SAVE_TARGET="$(session_id_by_name "$SAVE_SESSION")" && SAVE_TARGET="$SAVE_TARGET:"
fi

# While FAILED_CALLS names a file, failed tmux calls are noted there, with the pane
# or window that FAILED_FOR says they were for.
FAILED_CALLS=""
FAILED_FOR="-"
tmux() {
	command tmux -u "$@" && return
	local status=$?
	note_failure
	return "$status"
}
note_failure() {
	[ -z "$FAILED_CALLS" ] || echo "$FAILED_FOR" >> "$FAILED_CALLS"
}

grouped_sessions_format() {
	local format
	format+="#{session_grouped}"
	format+="${delimiter}"
	format+="#{session_group}"
	format+="${delimiter}"
	format+="#{session_id}"
	format+="${delimiter}"
	format+="#{session_name}"
	echo "$format"
}

pane_format() {
	local format
	format+="pane"
	format+="${delimiter}"
	format+="#{session_name}"
	format+="${delimiter}"
	format+="#{window_index}"
	format+="${delimiter}"
	format+="#{window_active}"
	format+="${delimiter}"
	format+=":#{window_flags}"
	format+="${delimiter}"
	format+="#{pane_index}"
	format+="${delimiter}"
	format+="#{pane_title}"
	format+="${delimiter}"
	# A directory's name can have newlines and tabs, which would add lines and fields.
	format+=":#{s/["$'\n\t'"]/?/:pane_current_path}"
	format+="${delimiter}"
	format+="#{pane_active}"
	format+="${delimiter}"
	format+="#{pane_current_command}"
	format+="${delimiter}"
	format+="#{pane_pid}"
	format+="${delimiter}"
	format+="#{history_size}"
	echo "$format"
}

window_format() {
	local format
	format+="window"
	format+="${delimiter}"
	format+="#{session_name}"
	format+="${delimiter}"
	format+="#{window_id}"
	format+="${delimiter}"
	format+="#{window_index}"
	format+="${delimiter}"
	format+=":#{window_name}"
	format+="${delimiter}"
	format+="#{window_active}"
	format+="${delimiter}"
	format+=":#{window_flags}"
	format+="${delimiter}"
	format+="#{window_layout}"
	echo "$format"
}

dump_panes_raw() {
	tmux list-panes -s -t "$SAVE_TARGET" -F "$(pane_format)"
}

dump_windows_raw(){
	tmux list-windows -t "$SAVE_TARGET" -F "$(window_format)"
}

toggle_window_zoom() {
	local target="$1"
	tmux resize-pane -Z -t "$target"
}

_save_command_strategy_file() {
	local save_command_strategy="$(get_tmux_option "$save_command_strategy_option" "$default_save_command_strategy")"
	local strategy_file="$CURRENT_DIR/../save_command_strategies/${save_command_strategy}.sh"
	local default_strategy_file="$CURRENT_DIR/../save_command_strategies/${default_save_command_strategy}.sh"
	if [ -e "$strategy_file" ]; then # strategy file exists?
		echo "$strategy_file"
	else
		echo "$default_strategy_file"
	fi
}

# Prints the locale to run the strategy in, or nothing if the current one will do. In
# others, ps on macOS prints "é" as "M-CM-)". Linux lists "C.UTF-8" as "C.utf8".
strategy_locale() {
	[ "$(locale charmap 2>/dev/null)" != "UTF-8" ] || return
	locale -a 2>/dev/null | LC_ALL=C awk '
		{ name = tolower($0); sub(/utf-8$/, "utf8", name); listed[name] = $0 }
		END { print ("c.utf8" in listed ? listed["c.utf8"] : listed["en_us.utf8"]) }
	'
}

pane_full_command() {
	local pane_pid="$1" strategy_locale="$2"
	local strategy_file="$(_save_command_strategy_file)"
	# execute strategy script to get pane full command
	if [ -n "$strategy_locale" ]; then
		LC_ALL="$strategy_locale" "$strategy_file" "$pane_pid"
	else
		"$strategy_file" "$pane_pid"
	fi
}

number_nonempty_lines_on_screen() {
	local pane_id="$1"
	tmux capture-pane -pJ -t "$pane_id" |
		sed '/^$/d' |
		wc -l |
		sed 's/ //g'
}

# tests if there was any command output in the current pane
pane_has_any_content() {
	local pane_id="$1"
	local history_size="$(tmux display -p -t "$pane_id" -F "#{history_size}")"
	local cursor_y="$(tmux display -p -t "$pane_id" -F "#{cursor_y}")"
	# doing "cheap" tests first
	[ "$history_size" -gt 0 ] || # history has any content?
		[ "$cursor_y" -gt 0 ] || # cursor not in first line?
		[ "$(number_nonempty_lines_on_screen "$pane_id")" -gt 1 ]
}

# True when the trailing content of the pane is a shell prompt rather than a live
# full-screen program - the cursor is at or below the last non-blank row. That
# covers both an idle shell (cursor on its prompt) and a shell that just exited
# via Ctrl-d/EOF (cursor jumped past the prompt to the bottom). It is false only
# when the cursor sits ABOVE the last content, i.e. a full-screen app (vim, less)
# is drawing - exactly when the trailing lines must not be treated as a prompt.
# Capture the visible rows without -J so row indices line up with #{cursor_y}.
pane_prompt_at_bottom() {
	local pane_id="$1"
	local cursor_y="$(tmux display -p -t "$pane_id" -F "#{cursor_y}")"
	local last_row="$(tmux capture-pane -ep -t "$pane_id" |
		awk -v esc="$(printf '\033')" '
			function visible(s) {
				gsub(esc "\\[[0-9;?]*[ -/]*[@-~]", "", s)
				gsub(esc "\\][^\007]*\007", "", s)
				gsub(/[ \t]+$/, "", s)
				return s
			}
			{ if (visible($0) != "") last = NR }
			END { print last - 1 }')"
	[ "$cursor_y" -ge "$last_row" ] 2>/dev/null
}

capture_pane_contents() {
	local pane_id="$1"
	local start_line="-$2"
	local pane_contents_area="$3"
	local file="$4"
	local FAILED_FOR="$pane_id"
	if pane_has_any_content "$pane_id"; then
		if [ "$pane_contents_area" = "visible" ]; then
			start_line="0"
		fi
		# Drop trailing blank lines (incl. escape-only prompt redraws) so a
		# Ctrl-d exit doesn't leave a gap of empty lines in the snapshot. When the
		# pane's trailing content is a shell prompt (idle, or just exited via EOF),
		# drop that prompt too: the restored shell redraws its own, so keeping it
		# yields a duplicate that piles up across save/restore cycles.
		local filter="strip_trailing_blank_lines"
		pane_prompt_at_bottom "$pane_id" && filter="strip_trailing_prompt"
		tmux capture-pane -epJ -S "$start_line" -t "$pane_id" |
			"$filter" > "$file" || note_failure
	fi
}

get_active_window_index() {
	local session_id="$1"
	tmux list-windows -t "$session_id:" -F "#{window_flags} #{window_index}" |
		awk '$1 ~ /\*/ { print $2; }'
}

get_alternate_window_index() {
	local session_id="$1"
	tmux list-windows -t "$session_id:" -F "#{window_flags} #{window_index}" |
		awk '$1 ~ /-/ { print $2; }'
}

# The original of a group is its oldest session, the one with the lowest id. Ids are
# compared as numbers: "$10" is newer than "$9".
dump_grouped_sessions() {
	local current_session_group=""
	local original_session sessions
	sessions="$(tmux list-sessions -F "$(grouped_sessions_format)")" || return
	printf '%s\n' "$sessions" |
		grep "^1" |
		cut -c 3- |
		LC_ALL=C sort -t "$d" -k 1,1 -k 2.2,2n |
		while IFS=$d read -r session_group session_id session_name; do
			if [ "$session_group" != "$current_session_group" ]; then
				# this session is the original/first session in the group
				original_session="$session_name"
				current_session_group="$session_group"
			else
				# this session "points" to the original session
				active_window_index="$(get_active_window_index "$session_id")"
				alternate_window_index="$(get_alternate_window_index "$session_id")"
				echo "grouped_session${d}${session_name}${d}${original_session}${d}:${alternate_window_index}${d}:${active_window_index}"
			fi
		done
	return 0
}

# Emits the single "grouped_session" line for the given session, if it is a
# grouped (secondary) session. Reads the pre-computed dump from the environment.
dump_grouped_session_line() {
	local session="$1"
	echo "$GROUPED_SESSIONS_DUMP" |
		session="$session" awk 'BEGIN { FS="\t" } $1 == "grouped_session" && $2 == ENVIRON["session"]'
}

# translates pane pid to process command running inside a pane
dump_panes() {
	local full_command strategy_locale="$(strategy_locale)"
	dump_panes_raw |
		while IFS=$d read -r line_type session_name window_number window_active window_flags pane_index pane_title dir pane_active pane_command pane_pid history_size; do
			# not saving panes from grouped sessions
			if is_session_grouped "$session_name"; then
				continue
			fi
			full_command="$(pane_full_command "$pane_pid" "$strategy_locale")"
			# Never saved in part: a newline or tab would also forge a layout line
			# or field.
			case "$full_command" in *$'\n'*|*$'\t'*) full_command="" ;; esac
			# The path is a single tab-delimited field and restore always quotes it
			# (`-c "$dir"`), so it is stored verbatim. It used to go through an
			# unquoted `echo $dir`, which collapsed consecutive spaces, so a path
			# containing them failed to restore. Paths with single spaces did restore.
			# (tmux-resurrect#548)
			printf '%s\n' "${line_type}${d}${session_name}${d}${window_number}${d}${window_active}${d}${window_flags}${d}${pane_index}${d}${pane_title}${d}${dir}${d}${pane_active}${d}${pane_command}${d}:${full_command}"
		done
}

dump_windows() {
	dump_windows_raw |
		while IFS=$d read -r line_type session_name window_id window_index window_name window_active window_flags window_layout; do
			[ "$line_type" = "window" ] || continue
			# not saving windows from grouped sessions
			if is_session_grouped "$session_name"; then
				continue
			fi
			FAILED_FOR="$window_id"
			automatic_rename="$(tmux show-window-options -vt "$window_id" automatic-rename)"
			# If the option was unset, use ":" as a placeholder.
			[ -z "${automatic_rename}" ] && automatic_rename=":"
			echo "${line_type}${d}${session_name}${d}${window_index}${d}${window_name}${d}${window_active}${d}${window_flags}${d}${window_layout}${d}${automatic_rename}"
		done
}

dump_pane_contents() {
	local pane_contents_area="$(get_tmux_option "$pane_contents_area_option" "$default_pane_contents_area")"
	tmux list-panes -s -t "$SAVE_TARGET" -F "#{pane_id}${d}#{window_index}${d}#{pane_index}${d}#{history_size}" |
		while IFS=$d read -r pane_id window_number pane_index history_size; do
			capture_pane_contents "$pane_id" "$history_size" "$pane_contents_area" \
				"$(pane_contents_file "save" "$1:$window_number.$pane_index")"
		done
}

# Builds the session's snapshot in the staging area: ./layout (+ ./pane_contents/).
stage_session() {
	local session="$1" layout_file="$(snapshot_layout_file "save")"
	staging_empty
	local FAILED_CALLS="$PERSIST_STAGING/failed_calls"

	if is_session_grouped "$session"; then
		# grouped sessions share the original session's layout, so we only
		# record the grouping itself - never panes, windows or pane contents.
		dump_grouped_session_line "$session" > "$layout_file"
	else
		{
			dump_panes
			dump_windows
		} > "$layout_file"
		if [ "$CAPTURE_PANE_CONTENTS" = "on" ]; then
			mkdir -p "$(pane_contents_dir "save")"
			dump_pane_contents "$session"
		fi
	fi
}

# One line per pane: ids, position, and what identifies the session (its id and
# creation time, and the server's pid, because a new server gives out the same ids
# again), and its name. Fails if the session is gone.
list_live_panes() {
	tmux list-panes -s -t "$SAVE_TARGET" -F "#{pane_id}${d}#{window_id}${d}#{window_index}${d}#{pane_index}${d}#{session_id} #{session_created} #{pid}${d}#{session_name}" 2>/dev/null
}

# True if a call for the staged snapshot failed. Calls for a pane or window that is no
# longer among the live ones ($1) don't count: it closed in the meantime.
staging_failed() {
	local live="$1" id
	while IFS= read -r id; do
		[[ "$id" == "-" || "$d${live//$'\n'/$d}$d" == *"$d$id$d"* ]] && return
	done 2>/dev/null < "$PERSIST_STAGING/failed_calls"
	return 1
}

# Prints what the staged layout has: "grouped", or its panes and windows by index.
# Fails if it is no usable layout of session $1.
staged_layout() {
	SAVED_NAME="$1" awk -F'\t' '
		$1 == "grouped_session" && $3 != "" && $5 ~ /^:[0-9]+$/ { grouped = 1; print "grouped" }
		$1 == "pane" { pane = 1; print "pane", $3, $6 }
		$1 == "window" { window = 1; print "window", $3 }
		($1 == "pane" || $1 == "window") && $2 "" != ENVIRON["SAVED_NAME"] "" { foreign = 1 }
		END { exit !(grouped || (pane && window && !foreign)) }
	' "$(snapshot_layout_file "save")"
}

# Stages the session. Fails if the staged files must not become its snapshot, because
# the session or the server is gone or was replaced, or because a needed call failed.
# Returns 2 if the session no longer has the name $1, under which it is staged.
stage_complete_session() {
	local session="$1" live before identity staged attempt result
	live="$(list_live_panes)" || return
	identity="$(cut -f 5 <<< "$live" | head -1)"
	[ "${identity##* }" = "$SERVER_PID" ] || return
	for attempt in 1 2 3; do
		before="$live"
		result=1
		stage_session "$session"
		live="$(list_live_panes)" || return
		[ "$(cut -f 5 <<< "$live" | head -1)" = "$identity" ] || return
		[ "$(cut -f 6 <<< "$live" | head -1)" = "$session" ] || return 2
		staging_failed "$live" && continue
		staged="$(staged_layout "$session")" || continue
		result=0
		# If panes or windows were opened, closed or moved in the meantime, try again.
		# A session where that never stops is saved as it was staged last.
		[ "$live" = "$before" ] || continue
		[ "$staged" = "grouped" ] && break
		[ "$(sort <<< "$staged")" = "$(awk -F'\t' '{ print "pane", $3, $4 }
			!seen[$3]++ { print "window", $3 }' <<< "$live" | sort)" ] && break
	done
	rm -f "$PERSIST_STAGING/failed_calls"
	return "$result"
}

# Prints the session's state. Fails if the session is gone, also if another server has
# one with the same id now.
live_state() {
	[ "$(tmux display-message -p "#{pid}" 2>/dev/null)" = "$SERVER_PID" ] && session_state "$SAVE_TARGET"
}

# Whether the state $1 lets this save go ahead: 0, 3 if an automatic save has to skip
# the session, or 4 if a running restore keeps a manual one away.
state_allows_save() {
	if show_output; then
		[[ "$1" != restoring-* ]] || ! restore_owner_alive "$1" || return 4
	else
		autosave_allowed "$SAVE_TARGET" "$session" || return 3
	fi
}

# The last check of a save: 2 if the state has changed since the session was staged.
state_still_allows_save() {
	local now
	now="$(live_state)" || return 1
	state_allows_save "$now" || return
	[ "$now" = "$state" ] || return 2
}

# Says that automatic saving is paused because a restore was killed. Once a client has
# seen it, the state keeps it from being said again.
report_interrupted_restore() {
	local message="tmux-persist: the restore of '$session' was interrupted. Automatic saving of it is paused until you restore it again or save it with the save key."
	if display_message "$message"; then
		session_state_set "$SAVE_TARGET" "$state" "unfinished"
	else
		echo "$message" >&2
	fi
}

# Saves one session as a single snapshot file, "<session>_<timestamp>.tgz",
# bundling its layout and (when enabled) its pane contents. Leaves the staging area to
# save_or_note. Returns 0 only if the session has a snapshot of this moment, 3 or 4 if
# its state does not allow saving (see state_allows_save), and 1 or 2 if that failed.
save_session() {
	local session="$1" name state old attempt status
	local user_umask="$(umask)"

	for attempt in 1 2 3; do
		state="$(live_state)" || return 1
		name="$(session_name_by_id "${SAVE_TARGET%:}")" || return 1
		if [ "$name" != "$session" ]; then
			session="$name"
			# The list of groups has the old name.
			GROUPED_SESSIONS_DUMP="$(dump_grouped_sessions)" || return 1
			get_grouped_sessions "$GROUPED_SESSIONS_DUMP"
		fi
		old="$(snapshot_last "$session")"
		if ! show_output && [[ "$state" == restoring-* ]] && ! restore_owner_alive "$state"; then
			report_interrupted_restore
			return 3
		fi
		state_allows_save "$state" || return

		# The staged files must be private, but the hook below gets the user's own umask.
		umask 077
		stage_complete_session "$session"
		status=$?
		umask "$user_umask"
		[ "$status" -ne 2 ] || continue
		[ "$status" -eq 0 ] || return 1

		execute_hook "post-save-layout" "$(snapshot_layout_file "save")"

		snapshot_create "$session" "$old" state_still_allows_save
		status=$?
		[ "$status" -eq 2 ] || break
	done
	if [ "$status" -eq 0 ] && show_output; then
		session_state_set "$SAVE_TARGET" "$state" "done"
	fi
	return "$status"
}

SAVED="false"         # whether at least one session was saved
NOT_SAVED=""          # for the message
MISSING=""            # the message, if there is no session of the given name
SKIPPED=""            # same, for sessions the user chose not to save
UNSAVED_SESSIONS=()   # both kinds, and those skipped because of their state

# Saves a session and notes the outcome. In a subshell, so that a user hook that exits
# ends only that. What save_session returned is told by a file, because the exit status
# can be the hook's. Without input, or a hook could read the list of sessions.
save_or_note() {
	local session="$1" result

	# Skip unnamed (numeric-named) sessions, but only if the user explicitly
	# opts out of saving them (@persist-save-unnamed off) - saved normally by
	# default, like any other session, so nothing is ever silently dropped out
	# of the box. Saving throwaway sessions litters the persist dir with
	# "8_<ts>" snapshots - opting out trades that clutter for a narrow residual
	# risk (see is_session_unnamed, variables.sh).
	if [ "$(get_tmux_option "$save_unnamed_option" "$default_save_unnamed")" != "on" ] \
		&& is_session_unnamed "$session"; then
		UNSAVED_SESSIONS+=("$session")
		SKIPPED+="${SKIPPED:+, }'$session'"
		return
	fi

	staging_create "save" &&
		( save_session "$session"; echo $? > "$PERSIST_STAGING/result" ) < /dev/null
	result="$(cat "$PERSIST_STAGING/result" 2>/dev/null)"
	if [ "$result" = 0 ]; then
		SAVED="true"
	else
		UNSAVED_SESSIONS+=("$session")
		case "$result" in
			3) ;;   # not a failure
			4) NOT_SAVED+="${NOT_SAVED:+, }'$session' (it is being restored)" ;;
			*) NOT_SAVED+="${NOT_SAVED:+, }'$session'" ;;
		esac
	fi
	[ -z "$PERSIST_STAGING" ] || rm -rf "$PERSIST_STAGING"
	unset PERSIST_STAGING   # a user's hook can start a restore
}

save_all() {
	local session sessions="$SAVE_TARGET" retention_read="false"
	# Whatever was listed before a failure may not be all.
	if [ "$SAVE_ALL" = "true" ] && ! sessions="$(tmux list-sessions -F "#{session_id} #{session_name}" 2>/dev/null)"; then
		NOT_SAVED="tmux did not answer"
		return
	fi
	if [ -z "$sessions" ]; then
		if [ -n "$SAVE_SESSION" ] || [ "$NAME_REQUIRED" = "true" ]; then
			MISSING="no session named $SAVE_SESSION"
		else   # e.g. invoked with no attached client and no session arg
			NOT_SAVED="no session found"
		fi
		return
	fi
	# Now, because another server, with other settings, could be running at the end.
	read_retention && retention_read="true"

	# Compute grouped-session info. It is needed so that panes/windows belonging
	# to a grouped session are skipped (they share the original session's
	# layout). Both are exported so save_session and its subshells can read them.
	export GROUPED_SESSIONS_DUMP CAPTURE_PANE_CONTENTS
	if [ "$_PERSIST_DIR_READ" != "true" ] || ! GROUPED_SESSIONS_DUMP="$(dump_grouped_sessions)" ||
		! CAPTURE_PANE_CONTENTS="$(get_tmux_option "$pane_contents_option" "$default_pane_contents")"; then
		NOT_SAVED="tmux did not answer"
		return
	fi
	get_grouped_sessions "$GROUPED_SESSIONS_DUMP"
	ensure_persist_dir
	remove_old_staging

	if [ "$SAVE_ALL" = "true" ]; then
		# Used by the auto-save-on-exit hooks: tmux gives no "current session"
		# on detach, so save every live session to be safe.
		while IFS= read -r session; do
			SAVE_TARGET="${session%% *}:"
			save_or_note "${session#* }"
		done <<< "$sessions"
	else
		save_or_note "$SAVE_SESSION"
	fi

	# Drop snapshots that are now too old, but none of a session that was to be saved
	# and was not: they are all it has.
	if [ "$SAVED" = "true" ] && [ "$retention_read" = "true" ]; then
		prune_all_old_backups "${UNSAVED_SESSIONS[@]}"
	fi

	( execute_hook "post-save-all" )   # a hook that exits must not skip the message
}

show_output() {
	[ "$SCRIPT_OUTPUT" != "quiet" ]
}

main() {
	if supported_tmux_version_ok; then
		if show_output; then
			start_spinner "Saving..." ""   # what to say at the end is not known yet
		fi
		save_all
		if show_output; then
			stop_spinner
			if [ -n "$MISSING" ]; then
				display_message "tmux-persist: $MISSING"
			elif [ -n "$NOT_SAVED" ]; then
				display_message "tmux-persist: not saved: $NOT_SAVED"
			elif [ "$SAVED" != "true" ]; then
				display_message "tmux-persist: not saved: $SKIPPED (unnamed, and $save_unnamed_option is off)"
			else
				display_message "Tmux environment saved!${SKIPPED:+ Skipped unnamed: $SKIPPED}"
			fi
		elif [ -n "$MISSING$NOT_SAVED" ]; then
			echo "tmux-persist: ${MISSING:-not saved: $NOT_SAVED}" >&2
		fi
	fi
	return 0   # also if nobody saw the message, or run-shell shows "returned 1"
}
main
