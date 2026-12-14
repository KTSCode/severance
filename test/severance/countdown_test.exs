defmodule Severance.CountdownTest do
  use ExUnit.Case, async: false
  use Mimic

  import ExUnit.CaptureLog

  alias Severance.Countdown
  alias Severance.System.Test

  doctest Countdown

  @frozen_now ~N[2026-04-09 10:00:00]

  setup do
    frozen = @frozen_now
    Application.put_env(:severance, :now_fn, fn -> frozen end)
    on_exit(fn -> Application.delete_env(:severance, :now_fn) end)
    :ok
  end

  describe "overtime/0" do
    test "switches mode from severance to overtime" do
      start_supervised!({Countdown, shutdown_time: ~T[23:59:59]})

      assert :ok = Countdown.overtime()
      assert Countdown.mode() == :overtime
    end
  end

  describe "cancel_overtime/0" do
    setup do
      parent = self()

      stub(Test, :shutdown_machine, fn ->
        send(parent, :shutdown_machine_called)
        :ok
      end)

      :ok
    end

    test "returns :not_overtime and leaves severance mode alone" do
      start_supervised!({Countdown, shutdown_time: ~T[23:59:59]})

      assert Countdown.cancel_overtime() == :not_overtime
      assert Countdown.mode() == :severance
    end

    test "before shutdown time, switches back to severance without shutting down" do
      pid = start_supervised!({Countdown, shutdown_time: ~T[23:59:59], mode: :overtime})
      Mimic.allow(Test, self(), pid)

      assert Countdown.cancel_overtime() == :ok
      assert Countdown.mode() == :severance
      refute_received :shutdown_machine_called
    end

    test "after shutdown time, shuts down immediately and stops the burst" do
      capture_log(fn ->
        pid = start_supervised!({Countdown, shutdown_time: ~T[00:00:01], mode: :overtime})
        Mimic.allow(Test, self(), pid)

        # Let :late_start run and the overtime burst get going
        Process.sleep(100)
        assert is_reference(:sys.get_state(pid).burst_ref)

        assert Countdown.cancel_overtime() == :shutting_down
        assert_received :shutdown_machine_called

        state = :sys.get_state(pid)
        assert state.mode == :severance
        assert state.phase == :done
        assert state.burst_ref == nil

        {:messages, messages} = Process.info(pid, :messages)
        refute Enum.any?(messages, &match?({:overtime_burst, _}, &1))
      end)
    end

    test "on a weekend, switches mode but never shuts down" do
      # 2026-04-11 is a Saturday
      Application.put_env(:severance, :now_fn, fn -> ~N[2026-04-11 10:00:00] end)

      capture_log(fn ->
        pid = start_supervised!({Countdown, shutdown_time: ~T[00:00:01], mode: :overtime})
        Mimic.allow(Test, self(), pid)

        assert Countdown.cancel_overtime() == :weekend
        assert Countdown.mode() == :severance
        refute_received :shutdown_machine_called
      end)
    end
  end

  describe "mode/0" do
    test "defaults to severance mode" do
      start_supervised!({Countdown, shutdown_time: ~T[23:59:59]})

      assert Countdown.mode() == :severance
    end
  end

  describe "status/0" do
    test "returns %Severance.Status{} with mode, phase, shutdown_time, minutes_remaining" do
      future = @frozen_now |> NaiveDateTime.add(3600) |> NaiveDateTime.to_time()
      start_supervised!({Countdown, shutdown_time: future})

      status = Countdown.status()

      assert %Severance.Status{} = status
      assert status.mode == :severance
      assert status.phase == :waiting
      assert status.shutdown_time == future
      assert is_integer(status.minutes_remaining)
      assert is_integer(status.seconds_remaining)
    end

    test "reflects overtime mode" do
      future = @frozen_now |> NaiveDateTime.add(3600) |> NaiveDateTime.to_time()
      start_supervised!({Countdown, shutdown_time: future})
      Countdown.overtime()

      status = Countdown.status()

      assert status.mode == :overtime
    end

    test "populates shutdown_on_late_start from Application env" do
      original = Application.get_env(:severance, :shutdown_on_late_start)
      Application.put_env(:severance, :shutdown_on_late_start, true)

      on_exit(fn ->
        if original == nil,
          do: Application.delete_env(:severance, :shutdown_on_late_start),
          else: Application.put_env(:severance, :shutdown_on_late_start, original)
      end)

      future = @frozen_now |> NaiveDateTime.add(3600) |> NaiveDateTime.to_time()
      start_supervised!({Countdown, shutdown_time: future})

      status = Countdown.status()

      assert status.shutdown_on_late_start == true
    end
  end

  describe "tmux isolation" do
    test "never reads or writes tmux status-right" do
      capture_log(fn ->
        pid = start_supervised!({Countdown, shutdown_time: ~T[23:59:59]})
        send(pid, :check_countdown_start)
        Process.sleep(50)

        refute_received {:tmux_cmd, ["show-option" | _]}
        refute_received {:tmux_cmd, ["set-option" | _]}
      end)
    end
  end

  describe "retry_shutdown" do
    setup do
      original = Application.get_env(:severance, :shutdown_on_late_start)
      Application.put_env(:severance, :shutdown_on_late_start, true)

      on_exit(fn ->
        if original == nil,
          do: Application.delete_env(:severance, :shutdown_on_late_start),
          else: Application.put_env(:severance, :shutdown_on_late_start, original)
      end)

      :ok
    end

    test "retries shutdown and schedules another retry indefinitely" do
      capture_log(fn ->
        pid = start_supervised!({Countdown, shutdown_time: ~T[00:00:01]})

        # Let late_start trigger handle_shutdown which fires
        # the first shutdown + schedules :retry_shutdown
        Process.sleep(100)

        state = :sys.get_state(pid)
        assert state.phase == :done

        # Send :retry_shutdown — it should call shutdown_machine
        # and schedule another :retry_shutdown (no stop condition)
        send(pid, :retry_shutdown)
        Process.sleep(50)

        assert Process.alive?(pid)
      end)
    end
  end

  describe "past_shutdown?/1" do
    test "returns true for a time in the past" do
      assert Countdown.past_shutdown?(~T[00:00:01]) == true
    end

    test "returns false for a time in the future" do
      refute Countdown.past_shutdown?(~T[23:59:59])
    end
  end

  describe "late start" do
    test "fires overtime burst instead of shutdown when in overtime mode" do
      capture_log(fn ->
        pid = start_supervised!({Countdown, shutdown_time: ~T[00:00:01], mode: :overtime})

        # Let the GenServer process :late_start and begin the burst
        Process.sleep(100)

        assert Process.alive?(pid)

        # The test adapter sends :shutdown_machine to self() (the GenServer)
        # when shutdown_machine/0 is called. In overtime mode,
        # shutdown_machine should never be called.
        {:messages, messages} = Process.info(pid, :messages)
        refute :shutdown_machine in messages
      end)
    end
  end

  describe "overtime notification toggle" do
    setup do
      original = Application.get_env(:severance, :overtime_notifications)

      on_exit(fn ->
        Application.put_env(:severance, :overtime_notifications, original || true)
      end)

      :ok
    end

    test "skips overtime burst when overtime_notifications is false (late start in overtime mode)" do
      Application.put_env(:severance, :overtime_notifications, false)

      capture_log(fn ->
        pid = start_supervised!({Countdown, shutdown_time: ~T[00:00:01], mode: :overtime})
        Process.sleep(100)

        assert Process.alive?(pid)

        # With notifications disabled, late_start should immediately finish
        # and set phase to :done without scheduling any burst
        state = :sys.get_state(pid)
        assert state.phase == :done
      end)
    end

    test "fires overtime burst when overtime_notifications is true (late start in overtime mode)" do
      Application.put_env(:severance, :overtime_notifications, true)

      capture_log(fn ->
        pid = start_supervised!({Countdown, shutdown_time: ~T[00:00:01], mode: :overtime})
        Process.sleep(100)

        assert Process.alive?(pid)

        # With notifications enabled, the burst is in progress (takes 60s to
        # complete), so phase should NOT be :done yet
        state = :sys.get_state(pid)
        refute state.phase == :done
      end)
    end
  end

  describe "shutdown_on_late_start gate" do
    setup do
      original = Application.get_env(:severance, :shutdown_on_late_start)

      on_exit(fn ->
        if original == nil,
          do: Application.delete_env(:severance, :shutdown_on_late_start),
          else: Application.put_env(:severance, :shutdown_on_late_start, original)
      end)

      :ok
    end

    test "default (unset) does not power off on a late weekday start" do
      parent = self()

      stub(Test, :shutdown_machine, fn ->
        send(parent, :shutdown_machine_called)
        :ok
      end)

      capture_log(fn ->
        pid = start_supervised!({Countdown, shutdown_time: ~T[00:00:01]})
        Mimic.allow(Test, self(), pid)
        Process.sleep(100)

        assert Process.alive?(pid)
        refute_received :shutdown_machine_called
      end)
    end

    test "default (unset) with overtime_notifications false lands on :done" do
      Application.put_env(:severance, :overtime_notifications, false)
      on_exit(fn -> Application.put_env(:severance, :overtime_notifications, true) end)

      capture_log(fn ->
        pid = start_supervised!({Countdown, shutdown_time: ~T[00:00:01]})
        Process.sleep(100)

        state = :sys.get_state(pid)
        assert state.phase == :done
      end)
    end

    test "default (unset) with overtime_notifications true does not reach :done yet" do
      Application.put_env(:severance, :overtime_notifications, true)

      capture_log(fn ->
        pid = start_supervised!({Countdown, shutdown_time: ~T[00:00:01]})
        Process.sleep(100)

        state = :sys.get_state(pid)
        refute state.phase == :done
      end)
    end

    test "true powers off on a late weekday start" do
      Application.put_env(:severance, :shutdown_on_late_start, true)

      parent = self()

      # Global mode (not the private-mode Mimic.allow/3 pattern used
      # elsewhere in this file): init/1 self-sends :late_start synchronously,
      # so the GenServer can process it — and call shutdown_machine/0 — before
      # this test process would otherwise win the race to call
      # Mimic.allow(Test, self(), pid) with the freshly-returned pid.
      Mimic.set_mimic_global()

      stub(Test, :shutdown_machine, fn ->
        send(parent, :shutdown_machine_called)
        :ok
      end)

      capture_log(fn ->
        pid = start_supervised!({Countdown, shutdown_time: ~T[00:00:01]})
        Process.sleep(100)

        assert_received :shutdown_machine_called
        state = :sys.get_state(pid)
        assert state.phase == :done
      end)
    end
  end

  describe "check_countdown_start poll" do
    test "stays in waiting when countdown start is in the future" do
      capture_log(fn ->
        pid = start_supervised!({Countdown, shutdown_time: ~T[23:59:59]})
        send(pid, :check_countdown_start)
        Process.sleep(100)

        state = :sys.get_state(pid)
        assert state.phase == :waiting
      end)
    end

    test "transitions to gentle when countdown start time has passed" do
      # Start with far-future time so init stays in :waiting,
      # then swap shutdown_time to 20min from now (countdown window active)
      capture_log(fn ->
        pid = start_supervised!({Countdown, shutdown_time: ~T[23:59:59]})
        Process.sleep(50)

        frozen_time = NaiveDateTime.to_time(@frozen_now)
        countdown_active_time = Time.add(frozen_time, 20, :minute)

        :sys.replace_state(pid, fn state ->
          %{state | shutdown_time: countdown_active_time}
        end)

        send(pid, :check_countdown_start)
        Process.sleep(100)

        state = :sys.get_state(pid)
        assert state.phase == :gentle
      end)
    end

    test "triggers late_start when past shutdown time, without powering off (clock jump)" do
      # Start with far-future time so init stays in :waiting, then swap to a
      # past time and let the poll detect it — simulating a clock jump
      # (e.g. sleep at 16:00, wake at 18:00 past a 17:00 shutdown_time).
      parent = self()

      stub(Test, :shutdown_machine, fn ->
        send(parent, :shutdown_machine_called)
        :ok
      end)

      capture_log(fn ->
        pid = start_supervised!({Countdown, shutdown_time: ~T[23:59:59]})
        Mimic.allow(Test, self(), pid)
        Process.sleep(50)

        :sys.replace_state(pid, fn state ->
          %{state | shutdown_time: ~T[00:00:01]}
        end)

        send(pid, :check_countdown_start)
        Process.sleep(100)

        refute_received :shutdown_machine_called
      end)
    end
  end

  describe "reset_state/2" do
    test "rolls over to a fresh waiting state when the day advances" do
      state = %Countdown{
        shutdown_time: ~T[17:00:00],
        mode: :overtime,
        phase: :done,
        day: ~D[2026-04-09]
      }

      assert {:reset, fresh} = Countdown.reset_state(state, ~D[2026-04-10])
      assert fresh.mode == :severance
      assert fresh.phase == :waiting
      assert fresh.shutdown_time == ~T[17:00:00]
      assert fresh.day == ~D[2026-04-10]
    end

    test "leaves the session untouched when the date has not advanced" do
      # A DST-driven early fire: the timer elapsed but the wall clock has not
      # crossed midnight, so the session must be left untouched.
      state = %Countdown{
        shutdown_time: ~T[17:00:00],
        mode: :overtime,
        phase: :done,
        day: ~D[2026-04-09]
      }

      assert {:wait, ^state} = Countdown.reset_state(state, ~D[2026-04-09])
    end
  end

  describe "midnight reset" do
    test "reschedules the countdown lifecycle on a day rollover" do
      capture_log(fn ->
        # Shutdown 20 minutes out puts T-30 in the past, so a fresh start
        # transitions straight into the countdown. A stale session day makes
        # the frozen "today" a rollover.
        pid = start_supervised!({Countdown, shutdown_time: ~T[10:20:00], mode: :overtime})
        Process.sleep(50)
        :sys.replace_state(pid, fn state -> %{state | phase: :done, day: ~D[2026-04-08]} end)

        send(pid, :midnight_reset)
        Process.sleep(50)

        state = :sys.get_state(pid)
        assert state.phase == :gentle
        assert state.mode == :severance
        assert state.day == ~D[2026-04-09]
      end)
    end
  end

  describe "reload/1" do
    test "updates shutdown_time and resets phase to :waiting" do
      pid = start_supervised!({Countdown, shutdown_time: ~T[23:59:59]})

      assert :ok = Countdown.reload(~T[23:58:00])

      state = :sys.get_state(pid)
      assert state.shutdown_time == ~T[23:58:00]
      assert state.phase == :waiting
    end

    test "preserves :overtime mode" do
      pid = start_supervised!({Countdown, shutdown_time: ~T[23:59:59]})
      Countdown.overtime()

      Countdown.reload(~T[23:58:00])

      state = :sys.get_state(pid)
      assert state.mode == :overtime
    end

    test "cancels the prior timer" do
      pid = start_supervised!({Countdown, shutdown_time: ~T[23:59:59]})
      old_ref = :sys.get_state(pid).timer_ref

      Countdown.reload(~T[23:58:00])

      new_ref = :sys.get_state(pid).timer_ref
      assert Process.read_timer(old_ref) == false
      refute new_ref == old_ref
    end

    test "reloading to a past time takes the :late_start path without powering off" do
      parent = self()

      stub(Test, :shutdown_machine, fn ->
        send(parent, :shutdown_machine_called)
        :ok
      end)

      pid = start_supervised!({Countdown, shutdown_time: ~T[23:59:59]})
      Mimic.allow(Test, self(), pid)

      log =
        capture_log(fn ->
          Countdown.reload(~T[00:00:01])
          Process.sleep(50)
        end)

      assert log =~ "Started after shutdown time."
      refute_received :shutdown_machine_called
    end

    test "flushes a stale :late_start a racing :midnight_reset queued ahead of reload" do
      # :midnight_reset fires independently of reload (a Process.send_after
      # timer, not a self-send inside reload's own handler), so it can be
      # queued in the mailbox strictly before an already-in-flight reload
      # call. If it resets to a still-past shutdown_time, it self-sends
      # :late_start with timer_ref: nil right before reload's handle_call
      # runs — exactly the case the old cancel_timer(%{timer_ref: nil})
      # no-op clause let through.
      parent = self()

      stub(Test, :shutdown_machine, fn ->
        send(parent, :shutdown_machine_called)
        :ok
      end)

      pid = start_supervised!({Countdown, shutdown_time: ~T[23:59:59]})
      Mimic.allow(Test, self(), pid)

      # Suspend to deterministically queue :midnight_reset ahead of the
      # reload call, rather than racing real timers.
      :sys.suspend(pid)
      :sys.replace_state(pid, fn state -> %{state | day: ~D[2026-04-08], shutdown_time: ~T[00:00:01]} end)
      send(pid, :midnight_reset)

      task = Task.async(fn -> capture_log(fn -> Countdown.reload(~T[23:59:59]) end) end)
      # Give the reload call's message time to queue behind :midnight_reset
      # before resuming — resuming while still suspended would let the
      # GenServer.call block indefinitely.
      Process.sleep(20)
      :sys.resume(pid)
      Task.await(task)
      Process.sleep(30)

      refute_received :shutdown_machine_called

      state = :sys.get_state(pid)
      assert state.phase == :waiting
    end
  end

  describe "ms_until_midnight/1" do
    test "returns milliseconds until the next local midnight" do
      assert Countdown.ms_until_midnight(~N[2026-04-09 23:00:00]) == 3_600_000
      assert Countdown.ms_until_midnight(~N[2026-04-09 00:00:00]) == 86_400_000
    end
  end

  describe "ms_until_midnight_check/1" do
    test "caps the delay at one minute when midnight is further away" do
      assert Countdown.ms_until_midnight_check(~N[2026-04-09 10:00:00]) == 60_000
    end

    test "returns the time left when midnight is under a minute away" do
      assert Countdown.ms_until_midnight_check(~N[2026-04-09 23:59:30]) == 30_000
    end
  end

  describe "weekend detection" do
    test "weekend?/1 returns true for Saturday and Sunday" do
      # 2026-03-28 is a Saturday
      assert Countdown.weekend?(~D[2026-03-28]) == true
      # 2026-03-29 is a Sunday
      assert Countdown.weekend?(~D[2026-03-29]) == true
    end

    test "weekend?/1 returns false for weekdays" do
      # 2026-03-26 is a Thursday
      assert Countdown.weekend?(~D[2026-03-26]) == false
    end
  end

  describe "activity log integration" do
    setup do
      dir = Path.join(System.tmp_dir!(), "severance_test_#{System.unique_integer([:positive])}")
      log_file = Path.join(dir, "activity.log")
      Application.put_env(:severance, :log_file, log_file)

      on_exit(fn ->
        Application.delete_env(:severance, :log_file)
        Application.delete_env(:severance, :activity_log_started_at)
        File.rm_rf!(dir)
      end)

      %{log_file: log_file}
    end

    test "overtime/0 logs an overtime event", %{log_file: log_file} do
      start_supervised!({Countdown, shutdown_time: ~T[23:59:59]})
      Countdown.overtime()

      assert File.exists?(log_file)
      contents = File.read!(log_file)
      assert contents =~ "overtime"
    end

    test "cancel_overtime/0 logs an overtime_cancelled event", %{log_file: log_file} do
      start_supervised!({Countdown, shutdown_time: ~T[23:59:59], mode: :overtime})
      Countdown.cancel_overtime()

      assert File.read!(log_file) =~ "overtime_cancelled"
    end

    test "cancel_overtime/0 logs nothing when overtime is not active", %{log_file: log_file} do
      start_supervised!({Countdown, shutdown_time: ~T[23:59:59]})
      Countdown.cancel_overtime()

      refute File.exists?(log_file)
    end

    test "terminate logs a stopped event on normal shutdown", %{log_file: log_file} do
      Application.put_env(:severance, :activity_log_started_at, @frozen_now)
      pid = start_supervised!({Countdown, shutdown_time: ~T[23:59:59]})

      GenServer.stop(pid)
      Process.sleep(50)

      assert File.exists?(log_file)
      contents = File.read!(log_file)
      assert contents =~ "stopped"
      assert contents =~ "duration_minutes="
    end

    test "terminate does not log stopped on crash", %{log_file: log_file} do
      pid = start_supervised!({Countdown, shutdown_time: ~T[23:59:59]})

      Process.exit(pid, :kill)
      Process.sleep(50)

      refute File.exists?(log_file)
    end
  end
end
