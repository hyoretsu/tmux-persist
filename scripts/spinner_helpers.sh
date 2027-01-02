start_spinner() {
	"$CURRENT_DIR/tmux_spinner.sh" "$1" "$2" &
	export SPINNER_PID=$!
}

stop_spinner() {
	kill $SPINNER_PID
	# Wait for it, or its last message could replace the one shown after this. TERM may
	# be ignored, so don't wait forever.
	local i
	for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
		kill -0 $SPINNER_PID 2>/dev/null || break
		sleep 0.05
	done
	kill -KILL $SPINNER_PID 2>/dev/null
	wait $SPINNER_PID 2>/dev/null
}
