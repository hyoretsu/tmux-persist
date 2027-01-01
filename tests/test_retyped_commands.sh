#!/usr/bin/env bash
# Restore types a pane's saved command line into a shell. The save strategies
# lose its quotes, so nothing in it may be read as shell syntax, whatever the
# shell, and an ordinary command must be typed as it was.

source "$(dirname "$0")/helpers/test_helpers.sh"

for locale in en_US.UTF-8 C.UTF-8; do
	[ "$(LC_ALL=$locale locale charmap 2>/dev/null)" = "UTF-8" ] && export LC_ALL="$locale" && break
done

# Every payload calls "pwned <id>" or writes to a file in BIN_DIR.
BIN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/persist-test-bin.XXXXXX")"
PWNED_LOG="$BIN_DIR/log"
: > "$PWNED_LOG"
printf '#!/bin/sh\necho "$1" >> "%s"\n' "$PWNED_LOG" > "$BIN_DIR/pwned"
# Stand-in for a restored program: records its arguments, one per line, in a file
# named after the first one.
cat > "$BIN_DIR/persist-view" <<EOF
#!/bin/sh
[ "\$1" = "$BIN_DIR/hold" ] && shift
printf '%s\n' "\$@" > "$BIN_DIR/tmp.\$1"
mv "$BIN_DIR/tmp.\$1" "$BIN_DIR/args.\$1"
EOF
# Waits until every pane shows a prompt: a shell that is still starting may lose
# what is typed into it.
cat > "$BIN_DIR/wait-for-prompts" <<'EOF'
#!/usr/bin/env bash
for pane in $(tmux list-panes -s -t "$1" -F '#{pane_id}'); do
	for _ in $(seq 50); do
		tmux capture-pane -p -t "$pane" | grep -q . && break
		sleep 0.1
	done
done
EOF
# Names that send-keys reads as a key and as an option.
for name in Home -l; do printf '#!/bin/sh\necho ran > "%s/args.%s"\n' "$BIN_DIR" "$name" > "$BIN_DIR/$name"; done
chmod +x "$BIN_DIR"/*

pwned()    { \grep -qx "$1" "$PWNED_LOG"; }
recorded() { cat "$BIN_DIR/args.$1" 2>/dev/null; }
words()    { printf '%s\n' "$@"; }

# --- what is typed, byte by byte ---

# The pane that gets every command records what arrives in it. Its program is the
# session's default-shell, so that it counts as an idle shell.
stop_here() { # reason
	_ko "setup: $1"
	teardown
	case "$BIN_DIR" in */persist-test-bin.*) rm -r "$BIN_DIR" ;; esac
	finish
	exit 1
}
setup
RECORD="$BIN_DIR/record"
: > "$RECORD"
CAT="$(type -P cat)"
typist="$(tmuxp new-session -d -P -F '#{session_id}' -s typist /bin/sh -c "stty raw -echo && : > '$BIN_DIR/recording' && exec '$CAT' >> '$RECORD'")"
tmuxp set-option -t "$typist:" default-shell "$CAT"
tmuxp set-option -t "$typist:" @persist-session "restoring-$$-1"
RECORDER="$(tmuxp list-panes -t "$typist:" -F '#{pane_id}')"
records() { [ -e "$BIN_DIR/recording" ] && [ "$(tmuxp list-panes -t "$typist:" -F '#{pane_current_command}')" = cat ]; }
poll_until 10 records || stop_here "a pane that records"
tmuxp run-shell "echo \"\$TMUX\" > '$BIN_DIR/TMUX'"
RECORDER_TMUX="$(cat "$BIN_DIR/TMUX")"
# Without $TMUX the product would reach the user's own server.
[[ "$RECORDER_TMUX" == */"$TEST_SOCKET",* ]] || stop_here "no test server (got '$RECORDER_TMUX')"

# restore.sh up to the line that starts it.
mkdir "$BIN_DIR/product"
cp -R "$PLUGIN_DIR/scripts" "$PLUGIN_DIR/strategies" "$BIN_DIR/product"
[ "$(\grep -cx main "$PLUGIN_DIR/scripts/restore.sh")" = 1 ] || stop_here "the line in restore.sh that calls main"
sed '/^main$/,$d' "$PLUGIN_DIR/scripts/restore.sh" > "$BIN_DIR/product/scripts/restore.sh"

# Lets restore type a saved command line, through the real tmux.
type_command() ( # command [@persist-processes] [dir]
	export TMUX="$RECORDER_TMUX"
	unset TMUX_PANE
	command="$1" processes="${2:-persist-view mosh-client irb}" dir="${3:-/nonexistent}"
	source "$BIN_DIR/product/scripts/restore.sh" quiet -- typist
	get_tmux_option() {
		case "$1" in
			@persist-processes) echo "$processes" ;;
			@persist-strategy-irb|@persist-strategy-mosh-client) echo default_strategy ;;
			@persist-strategy-vim|@persist-strategy-nvim) echo session ;;
			@persist-strategy-claude|@persist-strategy-codex|@persist-strategy-opencode) echo session ;;
			*) echo "$2" ;;
		esac
	}
	TARGET="$typist:" OWN_STATE="restoring-$$-1" CREATED_PANES=$'\t'"0.0 $RECORDER"$'\t'
	restore_pane_process "$command" typist 0 0 "$dir"
)
# Prints what arrived, without the Enter at its end. The mark is sent after it, so
# everything before the mark has arrived when the mark has.
MARK="<end of the command>"
mark_arrived() { LC_ALL=C \grep -qF "$MARK" "$RECORD"; }
typed() { # the same arguments
	local arrived
	: > "$RECORD"
	type_command "$@" >/dev/null
	tmuxp send-keys -t "$RECORDER" -l "$MARK"
	poll_until 10 mark_arrived || { echo "<nothing arrives>"; return; }
	# bash drops NUL bytes, and line breaks at the end of a "$(...)". So both are made visible.
	arrived="$(LC_ALL=C tr '\000' '\001' < "$RECORD")"
	arrived="${arrived%"$MARK"}"
	case "$arrived" in
		"") ;;
		$'\r'|*$'\n\r') printf '%s\n' "$arrived<extra Enter>" ;;
		*$'\r') printf '%s\n' "${arrived%$'\r'}" ;;
		*) printf '%s\n' "$arrived<no Enter>" ;;
	esac
}

ready="$(typed 'persist-view ready')"
[ "$ready" = 'persist-view ready' ] || stop_here "a plain command does not arrive as it is (got '$ready'). Does type_command still prepare what restore_pane_process needs?"

assert_unchanged() { assert_eq "$(typed "$1")" "$1" "typed as it was: $1"; }
assert_unchanged 'claude --resume 0b1c2d3e-4f50-6172-8394-a5b6c7d8e9f0 --model=opus'
assert_unchanged '/opt/claude-code/bin/claude --dangerously-skip-permissions -c'
assert_unchanged 'codex resume 0b1c2d3e'
assert_unchanged 'opencode -s ses_1 --port 80'
assert_unchanged 'vim -u NONE +12 /a/b-c_d.txt'
assert_unchanged 'tail -n 5 -f /var/log/x.log'
assert_unchanged 'persist-view -p 22 -o A=b user@host.example:dir 50% a,b x+y'
assert_eq "$(typed 'claude --model opus')" 'claude --model opus --continue' "agent strategy still applies"
assert_eq "$(typed 'mosh-client -# charm tmux at | 198.51.100.7 60001')" 'mosh charm tmux at' "mosh strategy still applies"
assert_eq "$(typed 'irb GREP_COLOR=34;47 RBENV_VERSION=1.9')" 'irb' "irb strategy still applies"
assert_eq "$(typed 'Home')" '' "a program that is not on the list is not typed"

# Only the words that need quotes get them.
assert_eq "$(typed 'tail -f a;pwned x')" "tail -f 'a;pwned' x" "raw command is quoted"
assert_eq "$(typed 'claude -p a;pwned x')" "claude -p 'a;pwned' x --continue" "agent strategy output is quoted"
assert_eq "$(typed 'mosh-client -# a;pwned x | 198.51.100.7 60001')" "mosh 'a;pwned' x" "mosh strategy output is quoted"
assert_eq "$(typed 'irb a;pwned x')" "irb 'a;pwned' x" "irb strategy output is quoted"
assert_eq "$(typed 'vim $(pwned x)')" "vim '\$(pwned' 'x)'" "vim strategy output is quoted"
mkdir "$BIN_DIR/a;pwned dir"
touch "$BIN_DIR/a;pwned dir/Session.vim"
assert_eq "$(typed 'vim $(pwned x)' '' "$BIN_DIR/a;pwned dir")" 'vim -S' "vim session is found in a hostile directory"
assert_eq "$(typed 'A=b vim' ':all:')" "'A=b' vim" "a program name is not read as an assignment"
assert_eq "$(typed 'less =ls ~root a==ls %1')" "less '=ls' '~root' 'a==ls' '%1'" "shell shortcuts are quoted"

# What tmux reads in a command line of its own: quotes, variables, formats, separators.
hostile=(
	"it's" "''" "'" '"' 'a"b"' "'\"'" 'a;' ';' 'a\;' ';;' '\' 'a\' '\\' "\\'" '\"' '\n' '\u0041' '\101'
	'$HOME' '${HOME}' '$(pwned)' '`pwned`' '#{pid}' '#{session_name}' '#(pwned)' '#S' '##' '#[x]' '#' '#,' '#}'
	'%1' '%%' '%if' '~' '~root' '-l' '--' '-t' '{' '}' '{}' '{a,b}' '}a{' '!!' '&&' '|' 'C-c' 'Enter' '=' '*'
	$'\303\251' $'\343\201\202;' $'\360\237\230\200\\'
)
for text in "${hostile[@]}"; do
	quoted="$(typed "tail x${text} ${text}" :all:)"
	set --
	eval "set -- $quoted"
	assert_eq "$(words "$@")" "$(words tail "x$text" "$text")" "arrives as it was: $text"
done
strategy_text() { # text
	assert_eq "$(typed x "'x->$1'")" "$1" "inline strategy arrives as it was: $1"
}
for text in 'a "b" $HOME ${HOME} ~ #{pid} #(pwned) #S ## %1 {a} \n \\ ;' 'a && b; c' 'a \;' '"' '$HOME' '#{pid}' '~' '-l' '{' 'a;'; do strategy_text "$text"; done

# Two strategies for one program are typed as two lines.
for text in '  b' '  #comment' '#comment' ' #{pid}' '#{pid} #(pwned)' "  ' #x" ' " #x' ' \' ' $HOME;' '%1' '~' '}'; do
	assert_eq "$(typed x "$(printf '%q %q' 'x->a' "x->$text")")" "$(words a "$text")" "a second line arrives as it was: $text"
done

# Control characters are key presses, so the command is not typed at all.
for char in $'\003' $'\r' $'\033' $'\177'; do
	assert_eq "$(typed "tail a${char}pwned x")" '' "$(printf 'not typed with control character %q' "$char")"
done

assert_eq "$(typed $'tail a\302\210b')" '' "not typed with a control character from outside ASCII"
assert_eq "$(typed $'tail a\210b' 2>/dev/null)" '' "not typed with a byte that is not UTF-8"
assert_eq "$(LC_ALL=C typed $'tail a\303\210b' 2>/dev/null)" '' "not typed with a non-ASCII character if the locale is not UTF-8"
assert_eq "$(typed $'tail \303\210.txt')" $'tail \'\303\210.txt\'' "typed with a non-ASCII character in a UTF-8 locale"

for bytes in 'tail a\343\201b' 'tail a\340\200\212b' 'tail a\355\240\200b' 'tail a\364\220\200\200b' 'tail a\360\237\230'; do
	assert_eq "$(typed "$(printf "$bytes")" :all: 2>/dev/null)" '' "not typed with incomplete or invalid UTF-8: $bytes"
done
assert_eq "$(typed $'tail \343\201\202\360\237\230\200')" $'tail \'\343\201\202\360\237\230\200\'' "typed with characters of three and four bytes"

# --- inline strategies: the user's text is shell code, the saved arguments are not ---
inline='"~rails server->cd /r && rails s *" "~old->a && b" "~quoted->sh -c '\''run *'\''" "~after->sh -c '\''x'\'' *"'
assert_eq "$(typed '/r/ruby script/rails server -p 80' "$inline")" 'cd /r && rails s -p 80' "inline strategy: ordinary arguments"
assert_eq "$(typed '/r/ruby script/rails server a;pwned x,y &' "$inline")" "cd /r && rails s 'a;pwned' x,y '&'" "inline strategy: hostile arguments"
assert_eq "$(typed '/r/old x;y' "$inline")" 'a && b' "inline strategy without arguments is typed as it is"
assert_eq "$(cd "$PLUGIN_DIR" && typed 'x a b' '"x->foo * && bar"')" 'foo a b && bar' "inline strategy: * is not a file name pattern"
assert_eq "$(typed '/r/quoted a b' "$inline")" "sh -c 'run a b'" "inline strategy: ordinary arguments inside quotes"
assert_eq "$(typed '/r/quoted a $(pwned)' "$inline")" '' "inline strategy: hostile arguments inside quotes are not typed"
assert_eq "$(typed '/r/after a;b' "$inline")" '' "inline strategy: hostile arguments after quotes are not typed"
assert_eq "$(typed '/r/after a b' "$inline")" "sh -c 'x' a b" "inline strategy: ordinary arguments after quotes"
assert_eq "$(typed 'foo ;pwned;#' "\"foo->echo \\\$'prefix\\\\' *'\"")" '' "inline strategy: hostile arguments inside \$'...' are not typed"
assert_eq "$(typed 'foo,bar a,b' '"foo,bar->echo *"')" 'echo a,b' "inline strategy: a comma in the program's name"
typed_xpg_echo() { shopt -s xpg_echo; typed "$@"; }
assert_eq "$(typed_xpg_echo '/r/rails server a\\;pwned' "$inline")" "cd /r && rails s 'a'\\\\''\\\\';pwned'" "inline strategy: backslashes survive xpg_echo"
mkdir "$BIN_DIR/glob"
touch "$BIN_DIR/glob/\$(command pwned glob)"
(cd "$BIN_DIR/glob" && PATH="$BIN_DIR:$PATH" typed 'x a b' '"x->foo * && bar"' >/dev/null)
pwned glob && _ko "inline strategy: a file name is not run" || _ok "inline strategy: a file name is not run"
# GNU sed runs commands with the "e" flag.
typed "/r/rails server ;echo gnu >> $PWNED_LOG;#,e;#" "$inline" >/dev/null 2>&1
pwned gnu && _ko "inline strategy: arguments are not run by sed" || _ok "inline strategy: arguments are not run by sed"

# --- linux_procfs saves words already escaped: they are kept whole ---
saved_words=(persist-view 'a b' 'c;d' "it's" 'e\f' '' $'\303\251 g' '~h' 'i!')
eval "set -- $(typed "$(printf '%q ' "${saved_words[@]}")")"
assert_eq "$(words "$@")" "$(words "${saved_words[@]}")" "escaped words are kept"
assert_eq "$(typed "$(printf '%q ' persist-view $'a\nb')")" '' "escaped newline is not typed"
assert_eq "$(typed 'persist-view a\;b c')" "persist-view 'a'\\\\';b' c" "a backslash in unescaped text is literal"

for bash in "$(command -v bash)" /bin/bash; do
	saved="$(LC_ALL=C "$bash" -c 'printf "%q " "$@"' - "${saved_words[@]}")"
	eval "set -- $(typed "$saved")"
	assert_eq "$(words "$@")" "$(words "${saved_words[@]}")" "escaped words are kept, saved by $bash in the C locale"
done
assert_eq "$(typed "tail \$'caf\\303\\251 it\\'s \\\\.log' ")" $'tail \'caf\303\251 it\'\\\'\'s \'\\\\\'.log\'' "bytes of a UTF-8 character are decoded"
assert_eq "$(typed "tail \$'caf\\303.log' ")" '' "a decoded byte that is not UTF-8 is not typed"
assert_eq "$(typed "tail \$'a\\nb' ")" '' "an escaped newline in a word is not typed"
# Text can imitate that format. It is still checked and quoted.
assert_eq "$(typed "tail \$'\\381\\393pwned\\395' ")" '' "invalid octal does not become control characters"
assert_eq "$(typed "tail \$'\\001\\015' ")" '' "octal does not become control characters"
assert_eq "$(typed 'tail a\;pwned\ \$\(pwned\) ')" "tail 'a;pwned \$(pwned)'" "text that looks escaped is quoted"
assert_eq "$(typed $'tail a\\\033b ')" '' "an escaped control character is not typed"

# --- a true match is never lost, whatever the arguments are ---
for claude in claude /opt/claude-code/bin/claude; do
	for args in '' ' --model opus notes/2.1.358' ' --add-dir /a/2.1.358 -c' ' -r x /a/node ../b/claude'; do
		saved="$claude$args"
		case "$args" in *' -c'|*' -r '*) want="$saved" ;; *) want="$saved --continue" ;; esac
		assert_eq "$(typed "$saved")" "$want" "matches claude: $saved"
	done
done

tmuxp kill-session -t "$typist:"

# --- typed into real shells ---
tmuxp set -g @persist-save-on-exit off
tmuxp set -g @persist-processes 'persist-view Home -l "~run-rails->pwned inline-ok && persist-view inline *"'
tmuxp set -g @persist-hook-pre-restore-pane-processes "$BIN_DIR/wait-for-prompts \"\$RESTORE_SESSION\""
load_plugin
tmuxp set-hook -gu session-created
mkdir -p "$TEST_PERSIST_DIR/home/.config/fish"
for rc in .profile .zshrc; do echo "PATH='$BIN_DIR':\$PATH" > "$TEST_PERSIST_DIR/home/$rc"; done
# Ubuntu's /etc/zsh/zshrc runs compinit. Where other users can write to zsh's
# directories, as on GitHub's runners, it asks a question, which takes the first
# character typed.
echo skip_global_compinit=1 > "$TEST_PERSIST_DIR/home/.zshenv"
echo "setenv PATH '$BIN_DIR':\$PATH" > "$TEST_PERSIST_DIR/home/.tcshrc"
echo "set -gx PATH '$BIN_DIR' \$PATH" > "$TEST_PERSIST_DIR/home/.config/fish/config.fish"
tmuxp set-environment -g HOME "$TEST_PERSIST_DIR/home"
tmuxp set-environment -gr ZDOTDIR
tmuxp set-environment -gr XDG_CONFIG_HOME

# After a failure, prints what the panes of a session show.
show_panes_if_failed() { # session failures-before
	[ "$TESTS_FAILED" -gt "$2" ] || return
	local pane
	for pane in $(tmuxp list-panes -s -t "$1" -F '#{pane_id}'); do
		echo "    $1 $pane:"
		pane_text "$pane" | sed '/^$/d; s/^/    | /'
	done
}

# Writes a snapshot by hand, as an older version would have saved it, with one
# window for each command line.
write_snapshot() { # session command...
	local session="$1" file="$1_20200101T000000.txt" i=0 command; shift
	for command in "$@"; do
		printf 'pane\t%s\t%s\t1\t:*\t0\tt\t:%s\t1\t2.1.358\t:%s\n' "$session" "$i" "$BIN_DIR" "$command"
		i=$((i + 1))
	done > "$TEST_PERSIST_DIR/$file"
	ln -sf "$file" "$TEST_PERSIST_DIR/${session}_last"
}

IDS=(semicolon dollar backtick and pipe redirect quotes bang hash glob accents format)
ARGS=(
	'x;pwned semicolon'
	'$(pwned dollar) ${HOME} $HOME'
	'`pwned backtick`'
	'x&&pwned and & pwned and'
	'x|pwned pipe'
	"x >$BIN_DIR/redirected <$BIN_DIR/log"
	"it's \"a\\b\\\" 'c' '';pwned quotes"
	'a!b !! !pwned ^a^b x!'
	'# a#b #;pwned hash'
	'* ? [a-z] {a,b} ~ ~root =ls a==ls (x) \n \'
	$'\303\210;pwned \303\211\343\201\202'
	'#{pid} #(pwned format) #S ## #[x] %1 %% a\; b;'
)
all_recorded() { # shell
	local id
	for id in "${IDS[@]}" ordinary inline Home -l; do [ -e "$BIN_DIR/args.$id" ] || return 1; done
}

# "2.1.358" is also the saved name of the running program, as with claude.
ordinary='--resume 0b1c-2d notes/2.1.358 --model=opus /p/a.txt http://h.example/?a=1&b=2 u@h:~/x a=~b 50% k:v a,b /a/2.1.358'
check_shell() { # shell
	local shell="$1" commands=() i path="" failed="$TESTS_FAILED"
	for ((i = 0; i < ${#IDS[@]}; i++)); do
		# every other command is started by its full path
		[ -z "$path" ] && path="$BIN_DIR/" || path=""
		commands+=("${path}persist-view ${IDS[i]} ${ARGS[i]}")
	done
	commands+=("$BIN_DIR/persist-view ordinary $ordinary" "/x/run-rails a;pwned inline b" Home '-l a')
	rm -f "$BIN_DIR"/args.* "$BIN_DIR/redirected"
	: > "$PWNED_LOG"
	tmuxp set -g default-shell "$(command -v "$shell")"
	write_snapshot "$shell" "${commands[@]}"
	restore "$shell"
	poll_until 10 all_recorded
	poll_until 5 pwned inline-ok
	for ((i = 0; i < ${#IDS[@]}; i++)); do
		assert_eq "$(recorded "${IDS[i]}")" "$(set -f; words "${IDS[i]}" ${ARGS[i]})" "$shell: ${IDS[i]} arguments arrive literally"
	done
	assert_eq "$(recorded ordinary)" "$(set -f; words ordinary $ordinary)" "$shell: ordinary arguments arrive unchanged"
	assert_eq "$(recorded inline)" "$(words inline 'a;pwned' inline b)" "$shell: inline strategy arguments arrive literally"
	assert_file "$BIN_DIR/args.Home" "$shell: a command named like a key is typed"
	assert_file "$BIN_DIR/args.-l" "$shell: a command named like an option is typed"
	assert_eq "$(cat "$PWNED_LOG")" inline-ok "$shell: only the inline strategy's own command ran"
	assert_no_file "$BIN_DIR/redirected" "$shell: no redirection"
	show_panes_if_failed "$shell" "$failed"
	tmuxp kill-session -t "$shell"
}
for shell in bash zsh dash tcsh fish; do
	if command -v "$shell" >/dev/null 2>&1; then check_shell "$shell"; else echo "  skip - $shell is not installed"; fi
done

# --- saved from a running program, then restored ---
# Runs as "persist-view <hold> ...", a name neither pgrep nor ps takes for bash.
printf '#!/bin/sh\necho "$$" > "%s/held.$1"\nwhile :; do sleep 1; done\n' "$BIN_DIR" > "$BIN_DIR/hold"
cat > "$BIN_DIR/start" <<EOF
#!/usr/bin/env bash
case "\$1" in
	bare) exec -a persist-view bash "$BIN_DIR/hold" bare 'x;pwned bare' '\$(pwned bare)' ;;
	full) exec -a "$BIN_DIR/persist-view" bash "$BIN_DIR/hold" full 'x;pwned full' '\$(pwned full)' ;;
	newline) exec -a persist-view bash "$BIN_DIR/hold" newline \$'x\npane\tnewline\t7\t1\t:*\t0\tt\t:/\t1\tx\t:tail;pwned\npwned newline' ;;
esac
EOF
chmod +x "$BIN_DIR/hold" "$BIN_DIR/start"
# Running ps may be forbidden, as in a macOS sandbox. Not "ps -a": it also fails on
# Linux when it finds no process.
ps -p $$ >/dev/null 2>&1 || tmuxp set -g @persist-save-command-strategy pgrep
tmuxp set -g default-shell "$(command -v bash)"
: > "$PWNED_LOG"
for id in bare full newline; do
	tmuxp new-session -d -s "$id"
	poll_until 10 eval 'pane_text "$id" | \grep -q .'
	tmuxp send-keys -t "$id" "$BIN_DIR/start $id" Enter
	poll_until 10 test -e "$BIN_DIR/held.$id"
	save "$id"
	{
		echo "pane pid: $(tmuxp display-message -p -t "$id" '#{pane_pid}'), processes:"
		ps -ao ppid,pid,pgid,stat,args 2>&1 | \grep -e "^ *$(tmuxp display-message -p -t "$id" '#{pane_pid}') " -e PPID -e ps:
		echo "saved:"
		tar xzOf "$TEST_PERSIST_DIR/${id}_last" ./layout
	} > "$BIN_DIR/saved.$id"
	[ "$id" = full ] && pgrep_saved="$("$PLUGIN_DIR/save_command_strategies/pgrep.sh" "$(tmuxp display-message -p -t full '#{pane_pid}')")"
	tmuxp kill-session -t "$id"
done
assert_eq "$pgrep_saved" "$BIN_DIR/persist-view $BIN_DIR/hold full x;pwned full \$(pwned full)" "pgrep: a running command is saved with its arguments"
layout="$(tar xzOf "$TEST_PERSIST_DIR/newline_last" ./layout)"
assert_eq "$(printf '%s\n' "$layout" | \grep -c '^pane')" 1 "an argument with a newline does not forge a pane"
# So is the name of a directory: what looks like a pane of another session in it must
# not be saved, nor keep the session from being saved.
mkdir "$BIN_DIR/"$'dir\npane\tforged\t0\t1\t:*\t0\tt\t:x\t1\tx\t1\t0'
tmuxp new-session -d -s newline-dir -c "$BIN_DIR/"$'dir\npane\tforged\t0\t1\t:*\t0\tt\t:x\t1\tx\t1\t0'
sleep 0.5
save newline-dir
tmuxp kill-session -t newline-dir
assert_eq "$(tar xzOf "$TEST_PERSIST_DIR/newline-dir_last" ./layout | awk -F'\t' '{ print $1, $2, NF }')" "$(words 'pane newline-dir 11' 'window newline-dir 8')" "a directory with a newline does not forge a pane"
for id in bare full; do
	restore "$id"
	poll_until 10 test -e "$BIN_DIR/args.$id"
done
for id in bare full; do
	failed="$TESTS_FAILED"
	assert_eq "$(recorded "$id")" "$(words "$id" 'x;pwned' "$id" '$(pwned' "$id)")" "$id command: saved and restored literally"
	[ "$TESTS_FAILED" = "$failed" ] || sed 's/^/    /' "$BIN_DIR/saved.$id"
	show_panes_if_failed "$id" "$failed"
done
assert_eq "$(cat "$PWNED_LOG")" '' "saved commands: nothing else ran"

# --- sessions with a backslash or a "$" in the name, which tmux may store escaped ---
mkdir "$TEST_PERSIST_DIR/sessions"
tmuxp set -g @persist-dir "$TEST_PERSIST_DIR/sessions"
sessions_state() {
	tmuxp list-panes -a -F '#{session_name} #{session_group} #{window_zoomed_flag} #{pane_index} #{pane_current_command}' | \grep '^[st][\$]'
}
tails_run() { [ "$(sessions_state | \grep -c ' tail$')" = 3 ]; }
session_ids=()
for name in 's\b' 's$b'; do
	id="$(tmuxp new-session -d -P -F '#{session_id}' -s "$name")"
	session_ids+=("$id")
	tmuxp split-window -t "$id:"
	tmuxp send-keys -t "$id:" 'tail -f /dev/null' Enter
done
tmuxp resize-pane -Z -t "${session_ids[0]}:"
session_ids+=("$(tmuxp new-session -d -P -F '#{session_id}' -s 't\b' -t "${session_ids[0]}:")")
poll_until 10 tails_run
before="$(sessions_state)"
save all
for id in "${session_ids[@]}"; do tmuxp kill-session -t "$id"; done
restore all
poll_until 10 tails_run
assert_eq "$(sessions_state)" "$before" "sessions with a backslash or a dollar sign are the same after a save and restore"
assert_contains "$before" ' 1 1 tail' "a zoomed pane and its program were saved"
for id in $(tmuxp list-sessions -F '#{session_id} #{session_name}' | \grep ' [st][\$]' | cut -d' ' -f1); do tmuxp kill-session -t "$id"; done
tmuxp set -g @persist-dir "$TEST_PERSIST_DIR"

# --- a command with a newline or a tab is left out, not cut short ---
# Stand-in for pgrep: prints a saved command, then a second process.
mkdir "$BIN_DIR/stub"
cat > "$BIN_DIR/stub/pgrep" <<EOF
#!/bin/sh
# Like macOS pgrep: the delimiter only goes between processes, then a newline.
end="
"
[ "\$2" = -d ] && end="\$3"
[ "\$2" = -d ] && [ -e "$BIN_DIR/busybox" ] && exit 1
printf '101 '; cat "$BIN_DIR/command"
[ -e "$BIN_DIR/single" ] || printf '%s102 other x' "\$end"
echo
EOF
printf '#!/bin/sh\necho "  551 other"\necho "   55 tail x y"\necho "   55 other"\n' > "$BIN_DIR/stub/ps"
chmod +x "$BIN_DIR"/stub/*
assert_eq "$(PATH="$BIN_DIR/stub:$PATH" "$PLUGIN_DIR/save_command_strategies/ps.sh" 55)" 'tail x y' "ps: only the first process is saved"
tmuxp set -g @persist-save-command-strategy pgrep
tmuxp set-environment -g PATH "$BIN_DIR/stub:$BIN_DIR:$PATH"
tmuxp new-session -d -s stub
assert_saved() { # command saved-as description
	printf '%s' "$1" > "$BIN_DIR/command"
	save stub
	assert_eq "$(tar xzOf "$TEST_PERSIST_DIR/stub_last" ./layout | awk -F'\t' '/^pane/ { print $11 "|" NF }')" "$2|11" "$3"
}
assert_saved 'tail x;y' ':tail x;y' "pgrep: only the first process is saved"
assert_saved $'tail a\nb' ':' "a command with a newline is not saved"
assert_saved $'tail a\n' ':' "a command ending in a newline is not saved"
assert_saved $'tail a\tb' ':' "a command with a tab is not saved"
touch "$BIN_DIR/single"
assert_saved 'tail x;y' ':tail x;y' "pgrep: a single process is saved"
assert_saved $'tail a\n' ':' "a single command ending in a newline is not saved"
assert_saved $'tail a\nb' ':' "a single command with a newline is not saved"
touch "$BIN_DIR/busybox"
assert_saved 'tail x;y' ':tail x;y' "pgrep without -d: a single process is saved"
assert_saved $'tail a\nb' ':' "pgrep without -d: a command with a newline is not saved"
assert_saved $'tail a\n' ':' "pgrep without -d: a command ending in a newline is not saved"
rm -f "$BIN_DIR/single"
assert_saved 'tail x;y' ':' "pgrep without -d: nothing is saved for several processes"
rm -f "$BIN_DIR/busybox"
head -c 200000 /dev/zero | tr '\0' x > "$BIN_DIR/command"
SECONDS=0
PATH="$BIN_DIR/stub:$PATH" "$PLUGIN_DIR/save_command_strategies/pgrep.sh" 55 | wc -c | grep -q 200001 && [ "$SECONDS" -lt 3 ] &&
	_ok "pgrep: a very long command is saved quickly" || _ko "pgrep: a very long command is saved quickly ($SECONDS s)"
echo 'shopt -s xpg_echo' > "$BIN_DIR/xpg_echo"
tmuxp set-environment -g BASH_ENV "$BIN_DIR/xpg_echo"
forged='tail x\npane\tstub\t9\t1\t:*\t0\tt\t:/\t1\ttail\t:tail x'
assert_saved "$forged" ":$forged" "xpg_echo does not turn backslashes into a forged pane"
tmuxp set-environment -gu BASH_ENV

write_snapshot old $'persist-view tab a\tb' 'persist-view after'
restore old
poll_until 10 test -e "$BIN_DIR/args.after"
assert_no_file "$BIN_DIR/args.tab" "an old snapshot's command with a tab is not typed"
assert_eq "$(recorded after)" after "the next command of an old snapshot is"
tmuxp kill-session -t old

# --- text from a snapshot that tmux would expand as a format ---
# tmux stops a "#()" job when the client that started it exits, so this stand-in
# holds the client. Without it a job only runs now and then.
cat > "$BIN_DIR/stub/tmux" <<EOF
#!/bin/sh
case " \$* " in
	*" new-session "*|*" new-window "*|*" split-window "*|*" -T "*|*" rename-window "*|*" rename-session "*|*" show-option -gqv @persist-strategy-"*)
		exec "$(command -v tmux)" "\$@" \\; run-shell "sleep 0.2" ;;
	*) exec "$(command -v tmux)" "\$@" ;;
esac
EOF
chmod +x "$BIN_DIR/stub/tmux"
format_line() { # window pane id
	mkdir "$BIN_DIR/dir#(pwned dir-$3)"
	printf 'pane\tformats\t%s\t1\t:*\t%s\ttitle#(pwned title-%s)\t:%s\t1\tx\t:%s\n' "$1" "$2" "$3" \
		"$BIN_DIR/dir#(pwned dir-$3)" "#(pwned\${IFS}option-$3)/persist-view a"
}
{
	format_line 0 0 session; format_line 0 1 split; format_line 1 0 window
	printf 'window\tformats\t0\t:name#(pwned name)\t1\t:*\t#(pwned layout)\toff\n'
} > "$TEST_PERSIST_DIR/formats_20200101T000000.txt"
ln -sf formats_20200101T000000.txt "$TEST_PERSIST_DIR/formats_last"
: > "$PWNED_LOG"
restore formats
assert_eq "$(sort -u "$PWNED_LOG")" '' "formats in a snapshot are not run"
assert_eq "$(tmuxp list-panes -s -t formats -F '#{pane_title}')" "$(words 'title#(pwned title-session)' 'title#(pwned title-split)' 'title#(pwned title-window)')" "pane titles with a format are restored"
assert_eq "$(tmuxp list-panes -s -t formats -F '#{pane_current_path}' | sed 's/.*dir#/dir#/')" "$(words 'dir#(pwned dir-session)' 'dir#(pwned dir-split)' 'dir#(pwned dir-window)')" "directories with a format are restored"
assert_eq "$(tmuxp display-message -p -t formats:0 '#{window_name}')" 'name#(pwned name)' "a window name with a format is restored"

tmuxp kill-session -t formats

# --- names, titles and directories come back exactly ---
# A backslash is doubled, as some tmux versions save it.
NAMES=('a##b' 'a#Sb' 'a#' 'a#,b' 'C#Sharp' 'a#{host}b' 'a#(x)' 'a#[x]' 'a##[x]' 'a###[x]#' 'a\\b' 'a;' 'a\\;' '-ab')
i=0
for name in "${NAMES[@]}"; do
	mkdir -p "$BIN_DIR/names/$name"
	printf 'pane\tnames\t%s\t1\t:*\t0\t%s\t:%s\t1\tx\t:\n' "$i" "$name" "$BIN_DIR/names/$name"
	printf 'window\tnames\t%s\t:%s\t1\t:*\tx\toff\n' "$i" "$name"
	i=$((i + 1))
done > "$TEST_PERSIST_DIR/names_20200101T000000.txt"
ln -sf names_20200101T000000.txt "$TEST_PERSIST_DIR/names_last"
restore names
for ((i = 0; i < ${#NAMES[@]}; i++)); do
	assert_eq "$(tmuxp display-message -p -t "names:$i" '#{window_name}')" "${NAMES[i]}" "window name ${NAMES[i]}"
	assert_eq "$(tmuxp display-message -p -t "names:$i" '#{pane_title}')" "${NAMES[i]}" "pane title ${NAMES[i]}"
	assert_eq "$(tmuxp display-message -p -t "names:$i" '#{pane_current_path}' | sed 's,.*/names/,,')" "${NAMES[i]}" "directory ${NAMES[i]}"
done
tmuxp kill-session -t names
name='s#Sb##;'
format_name="$(printf 'pane\t%s\t0\t1\t:*\t0\tt\t:/\t1\tx\t:\n' "$name")"
echo "$format_name" > "$TEST_PERSIST_DIR/named_20200101T000000.txt"
ln -sf named_20200101T000000.txt "$TEST_PERSIST_DIR/named_last"
restore named
assert_contains "$(tmuxp list-sessions -F '#{session_name}')" "$name" "session name $name"

mkdir "$BIN_DIR/names/El Gato"
printf 'pane\told-dir\t0\t1\t:*\t0\tt\t:%s\t1\tx\t:\n' "$BIN_DIR/names/El\\ Gato" > "$TEST_PERSIST_DIR/old-dir_20200101T000000.txt"
ln -sf old-dir_20200101T000000.txt "$TEST_PERSIST_DIR/old-dir_last"
restore old-dir
assert_contains "$(tmuxp display-message -p -t old-dir: '#{pane_current_path}')" "/names/El Gato" "an old snapshot's escaped space in a directory"

# --- backslashes, through a real save and restore ---
tmuxp kill-session -t old-dir
echo other > "$BIN_DIR/command"
BACKSLASHES=('a\b' 'a\\b' 'x\' 'a\;' 'El\ Gato' '$HOME')
live_state() { tmuxp list-panes -s -t real -F '#{window_index} #{window_name} #{pane_title} #{pane_current_path}'; }
tmuxp new-session -d -s real
for ((i = 0; i < ${#BACKSLASHES[@]}; i++)); do
	name="${BACKSLASHES[i]}"
	mkdir -p "$BIN_DIR/real/$name"
	# A ";" at the end needs a backslash for tmux itself.
	[[ "$name" == *\; ]] && name="${name%;}\\;"
	tmuxp new-window -d -t "real:$((i + 1))" -c "$BIN_DIR/real/$name"
	tmuxp rename-window -t "real:$((i + 1))" "$name"
	tmuxp select-pane -t "real:$((i + 1))" -T "$name"
done
sleep 1
before="$(live_state)"
for name in "${BACKSLASHES[@]}"; do assert_contains "$before" "/real/$name" "before saving, a pane is in $name"; done
for cycle in 1 2; do
	save real
	tmuxp kill-session -t real
	restore real
	assert_eq "$(live_state)" "$before" "backslashes are the same after $cycle save and restore"
done
tmuxp kill-session -t real

# --- a pane line of tmux-resurrect before 2021-08: window name, no title ---
mkdir "$BIN_DIR/two"
{
	printf 'pane\tv2\t0\t:ed\t1\t:*\t0\t:%s\t1\ttail\t:tail -f x\n' "$BIN_DIR/names/El\\ Gato"
	printf 'pane\tv2\t0\t:ed\t1\t:*\t1\t:%s\t0\tbash\t:\n' "$BIN_DIR/two"
	printf 'pane\tv2\t1\t:two\t0\t:-\t0\t:%s\t1\tbash\t:\n' "$BIN_DIR/two"
	printf 'pane\tv2\t1\t:two\t0\t:-;\t0\t:%s\t1\tbash\t:\n' "$BIN_DIR/two"
	printf 'pane\tv2\t2\t:three\t0\t: \t0\t:%s\t1\tbash\t:\n' "$BIN_DIR/two" # tmux 1.9: no flags
	printf 'window\tv2\t0\t1\t:*\tx\nwindow\tv2\t1\t0\t:-\tx\n'
} > "$TEST_PERSIST_DIR/v2_20200101T000000.txt"
ln -sf v2_20200101T000000.txt "$TEST_PERSIST_DIR/v2_last"
restore v2
assert_eq "$(tmuxp list-panes -s -t v2 -F '#{window_index} #{pane_current_path}' | sed 's, .*/, ,')" "$(words '0 El Gato' '0 two' '1 two' '2 two')" "an old tmux-resurrect snapshot is restored, without its forged line"
tmuxp kill-session -t v2

# --- a forged number is not run as a tmux command (last: it stopped the server) ---
{
	printf 'pane\tforged\t0\t1\t:*\t0\tt\t:/\t1\tx\t:\n'
	printf 'pane\tforged\t0\t1\t:*\t0;\tt\t:/\t1\tx\t:\n'
	printf 'window\tforged\t0;\t:x\t1\t:*\tkill-server\toff\n'
	printf 'grouped_session\tforged-alternate\tforged\t:0;\t:0\n'
	printf 'grouped_session\tforged-active\tforged\t:0\t:0;\n'
} > "$TEST_PERSIST_DIR/forged_20200101T000000.txt"
ln -sf forged_20200101T000000.txt "$TEST_PERSIST_DIR/forged_last"
restore forged
tmuxp has-session -t forged 2>/dev/null && _ok "a forged window number is ignored" || _ko "a forged window number is ignored"
assert_eq "$(live_pane_count forged)" 1 "a forged pane number is ignored"
assert_not_contains "$(tmuxp list-sessions -F '#{session_name}')" forged- "a forged window number of a grouped session is ignored"

teardown
rm -rf "$BIN_DIR"
finish
