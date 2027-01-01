#!/usr/bin/env bash
# strip_trailing_blank_lines: trailing escape-only / whitespace-only lines are
# dropped (the Ctrl-d prompt-redraw gap), kept lines and interior blanks stay.

source "$(dirname "$0")/helpers/test_helpers.sh"

# helpers.sh asks tmux for options as soon as it is sourced. Without $TMUX, or with a
# broken one, that would be the developer's own server.
setup
TMUX="$(tmuxp display-message -p '#{socket_path},#{pid},0')"
[ -S "${TMUX%%,*}" ] || { echo "no test server" >&2; exit 1; }
export TMUX
# shellcheck source=/dev/null
source "$PLUGIN_DIR/scripts/variables.sh"
# shellcheck source=/dev/null
source "$PLUGIN_DIR/scripts/helpers.sh"

esc="$(printf '\033')"

input="line1
${esc}[32mcolored${esc}[0m

trailing-real
${esc}[34m   ${esc}[0m
   "

out="$(printf '%s\n' "$input" | strip_trailing_blank_lines)"

assert_eq        "$(printf '%s\n' "$out" | tail -1)" "trailing-real" "trailing escape/whitespace lines dropped"
assert_contains  "$out" "line1"   "first line kept"
assert_contains  "$out" "colored" "colored line kept (escapes preserved)"
assert_contains  "$out" "$esc"    "escape sequences preserved in kept lines"
assert_eq        "$(printf '%s\n' "$out" | grep -c '^$')" "1" "interior blank line preserved"

# all-blank input collapses to nothing
empty_out="$(printf '%s\n' "   ${esc}[0m
   " | strip_trailing_blank_lines)"
assert_eq "$empty_out" "" "all-blank input yields empty output"

# --- strip_trailing_prompt ---
#
# The last line with text is the line of the cursor: save.sh only calls the function if
# that is so. This line is a prompt and goes. Every other line is output until the
# opposite is proven. In the worst case a prompt stays, but never is output lost.

# As it looks on screen: no escapes, spaces at the end, or blank lines at the end.
plain() { LC_ALL=C sed "s/${esc}\[[0-9;?]*[ -\/]*[@-~]//g; s/[[:space:]]*\$//"; }
stripped() { echo "$(printf '%s\n' "$1" | strip_trailing_prompt | plain)"; }
without_last_line() { echo "$(printf '%s\n' "$1" | sed '$d' | plain)"; }

# Everything above the line of the cursor must still be there.
only_cursor_line_goes() { # capture label
	assert_eq "$(stripped "$1")" "$(without_last_line "$1")" "$2"
}

# Rows marked (guard) also pass without the fix. They are for fixes that go too far.

# what zsh, Starship and Powerlevel10k really draw after one command
only_cursor_line_goes "   "$'
% echo MARK_ONE
MARK_ONE
% ' "capture of zsh: output of the only command stays"
only_cursor_line_goes $'

\e[1m\e[36mrepo\e[0m on \e[1m\e[35m\xee\x82\xa0 master\e[0m
\e[1m\e[32m❯\e[0m echo MARK_ONE
MARK_ONE

\e[1m\e[36mrepo\e[0m on \e[1m\e[35m\xee\x82\xa0 master\e[0m
\e[1m\e[32m❯\e[0m ' "capture of Starship: all but the line of the cursor stays"
only_cursor_line_goes $'
\e[38;5;242m╭─\e[38;5;31m\e[48;5;238m \xef\x81\xbc \e[1m\e[38;5;39m~\e[0m\e[38;5;31m\e[48;5;238m/\e[1m\e[38;5;39mrepo\e[0m \e[38;5;238m\xee\x82\xb2\e[38;5;70m\e[48;5;238m ✔ \e[38;5;242m\e[49m─╮
╰─\e[39m echo MARK_ONE                                         \e[38;5;242m─╯
\e[39mMARK_ONE

\e[38;5;242m╭─\e[38;5;31m\e[48;5;238m \xef\x81\xbc \e[1m\e[38;5;39m~\e[0m\e[38;5;31m\e[48;5;238m/\e[1m\e[38;5;39mrepo\e[0m \e[38;5;238m\xee\x82\xb2\e[38;5;70m\e[48;5;238m ✔ \e[38;5;242m\e[49m─╮
╰─\e[39m                                                       \e[38;5;242m─╯' \
	"capture of Powerlevel10k: all but the line of the cursor stays"

# output that is short, or repeats itself
only_cursor_line_goes '
$ seq 3
1
2
3
$ ' "seq 3 under a blank line"
only_cursor_line_goes '$ seq 3
1
2
3
$ ' "seq 3 on the first line"
only_cursor_line_goes '$ seq 9 | tail -5
5
6
7
8
9
$ ' "numbers, more lines than a prompt has"
only_cursor_line_goes '
$ yes | head -2
y
y
$ ' "yes | head"
only_cursor_line_goes '
a
b
$ yes | head -4
y
y
y
y
$ ' "yes | head, longer (guard)"
only_cursor_line_goes 'notes.txt
$ ls
notes.txt
$ ls
notes.txt
$ ' "ls twice"
only_cursor_line_goes '
$ tail -2 log
10:00:01 ok 12
10:00:02 ok 15
$ ' "log with times"
only_cursor_line_goes '$ cat table
+----+----+
| 10 | 20 |
+----+----+
| 30 | 40 |
+----+----+
$ ' "table"
only_cursor_line_goes '$ load
[#  ] 33%
[## ] 66%
[###] 100%
$ ' "progress lines"
only_cursor_line_goes '$ load
 33%
 66%
100%
$ ' "progress in numbers only"
only_cursor_line_goes '$ count
Total: 5

Total: 7
$ ' "two similar lines with a blank one between them"
only_cursor_line_goes '$ date
12:00

12:01

$ ' "two times with a blank line between them"
# grey is ESC[38;5;8m, and ESC[8m hides text
only_cursor_line_goes "$ count
Total: 5
${esc}[38;5;8m ${esc}[0m
Total: 7
\$ " "two similar lines with a grey blank one between them"
only_cursor_line_goes '$ echo hi; echo exit
hi
exit
$ ' "output that ends with exit, prompt below (guard)"
only_cursor_line_goes '$ draw
──────
│ ✔ │
──────
$ ' "output without any ASCII letter"
only_cursor_line_goes '$ make
Done.
$
$ make
Done.
$ ' "the same output above two empty prompts"

# an empty command line is a command line too: nobody can tell it from a prompt that an
# earlier version left behind
only_cursor_line_goes '$ echo hi
hi
$
$
$
$ ' "empty command lines, one-line prompt"
only_cursor_line_goes 'real-output

╭─ /tmp ✔ 14:15:48 ─╮
╰─ ─╯
╭─ /tmp ✔ 14:16:24 ─╮
╰─ ─╯
╭─ /tmp ✔ 15:17:22 ─╮
╰─ ─╯' "empty command lines, two-line prompt"
only_cursor_line_goes '╭─ a 14:15:48 ─╮
╰─ ─╯

╭─ a 15:30:01 ─╮
╰─ ❯ ─╯' "empty command line on top of the capture"

# commands without output
only_cursor_line_goes 'Videos

╭─ ~ system 16:14:49 ─╮
╰─ ❯ touch a.txt

╭─ ~ system 16:15:04 ─╮
╰─ ❯ rm a.txt

╭─ ~ system 16:15:06 ─╮
╰─ ❯ ' "commands without output"

# one-line prompts
only_cursor_line_goes "keep-me-1
keep-me-2

${esc}[36m\$ ${esc}[0m" "one-line prompt below a blank line (guard)"
only_cursor_line_goes "keep-me-1
keep-me-2
${esc}[36m\$ ${esc}[0m" "one-line prompt right below output (guard)"
only_cursor_line_goes "out-1
out-2
out-3
out-4
out-5
${esc}[36m\$ ${esc}[0m" "one-line prompt below many lines (guard)"

# Typed, but not entered: part of the line of the cursor, so it goes with it. Nothing
# tells where the prompt ends, and it never ran. What was entered above it stays.
assert_eq "$(stripped '$ echo hi
hi
$ typed, not entered')" '$ echo hi
hi' "text that was not entered goes with its prompt (guard)"
only_cursor_line_goes '$ ls
$ ls
$ ls' "the same text was entered before"
only_cursor_line_goes '$ for i in 1 2; do
> echo $i
> ' "a command that is not complete: the entered lines stay (guard)"

# one blank line below what stays, and nothing at all if nothing stays
assert_eq "$(printf 'kept-line\n$ \n' | strip_trailing_prompt | wc -l | tr -d ' ')" "2" "one blank line below what stays (guard)"
assert_eq "$(printf '\n$ \n' | strip_trailing_prompt | wc -c | tr -d ' ')" "0" "only a prompt: nothing is saved (guard)"
assert_eq "$(printf '\n  \n' | strip_trailing_prompt | wc -c | tr -d ' ')" "0" "only blank lines: nothing is saved (guard)"

# --- save and restore cycles ---
#
# A restored pane shows the saved text, and below it what a new shell draws.
restored_and_saved() { # what the new shell shows, up to the line of the cursor
	text="$(printf '%s%s\n' "$text" "$1" | strip_trailing_prompt; echo x)"
	text="${text%x}"
}
seen() { echo "$(printf '%s' "$text" | plain)"; }

# The first save may leave the upper lines of the prompt, and no later one may add to them.
# "first save" also passes without the fix for one line, for two lines without a blank one
# above them, and for the clock that moves the spaces.
stays_the_same() { # label history prompt...
	local label="$1" history="$2" first prompt cycle=1 wrong=""; shift 2
	text="$history"$'\n'
	restored_and_saved "$1"; first="$(seen)"
	assert_eq "$first" "$(without_last_line "$history"$'\n'"$1")" "$label: first save"
	for prompt in "$@" "$@"; do
		cycle=$((cycle + 1))
		restored_and_saved "$prompt"
		[ "$(seen)" = "$first" ] || wrong="$wrong $cycle"
	done
	assert_eq "$wrong" "" "$label: cycles that changed the text (guard)"
}
history='$ echo out
out'
stays_the_same "cycles, one line" "$history" '$ ' '$ ' '$ '
stays_the_same "cycles, one line below a blank one" "$history" $'\n$ ' $'\n$ ' $'\n$ '
stays_the_same "cycles, one line with a clock on the right" "$history" \
	'~ %            9:59:59' '~ %           10:00:00' '~ %           10:00:07'
stays_the_same "cycles, two lines" "$history" $'~/repo master\n❯ ' $'~/repo master\n❯ ' $'~/repo master\n❯ '
stays_the_same "cycles, two lines below a blank one" "$history" $'\n~/repo master\n❯ ' $'\n~/repo master\n❯ '
stays_the_same "cycles, two lines with a right side and a clock" "$history" \
	$'\n╭─ ~/repo ────── 9:59:59 ─╮\n╰─ ❯                     ─╯' \
	$'\n╭─ ~/repo ───── 10:00:00 ─╮\n╰─ ❯                     ─╯' \
	$'\n╭─ ~/repo ───── 23:10:59 ─╮\n╰─ ❯                     ─╯'
stays_the_same "cycles, a clock that moves the spaces" "$history" \
	$'~/repo        9:59:59\n❯ ' $'~/repo       10:00:00\n❯ '
stays_the_same "cycles, three lines" "$history" \
	$'\n┌ ~/repo\n├ master\n└ $ ' $'\n┌ ~/repo\n├ master\n└ $ '
stays_the_same "cycles, upper line of the prompt is all there is" '' $'~/repo master\n❯ ' $'~/repo master\n❯ '

# a prompt that has changed may stay once more, but then it is the one that counts
text="$history"$'\n'
for prompt in '~/a ✘ 1' '~/a ✔' '~/a ✔' '~/a ✔' '~/a ✔'; do restored_and_saved "$prompt"$'\n❯ '; done
assert_eq "$(seen | \grep -c '~/a')" "2" "cycles, upper line changes once: one more stays"
assert_contains "$(seen)" "$history" "cycles, upper line changes once: output stays (guard)"

# work after a restore, in front of more cycles
text="$history"$'\n'
restored_and_saved $'~/repo\n❯ '
restored_and_saved $'~/repo\n❯ seq 2\n1\n2\n~/repo\n❯ '
worked="$(seen)"
assert_contains "$worked" $'~/repo\n❯ seq 2\n1\n2\n~/repo' "work after a restore: stays (guard)"
restored_and_saved $'~/repo\n❯ '
restored_and_saved $'~/repo\n❯ '
assert_eq "$(seen)" "$worked" "work after a restore: later cycles add nothing (guard)"

# The same after a restore as before it. That is no proof if something was run.
same_again() { # label history prompt shown-below-the-restored-text
	text="$2"$'\n'
	restored_and_saved "$3"
	restored_and_saved "$4"
	assert_eq "$(seen | \grep .)" "$2"$'\n'"$(without_last_line "$4")" "same command after a restore, $1"
}
same_again "similar output" $'$ make\n5 passed' '$ ' $'$ make\n7 passed\n$ '
same_again "same output" $'$ make\nok' '$ ' $'$ make\nok\n$ '
same_again "folder and clock in the prompt" $'~/a % make\nok 1' '~/a %      9:59' $'~/a % make\nok 2\n~/a %      10:00'
same_again "text that was not entered" $'$ make\nok 1' '$ ' $'$ make\nok 2\n$ git log'
same_again "other sign after an error (guard)" \
	$'~/a\n❯ make\nerror 1\n~/a' '❯ ' $'~/a\n❯ make\nerror 2\n~/a\n✗ '

# What a shell shows by itself when it starts is not proven to be a prompt the first
# time. Nor is it if only the glyphs differ, which awk on macOS takes for equal.
text="$history"$'\n'
restored_and_saved '$ '
restored_and_saved $'Welcome\n$ '
assert_eq "$(seen | \grep .)" "$history"$'\nWelcome' "message of a new shell: stays the first time"
restored_and_saved $'Welcome\n$ '
restored_and_saved $'Welcome\n$ '
assert_eq "$(seen | \grep .)" "$history"$'\nWelcome' "message of a new shell: later cycles add nothing"
utf8="$(locale -a 2>/dev/null | \grep -iE '^(en_US|C)\.utf-?8$' | head -1)"
outer_locale="${LC_ALL-not set}"
export LC_ALL="${utf8:-C}"
text=$'$ show\n結果\n'
restored_and_saved '$ '
restored_and_saved $'準備\n$ '
assert_eq "$(seen | \grep .)" $'$ show\n結果\n準備' "UTF-8: other glyphs are another text"
if [ "$outer_locale" = "not set" ]; then unset LC_ALL; else export LC_ALL="$outer_locale"; fi

teardown
finish
