start_spinner() {
	$CURRENT_DIR/tmux_spinner.sh "$1" "$2" &
	export SPINNER_PID=$!
}

stop_spinner() {
	kill $SPINNER_PID
	# or its last message could replace the one shown after this
	wait $SPINNER_PID 2>/dev/null
}
