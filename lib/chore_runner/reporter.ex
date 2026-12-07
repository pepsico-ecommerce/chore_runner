defmodule ChoreRunner.Reporter do
  use GenServer
  require Logger
  alias ChoreRunner.{Chore, ChoreSupervisor}

  @reporter_pid_dict_key :chore_reporter_pid
  @pubsub_dict_key :chore_pubsub
  @chore_id_dict_key :chore_id
  def __process_dict_key__, do: @reporter_pid_dict_key

  def init({opts, chore}) do
    emit_telemetry(:init, %{chore: chore, opts: opts})
    pubsub = Keyword.get(opts, :pubsub)
    max_logs = Keyword.get(opts, :max_logs, 2000)
    forward_logs = Keyword.get(opts, :forward_logs_to_logger, false)
    finished_function = Keyword.get(opts, :result_handler, & &1)

    unless pubsub do
      Logger.warning(":pubsub option not supplied to `ChoreRunner.Reporter`")
    end

    send(self(), :broadcast)

    {:ok,
     %{
       chore: Map.put(chore, :reporter, self()),
       last_sent_chore: chore,
       pubsub: pubsub,
       max_logs: max_logs,
       forward_logs_to_logger: forward_logs,
       finished_function: finished_function
     }}
  end

  # def start_link(init_opts, opts \\ [])

  def start_link(init_opts, opts) do
    merged_opts = Keyword.merge(init_opts, opts)
    chore = Keyword.fetch!(merged_opts, :chore)
    GenServer.start_link(__MODULE__, {merged_opts, chore}, name: name(chore))
  end

  defp report_started,
    do: GenServer.cast(get_reporter_pid(), {:chore_started, DateTime.utc_now()})

  defp report_finished(result),
    do: GenServer.cast(get_reporter_pid(), {:chore_finished, DateTime.utc_now(), result})

  def report_failed(reporter \\ nil, reason),
    do:
      GenServer.cast(reporter || get_reporter_pid(), {:chore_failed, reason, DateTime.utc_now()})

  @doc """
  Logs a message at the default `:info` level with `:text` format.
  """
  def log(message) when not is_pid(message) and not is_nil(message),
    do: do_log(nil, message, :info, :text)

  @doc """
  Two-arity form: either `log(reporter_pid, message)` for an explicit reporter,
  or `log(message, opts)` with `level:` and `format:` options.

  Valid levels: `:debug | :info | :warning | :error` (default `:info`).
  Valid formats: `:text | :markdown` (default `:text`).
  """
  def log(reporter, message) when is_pid(reporter) or is_nil(reporter),
    do: do_log(reporter, message, :info, :text)

  def log(message, opts) when is_list(opts),
    do:
      do_log(
        nil,
        message,
        Keyword.get(opts, :level, :info),
        Keyword.get(opts, :format, :text)
      )

  @doc """
  Logs a message with an explicit reporter and keyword options (`level:`, `format:`).
  """
  def log(reporter, message, opts),
    do:
      do_log(
        reporter,
        message,
        Keyword.get(opts, :level, :info),
        Keyword.get(opts, :format, :text)
      )

  @doc "Logs a message at the `:debug` level."
  def log_debug(message), do: do_log(nil, message, :debug, :text)

  @doc "Logs a message at the `:warning` level."
  def log_warning(message), do: do_log(nil, message, :warning, :text)

  @doc "Logs a message at the `:error` level."
  def log_error(message), do: do_log(nil, message, :error, :text)

  defp do_log(reporter, message, level, format) do
    GenServer.cast(
      reporter || get_reporter_pid(),
      {:log, %{message: message, level: level, format: format}, DateTime.utc_now()}
    )
  end

  def register_download(reporter \\ nil, download),
    do: GenServer.cast(reporter || get_reporter_pid(), {:register_download, download})

  def set_counter(reporter \\ nil, name, value),
    do: do_update_counter(reporter, name, value, :set)

  def inc_counter(reporter \\ nil, name, amount),
    do: do_update_counter(reporter, name, amount, :inc)

  defp do_update_counter(reporter, name, value, operation),
    do: GenServer.cast(reporter || get_reporter_pid(), {:update_counter, name, value, operation})

  @doc """
  Reports progress. `done` is the number of items completed, `total` is the total count.
  Can be called without an explicit reporter from within a chore.
  """
  def set_progress(done, total) when is_integer(done) and is_integer(total),
    do: GenServer.cast(get_reporter_pid(), {:update_progress, done, total})

  def set_progress(reporter, done, total),
    do: GenServer.cast(reporter || get_reporter_pid(), {:update_progress, done, total})

  def get_chore_state(%Chore{} = chore) do
    GenServer.call(name(chore), :chore_state)
  end

  def get_reporter, do: get_reporter_pid()

  def handle_call(:chore_state, _from, %{chore: chore} = state), do: {:reply, chore, state}

  def handle_call(
        {:start_chore_task, input, _opts},
        _from,
        %{chore: %Chore{id: id, mod: chore_mod, task: nil} = chore} = state
      ) do
    reporter_pid = self()

    task =
      Task.Supervisor.async_nolink(ChoreSupervisor, fn ->
        set_up_process_dict(id, reporter_pid, state.pubsub)

        restriction = chore_mod.restriction()

        lock_arg =
          case restriction do
            :none -> :none
            :self -> chore_mod
            :global -> :global
          end

        if try_lock(lock_arg) do
          report_started()
          result = chore_mod.run(input)
          report_finished(result)
        else
          message = lock_holder_message(chore_mod, restriction, id)
          report_failed(message)
        end
      end)

    new_chore = %Chore{chore | task: task}
    {:reply, new_chore, %{state | chore: new_chore}}
  end

  def handle_call(:stop_chore, _from, state) do
    case Task.Supervisor.terminate_child(ChoreSupervisor, state.chore.task.pid) do
      :ok ->
        timestamp = DateTime.utc_now()

        new_state =
          state
          |> put_log_entry(%{
            message: "Stopping Chore",
            level: :info,
            at: timestamp,
            format: :text
          })
          |> do_stop_chore(timestamp)

        {:reply, :ok, new_state}

      _ ->
        {:reply, :error, state}
    end
  end

  def handle_cast({:chore_started, timestamp}, state) do
    new_state = %{state | chore: %{state.chore | started_at: timestamp, status: :running}}
    emit_telemetry(:start_chore, %{state: new_state, status: :running})
    broadcast(new_state.pubsub, new_state.chore, :chore_started)
    {:noreply, new_state}
  end

  def handle_cast({:chore_finished, timestamp, result}, state) do
    if already_terminal?(state) do
      {:noreply, state}
    else
      new_state = %{
        state
        | chore: %{state.chore | finished_at: timestamp, result: result, status: :finished}
      }

      emit_telemetry(:chore_finished, %{chore: %{state.chore | result: nil}, status: :finished})
      broadcast(new_state.pubsub, new_state.chore, :chore_finished)
      state.finished_function.(new_state.chore)
      {:noreply, new_state}
    end
  end

  def handle_cast({:chore_failed, reason, timestamp}, state) do
    {:noreply, fail_chore(state, reason, nil, timestamp)}
  end

  def handle_cast(
        {:log, %{message: message, level: level, format: format}, timestamp},
        state
      ) do
    entry = %{message: message, level: level, at: timestamp, format: format}
    new_state = put_log_entry(state, entry)

    if state.forward_logs_to_logger do
      Logger.log(level, message, chore_id: state.chore.id, chore: inspect(state.chore.mod))
    end

    emit_telemetry(:log, %{state: new_state})
    {:noreply, new_state}
  end

  def handle_cast({:register_download, download}, state) do
    state.chore.downloads
    |> put_in([download | state.chore.downloads])
    |> tap(&emit_telemetry(:register_download, %{state: &1}))
    |> then(&{:noreply, &1})
  end

  def handle_cast({:update_counter, name, value, operation}, state) when is_number(value) do
    state.chore.values[name]
    |> update_in(&do_update_values(&1, value, operation))
    |> tap(&emit_telemetry(:update_counter, %{state: &1}))
    |> then(&{:noreply, &1})
  end

  def handle_cast({:update_progress, done, total}, state) do
    new_state = %{state | chore: %{state.chore | progress: %{done: done, total: total}}}
    emit_telemetry(:update_progress, %{state: new_state})
    broadcast(new_state.pubsub, new_state.chore, :chore_update)
    {:noreply, new_state}
  end

  # Marks the chore as failed, stores the error struct, appends a log entry, broadcasts,
  # and calls finished_function. Idempotent: a no-op when the chore is already terminal.
  defp fail_chore(state, reason, stacktrace, timestamp) do
    if already_terminal?(state) do
      state
    else
      error = %{reason: reason, stacktrace: stacktrace}
      human_reason = if is_binary(reason), do: reason, else: inspect(reason)

      new_state = %{
        state
        | chore: %{state.chore | finished_at: timestamp, status: :failed, error: error}
      }

      new_state =
        put_log_entry(new_state, %{
          message: "Failed with reason: #{human_reason}",
          level: :error,
          at: timestamp,
          format: :text
        })

      emit_telemetry(:chore_failed, %{state: new_state, error_reason: reason, status: :failed})
      broadcast(new_state.pubsub, new_state.chore, :chore_failed)
      state.finished_function.(new_state.chore)
      new_state
    end
  end

  # Marks the chore as stopped, broadcasts, and calls finished_function.
  # Idempotent: a no-op when the chore is already terminal.
  defp do_stop_chore(state, timestamp) do
    if already_terminal?(state) do
      state
    else
      new_state = %{state | chore: %{state.chore | finished_at: timestamp, status: :stopped}}
      emit_telemetry(:stop_chore, %{state: new_state, status: :stopped})
      broadcast(new_state.pubsub, new_state.chore, :chore_failed)
      state.finished_function.(new_state.chore)
      new_state
    end
  end

  defp already_terminal?(%{chore: %{status: status}}),
    do: status in [:failed, :finished, :stopped]

  def handle_info(:broadcast, %{pubsub: nil} = state), do: {:noreply, state}

  def handle_info(:broadcast, %{chore: %{finished_at: finished_at}} = state)
      when not is_nil(finished_at),
      do: {:noreply, state}

  def handle_info(:broadcast, %{chore: chore, last_sent_chore: last_sent_chore} = state) do
    Process.send_after(self(), :broadcast, 10)

    if chore == last_sent_chore do
      {:noreply, state}
    else
      broadcast(state.pubsub, diff_chore(last_sent_chore, chore), :chore_update)

      {:noreply, %{state | last_sent_chore: chore}}
    end
  end

  # Task return value arrives after the chore_finished cast; guard so we don't overwrite
  # the real result once the chore is already in a terminal state.
  def handle_info({ref, result}, %{chore: %{task: %{ref: ref}, finished_at: nil}} = state),
    do: {:noreply, put_in(state.chore.result, result)}

  def handle_info({ref, _}, %{chore: %{task: %{ref: ref}}} = state),
    do: {:noreply, state}

  def handle_info({:DOWN, ref, _, _, {error, trace}}, %{chore: %{task: %{ref: ref}}} = state) do
    {:stop, :normal, fail_chore(state, error, trace, DateTime.utc_now())}
  end

  def handle_info({:DOWN, ref, _, _, _}, %{chore: %{task: %{ref: ref}}} = state),
    do: {:stop, :normal, state}

  defp diff_chore(%Chore{} = prev, %Chore{} = current) do
    %Chore{current | logs: current.logs -- prev.logs}
  end

  defp do_update_values(nil, value, operation), do: do_update_values(0, value, operation)
  defp do_update_values(original, value, :inc), do: original + value
  defp do_update_values(_original, value, :set), do: value

  defp put_log_entry(%{chore: chore, max_logs: max_logs} = state, entry) do
    new_logs = chore.logs ++ [entry]

    if length(new_logs) > max_logs do
      excess = length(new_logs) - max_logs

      %{
        state
        | chore: %{
            chore
            | logs: Enum.drop(new_logs, excess),
              dropped_logs: chore.dropped_logs + excess
          }
      }
    else
      %{state | chore: %{chore | logs: new_logs}}
    end
  end

  defp set_up_process_dict(chore_id, reporter_pid, pubsub) do
    Process.put(@chore_id_dict_key, chore_id)
    Process.put(@reporter_pid_dict_key, reporter_pid)
    Process.put(@pubsub_dict_key, pubsub)
  end

  defp get_reporter_pid do
    case Process.get(@reporter_pid_dict_key) do
      nil ->
        :"$callers"
        |> Process.get()
        |> Enum.find(fn pid ->
          Process.info(pid, :dictionary)[@reporter_pid_dict_key]
        end)
        |> case do
          nil -> raise "Attempted to call a chore reporting function outside of a chore"
          pid -> pid
        end

      pid ->
        pid
    end
  end

  defp try_lock(:none), do: true
  defp try_lock(lock_type), do: :global.set_lock(lock_id(lock_type), all_nodes(), 0)

  defp lock_id(:global), do: {__MODULE__, self()}
  defp lock_id(chore_mod), do: {chore_mod, self()}

  defp all_nodes, do: [node() | Node.list()]

  defp name(%Chore{id: id}), do: {:global, {__MODULE__, id}}

  defp lock_holder_message(chore_mod, restriction, this_id) do
    running = ChoreRunner.list_running_chores()

    holders =
      case restriction do
        :self ->
          Enum.filter(running, fn c -> c.mod == chore_mod && c.id != this_id end)

        :global ->
          Enum.filter(running, fn c ->
            c.id != this_id && function_exported?(c.mod, :restriction, 0) &&
              c.mod.restriction() == :global
          end)
      end

    case holders do
      [] ->
        "Lock is held by another node"

      [holder | _] ->
        started_by =
          Map.get(holder.extra_data, :started_by) || Map.get(holder.extra_data, "started_by")

        msg =
          "Another run holds the lock: #{inspect(holder.mod)} (id #{holder.id}) started #{holder.started_at}"

        if started_by, do: msg <> " by #{started_by}", else: msg
    end
  end

  defp broadcast(nil, _, _), do: :noop

  defp broadcast(pubsub, chore, key) do
    Phoenix.PubSub.broadcast(
      pubsub,
      ChoreRunner.chore_pubsub_topic(:all),
      {key, chore}
    )

    Phoenix.PubSub.broadcast(
      pubsub,
      ChoreRunner.chore_pubsub_topic(chore),
      {key, chore}
    )
  end

  events = [
    :chore_failed,
    :chore_finished,
    :init,
    :log,
    :register_download,
    :start_chore,
    :stop_chore,
    :update_counter,
    :update_progress
  ]

  defp emit_telemetry(event, meta, measurements \\ %{})

  for event <- events do
    defp emit_telemetry(unquote(event), meta, measurements) do
      [:chore_runner, :reporter, unquote(event)]
      |> :telemetry.execute(measurements, meta)
    end
  end
end
