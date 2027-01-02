# The state of a session, kept in its option @persist-session:
#   unset                    not looked at yet, its hook restore may be due
#   restoring-<pid>-<epoch>  a restore owns it
#   unfinished               its restore stopped halfway
#   done-<epoch>             a restore created panes here and finished then
#   done                     nothing pending
# A <target> is a session target that ends in ":".
#
# If the caller sets SERVER_PID, a session on any other server counts as gone: it can
# have the same id. The pid is checked in the same tmux command as the state.

# Prints the state, or nothing if it is unset. Fails if the session is gone.
session_state() { # target
	local answer pid
	# "display-message" alone succeeds without the session, and a format would also give a
	# global value.
	answer="$(tmux has-session -t "$1" \; display-message -p "#{pid}" \; show-options -qv -t "$1" @persist-session 2>/dev/null)" || return 1
	pid="${answer%%$'\n'*}"
	[ "$pid" = "${SERVER_PID-$pid}" ] || return 1
	answer="${answer#"$pid"}"
	printf '%s\n' "${answer#$'\n'}"
}

# True if a call printed the line "persist-<word>-<own pid>". A hook of the user can print
# other lines in the same call.
call_printed() { # word output
	[[ $'\n'"$2"$'\n' == *$'\n'"persist-$1-$$"$'\n'* ]]
}

# Changes the state only if it is the expected one (empty: unset). tmux runs the
# comparison and the change as one step.
session_state_set() { # target expected new
	# Someone can set a state by hand, and tmux would expand a format in it.
	[[ "$2" != *[!A-Za-z0-9-]* ]] || return 1
	# By id, because tmux parses the command and a name can have quotes.
	local id="$(tmux display-message -p -t "$1" "#{session_id}" 2>/dev/null)"
	[ -n "$id" ] || return
	local pid="#{pid}"
	local condition="#{&&:#{==:#{pid},${SERVER_PID-$pid}},#{==:#{@persist-session},$2}}"
	local change="set-option -t '$id:' @persist-session '$3' ; display-message -p persist-changed-$$"
	call_printed changed "$(tmux if-shell -F -t "$id:" "$condition" "$change" 2>/dev/null)"
}

# True if the process in a "restoring-" state is a running restore.sh, or if that
# can't be checked.
restore_owner_alive() { # state
	local pid command
	[[ "$1" =~ ^restoring-[0-9]+- ]] || return 0
	pid="${1#restoring-}"
	pid="${pid%%-*}"
	kill -0 "$pid" 2>/dev/null || return 1
	command="$(ps -ww -o args= -p "$pid" 2>/dev/null)" || return 0
	[[ "$command" == *restore.sh* ]]
}

# True while the run of "restore.sh all" that set @persist-restoring-all is working. After
# KILL the option stays, and another process can get the number later. So one that was started
# after the option was set does not count. The states don't use this: if the clock jumps, a
# restore that is working would lose its session to another one. Here only the pause ends.
# If ps can't tell, the run counts as working: a save that is skipped can be made up for, a
# latest snapshot that was replaced by an empty session can't.
restore_by_hand_works() { # value
	local pid started now
	[ -n "$1" ] && restore_owner_alive "$1" || return
	[[ "$1" =~ ^restoring-([0-9]+)-([0-9]+)-all$ ]] || return 0
	pid="${BASH_REMATCH[1]}"
	started="${BASH_REMATCH[2]}"
	now="$(date +%s)"   # before ps, which can take long
	# [[days-]hours:]minutes:seconds
	[[ "$(ps -o etime= -p "$pid" 2>/dev/null)" =~ ^\ *((([0-9]+)-)?([0-9]+):)?([0-9]+):([0-9]+)\ *$ ]] || return 0
	# Both times are rounded.
	[ $(( ((10#${BASH_REMATCH[3]:-0} * 24 + 10#${BASH_REMATCH[4]:-0}) * 60 + 10#${BASH_REMATCH[5]}) * 60 + 10#${BASH_REMATCH[6]} + 2 )) -ge $((now - started)) ]
}

# Fails if an automatic save must skip the session: a restore owns it, stopped
# halfway, is less than a minute old, or is still due, also from a restore of all sessions.
autosave_allowed() { # target name
	local state age created marks by_hand
	state="$(session_state "$1")" || return 1
	case "$state" in
		unfinished|restoring-*)
			return 1 ;;
		done-*)
			[[ "$state" =~ ^done-[0-9]+$ ]] || return 0
			age=$(( $(date +%s) - 10#${state#done-} ))
			[ "$age" -lt 0 ] || [ "$age" -ge 60 ] ;;
		"")
			[ -e "$(last_session_file "$2")" ] || return 0
			[ "$(tmux show-option -gqv "$startup_option" 2>/dev/null)" != "1" ] || return 1
			# Ends with its process: once a run by hand was killed, nothing restores the session.
			by_hand="$(tmux show-option -gqv "$restoring_all_option" 2>/dev/null)"
			! restore_by_hand_works "$by_hand" || return 1
			tmux show-hooks -g session-created 2>/dev/null | \grep -qF "restore.sh" || return 0
			# Not with display-message: without the session, that ends the server of tmux 3.2a.
			read -r created marks <<< "$(tmux list-windows -t "$1" -F "#{session_created} #{@persist-marks}" 2>/dev/null)"
			# Without the marks nothing tells whether the hook has run already.
			[ -n "$created" ] && [ "$marks" != "1" ] && [ $(( $(date +%s) - created )) -ge 60 ] ;;
	esac
}

# Creates a private work folder for one save or restore, and sets PERSIST_STAGING.
staging_create() { # save|restore
	export PERSIST_STAGING
	PERSIST_STAGING="$(mktemp -d "$(persist_dir)/.$1.XXXXXX" 2>/dev/null)"
}

staging_empty() {
	rm -r "$PERSIST_STAGING" 2>/dev/null
	mkdir -m 0700 "$PERSIST_STAGING"
}

# Removes the work folders that killed saves and restores left.
remove_old_staging() {
	local folder
	# A session's files can have such a name too, but they are no folders.
	find "$(persist_dir)/" -maxdepth 1 -type d \( -name ".save.*" -o -name ".restore.*" \) -mmin +60 2>/dev/null |
		while IFS= read -r folder; do
			rm -r "$folder"
		done
}
