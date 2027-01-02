# Automatic saving and restoring

`tmux-persist` installs a few tmux hooks so you rarely have to think about
saving or restoring. Both behaviors are **enabled by default**. It can also
[restore every saved session when tmux starts](#restore-everything-when-tmux-starts),
which is off by default.

## Auto-save on exit

Sessions are saved automatically when:

- a client **detaches** (`prefix + d`),
- a client **disconnects** (terminal closed / connection dropped),
- a session is **closed** (`Ctrl-d` out of the last pane).

This is wired with the `client-detached` and `session-closed` tmux hooks. On
detach/disconnect the session is still alive, so its full contents are captured.

Disable it with:

    set -g @persist-save-on-exit 'off'

### Saving on `Ctrl-d` (shell integration)

`Ctrl-d` is special. It makes the shell exit, which closes the pane and then the
session. By the time tmux fires `pane-exited` / `session-closed`, the pane is
already gone — its contents can no longer be captured. So the auto-save hooks
alone leave a `Ctrl-d`-closed session with only its most recent snapshot (the
last detach or manual save).

To save *at the moment of* `Ctrl-d`, save from the shell just before it exits,
while the pane is still alive. This only saves; it does not change what `Ctrl-d`
does. Add the snippet for your shell to its rc file. `@persist-save-script-path`
is set by the plugin, so you never hardcode the path. What follows `--`
is always read as a session name, even if it is `all` or `quiet`.

bash, ksh, dash, POSIX `sh` — `trap … EXIT` (`~/.bashrc`, `~/.kshrc`, `$ENV`):

    if [ -n "$TMUX" ]; then
      _persist_save_on_exit() {
        set +m   # or bash can print "child setpgid: Operation not permitted" here
        script="$(tmux show-option -gqv @persist-save-script-path)"
        [ -n "$script" ] && "$script" quiet -- "$(tmux display-message -p -t "$TMUX_PANE" '#{session_name}')" >/dev/null 2>&1
      }
      trap _persist_save_on_exit EXIT
    fi

zsh (`~/.zshrc`) — uses the `zshexit` hook:

    if [ -n "$TMUX" ]; then
      zshexit() {
        local script; script="$(tmux show-option -gqv @persist-save-script-path)"
        [ -n "$script" ] && "$script" quiet -- "$(tmux display-message -p -t "$TMUX_PANE" '#{session_name}')" >/dev/null 2>&1
      }
    fi

fish (`~/.config/fish/config.fish`) — uses the `fish_exit` event:

    if set -q TMUX
      function __persist_save_on_exit --on-event fish_exit
        set -l script (tmux show-option -gqv @persist-save-script-path)
        test -n "$script"; and "$script" quiet -- (tmux display-message -p -t "$TMUX_PANE" '#{session_name}') >/dev/null 2>&1
      end
    end

`csh`/`tcsh` have no exit hook, so this trick is not possible there; rely on the
detach/disconnect auto-save instead.

## Auto-restore on session creation

When a session is created, its saved contents are restored automatically (using
the `session-created` hook). Create a session named like a saved one and it
comes back with its windows, panes and pane contents:

    tmux new -s my-project

Sessions with no saved snapshot are left untouched and produce no message.

A program you start in the first 5 seconds of such a session can be lost: the restore
can still replace the first pane then. Turn auto-restore off if that matters to you.

A session whose name is only a number is not restored automatically if its snapshot is
older than `@persist-delete-backup-after` allows. A message says so. Press the restore
key in the session to get it back.

When the plugin is loaded, it also restores the sessions that are less than a minute
old. Older ones are left as they are, also if you turn auto-restore on later.

Disable it with:

    set -g @persist-auto-restore 'off'

## Restore everything when tmux starts

With this option, starting tmux brings back all saved sessions and their programs:

    set -g @persist-startup-restore 'on'

It is off by default, and any value other than `on` means off. It applies from the next
start of the tmux server. If you turn it on in a running server, a message says so when
you reload the config. Only a server that is less than a minute old restores right then.

- **The first terminal waits.** It shows nothing until the sessions are back. With 12 to
  15 sessions that took 13 to 23 seconds on a busy Mac. After at most 60 seconds tmux goes
  on, and the restore continues in the background. If the session you asked for is not
  there yet, `tmux attach -t <name>` fails. Try again a little later.
- **If you close the first terminal while it waits,** the next one can wait for up to 60
  seconds too. The restore goes on.
- **Use `tmux new -A -s <name>`** to start tmux. `tmux new -s <name>` fails with
  "duplicate session" if that session was restored. Plain `tmux` adds a new numbered
  session at every start, which is saved and comes back at the next one.
- **Closed sessions come back too,** also those you closed on purpose. Sessions that were
  last saved long before the others are skipped, as with
  [`restore.sh all`](restoring_previously_saved_environment.md#restoring-everything-at-once).
- **It runs once per server.** Reloading the config later does not bring back a session
  that you have closed.
- **It only runs on a server whose socket is called `default`,** which is the one that
  plain `tmux` uses. A server started with `tmux -L work` restores nothing by itself.
- **It shows no message,** also if something could not be restored, because no terminal may
  be there to show it. To see what is missing, skipped or damaged, run
  `~/path/to/tmux-persist/scripts/restore.sh all`. It changes nothing in sessions that are
  complete. Run it also if the restore was interrupted: reloading the config does not
  continue it.

It does not depend on `@persist-auto-restore`, which restores one session when you create
it. You can use either or both, also with `@continuum-restore` on: whichever comes second
changes nothing in sessions that are complete. Of this option and `@continuum-restore` you
need only one. If your config or a script of yours already runs `restore.sh all` when tmux
starts, remove that.

If nothing is restored, and the key bindings are missing too, the server may have been
started with a short `PATH` that does not include `tmux`, for example by a login service.

## Manual save and restore

The key bindings still work and act on the **current** session only:

- `prefix + Ctrl-s` — save the session you are attached to
- `prefix + Ctrl-r` — restore the session you are attached to

To restore a specific session by name from the shell:

    $ ~/path/to/tmux-persist/scripts/restore.sh <session-name>

## What a restore replaces

A restore adds the windows and panes that are missing. It goes by their numbers. When you
close a pane, or a window with `renumber-windows` on, the ones after it move up. Restoring
the session again then adds a second copy of the last one, not the one that you closed.

It never closes or types into a pane that is in use. Only the single pane of a new session
is replaced, and only if it shows a shell with nothing running in it. The session must be
less than a minute old, unless auto-restore does it. A pane that a restore created is never
replaced.

If the restore keeps a shell in the place of a saved program, a message names the
program. To start it, run `tmux kill-session` in that session and open the session
again. Press the restore key too if auto-restore is off.

If a restore was interrupted, restore the session again: the missing panes are added. A
program that may not have been started is named in the message, and is not started again.
