defmodule ChoreRunner.ReporterTest do
  use ExUnit.Case
  import ExUnit.CaptureLog

  alias ChoreRunner.Reporter

  # ---------------------------------------------------------------------------
  # Shared test chores
  # ---------------------------------------------------------------------------

  defmodule FinishedChore do
    use ChoreRunner.Chore
    def restriction, do: :none
    def inputs, do: []
    def run(_), do: {:ok, :done}
  end

  defmodule RaisingChore do
    use ChoreRunner.Chore
    def restriction, do: :none
    def inputs, do: []
    def run(_), do: raise("intentional crash")
  end

  defmodule SleeperChore do
    use ChoreRunner.Chore
    def restriction, do: :none
    def inputs, do: []

    def run(_) do
      Process.sleep(10_000)
    end
  end

  defmodule ExplicitFailChore do
    use ChoreRunner.Chore
    def restriction, do: :none
    def inputs, do: []

    def run(_) do
      report_failed("explicit failure reason")
    end
  end

  defmodule LogLevelsChore do
    use ChoreRunner.Chore
    def restriction, do: :none
    def inputs, do: []

    def run(_) do
      log("info message")
      log("debug message", level: :debug)
      log_warning("warning message")
      log_error("error message")
      {:ok, :done}
    end
  end

  defmodule ProgressChore do
    use ChoreRunner.Chore
    def restriction, do: :none
    def inputs, do: []

    def run(_) do
      set_progress(5, 10)
      set_progress(10, 10)
      {:ok, :done}
    end
  end

  defmodule ManyLogsChore do
    use ChoreRunner.Chore
    def restriction, do: :none
    def inputs, do: [int(:n)]

    def run(%{n: n}) do
      Enum.each(1..n, fn i -> log("log #{i}") end)
      {:ok, :done}
    end
  end

  defmodule ForwardLogChore do
    use ChoreRunner.Chore
    def restriction, do: :none
    def inputs, do: []

    def run(_) do
      log("hello from chore")
      {:ok, :done}
    end
  end

  defmodule SelfLockChore do
    use ChoreRunner.Chore
    # default restriction is :self
    def inputs, do: []

    def run(_) do
      Process.sleep(10_000)
    end
  end

  # ---------------------------------------------------------------------------
  # Setup: start a fresh ChoreRunner supervisor for each test
  # ---------------------------------------------------------------------------

  setup do
    start_supervised!(%{
      id: ChoreRunner.Supervisor,
      start: {ChoreRunner.Supervisor, :start_link, [[]]}
    })

    :ok
  end

  # ---------------------------------------------------------------------------
  # Helper: run a chore, send result to test pid, await it
  # ---------------------------------------------------------------------------

  defp run_and_wait(chore_mod, inputs \\ %{}, extra_opts \\ []) do
    pid = self()
    ref = make_ref()

    opts =
      Keyword.merge(
        [
          result_handler: fn chore ->
            send(pid, {ref, chore})
          end
        ],
        extra_opts
      )

    {:ok, chore} = ChoreRunner.run_chore(chore_mod, inputs, opts)
    {ref, chore}
  end

  # ---------------------------------------------------------------------------
  # 1. Explicit run status
  # ---------------------------------------------------------------------------

  describe "status transitions" do
    test "finished chore has status :finished" do
      {ref, _} = run_and_wait(FinishedChore)
      assert_receive {^ref, chore}, 1000
      assert chore.status == :finished
    end

    test "result_handler is called exactly once on finish" do
      {ref, _} = run_and_wait(FinishedChore)
      assert_receive {^ref, _chore}, 1000
      refute_receive {^ref, _}, 200
    end

    test "raising chore has status :failed" do
      {ref, _} = run_and_wait(RaisingChore)
      assert_receive {^ref, chore}, 1000
      assert chore.status == :failed
    end

    test "raising chore stores error reason and stacktrace" do
      {ref, _} = run_and_wait(RaisingChore)
      assert_receive {^ref, chore}, 1000

      assert %{reason: %RuntimeError{message: "intentional crash"}, stacktrace: [_ | _]} =
               chore.error
    end

    test "result_handler called exactly once for a raising chore" do
      {ref, _} = run_and_wait(RaisingChore)
      assert_receive {^ref, _chore}, 1000
      refute_receive {^ref, _}, 200
    end

    test "explicit report_failed sets status :failed" do
      {ref, _} = run_and_wait(ExplicitFailChore)
      assert_receive {^ref, chore}, 1000
      assert chore.status == :failed
    end

    test "explicit report_failed stores reason in chore.error" do
      {ref, _} = run_and_wait(ExplicitFailChore)
      assert_receive {^ref, chore}, 1000
      assert chore.error.reason == "explicit failure reason"
      assert is_nil(chore.error.stacktrace)
    end

    test "result_handler called exactly once for explicit report_failed" do
      {ref, _} = run_and_wait(ExplicitFailChore)
      assert_receive {^ref, _chore}, 1000
      refute_receive {^ref, _}, 200
    end

    test "stopped chore has status :stopped" do
      {ref, chore} = run_and_wait(SleeperChore)
      # Allow task to start running
      Process.sleep(100)
      :ok = ChoreRunner.stop_chore(chore)
      assert_receive {^ref, stopped_chore}, 500
      assert stopped_chore.status == :stopped
    end

    test "result_handler called exactly once for stopped chore" do
      {ref, chore} = run_and_wait(SleeperChore)
      Process.sleep(100)
      :ok = ChoreRunner.stop_chore(chore)
      assert_receive {^ref, _chore}, 500
      refute_receive {^ref, _}, 200
    end
  end

  # ---------------------------------------------------------------------------
  # 2. Log levels, log entry shape
  # ---------------------------------------------------------------------------

  describe "log levels and entry shape" do
    test "log entries are stored as maps with message, level, at, format" do
      {ref, _} = run_and_wait(LogLevelsChore)
      assert_receive {^ref, chore}, 1000

      info_entry = Enum.find(chore.logs, &(&1.message == "info message"))
      assert %{message: "info message", level: :info, format: :text} = info_entry
      assert %DateTime{} = info_entry.at
    end

    test "log/2 with level: :debug stores debug entry" do
      {ref, _} = run_and_wait(LogLevelsChore)
      assert_receive {^ref, chore}, 1000

      debug_entry = Enum.find(chore.logs, &(&1.message == "debug message"))
      assert %{level: :debug} = debug_entry
    end

    test "log_warning/1 stores warning entry" do
      {ref, _} = run_and_wait(LogLevelsChore)
      assert_receive {^ref, chore}, 1000

      warn_entry = Enum.find(chore.logs, &(&1.message == "warning message"))
      assert %{level: :warning} = warn_entry
    end

    test "log_error/1 stores error entry" do
      {ref, _} = run_and_wait(LogLevelsChore)
      assert_receive {^ref, chore}, 1000

      error_entry = Enum.find(chore.logs, &(&1.message == "error message"))
      assert %{level: :error} = error_entry
    end
  end

  # ---------------------------------------------------------------------------
  # 3. Bounded logs and dropped_logs counter
  # ---------------------------------------------------------------------------

  describe "max_logs cap and dropped_logs" do
    setup do
      # Restart supervisor with max_logs: 5
      stop_supervised!(ChoreRunner.Supervisor)

      start_supervised!(%{
        id: ChoreRunner.Supervisor,
        start: {ChoreRunner.Supervisor, :start_link, [[max_logs: 5]]}
      })

      :ok
    end

    test "drops oldest logs once max_logs is exceeded" do
      {ref, _} = run_and_wait(ManyLogsChore, %{n: 8})
      assert_receive {^ref, chore}, 1000
      # 5 user logs + "Failed with reason" or "finished" — reporter keeps 5 total
      assert length(chore.logs) <= 5
    end

    test "increments dropped_logs for every dropped entry" do
      {ref, _} = run_and_wait(ManyLogsChore, %{n: 8})
      assert_receive {^ref, chore}, 1000
      assert chore.dropped_logs >= 3
    end
  end

  # ---------------------------------------------------------------------------
  # 4. Logger forwarding
  # ---------------------------------------------------------------------------

  describe "forward_logs_to_logger" do
    test "does not emit to Logger by default" do
      logged =
        capture_log(fn ->
          {ref, _} = run_and_wait(ForwardLogChore)
          assert_receive {^ref, _chore}, 1000
        end)

      refute logged =~ "hello from chore"
    end

    test "emits to Logger when forward_logs_to_logger: true" do
      stop_supervised!(ChoreRunner.Supervisor)

      start_supervised!(%{
        id: ChoreRunner.Supervisor,
        start: {ChoreRunner.Supervisor, :start_link, [[forward_logs_to_logger: true]]}
      })

      logged =
        capture_log(fn ->
          {ref, _} = run_and_wait(ForwardLogChore)
          assert_receive {^ref, _chore}, 1000
        end)

      assert logged =~ "hello from chore"
    end
  end

  # ---------------------------------------------------------------------------
  # 5. Progress
  # ---------------------------------------------------------------------------

  describe "set_progress/2" do
    test "stores progress on the chore struct" do
      {ref, _} = run_and_wait(ProgressChore)
      assert_receive {^ref, chore}, 1000
      # progress is set during the chore; final value is the last set_progress call
      assert %{done: 10, total: 10} = chore.progress
    end
  end

  # ---------------------------------------------------------------------------
  # 6. Lock-holder message
  # ---------------------------------------------------------------------------

  describe "lock holder message" do
    test "names the holder when a :self-locked chore is already running" do
      pid = self()
      ref = make_ref()

      # Start the first (long-running) chore without a result_handler we care about
      {:ok, first_chore} = ChoreRunner.run_chore(SelfLockChore, %{}, [])

      # Give it time to start and acquire the lock
      Process.sleep(200)

      # Try to start a second one; it should fail to acquire the lock
      {:ok, _} =
        ChoreRunner.run_chore(SelfLockChore, %{},
          result_handler: fn chore -> send(pid, {ref, chore}) end
        )

      assert_receive {^ref, chore}, 1000
      assert chore.status == :failed
      assert is_binary(chore.error.reason)
      assert chore.error.reason =~ "Another run holds the lock"
      assert chore.error.reason =~ inspect(SelfLockChore)

      # Cleanup
      ChoreRunner.stop_chore(first_chore)
    end
  end
end
