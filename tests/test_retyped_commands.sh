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
chmod +x "$BIN_DIR"/*

pwned()    { \grep -qx "$1" "$PWNED_LOG"; }
recorded() { cat "$BIN_DIR/args.$1" 2>/dev/null; }
words()    { printf '%s\n' "$@"; }

# --- what is typed, without a tmux server ---

# Prints what restore types for a saved command line. Runs in a subshell, as the
# stand-ins below would break the rest of the tests.
typed() ( # command [pane_current_command] [@persist-processes] [dir]
	CURRENT_DIR="$PLUGIN_DIR/scripts"
	source "$CURRENT_DIR/variables.sh"
	processes="${3:-persist-view mosh-client irb}"
	remove_first_char() { echo "$1" | cut -c2-; }
	is_pane_registered_as_existing() { false; }
	pane_exists() { true; }
	get_tmux_option() {
		case "$1" in
			@persist-processes) echo "$processes" ;;
			@persist-strategy-irb|@persist-strategy-mosh-client) echo default_strategy ;;
			@persist-strategy-vim|@persist-strategy-nvim) echo session ;;
			@persist-strategy-claude|@persist-strategy-codex|@persist-strategy-opencode) echo session ;;
			*) echo "$2" ;;
		esac
	}
	tmux() {
		[ "$1" = send-keys ] || return
		shift 3
		[ "$1" = -l ] && shift 2
		[ "$1" = C-m ] || printf '%s\n' "$1"
	}
	source "$CURRENT_DIR/process_restore_helpers.sh"
	restore_pane_process "$1" s 0 0 "${4:-/nonexistent}" "$2"
)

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
assert_eq "$(typed 'vim $(pwned x)' '' '' "$BIN_DIR/a;pwned dir")" 'vim -S' "vim session is found in a hostile directory"
assert_eq "$(typed 'A=b vim' '' ':all:')" "'A=b' vim" "a program name is not read as an assignment"
assert_eq "$(typed 'less =ls ~root a==ls %1')" "less '=ls' '~root' 'a==ls' '%1'" "shell shortcuts are quoted"

# Control characters are key presses, so the command is not typed at all.
for char in $'\003' $'\r' $'\033' $'\177'; do
	assert_eq "$(typed "tail a${char}pwned x")" '' "$(printf 'not typed with control character %q' "$char")"
done

assert_eq "$(typed $'tail a\302\210b')" '' "not typed with a control character from outside ASCII"
assert_eq "$(typed $'tail a\210b' 2>/dev/null)" '' "not typed with a byte that is not UTF-8"
assert_eq "$(LC_ALL=C typed $'tail a\303\210b' 2>/dev/null)" '' "not typed with a non-ASCII character if the locale is not UTF-8"
assert_eq "$(typed $'tail \303\210.txt')" $'tail \'\303\210.txt\'' "typed with a non-ASCII character in a UTF-8 locale"

# --- inline strategies: the user's text is shell code, the saved arguments are not ---
inline='"~rails server->cd /r && rails s *" "~old->a && b" "~quoted->sh -c '\''run *'\''" "~after->sh -c '\''x'\'' *"'
assert_eq "$(typed '/r/ruby script/rails server -p 80' '' "$inline")" 'cd /r && rails s -p 80' "inline strategy: ordinary arguments"
assert_eq "$(typed '/r/ruby script/rails server a;pwned x,y &' '' "$inline")" "cd /r && rails s 'a;pwned' x,y '&'" "inline strategy: hostile arguments"
assert_eq "$(typed '/r/old x;y' '' "$inline")" 'a && b' "inline strategy without arguments is typed as it is"
assert_eq "$(typed '/r/quoted a b' '' "$inline")" "sh -c 'run a b'" "inline strategy: ordinary arguments inside quotes"
assert_eq "$(typed '/r/quoted a $(pwned)' '' "$inline")" '' "inline strategy: hostile arguments inside quotes are not typed"
assert_eq "$(typed '/r/after a;b' '' "$inline")" "sh -c 'x' 'a;b'" "inline strategy: hostile arguments after quotes"
# GNU sed runs commands with the "e" flag.
typed "/r/rails server ;echo gnu >> $PWNED_LOG;#,e;#" '' "$inline" >/dev/null 2>&1
pwned gnu && _ko "inline strategy: arguments are not run by sed" || _ok "inline strategy: arguments are not run by sed"

# --- linux_procfs saves words already escaped: they are kept whole ---
for locale in "$LC_ALL" C; do
	saved="$(LC_ALL=$locale bash -c 'printf "%q " "$@"' - persist-view 'a b' 'c;d' "it's" 'e\f' '' $'\303\251 g' '~h' 'i!')"
	eval "set -- $(typed "$saved")"
	assert_eq "$(words "$@")" "$(words persist-view 'a b' 'c;d' "it's" 'e\f' '' $'\303\251 g' '~h' 'i!')" "escaped words are kept, saved with locale $locale"
done
assert_eq "$(typed "$(printf '%q ' persist-view $'a\nb')")" '' "escaped newline is not typed"
assert_eq "$(typed 'persist-view a\;b c')" "persist-view 'a'\\\\';b' c" "a backslash in unescaped text is literal"

# --- a program path with a space ---
assert_eq "$(typed '/opt/top secret/deploy 200' deploy)" '' "'/opt/top secret/deploy' is not 'top'"
assert_eq "$(typed '/opt/top -d 5 /srv/deploy' top)" '/opt/top -d 5 /srv/deploy' "'/opt/top' with a path argument is"
assert_eq "$(typed '/opt/bin/claude -r x' 2.1.0)" '/opt/bin/claude -r x' "a program running under another name still matches"

# --- typed into real shells ---
setup
tmuxp set -g @persist-save-on-exit off
tmuxp set -g @persist-processes 'persist-view "~run-rails->pwned inline-ok && persist-view inline *"'
tmuxp set -g @persist-hook-pre-restore-pane-processes "$BIN_DIR/wait-for-prompts \"\$RESTORE_SESSION\""
load_plugin
tmuxp set-hook -gu session-created
mkdir -p "$TEST_PERSIST_DIR/home/.config/fish"
for rc in .profile .zshrc; do echo "PATH='$BIN_DIR':\$PATH" > "$TEST_PERSIST_DIR/home/$rc"; done
echo "setenv PATH '$BIN_DIR':\$PATH" > "$TEST_PERSIST_DIR/home/.tcshrc"
echo "set -gx PATH '$BIN_DIR' \$PATH" > "$TEST_PERSIST_DIR/home/.config/fish/config.fish"
tmuxp set-environment -g HOME "$TEST_PERSIST_DIR/home"
tmuxp set-environment -gr ZDOTDIR
tmuxp set-environment -gr XDG_CONFIG_HOME

# Writes a snapshot by hand, as an older version would have saved it, with one
# window for each command line.
write_snapshot() { # session command...
	local session="$1" file="$1_20200101T000000.txt" i=0 command; shift
	for command in "$@"; do
		printf 'pane\t%s\t%s\t1\t:*\t0\tt\t:%s\t1\tpersist-view\t:%s\n' "$session" "$i" "$BIN_DIR" "$command"
		i=$((i + 1))
	done > "$TEST_PERSIST_DIR/$file"
	ln -sf "$file" "$TEST_PERSIST_DIR/${session}_last"
}

IDS=(semicolon dollar backtick and pipe redirect quotes bang hash glob accents)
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
)
all_recorded() { # shell
	local id
	for id in "${IDS[@]}" ordinary inline; do [ -e "$BIN_DIR/args.$id" ] || return 1; done
}

ordinary='--resume 0b1c-2d --model=opus /p/a.txt http://h.example/?a=1&b=2 u@h:~/x a=~b 50% k:v a,b'
check_shell() { # shell
	local shell="$1" commands=() i path=""
	for ((i = 0; i < ${#IDS[@]}; i++)); do
		# every other command is started by its full path
		[ -z "$path" ] && path="$BIN_DIR/" || path=""
		commands+=("${path}persist-view ${IDS[i]} ${ARGS[i]}")
	done
	commands+=("persist-view ordinary $ordinary" "/x/run-rails a;pwned inline b")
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
	assert_eq "$(cat "$PWNED_LOG")" inline-ok "$shell: only the inline strategy's own command ran"
	assert_no_file "$BIN_DIR/redirected" "$shell: no redirection"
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
# Reading other processes with ps may be forbidden, as in a macOS sandbox.
ps -ao ppid,args >/dev/null 2>&1 || tmuxp set -g @persist-save-command-strategy pgrep
tmuxp set -g default-shell "$(command -v bash)"
: > "$PWNED_LOG"
for id in bare full newline; do
	tmuxp new-session -d -s "$id"
	poll_until 10 eval 'pane_text "$id" | \grep -q .'
	tmuxp send-keys -t "$id" "$BIN_DIR/start $id" Enter
	poll_until 10 test -e "$BIN_DIR/held.$id"
	save "$id"
	tmuxp kill-session -t "$id"
done
layout="$(tar xzOf "$TEST_PERSIST_DIR/newline_last" ./layout)"
assert_eq "$(printf '%s\n' "$layout" | \grep -c '^pane')" 1 "an argument with a newline does not forge a pane"
for id in bare full newline; do
	restore "$id"
	poll_until 10 test -e "$BIN_DIR/args.$id"
done
for id in bare full; do
	assert_eq "$(recorded "$id")" "$(words "$id" 'x;pwned' "$id" '$(pwned' "$id)")" "$id command: saved and restored literally"
done
assert_eq "$(cat "$PWNED_LOG")" '' "saved commands: nothing else ran"

teardown
rm -rf "$BIN_DIR"
finish
