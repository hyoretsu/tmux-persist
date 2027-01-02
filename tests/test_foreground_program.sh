#!/usr/bin/env bash
# The saved program of a pane is the one in the foreground, also if the shell started
# others in the background before it.

source "$(dirname "$0")/helpers/test_helpers.sh"

new_test_folder BIN_DIR
FILE="$BIN_DIR/followed"
: > "$FILE"

# A stand-in for ps, for the panes of this test only, because running ps can be forbidden
# and because some have less to tell. Everything but the group in the foreground, whose
# first process is in the file "foreground", is asked from the system. The file "mode" has
#   full      all columns that are listed below
#   busybox   like BusyBox: no -p, no "tpgid", and no "+" in "stat"
#   blocked   nothing at all, as in a macOS sandbox
#   real      no stand-in, the real ps answers
#   given     the processes in the file "given": stat, pid, ppid, pgid, tpgid and command.
#             Without -ww it cuts the lines, as on macOS where there is no terminal
# What it does not know is noted in the file "unknown", and fails. Each terminal that it is
# asked about is noted in the file "terminals".
cat > "$BIN_DIR/ps" <<STUB
#!/usr/bin/env perl
my (\$dir, \$pgrep, \$real) = ('$BIN_DIR', '$(type -P pgrep)', '$(type -P ps)');
STUB
cat >> "$BIN_DIR/ps" <<'STUB'
use strict;
use warnings;
sub content { open my $f, '<', "$dir/$_[0]" or return ''; my $text = <$f> // ''; chomp $text; $text }
my $mode = content('mode');
exec $real, @ARGV if $mode eq 'real';
sub refuse { print STDERR "ps: $_[0]\n"; exit 1 }
sub unknown { open my $f, '>>', "$dir/unknown"; print $f "$_[0] in: ps @ARGV\n"; refuse($_[0]) }
if ($mode eq 'blocked') { print STDERR "ps: Operation not permitted\n"; exit 126 }

my (@columns, %only, $terminal);
my $wide = 0;
my @rest = @ARGV;
while (@rest) {
	my $word = shift @rest;
	unknown("argument $word") unless $word =~ s/^-//;
	while ($word =~ s/^(.)//) {
		my $flag = $1;
		$wide++ if $flag eq 'w';
		next if $flag =~ /[aAexw]/;
		unknown("option -$flag") unless $flag =~ /[opt]/;
		refuse("invalid option -- '$flag'") if $mode eq 'busybox' and $flag ne 'o';
		my $value = length $word ? $word : shift @rest;
		$word = '';
		if ($flag eq 'o') {
			# A header takes the rest of the argument.
			while ($value =~ s/^([a-z]+)(?:=([^,]*.*)$|,|$)//) {
				my ($name, $header) = ($1, $2);
				if (defined $header and $header =~ s/^,//) { $value = $header; $header = '' }
				push @columns, [$name, $header // uc $name];
			}
		} elsif ($flag eq 'p') { $only{$_} = 1 for split /[ ,]+/, $value }
		else { $terminal = $value }
	}
}
unknown('no column') unless @columns;
if (defined $terminal) { open my $f, '>>', "$dir/terminals"; print $f "$terminal\n" }
my %known = map { $_ => 1 } qw(pid ppid pgid stat args command);
$known{tpgid} = 1 if $mode ne 'busybox';
for (@columns) { refuse("bad -o argument '$$_[0]'") if $mode eq 'busybox' and not $known{$$_[0]}; $known{$$_[0]} or unknown("column $$_[0]") }

if ($mode eq 'given') {
	my $width = (79, 131)[$wide];
	print join(' ', map { $$_[1] } @columns), "\n" if grep { length $$_[1] } @columns;
	open my $f, '<', "$dir/given" or unknown('no list');
	while (<$f>) {
		chomp;
		my %p; @p{qw(stat pid ppid pgid tpgid args)} = split ' ', $_, 6;
		$p{command} = $p{args};
		next if %only and not $only{$p{pid}};
		my $line = join ' ', map { $p{$$_[0]} } @columns;
		print defined $width ? substr($line, 0, $width) : $line, "\n";
	}
	exit 0;
}

# The panes' shells and everything below them, in the order of their numbers.
my $list = $^O eq 'linux' ? '-af' : '-lf';
my (%process, @parents);
my $tmux = content('tmux');
for (`$tmux list-panes -a -F '#{pane_pid} #{pane_tty}'`) {
	my ($pid, $tty) = split;
	$process{$pid} = { pid => $pid, ppid => 1, args => 'bash', tty => $tty };
	push @parents, $pid;
}
while (defined(my $parent = shift @parents)) {
	# The delimiter only goes between processes, so a newline in an argument can be told.
	for (split /\|ps\|/, `$pgrep $list -d '|ps|' -P $parent`) {
		my ($pid, $args) = /^(\d+) (.*?)\n?\z/s or next;
		# As the real ones print it: procps has a space for a newline, and "?" for a tab.
		if ($^O eq 'linux') { $args =~ tr/\n\t/ ?/ }
		else { $args =~ s/([\n\t])/sprintf '\\%03o', ord $1/ge }
		$process{$pid} = { pid => $pid, ppid => $parent, args => $args, tty => $process{$parent}{tty} };
		push @parents, $pid;
	}
}
my $foreground = content('foreground');
$foreground = $foreground ? getpgrp $foreground : 0;
my @lines;
for my $pid (sort { $a <=> $b } keys %process) {
	my $p = $process{$pid};
	next if %only and not $only{$pid};
	next if defined $terminal and $$p{tty} !~ m{(^|/)\Q$terminal\E$};
	$$p{pgid} = getpgrp $pid;
	$$p{tpgid} = $foreground;
	$$p{command} = $$p{args};
	$$p{stat} = 'S' . ($mode ne 'busybox' && $$p{pgid} == $foreground ? '+' : '');
	push @lines, join ' ', map { my $name = $$_[0]; $name =~ /^(args|command)$/ ? $$p{$name} : sprintf '%5s', $$p{$name} } @columns;
}
print join(' ', map { $$_[1] } @columns), "\n" if grep { length $$_[1] } @columns;
print "$_\n" for @lines;
exit(@lines ? 0 : 1);
STUB
# The same for pgrep, only used with "given".
mkdir "$BIN_DIR/given_bin" || exit 1
cat > "$BIN_DIR/given_bin/pgrep" <<STUB
#!/bin/bash
delimiter=\$'\\n' parent=""
while [ "\$#" -gt 0 ]; do
	case "\$1" in -d) delimiter="\$2"; shift ;; -P) parent="\$2"; shift ;; esac
	shift
done
awk -v parent="\$parent" -v delimiter="\$delimiter" '
	\$3 == parent { line = \$2; for (i = 6; i <= NF; i++) line = line " " \$i; printf "%s%s", (count++ ? delimiter : ""), line }
	END { if (count) print ""; exit !count }
' "$BIN_DIR/given"
STUB
chmod +x "$BIN_DIR/ps" "$BIN_DIR/given_bin/pgrep"

old_path="$PATH"
export PATH="$BIN_DIR:$PATH"
setup
PATH="$old_path"
echo "'$TEST_TMUX' -L $TEST_SOCKET" > "$BIN_DIR/tmux"
tmuxp set -g default-shell /bin/bash
tmuxp set -g default-command "env PS1=RDY HISTFILE= /bin/bash --norc --noprofile"
tmuxp set -g @persist-processes sleep

layout() { tar xzOf "$TEST_PERSIST_DIR/$1_last" ./layout 2>/dev/null; }
command_of() { tmuxp display-message -p -t "$1" '#{pane_current_command}'; }
runs() { [ "$(command_of "$1")" = "$2" ]; }
ready() { [ "$(pane_text "$1" | \grep . | tail -1)" = RDY ]; }
type_line() { tmuxp send-keys -t "$1" -l "$2"; tmuxp send-keys -t "$1" Enter; }
new_pane() { # session
	tmuxp kill-session -t "$1" 2>/dev/null
	tmuxp new-session -d -s "$1"
	poll_until 10 ready "$1" || _ko "setup: no prompt in $1"
}
next_number=71000
# Whether a process with this command line runs in the pane's shell.
has_process() { pgrep -P "$(tmuxp display-message -p -t "$1" '#{pane_pid}')" -f "^$2\$" >/dev/null; } # session command-line
in_background() { # session [command-line]
	local command="$2"
	next_number=$((next_number + 1))
	[ -n "$command" ] || command="sleep $next_number"
	type_line "$1" "$command & sleep 0.1; clear"
	poll_until 10 ready "$1" || _ko "setup: no prompt in $1"
	has_process "$1" "$command" || _ko "setup: no background job in $1"
}
# tmux itself tells that the program is in the foreground.
in_foreground() { # session command-line name
	local pid
	type_line "$1" "$2"
	poll_until 10 runs "$1" "$3" || _ko "setup: $3 is not in the foreground of $1 (but $(command_of "$1"))"
	pid="$(tmuxp display-message -p -t "$1" '#{pane_pid}')"
	pgrep -P "$pid" -f "$FILE" | head -1 > "$BIN_DIR/foreground"
	[ -s "$BIN_DIR/foreground" ] || _ko "setup: no process of $3"
}
# A second shell, with its own jobs, and a program in the foreground of that.
SECOND_SHELL="/bin/bash --norc --noprofile"
second_shell() { # session
	type_line "$1" "$SECOND_SHELL"
	poll_until 10 has_process "$1" "$SECOND_SHELL" || _ko "setup: no second shell in $1"
	poll_until 10 ready "$1" || _ko "setup: no prompt of the second shell in $1"
	type_line "$1" "tail -f $FILE"
	poll_until 10 runs "$1" tail || _ko "setup: no program in the second shell of $1"
	pgrep -P "$(pgrep -P "$(tmuxp display-message -p -t "$1" '#{pane_pid}')" -f "^$SECOND_SHELL\$")" -f "$FILE" > "$BIN_DIR/foreground"
	[ -s "$BIN_DIR/foreground" ] || _ko "setup: no process of the program in the second shell"
}
assert_saves() { # session command label
	save "$1"
	assert_eq "$(layout "$1" | awk -F'\t' '$1 == "pane" { print $11 }')" ":$2" "$3"
}
use() { # strategy mode
	tmuxp set -g @persist-save-command-strategy "$1"
	echo "$2" > "$BIN_DIR/mode"
}

for strategy in ps pgrep; do
	use "$strategy" full

	new_pane one
	in_foreground one "tail -f $FILE" tail
	assert_saves one "tail -f $FILE" "$strategy: a program alone is saved"

	new_pane one
	in_background one
	in_foreground one "tail -f $FILE" tail
	assert_saves one "tail -f $FILE" "$strategy: a program after a background job is saved"
	tmuxp kill-session -t one
	tmuxp new-session -d -s one
	restore one
	poll_until 10 runs one tail
	assert_eq "$(command_of one)" tail "$strategy: a program after a background job is restored"
	has_process one "tail -f $FILE" && _ok "$strategy: it is restored with its argument" || _ko "$strategy: it is restored with its argument"

	new_pane one
	in_background one
	in_background one
	in_foreground one "tail -f $FILE" tail
	assert_saves one "tail -f $FILE" "$strategy: a program after two background jobs is saved"

	new_pane one
	in_background one "tail -f $BIN_DIR/mode"
	in_foreground one "tail -f $FILE" tail
	assert_saves one "tail -f $FILE" "$strategy: the same program in the background is not taken for the one in the foreground"

	# As without a background job: the first of them, and the script, not what it runs.
	new_pane one
	in_foreground one "tail -f $FILE | cat" tail
	assert_saves one "tail -f $FILE" "$strategy: of a pipeline, the first program is saved"
	new_pane one
	in_background one
	in_foreground one "tail -f $FILE | cat" tail
	assert_saves one "tail -f $FILE" "$strategy: of a pipeline after a background job, the first program is saved"
	printf 'tail -f "$1"\n:\n' > "$BIN_DIR/script"
	new_pane one
	in_foreground one "/bin/bash $BIN_DIR/script $FILE" bash
	assert_saves one "/bin/bash $BIN_DIR/script $FILE" "$strategy: a script is saved, not what it runs"
	new_pane one
	in_background one
	in_foreground one "/bin/bash $BIN_DIR/script $FILE" bash
	assert_saves one "/bin/bash $BIN_DIR/script $FILE" "$strategy: a script after a background job is saved, not what it runs"

	new_pane one
	second_shell one
	assert_saves one "$SECOND_SHELL" "$strategy: a second shell is saved, not what runs in it"
	new_pane one
	in_background one
	second_shell one
	assert_saves one "$SECOND_SHELL" "$strategy: a second shell after a background job is saved, not what runs in it"

	# As without a background job. A command that pgrep prints with the newline is left out.
	# In the others nothing tells that it was one: ps of macOS prints \012, and procps a
	# space (its pgrep only since version 4). The command is never cut short, and the job does
	# not take its place.
	new_pane one
	in_background one
	in_foreground one "tail -f $FILE \$'x\\ny' 2>/dev/null" tail
	save one
	label="$strategy: a command with a newline after a background job"
	assert_eq "$(layout one | \grep -c '^pane')" 1 "$label: the pane is saved"
	saved="$(layout one | awk -F'\t' '$1 == "pane" { print $11 }')"
	case "$(uname) $strategy" in
		Linux*) whole="x y" ;;
		*" ps") whole='x\012y' ;;
		*) whole="" ;;
	esac
	if [ "$saved" = ":" ] || { [ -n "$whole" ] && [ "$saved" = ":tail -f $FILE $whole" ]; }; then
		_ok "$label: it is left out, or whole as the system prints it"
	else
		_ko "$label: it is left out, or whole as the system prints it (got '$saved')"
	fi

	# Nothing but the shell is in the foreground, and it must not hide the program.
	new_pane one
	in_foreground one "tail -f $FILE" tail
	tmuxp display-message -p -t one '#{pane_pid}' > "$BIN_DIR/foreground"
	tmuxp send-keys -t one C-z
	poll_until 10 runs one bash || _ko "setup: tail is not stopped"
	assert_saves one "tail -f $FILE" "$strategy: a stopped program is saved"

	new_pane one
	tmuxp display-message -p -t one '#{pane_pid}' > "$BIN_DIR/foreground"
	assert_saves one "" "$strategy: of an idle shell, no program is saved"
done

# ps can be slow if it lists everything, so it is only asked about the pane's terminal.
use ps full
new_pane one
in_foreground one "tail -f $FILE" tail
rm -f "$BIN_DIR/terminals"
save one
assert_eq "$(sed 's,^/dev/,,' "$BIN_DIR/terminals" 2>/dev/null | sort -u)" "$(tmuxp display-message -p -t one '#{pane_tty}' | sed 's,^/dev/,,')" "ps is asked about the terminal of the pane"

# --- given lists of processes, for what depends on the moment in a real pane ---
# 100 is the shell. The background job is always its first child.
assert_answers() { # command label; the list is the input
	local strategy
	cat > "$BIN_DIR/given"
	echo given > "$BIN_DIR/mode"
	for strategy in ps pgrep; do
		assert_eq "$(PATH="$BIN_DIR/given_bin:$BIN_DIR:$PATH" "$PLUGIN_DIR/save_command_strategies/$strategy.sh" 100)" "$1" "$strategy: $2"
	done
}
assert_answers "tail -f x" "the first program of a pipeline has ended: the one that is left is saved" <<'LIST'
Ss 100 1 100 302 bash
S 201 100 201 302 sleep 71
S+ 303 100 302 302 tail -f x
LIST
assert_answers "tail -f x" "a child with a terminal of its own does not hide the program" <<'LIST'
Ss 100 1 100 202 bash
S 201 100 201 202 sleep 71
S+ 202 100 202 202 tail -f x
Ss+ 203 100 203 203 other
LIST
assert_answers "" "what is in the foreground belongs to no child: no other program is saved for it" <<'LIST'
Ss 100 1 100 900 bash
S 201 100 201 900 sleep 71
S 202 100 202 900 sleep 72
S+ 900 1 900 900 other
LIST
long="tail -f $(printf '%0300d' 0)"
assert_answers "$long" "a long command is saved whole" <<LIST
Ss 100 1 100 202 bash
S 201 100 201 202 sleep 71
S+ 202 100 202 202 $long
LIST

# --- a ps that can't tell what is in the foreground ---
for how in "ps busybox" "pgrep busybox" "pgrep blocked"; do
	use ${how}
	label="${how% *}, where ps is ${how#* }"
	new_pane one
	in_foreground one "tail -f $FILE" tail
	assert_saves one "tail -f $FILE" "$label: a program alone is saved"
	new_pane one
	in_background one
	in_foreground one "tail -f $FILE" tail
	save one
	case "$(layout one | awk -F'\t' '$1 == "pane" { print $11 }')" in
		":sleep $next_number"|":tail -f $FILE") _ok "$label: one of two programs is saved" ;;
		*) _ko "$label: one of two programs is saved (got '$(layout one | \grep '^pane')')" ;;
	esac
done

# --- the real ps, where it can be run ---
if ps -p $$ >/dev/null 2>&1; then
	for strategy in ps pgrep; do
		use "$strategy" real
		new_pane one
		in_background one
		in_foreground one "tail -f $FILE" tail
		assert_saves one "tail -f $FILE" "$strategy, with the real ps: a program after a background job is saved"
	done
else
	echo "  skip - the real ps can't be run here"
fi

assert_eq "$(cat "$BIN_DIR/unknown" 2>/dev/null)" "" "the stand-in for ps knew every question"
teardown
remove_test_folder "$BIN_DIR"
finish
