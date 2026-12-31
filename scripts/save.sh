#!/usr/bin/env bash

CURRENT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"

source "$CURRENT_DIR/variables.sh"
source "$CURRENT_DIR/helpers.sh"
source "$CURRENT_DIR/spinner_helpers.sh"

# delimiters
d=$'\t'
delimiter=$'\t'

# Arguments (any order):
#   quiet         - produce no output (used by hooks)
#   all           - save every session (used by the auto-save-on-exit hooks,
#                   which fire without a "current session" to target)
#   <session>     - save this session instead of the current one
# Without "all" or a session argument the session the client is attached to is
# saved.
SCRIPT_OUTPUT=""
SAVE_SESSION=""
SAVE_ALL="false"
for arg in "$@"; do
	case "$arg" in
		quiet) SCRIPT_OUTPUT="quiet" ;;
		all) SAVE_ALL="true" ;;
		*) SAVE_SESSION="$arg" ;;
	esac
done
if [ "$SAVE_ALL" != "true" ] && [ -z "$SAVE_SESSION" ]; then
	SAVE_SESSION="$(tmux display-message -p "#{client_session}")"
fi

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
	format+=":#{pane_current_path}"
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

# The ":" after a session name makes tmux read all of it as the session. Without
# it, "2" can mean window 2 and "a.b" pane b of window a.
dump_panes_raw() {
	tmux list-panes -s -t "$1:" -F "$(pane_format)"
}

dump_windows_raw(){
	tmux list-windows -t "$1:" -F "$(window_format)"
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

pane_full_command() {
	local pane_pid="$1"
	local strategy_file="$(_save_command_strategy_file)"
	# execute strategy script to get pane full command
	$strategy_file "$pane_pid"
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
			"$filter" > "$(pane_contents_file "save" "$pane_id")"
	fi
}

get_active_window_index() {
	local session_name="$1"
	tmux list-windows -t "$session_name:" -F "#{window_flags} #{window_index}" |
		awk '$1 ~ /\*/ { print $2; }'
}

get_alternate_window_index() {
	local session_name="$1"
	tmux list-windows -t "$session_name:" -F "#{window_flags} #{window_index}" |
		awk '$1 ~ /-/ { print $2; }'
}

dump_grouped_sessions() {
	local current_session_group=""
	local original_session
	tmux list-sessions -F "$(grouped_sessions_format)" |
		grep "^1" |
		cut -c 3- |
		sort |
		while IFS=$d read session_group session_id session_name; do
			if [ "$session_group" != "$current_session_group" ]; then
				# this session is the original/first session in the group
				original_session="$session_name"
				current_session_group="$session_group"
			else
				# this session "points" to the original session
				active_window_index="$(get_active_window_index "$session_name")"
				alternate_window_index="$(get_alternate_window_index "$session_name")"
				echo "grouped_session${d}${session_name}${d}${original_session}${d}:${alternate_window_index}${d}:${active_window_index}"
			fi
		done
}

# Emits the single "grouped_session" line for the given session, if it is a
# grouped (secondary) session. Reads the pre-computed dump from the environment.
dump_grouped_session_line() {
	local session="$1"
	echo "$GROUPED_SESSIONS_DUMP" |
		awk -v s="$session" 'BEGIN { FS="\t" } $1 == "grouped_session" && $2 == s'
}

# translates pane pid to process command running inside a pane
dump_panes() {
	local full_command
	dump_panes_raw "$1" |
		while IFS=$d read line_type session_name window_number window_active window_flags pane_index pane_title dir pane_active pane_command pane_pid history_size; do
			# Same as in dump_windows.
			[ "$line_type" = "pane" ] || continue
			# not saving panes from grouped sessions
			if is_session_grouped "$session_name"; then
				continue
			fi
			full_command="$(pane_full_command $pane_pid)"
			# The path is a single tab-delimited field and restore always quotes it
			# (`-c "$dir"`), so it is stored verbatim. It used to go through an
			# unquoted `echo $dir`, which collapsed consecutive spaces, so a path
			# containing them failed to restore. Paths with single spaces did restore.
			# (tmux-resurrect#548)
			echo "${line_type}${d}${session_name}${d}${window_number}${d}${window_active}${d}${window_flags}${d}${pane_index}${d}${pane_title}${d}${dir}${d}${pane_active}${d}${pane_command}${d}:${full_command}"
		done
}

dump_windows() {
	dump_windows_raw "$1" |
		while IFS=$d read line_type session_name window_index window_name window_active window_flags window_layout; do
			# If the session closed after save_session checked its name, tmux may
			# list another one, whose name can contain newlines and forge lines.
			[ "$line_type" = "window" ] || continue
			# not saving windows from grouped sessions
			if is_session_grouped "$session_name"; then
				continue
			fi
			automatic_rename="$(tmux show-window-options -vt "${session_name}:${window_index}" automatic-rename)"
			# If the option was unset, use ":" as a placeholder.
			[ -z "${automatic_rename}" ] && automatic_rename=":"
			echo "${line_type}${d}${session_name}${d}${window_index}${d}${window_name}${d}${window_active}${d}${window_flags}${d}${window_layout}${d}${automatic_rename}"
		done
}

dump_pane_contents() {
	local pane_contents_area="$(get_tmux_option "$pane_contents_area_option" "$default_pane_contents_area")"
	dump_panes_raw "$1" |
		while IFS=$d read line_type session_name window_number window_active window_flags pane_index pane_title dir pane_active pane_command pane_pid history_size; do
			capture_pane_contents "${session_name}:${window_number}.${pane_index}" "$history_size" "$pane_contents_area"
		done
}

# Builds the session's snapshot in the staging area: ./layout (+ ./pane_contents/).
stage_session() {
	local session="$1" layout_file="$2"
	rm -rf "$(persist_dir)/save"
	mkdir -p "$(persist_dir)/save"

	if is_session_grouped "$session"; then
		# grouped sessions share the original session's layout, so we only
		# record the grouping itself - never panes, windows or pane contents.
		dump_grouped_session_line "$session" > "$layout_file"
	else
		{
			dump_panes   "$session"
			dump_windows "$session"
		} > "$layout_file"
		if [ "$CAPTURE_PANE_CONTENTS" = "on" ]; then
			mkdir -p "$(pane_contents_dir "save")"
			dump_pane_contents "$session"
		fi
	fi
}

# Compares the staged layout with the panes tmux lists now, after everything was
# staged. A server that still answers here also answered every earlier call, so a
# match means that nothing is missing, pane contents included.
# Returns 0 when complete, 1 when the session's panes or windows changed in the
# meantime, 2 when the session can't be listed (it or the server is gone).
check_staged_session() {
	local session="$1" layout_file="$2"
	local panes window_index pane_index name saved_name
	panes="$(tmux list-panes -s -t "$session:" -F "#{window_index}${d}#{pane_index}${d}#{session_name}" 2>/dev/null)" || return 2
	[ -n "$panes" ] || return 2
	# With the session gone, tmux may have picked another one with a similar name.
	while IFS=$d read -r window_index pane_index name; do
		[ "$name" = "$session" ] || return 2
	done <<< "$panes"

	if is_session_grouped "$session"; then
		awk -F'\t' '$1 == "grouped_session" && $3 != "" && $5 ~ /^:[0-9]+$/ { found = 1 }
			END { exit !found }' "$layout_file" 2>/dev/null || return 2
		return 0
	fi

	# The dump functions read names without -r, which drops backslashes.
	IFS=$d read saved_name <<< "$session"
	[ "$(printf '%s\n' "$panes" |
		awk -F'\t' '{ print "pane", $1, $2 } !seen[$1]++ { print "window", $1 }' | sort)" = \
	"$(SAVED_NAME="$saved_name" awk -F'\t' '
		$2 "" != ENVIRON["SAVED_NAME"] "" { next }
		$1 == "pane" { print "pane", $3, $6 }
		$1 == "window" { print "window", $3 }' "$layout_file" 2>/dev/null | sort)" ]
}

# Saves one session as a single snapshot file, "<session>_<timestamp>.tgz",
# bundling its layout and (when enabled) its pane contents. Fails if the session was
# not saved, except when "all" skips an unnamed one: the user asked for that.
save_session() {
	local session="$1"

	# Skip unnamed (numeric-named) sessions, but only if the user explicitly
	# opts out of saving them (@persist-save-unnamed off) - saved normally by
	# default, like any other session, so nothing is ever silently dropped out
	# of the box. Saving throwaway sessions litters the persist dir with
	# "8_<ts>" snapshots - opting out trades that clutter for a narrow residual
	# risk (see is_session_unnamed, variables.sh).
	if [ "$(get_tmux_option "$save_unnamed_option" "$default_save_unnamed")" != "on" ] \
		&& is_session_unnamed "$session"; then
		# Never silent when there's an actual chance of being seen: the narrow
		# residual case is_session_unnamed() can't rule out (the name
		# coincidentally matches this session's own hidden id counter) still
		# deserves a chance to be noticed and corrected - rename the session,
		# or set @persist-save-unnamed on. Warned only once per session (a
		# session-scoped option, not a file - it goes away on its own when
		# the session closes) so a long-lived throwaway session doesn't
		# re-nag on every detach/close - but only once the warning actually
		# had a client to show up in: display-message needs SOME client
		# attached somewhere on the server, `-t` or not, and a fully headless
		# auto-save (no client attached anywhere) has none. Not marking
		# "warned" on that failure means the next save attempt - possibly
		# with a real client attached - gets another chance to actually show
		# it, instead of the warning being silently lost to a save cycle
		# nobody could have seen it in anyway.
		# An unnamed session's name is its id. As a target, the bare number could
		# mean a window or pane of the current session.
		local target="\$$session:"
		if [ "$(tmux show-options -t "$target" -qv "$unnamed_warned_option" 2>/dev/null)" != "1" ]; then
			if display_message "tmux-persist: skipped saving unnamed session '$session' - set @persist-save-unnamed on to save sessions like this" "" "$target"; then
				tmux set-option -t "$target" "$unnamed_warned_option" 1 2>/dev/null
			fi
		fi
		[ "$SAVE_ALL" = "true" ]
		return
	fi

	local layout_file="$(snapshot_layout_file "save")"

	session_name_has_newline_or_tab "$session" && return 1

	# The staged files must be private, but the hook below gets the user's own umask.
	local user_umask="$(umask)"
	umask 077
	# Start over if a pane or window was opened or closed while it was being listed.
	local attempt staged
	for attempt in 1 2 3; do
		stage_session "$session" "$layout_file"
		check_staged_session "$session" "$layout_file"
		staged=$?
		[ "$staged" -eq 1 ] || break
	done
	umask "$user_umask"

	# Interrupted (e.g. the server is shutting down): keep the previous snapshot.
	if [ "$staged" -ne 0 ]; then
		rm -rf "$(persist_dir)/save"
		return 1
	fi

	# Again, now that everything is listed: a forged line of the expected type
	# passes the checks in dump_panes and dump_windows.
	if session_name_has_newline_or_tab "$session"; then
		rm -rf "$(persist_dir)/save"
		return 1
	fi

	execute_hook "post-save-layout" "$layout_file"

	snapshot_create "$session"
	local created=$?

	# remove the whole staging tree, not just its files
	rm -rf "$(persist_dir)/save"
	return "$created"
}

# Sessions that were requested but not saved, as "'a', 'b'".
NOT_SAVED=""
add_not_saved() {
	# tmux up to 3.1 allows newlines and tabs in names
	NOT_SAVED+="${NOT_SAVED:+, }'${1//[$'\n\t']/ }'"
}

save_all() {
	# Nothing to save (e.g. invoked with no attached client and no session arg).
	[ "$SAVE_ALL" = "true" ] || [ -n "$SAVE_SESSION" ] || return
	ensure_persist_dir
	# Compute grouped-session info. It is needed so that panes/windows belonging
	# to a grouped session are skipped (they share the original session's
	# layout). Both are exported so save_session and its subshells can read them.
	export GROUPED_SESSIONS_DUMP="$(dump_grouped_sessions)"
	get_grouped_sessions "$GROUPED_SESSIONS_DUMP"
	export CAPTURE_PANE_CONTENTS="off"
	capture_pane_contents_option_on && export CAPTURE_PANE_CONTENTS="on"

	if [ "$SAVE_ALL" = "true" ]; then
		# Used by the auto-save-on-exit hooks: tmux gives no "current session"
		# on detach, so save every live session to be safe.
		# In a subshell, so that a user hook that exits can't end the whole save.
		while IFS= read -r session; do
			( save_session "$session" ) || add_not_saved "$session"
		done < <(tmux list-sessions -F "#{session_name}" 2>/dev/null)
	else
		save_session "$SAVE_SESSION" || add_not_saved "$SAVE_SESSION"
	fi

	# Drop snapshots that are now too old, across all sessions.
	prune_all_old_backups

	execute_hook "post-save-all"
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
			if [ -n "$NOT_SAVED" ]; then
				display_message "tmux-persist: not saved: $NOT_SAVED"
			else
				display_message "Tmux environment saved!"
			fi
		fi
	fi
}
main
