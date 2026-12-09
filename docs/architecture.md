# Architecture

A current-state map of how Severance fits together. Unlike the dated,
point-in-time design docs under [`docs/specs/`](specs/), this file tracks
the live system and is updated as the code changes.

Severance is a background daemon that enforces a hard daily computer
shutdown with escalating warnings. It runs as a macOS LaunchAgent, drives
notifications and shutdown through `osascript`, integrates with tmux for a
status-bar countdown, and exposes an overtime opt-out over distributed
Erlang RPC.

## Entry points

A single binary is both the daemon and the CLI. `Severance.Application.start/2`
([`lib/severance/application.ex`](../lib/severance/application.ex)) picks a
path on boot:

- Running as a packaged Burrito binary with CLI arguments — parse the
  argv and `dispatch/1` the command (`sev status`, `sev otp`, `sev init`,
  `sev update`, …), then `System.halt/1`.
- Otherwise (dev/test, or `sev` with no command) — start the daemon
  supervision tree in-process.

`sev` with no subcommand spawns a detached background daemon via
`CLI.start_background/2`; `sev --daemon` runs the tree in the foreground.

## Process model

The daemon supervises two children, one-for-one:

```
Severance.Supervisor (one_for_one)
├── Severance.Countdown                       GenServer — the shutdown state machine
└── Severance.StatusPublisher.Supervisor      Supervisor (one_for_one)
    ├── Registry                               name registry for workers
    └── Severance.StatusPublisher.Worker …     one GenServer per configured publisher
```

- `Countdown` ([`lib/severance/countdown.ex`](../lib/severance/countdown.ex))
  owns all timing and shutdown behavior.
- `StatusPublisher.Supervisor`
  ([`lib/severance/status_publisher/supervisor.ex`](../lib/severance/status_publisher/supervisor.ex))
  starts a `Registry` plus one `Worker` per entry in the resolved
  `:publishers` config. A crashing publisher is isolated to its own worker
  and does not affect siblings or the countdown.

## Countdown state machine

`Countdown` moves through phases as the configured shutdown time
approaches:

```
waiting → gentle → aggressive → final → shutdown | overtime → done
```

- On `init`, it schedules a wake-up for T-30 (polling once per minute
  until then) and a separate midnight-reset check that also polls once
  per minute.
- At T-30 it enters `gentle` and begins ticking. Each `:tick` recomputes
  the phase from minutes-remaining (`Severance.Phase.phase_for_remaining/1`),
  sends a notification, and re-schedules the next tick at the phase's
  cadence (`Severance.Phase.interval_ms/1`).
- At T-15 (entering `aggressive`) it checks tmux for panes idle past the
  stale threshold and notifies for each.
- At T-0 (`shutdown`), in severance mode it notifies, calls
  `Severance.System.shutdown_machine/0`, and keeps retrying once per
  minute. In overtime mode it fires a notification burst instead.
- Weekends: `effective_mode/1` forces overtime regardless of the stored
  mode, so the machine never shuts down — you get the burst instead.
- Late start (`:late_start`): fires when `shutdown_time` has already passed
  at boot, `sev reload`, or the `:check_countdown_start` poll (which also
  catches a clock jump — e.g. sleep at 16:00, wake at 18:00 past a 17:00
  shutdown). By default (`shutdown_on_late_start: false`) this never powers
  the machine off immediately — it takes the same "burst or finish" path as
  the T-0 overtime arm (`maybe_burst_and_finish/1`, shared by both), leaving
  the daemon alive so the next `:midnight_reset` arms tomorrow. Setting
  `shutdown_on_late_start: true` restores the immediate power-off.
- Cancelling overtime (`sev notp` → `Countdown.cancel_overtime/0`): a no-op
  replying `:not_overtime` when the stored mode is already severance.
  Otherwise it flips the mode back and logs `overtime_cancelled`. Before
  `shutdown_time` nothing else changes — the running countdown shuts down at
  T-0. After `shutdown_time` on a weekday it cancels any in-progress burst
  (tracked in `burst_ref`, plus a mailbox flush of `:overtime_burst`) and
  runs the T-0 severance arm immediately. On weekends it never shuts down.
- Midnight reset: overtime is a single-day opt-out. The `:midnight_reset`
  check runs once per minute (`ms_until_midnight_check/1`) and resets the
  session to a fresh severance day once the local date advances,
  re-arming the next day's shutdown. It polls instead of setting one timer
  for midnight because BEAM timers count monotonic time, which stops while
  macOS sleeps; a single long timer fired hours late after an overnight
  sleep and skipped that day's shutdown.
- Reload (`sev reload`): re-resolves config and re-arms the countdown-start
  timer with the new `shutdown_time`, in place. `mode` and `day` are
  preserved. The struct tracks the pending countdown-start/tick timer in
  `timer_ref`; reload cancels it and flushes every self-sent transition
  message (`:tick`, `:check_countdown_start`, `:late_start`,
  `:start_countdown`) already in the mailbox — unconditionally, even when
  `timer_ref` is already `nil`, since `:check_countdown_start` and
  `schedule_countdown_start/1` both null it out right after self-sending
  one of those messages. Without the unconditional flush, a stale
  `:late_start` queued by an in-flight `:midnight_reset` (or a poll that
  fired moments before reload) could still run against the freshly-reloaded
  state and trigger a shutdown the reload was meant to avert. Reload
  deliberately does **not** touch the `:retry_shutdown` or
  `:overtime_burst` chains — those aren't tracked in `timer_ref` (the burst
  has its own `burst_ref`, used only by `cancel_overtime/0`) — so it
  can't be used to cancel a shutdown or opt-out already in progress.

### Phases as a single source of truth

`Severance.Phase` ([`lib/severance/phase.ex`](../lib/severance/phase.ex))
is the one place that defines the escalating phases. Each phase carries
its threshold (minutes-remaining lower bound), tick cadence, notification
sound, tmux color, and blink. Consumers read from it rather than each
holding a parallel copy:

| Consumer | Reads |
|---|---|
| `Countdown` | `phase_for_remaining/1`, `interval_ms/1` |
| `Notifier` | `sound/1` |
| `StatusPublisher.Tmux.Format` | `color/2`, `blink?/1` |
| `Status` | `name/0` (the `phase` type) |

Adding or re-ordering a phase is a one-place edit here. This sets up the
roadmap item "Configurable escalation phases": the static phase list is
the seam a config-driven version would replace.

`:waiting`, `:shutdown`, and `:done` are not part of the escalating
sequence proper — they have a status color but no tick cadence or sound.

## Configuration

Configuration is resolved in `Application.resolve_config/2`, layering
sources lowest-to-highest:

1. Compiled defaults (`config/config.exs`)
1. User config file (`~/.config/severance/config.exs`)
1. `SEVERANCE_SHUTDOWN_TIME` environment variable
1. `--shutdown-time` CLI flag

The user config file is **executed as Elixir code** via `Code.eval_file/1`
(`Severance.Config`, [`lib/severance/config.ex`](../lib/severance/config.ex)) —
it is not parsed as inert data. Publisher entries are functions defined in
that file, so it must live in a directory you control.

`start_daemon/1` snapshots layer 1 into `:compiled_defaults` Application env
once, at boot, before the first `resolve_config/2` call. `resolve_config/2`
reads layer 1 from that snapshot when present, falling back to a live
`Application.get_env` read otherwise (tests calling `resolve_config/2`
directly, without booting the daemon, have no snapshot). This matters
because `resolve_config/2` also *writes* `:overtime_notifications`,
`:log_file`, `:shutdown_on_late_start`, and `:publishers` as a side effect —
without the snapshot, layer 1 would drift to the last-resolved value instead
of staying the true compiled default, so deleting the user's config file and
reloading would read back stale prior settings rather than resetting to
defaults. When the
config file is missing, `:publishers` resets to `%{}` for the same reason —
a deleted config file clears the publisher set rather than leaving the
last-resolved one running.

A shutdown time pinned above the config file — by `--shutdown-time` at
launch or by `SEVERANCE_SHUTDOWN_TIME` — is reported back from
`Application.reload/1` as `pinned_by: :launch_flag | :env | nil`, so `sev
reload` can tell the user *why* an edited config file had no effect instead
of silently ignoring it.

## RPC seam

The daemon registers as `severance@localhost` (short names) with EPMD,
starting both EPMD and BEAM distribution itself
(`Application.ensure_distribution/0`) because Burrito's launcher never sets
`RELEASE_DISTRIBUTION`/`RELEASE_NODE`.

CLI commands that talk to a running daemon (`sev otp`, `sev notp`, `sev reload`,
`sev status`, and the `daemon_running?/0` readiness check) connect over
distributed Erlang in `CLI.with_daemon_rpc/2`:

1. Start a temporary node `severance_cli_<rand>@localhost`.
1. Set the cookie to `Node.get_cookie/0` — the cookie baked into the
   release, shared by both sides because the CLI and daemon are the same
   binary.
1. `Node.connect/1` to `severance@localhost`, then `:rpc.call/4` into
   `Severance.Countdown` (`sev otp`, `sev notp`, `sev status`) or
   `Severance.Application` (`sev reload`).

## System adapter (test seam)

All OS interaction — notifications, shutdown, tmux commands — goes through
the `Severance.System` behaviour
([`lib/severance/system.ex`](../lib/severance/system.ex)). `adapter/0`
returns the module configured under `:severance, :system_adapter`,
defaulting to `Severance.System.Real` (`osascript` + tmux CLI). Tests
configure `Severance.System.Test`, which records calls to the test process
mailbox instead of touching the machine. Nothing in the daemon shells out
directly; it always goes through the adapter.

## Status publishers

Publishers run on the daemon and push status snapshots
(`Severance.Status`) to a sink — a tmux user variable, a polybar file, etc.
Each is a map in the user config with a formatter function and an interval.
`sev init --with-tmux` seeds a tmux countdown publisher. See
[`docs/configuration.md`](configuration.md) for the full publisher
contract.

`sev reload` rebuilds the whole worker set: `StatusPublisher.Supervisor.reload/0`
terminates and deletes every `{:publisher, _}` child, then starts one per
entry in the (possibly changed) `:publishers` config. A publisher removed
from config gets its `:teardown` run on the way out; a new one runs
`:teardown` then `:setup` on init, same as any fresh worker start.

`reload/0` returns `{:ok, started_count, failed_names}` rather than
silently reporting the configured count — a publisher spec missing `:fn`
(or otherwise malformed) fails `Supervisor.start_child/2`, and that failure
is now collected rather than discarded. `Application.reload/1` propagates
the failed names as `failed_publishers:`; `CLI.run_reload/0` returns
`{:error, _}` when any publisher failed to start, so `sev reload` exits
non-zero and surfaces the bad config instead of claiming success.

## Module map

| Module | Responsibility |
|---|---|
| `Severance.Application` | Boot; dispatch CLI commands or start the tree; config resolution; distribution setup |
| `Severance.CLI` | Argument parsing, daemon lifecycle, RPC plumbing, status/usage output |
| `Severance.Countdown` | Shutdown state machine (phases, midnight reset, weekend, overtime) |
| `Severance.Phase` | Single source of truth for per-phase attributes |
| `Severance.Config` | Read/write the user config file |
| `Severance.Notifier` | Build and send macOS notifications per phase/mode |
| `Severance.Status` | Daemon-state snapshot passed to publishers and `sev status` |
| `Severance.ActivityLog` | Append-only session/overtime event log |
| `Severance.Init` | First-run setup: config, LaunchAgent plist, tmux instructions |
| `Severance.Updater` | Self-update from GitHub releases (OTP stdlib only) |
| `Severance.System` (+ `Real`/`Test`) | OS interaction behaviour and adapters |
| `Severance.StatusPublisher.*` | Publisher supervision, workers, and tmux helpers |

## Known rough edges

Documented here so they are visible; not fixed in this pass.

- **Config resolution leaks through Application env.** `resolve_config/2`
  writes resolved values (`:publishers`, `:overtime_notifications`,
  `:log_file`) into Application env as a side effect, and `Countdown` /
  `Worker` read them back piecemeal. There is no single runtime struct
  that represents the effective config.
- **RPC/distribution setup is duplicated.** The daemon
  (`Application.ensure_distribution/0`) and the CLI's connect path
  (`CLI.with_daemon_rpc/2`) each independently know about node naming,
  EPMD, cookies, and short names.
- **`Severance.CLI` is a large module** (~880 lines) carrying many
  responsibilities — argument parsing, daemon lifecycle, RPC plumbing,
  status formatting, publisher debugging, and usage text. Splitting it
  along those seams would make each piece independently testable.
