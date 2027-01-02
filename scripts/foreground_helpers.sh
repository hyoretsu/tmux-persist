# For the save strategies. Prints the child of the shell $1 that is in the foreground of its
# terminal, or that leads to the program there: a script or a second shell, not what runs in
# it. Of a pipeline that is the first program. Prints "<pid> <command line>", or only the
# pid without "args" as $2.
#
# Returns 1 if the shell itself is in the foreground or if that can't be told, and prints
# the first child then, if there is one. Returns 2 if ps doesn't know the columns (BusyBox)
# or can't be run. Otherwise the answer counts, also if it is empty: no other child is in
# the foreground.
foreground_child() {
	\ps -awwo "stat,pid,ppid,pgid,tpgid${2:+,$2}" 2>/dev/null |
		LC_ALL=C awk -v shell="$1" '
			# Forgets the way it went, so it ends even if the list has a circle.
			function child_above(pid,    up) {
				while ((up = parent[pid]) != "" && up != shell) {
					delete parent[pid]
					pid = up
				}
				return up == shell ? pid : ""
			}
			$2 $3 $4 ~ /^[0-9]+$/ && $5 ~ /^-?[0-9]+$/ {
				listed[++count] = $2
				parent[$2] = $3
				group[$2] = $4
				if ($3 != shell) next
				if (first == "") first = $2
				# The terminal of a session leader ("s") is not that of the shell.
				if ($1 !~ /s/ && $5 > 0) foreground = $5
				command = $0
				for (i = 1; i <= 5; i++) sub(/^ *[^ ]+/, "", command)
				commands[$2] = command   # after a space
			}
			END {
				if (!count) exit 2
				if (first == "") exit 1
				if (foreground == "" || foreground == shell) {
					print first commands[first]
					exit 1
				}
				child = child_above(foreground)
				for (i = 1; i <= count && child == ""; i++)
					if (group[listed[i]] == foreground) child = child_above(listed[i])
				if (child != "") print child commands[child]
			}
		'
}
