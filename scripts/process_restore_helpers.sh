restore_pane_processes_enabled() {
	local restore_processes="$(get_tmux_option "$restore_processes_option" "$restore_processes")"
	if [ "$restore_processes" == "false" ]; then
		return 1
	else
		return 0
	fi
}

restore_pane_process() {
	local pane_full_command="$1"
	local session_name="$2"
	local window_number="$3"
	local pane_index="$4"
	local dir="$5"
	local pane_command="$6"
	local command inline_strategy
	if _process_should_be_restored "$pane_full_command" "$session_name" "$window_number" "$pane_index" "$pane_command"; then
		# Purely cosmetic (so an attached client visually follows along as
		# processes relaunch pane by pane) - send-keys below already targets
		# the pane directly by its full "session:window.pane" address, so
		# the process itself restores correctly either way. Skipped with no
		# attached client (e.g. a boot-time "restore everything" with
		# nobody watching): switch-client fails loudly ("no current
		# client") in that case, and the unqualified select-pane right
		# after it - relying on switch-client having set the "current"
		# window - would otherwise mark some pane active in whatever
		# unrelated window tmux considers "current" server-side.
		if tmux list-clients 2>/dev/null | \grep -q .; then
			tmux switch-client -t "${session_name}:${window_number}"
			tmux select-pane -t "$pane_index"
		fi

		# The pane's shell parses what is typed below, so every part that comes
		# from the snapshot is quoted. Only inline strategies, which the user
		# wrote, are typed as they are. A command that can't be typed safely is
		# not restored.
		inline_strategy="$(_get_inline_strategy "$pane_full_command" "$pane_command")" || return # might not be defined
		if [ -n "$inline_strategy" ]; then
			# inline strategy exists
			# check for additional "expansion" of inline strategy, e.g. `vim` to `vim -S`
			if _strategy_exists "$inline_strategy"; then
				local strategy_file="$(_get_strategy_file "$inline_strategy")"
				inline_strategy="$("$strategy_file" "$pane_full_command" "$dir")"
				inline_strategy="$(_quote_saved_words "$inline_strategy" "$pane_full_command")" || return
			fi
			command="$inline_strategy"
		elif _strategy_exists "$pane_full_command"; then
			local strategy_file="$(_get_strategy_file "$pane_full_command")"
			local strategy_command="$("$strategy_file" "$pane_full_command" "$dir")"
			command="$(_quote_saved_words "$strategy_command" "$pane_full_command")" || return
		else
			# just invoke the saved command
			command="$(_quote_saved_words "$pane_full_command" "$pane_full_command")" || return
		fi
		# "-l" and "--": the text is never read as a key name or an option
		tmux send-keys -t "${session_name}:${window_number}.${pane_index}" -l -- "$command"
		tmux send-keys -t "${session_name}:${window_number}.${pane_index}" "C-m"
	fi
}

# private functions below

# Prints $1, text taken from the saved command $2, so that any shell (bash, zsh,
# fish, dash, tcsh) reads each word literally. Words made only of safe characters
# are printed as they are.
#
# Fails on control characters: typed into a pane they are key presses, whatever
# the quotes around them. So are the bytes of other non-ASCII characters where the
# locale is not UTF-8, e.g. tcsh deletes a word on the second byte of "\303\210".
#
# The save strategies lose the original quotes, so words are split at spaces. The
# exception is linux_procfs, which saves bash's "%q " output. If $2 looks like
# that, $1 is unescaped first, which keeps the original words.
_quote_saved_words() {
	printf '%s\n' "$2" "$1" | LC_ALL=C awk -v charmap="$(locale charmap 2>/dev/null)" '
		function end_word(   i, c, quoted, rest) {
			if (!in_word) return
			rest = word
			if (charmap == "UTF-8") gsub(/\302[\240-\277]|[\303-\364][\200-\277]+/, "", rest)
			if (rest ~ /[\200-\377]/) failed = 1
			# Unsafe only in some places: "=" and "%" first in a word, "=" in the
			# command name (an assignment), "==" and ":=" (zsh).
			if (word ~ /^[A-Za-z0-9_@%+=:,.\/-]+$/ && word !~ /^[=%]|==|:=/ && (count || word !~ /=/)) {
				quoted = word
			} else {
				# \047 is a single quote. fish reads backslashes inside single
				# quotes and tcsh reads "!" there, so both go outside, escaped.
				for (i = 1; i <= length(word); i++) {
					c = substr(word, i, 1)
					quoted = quoted (index("\047\\!", c) ? "\047\\" c "\047" : c)
				}
				quoted = "\047" quoted "\047"
			}
			line = line (count++ ? " " : "") quoted
			word = ""
			in_word = 0
		}
		NR == 1 {
			escaped = /^((\\[] !"#$&\047()*,;<>?[\\^`{|}~]|\$\047([^\047\\]|\\.)*\047|\047\047|[^] !"$&\047()*;<>?[\\^`{|}])+ )+$/
			next
		}
		NR > 2 || /[\001-\037\177]/ { failed = 1; exit }
		{
			for (i = 1; i <= length($0); i++) {
				c = substr($0, i, 1)
				if (c == " " && !ansi) { end_word(); continue }
				in_word = 1
				if (escaped && c == "\\") {
					c = substr($0, ++i, 1)
					# Inside $\047...\047, letters and codes below 200 (octal) are
					# control characters. The others are bytes of a UTF-8 character.
					if (ansi && c ~ /[2-3]/) {
						c = sprintf("%c", c * 64 + substr($0, i + 1, 1) * 8 + substr($0, i + 2, 1))
						i += 2
					} else if (ansi && c ~ /[A-Za-z0-9]/) {
						failed = 1
						exit
					}
				} else if (escaped && c == "$") {
					ansi = 1
					i++
					c = ""
				} else if (escaped && c == "\047") {
					# closes $\047, or is one half of an empty word
					ansi = 0
					c = ""
				}
				word = word c
			}
			end_word()
		}
		END { if (failed) exit 1; print line }
	'
}

_process_should_be_restored() {
	local pane_full_command="$1"
	local session_name="$2"
	local window_number="$3"
	local pane_index="$4"
	local pane_command="$5"
	if is_pane_registered_as_existing "$session_name" "$window_number" "$pane_index"; then
		# Scenario where pane existed before restoration, so we're not
		# restoring the proces either.
		return 1
	elif ! pane_exists "$session_name" "$window_number" "$pane_index"; then
		# pane number limit exceeded, pane does not exist
		return 1
	elif _restore_all_processes; then
		return 0
	elif _process_on_the_restore_list "$pane_full_command" "$pane_command"; then
		return 0
	else
		return 1
	fi
}

_restore_all_processes() {
	local restore_processes="$(get_tmux_option "$restore_processes_option" "$restore_processes")"
	if [ "$restore_processes" == ":all:" ]; then
		return 0
	else
		return 1
	fi
}

_process_on_the_restore_list() {
	local pane_full_command="$1"
	local pane_command="$2"
	# TODO: make this work without eval
	eval set $(_restore_list)
	local proc
	local match
	for proc in "$@"; do
		match="$(_get_proc_match_element "$proc")"
		if _proc_matches_full_command "$pane_full_command" "$match" "$pane_command"; then
			return 0
		fi
	done
	return 1
}

_proc_matches_full_command() {
	local pane_full_command="$1"
	local match="$2"
	local pane_command="$3" # might not be defined
	if _proc_starts_with_tildae "$match"; then
		match="$(remove_first_char "$match")"
		# regex matching the command makes sure `$match` string is somewhere in the command string
		if [[ "$pane_full_command" =~ ($match) ]]; then
			return 0
		fi
	else
		# regex matching the command makes sure process is a "word"
		if [[ "$pane_full_command" =~ (^${match} ) ]] || [[ "$pane_full_command" =~ (^${match}$) ]]; then
			return 0
		fi
		# Same check against the executable's basename, so an absolute-path
		# launch (e.g. `/opt/claude-code/bin/claude`, produced when a small PATH
		# wrapper exec's the real binary) still matches a bare entry like
		# `claude` on the restore list.
		_program_path_has_space "$pane_full_command" "$pane_command" && return 1
		local command_basename="$(_command_basename "$pane_full_command")"
		if [[ "$command_basename" =~ (^${match} ) ]] || [[ "$command_basename" =~ (^${match}$) ]]; then
			return 0
		fi
	fi
	return 1
}

# `/opt/top secret/deploy 200` looks like `/opt/top` with arguments. The name tmux
# saw running tells them apart where it is the executable's (macOS). On Linux tmux
# also cuts it at the space ("top"), so there the command still matches `top`.
_program_path_has_space() {
	local pane_full_command="$1"
	local pane_command="$2"
	local rest="${pane_full_command#* } "
	local path=" ${rest%%"/$pane_command "*}"
	[ -n "$pane_command" ] &&
		[ "$(_command_basename "$pane_full_command")" != "$pane_command" ] &&
		[ "$path" != " $rest" ] && [[ "$path" != *" /"* ]]
}

_get_proc_match_element() {
	echo "$1" | sed "s/${inline_strategy_token}.*//"
}

_get_proc_restore_element() {
	echo "$1" | sed "s/.*${inline_strategy_token}//"
}

# given full command: 'ruby /Users/john/bin/my_program arg1 arg2'
# and inline strategy: '~bin/my_program->my_program *'
# returns: 'arg1 arg2'
_get_command_arguments() {
	local pane_full_command="$1"
	local match="$2"
	if _proc_starts_with_tildae "$match"; then
		match="$(remove_first_char "$match")"
	fi
	echo "$pane_full_command" | sed "s,^.*${match}[^ ]* *,,"
}

_get_proc_restore_command() {
	local pane_full_command="$1"
	local proc="$2"
	local match="$3"
	local restore_element="$(_get_proc_restore_element "$proc")"
	if [[ "$restore_element" =~ " ${inline_strategy_arguments_token}" ]]; then
		# replaces "*" with command arguments
		local command_arguments="$(_get_command_arguments "$pane_full_command" "$match")"
		command_arguments="$(_quote_saved_words "$command_arguments" "$pane_full_command")" || return
		local before="${restore_element%%"$inline_strategy_arguments_token"*}"
		local after="${restore_element#*"$inline_strategy_arguments_token"}"
		# Quotes don't protect the arguments if "*" is itself inside quotes.
		if [[ "$command_arguments" == *\'* ]] && _ends_inside_quotes "$before"; then
			return 1
		fi
		echo "${before}${command_arguments}${after}"
	else
		echo "$restore_element"
	fi
}

# Removes everything that is complete, so only an unclosed quote is left.
_ends_inside_quotes() {
	[ -n "$(echo "$1" | sed -E "s/[^\"'\`\\\\]|\\\\.|'[^']*'|\"([^\"\\\\]|\\\\.)*\"|\`[^\`]*\`//g")" ]
}

_restore_list() {
	local user_processes="$(get_tmux_option "$restore_processes_option" "$restore_processes")"
	local default_processes="$(get_tmux_option "$default_proc_list_option" "$default_proc_list")"
	if [ -z "$user_processes" ]; then
		# user didn't define any processes
		echo "$default_processes"
	else
		echo "$default_processes $user_processes"
	fi
}

_proc_starts_with_tildae() {
	[[ "$1" =~ (^~) ]]
}

_get_inline_strategy() {
	local pane_full_command="$1"
	local pane_command="$2"
	# TODO: make this work without eval
	eval set $(_restore_list)
	local proc
	local match
	for proc in "$@"; do
		if [[ "$proc" =~ "$inline_strategy_token" ]]; then
			match="$(_get_proc_match_element "$proc")"
			if _proc_matches_full_command "$pane_full_command" "$match" "$pane_command"; then
				_get_proc_restore_command "$pane_full_command" "$proc" "$match" || return
			fi
		fi
	done
}

_strategy_exists() {
	local pane_full_command="$1"
	local strategy="$(_get_command_strategy "$pane_full_command")"
	if [ -n "$strategy" ]; then # strategy set?
		local strategy_file="$(_get_strategy_file "$pane_full_command")"
		[ -e "$strategy_file" ] # strategy file exists?
	else
		return 1
	fi
}

_get_command_strategy() {
	local pane_full_command="$1"
	local command="$(_just_command "$pane_full_command")"
	local strategy="$(get_tmux_option "${restore_process_strategy_option}${command}" "")"
	if [ -z "$strategy" ]; then
		# Fall back to the executable's basename so an absolute-path launch
		# (exec-wrapper packaging) resolves the strategy registered for the
		# bare command name (e.g. `claude` -> `claude_session.sh`).
		local command_basename="$(_command_basename "$pane_full_command")"
		if [ "$command_basename" != "$command" ]; then
			strategy="$(get_tmux_option "${restore_process_strategy_option}${command_basename}" "")"
		fi
	fi
	echo "$strategy"
}

_just_command() {
	echo "$1" | cut -d' ' -f1
}

# Basename of the command being run (first token of the full command), so
# matching and strategy lookup work whether the pane was launched as a bare
# command (`claude`) or via an absolute path (`/opt/.../claude`).
_command_basename() {
	local command="$(_just_command "$1")"
	echo "${command##*/}"
}

_get_strategy_file() {
	local pane_full_command="$1"
	local strategy="$(_get_command_strategy "$pane_full_command")"
	# Strategy files are named by the bare command (`claude_session.sh`), so use
	# the basename even when the pane was launched by absolute path.
	local command="$(_command_basename "$pane_full_command")"
	echo "$CURRENT_DIR/../strategies/${command}_${strategy}.sh"
}
