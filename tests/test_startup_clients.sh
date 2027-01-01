#!/usr/bin/env bash
# Starting tmux with @persist-startup-restore on, with real first clients: who waits, who
# gets in, and what is there then. See tests/helpers/startup_runs.sh.
#
# PERSIST_TEST_LONG=1 runs the long form: 15 sessions, the real time limit, and clients
# killed at several moments. It takes about a quarter of an hour and 23 terminals.
# PERSIST_TEST_STARTUP has more options for it, like
# "--versions 3.2a --bin-dir <folder> --runs kill0.5,kill2".

set -- --fast
[ -z "$PERSIST_TEST_LONG" ] || set --
# shellcheck disable=SC2086 # several options
exec bash "$(dirname "$0")/helpers/startup_runs.sh" "$@" $PERSIST_TEST_STARTUP
