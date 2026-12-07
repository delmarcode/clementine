defmodule Clementine.Runner do
  @moduledoc """
  The interpreter that animates a run: claim, heartbeat, execute the
  rollout, and suspend or finish exactly once — stopping cleanly on lease
  loss. Oban is not the runner; Oban is one place the runner runs.

  `execute/2` returns a closed union the host worker maps:

  - `{:finished, facts}` — a terminal wrote, or a drain requeued the run
    (the facts say which: on `status: :queued` the worker re-enqueues).
  - `{:suspended, token}` — the run parked in `waiting`; no finish occurred.
  - `{:discard, reason}` — nothing was written and nothing may be: a lost
    claim race, a lost lease (always this shape, wherever discovered), or a
    terminal that already exists.
  - `{:error, reason}` — the terminal write exhausted its retries; the run
    stays `running` and the reaper finishes the story.

  Failure handling is two-tier: any in-process exception is rescued and
  finished as `failed` with a normalized error — users should not wait two
  minutes to learn about a crash the process survived. Process death writes
  nothing; the linked heartbeat dies with the runner and the reaper
  interrupts after the stale threshold. There is no third tier.

  The heartbeat outlives the rollout: started after claim, linked, and
  stopped only after the terminal or suspend write returns, so those writes
  retry transient storage errors under a live lease instead of racing the
  reaper.

  The run's trace (`Clementine.Trace`) is recorded the same way: the
  rollout records each entry into a buffer the runner owns and writes the
  new ones at every iteration boundary, fenced on the epoch; the terminal
  or suspend write carries whatever is left, so it commits with the end,
  even when the rollout raised; so does a drain's requeue. A lost lease
  writes nothing.

  Cooperative cancellation reaches the run two ways: the rollout's boundary
  poll (the guarantee — worst-case latency is one iteration) and, when the
  lifecycle exports `subscribe_cancel/1`, a push notification that aborts
  the in-flight provider stream (≈ instant). The runner subscribes after
  claim, best-effort: a failed subscription costs latency, never
  correctness.
  """

  require Logger

  alias Clementine.{
    ApprovalRequest,
    Error,
    Events,
    Heartbeat,
    Lease,
    Result,
    Rollout,
    Run,
    Suspension
  }

  alias Clementine.Events.Stamper
  alias Clementine.LLM.Message.UserMessage
  alias Clementine.Trace.Recorder
  alias Clementine.Lifecycle.{Facts, Protocol}

  @type outcome ::
          {:finished, Facts.t()}
          | {:suspended, Clementine.ResumeToken.t()}
          | {:discard, reason :: term()}
          | {:error, term()}

  @doc """
  Claims and executes one run.

  ## Options

  - `:lifecycle` (required) - the host's `Clementine.Lifecycle` module
  - `:executor_id` (required) - human/telemetry identity for this execution
  - `:events` - a `Clementine.Events` sink (default `Clementine.Events.Null`)
  - `:ctx` - opaque host context threaded to the lifecycle
  - `:heartbeat` - `false` to run without a heartbeat process (the
    ephemeral, single-process path — lease loss is impossible there), or a
    keyword list (`interval:`) tuning it; defaults to on
  - `:delegation` - `true` when the lifecycle starts the children a
    `delegate` park names (`Clementine.Delegation`), as `Clementine.Runs`
    does; without it the rollout offers no `delegate` tool, whatever the
    agent's `delegates:`. Defaults to `false`
  - `:authorize_tool` - the tool policy, a two-arity function the
    rollout asks about each call to a tool declared
    `approval: {:policy, term}` (see `Clementine.Rollout.execute/2`);
    omitted, such a tool gates like `approval: :required`
  - `:drain_grace` - milliseconds a drain lets the tool calls that may
    act run out before it kills them (`Clementine.Rollout.execute/2`).
    Keep it inside the window the host's shutdown gives the run (Oban's
    `shutdown_grace_period`, less the time the end takes to write):
    `Clementine.Runs` does. Defaults to `0`, which kills them at once
  - `:rollout_execute` - the rollout engine, defaulting to
    `&Clementine.Rollout.execute/2`. A seam for deterministic tests of
    runner branches the real engine cannot yet produce on demand; not host
    API.

  The execution deadline is minted at claim from the rollout's
  `max_duration` limit.
  """
  @spec execute(Run.t(), keyword()) :: outcome()
  def execute(%Run{} = run, opts) do
    lifecycle = Keyword.fetch!(opts, :lifecycle)
    executor = Keyword.fetch!(opts, :executor_id)
    ctx = Keyword.get(opts, :ctx)
    max_duration = run.rollout |> Rollout.limits() |> Keyword.get(:max_duration)

    case Protocol.claim(lifecycle, run.ref,
           executor: executor,
           ctx: ctx,
           max_duration: max_duration,
           agent_key: Rollout.agent_key(run.rollout)
         ) do
      {:ok, lease} -> run_leased(run, lease, opts)
      {:error, reason} -> {:discard, reason}
    end
  end

  defp run_leased(run, lease, opts) do
    sink = Keyword.get(opts, :events, Events.Null)
    rollout_execute = Keyword.get(opts, :rollout_execute, &Rollout.execute/2)
    stamper = Events.stamper(sink, lease)
    heartbeat = start_heartbeat(lease, stamper, Keyword.get(opts, :heartbeat, []))
    recorder = start_recorder(lease)
    subscribe_cancel(lease)

    try do
      rollout_result =
        try do
          rollout_execute.(run.rollout,
            resume: lease.resume,
            emit: stamper,
            trace: recorder,
            delegation: Keyword.get(opts, :delegation, false),
            cancel?: fn -> Protocol.cancellation(lease) end,
            mark_effects: fn -> Protocol.mark_effects(lease) end,
            authorize_tool: Keyword.get(opts, :authorize_tool),
            deadline: lease.deadline,
            drain_grace: Keyword.get(opts, :drain_grace, 0)
          )
        rescue
          e -> {:error, Error.from_exception(:error, e, __STACKTRACE__)}
        catch
          kind, reason -> {:error, Error.from_exception(kind, reason, __STACKTRACE__)}
        end

      # Heartbeat still live: the terminal/suspend write retries transient
      # storage errors without racing the reaper.
      settle(rollout_result, run, lease, stamper, recorder)
    after
      Recorder.close(recorder)
      if heartbeat, do: Heartbeat.stop(heartbeat)
    end
  end

  # The trace buffer for this execution, written through the protocol's
  # fenced trace write.
  defp start_recorder(lease) do
    Recorder.new(lease.run_ref, lease.epoch, &Protocol.record_trace(lease, &1))
  end

  defp start_heartbeat(_lease, _stamper, false), do: nil

  defp start_heartbeat(lease, stamper, opts) when is_list(opts) do
    {:ok, pid} =
      Heartbeat.start_link(lease, Keyword.merge(opts, notify: self(), usage: stamper))

    pid
  end

  # The optional cancel push channel: delivery lands in this process's
  # mailbox as {:clementine, :cancel, reason} and the rollout's blocking
  # points honor it. Best-effort — the boundary poll is the guarantee, so
  # a failed subscription is logged, never fatal.
  defp subscribe_cancel(%Lease{lifecycle: lifecycle} = lease) do
    if function_exported?(lifecycle, :subscribe_cancel, 1) do
      try do
        lease.lifecycle.subscribe_cancel(lease)
      rescue
        e ->
          Logger.warning(
            "#{inspect(lifecycle)}.subscribe_cancel/1 raised: #{Exception.message(e)} " <>
              "(run: #{inspect(lease.run_ref)}); falling back to the boundary poll"
          )
      catch
        kind, reason ->
          Logger.warning(
            "#{inspect(lifecycle)}.subscribe_cancel/1 #{kind}: #{inspect(reason)} " <>
              "(run: #{inspect(lease.run_ref)}); falling back to the boundary poll"
          )
      end
    end

    :ok
  end

  # The rollout's closed return set, every branch — plus the defensive
  # catch-all: a contract violation from a buggy rollout must become
  # finish(failed), never a CaseClauseError that turns into a two-minute
  # reaped mystery. Results that end a run early (a cancel, a failure, a
  # drain's interrupt) get the stamper's accumulated approximation.
  # A raise arrives as a bare error (the rescue in run_leased/3), its
  # completed steps gone with the process state that held them. Every
  # write that ends or parks the run carries the trace entries the
  # rollout recorded and has not written.
  defp settle(rollout_result, run, lease, stamper, recorder) do
    case rollout_result do
      {:ok, %Result.Completed{} = result} ->
        finish(lease, result, recorder)

      {:suspend, %Suspension.Request{} = request} ->
        suspend(lease, request, stamper, recorder)

      {:cancelled, %Result.Cancelled{} = result} ->
        finish(lease, %{result | usage: Stamper.usage(stamper)}, recorder)

      {:drained, %Suspension.Request{} = checkpoint} ->
        requeue(lease, [checkpoint: checkpoint, cursor: Stamper.cursor(stamper)], recorder)

      # Drained at a resume's first checks: the park and its resume stand.
      {:drained, :resume} ->
        requeue(lease, [resume: :stored], recorder)

      {:drained, %Result.Interrupted{} = result} ->
        finish(lease, %{result | usage: Stamper.usage(stamper)}, recorder)

      # Usage as for any failure, the stamper's: it counts from a resumed
      # run's checkpoint even when the failure was restoring it.
      {:error, %Result.Failed{error: %Error{}} = result} ->
        finish(lease, %{result | usage: Stamper.usage(stamper)}, recorder)

      {:error, %Error{} = error} ->
        finish(lease, failed(run, error, stamper), recorder)

      :lost_lease ->
        {:discard, :lost_lease}

      other ->
        finish(lease, failed(run, Error.invalid_return(other), stamper), recorder)
    end
  end

  # A failure the rollout did not end itself (a raise, a value outside
  # its contract) is the run's prompt and no steps: whatever it had
  # completed went with it.
  defp failed(%Run{rollout: %Rollout{input: input}}, error, stamper) do
    %Result.Failed{
      error: error,
      input_message: if(is_binary(input), do: UserMessage.new(input)),
      usage: Stamper.usage(stamper)
    }
  end

  defp suspend(lease, request, stamper, recorder) do
    case Protocol.suspend(lease, request,
           cursor: Stamper.cursor(stamper),
           trace: Recorder.pending(recorder)
         ) do
      {:ok, token} ->
        # An approval UI must never precede a durable suspension: the
        # advisory event goes out only after the suspend committed.
        emit_approval_requested(stamper, request)
        {:suspended, token}

      {:cancelled, facts} ->
        {:finished, facts}

      {:error, :lost_lease} ->
        {:discard, :lost_lease}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp emit_approval_requested(stamper, %Suspension.Request{
         reason: {:approval, %ApprovalRequest{} = approval}
       }) do
    Stamper.emit(stamper, :approval_requested, %{
      tool_use_id: approval.tool_use_id,
      name: approval.tool_name,
      args: approval.args
    })
  end

  defp emit_approval_requested(_stamper, %Suspension.Request{}), do: :ok

  defp finish(lease, result, recorder) do
    case Protocol.finish(lease, result, trace: Recorder.pending(recorder)) do
      {:ok, facts} -> {:finished, facts}
      {:error, :lost_lease} -> {:discard, :lost_lease}
      {:error, :already_terminal} -> {:discard, :already_terminal}
      # Retries exhausted; the run stays running and the reaper acts.
      {:error, reason} -> {:error, reason}
    end
  end

  # Drain resolution: the run survives the deploy. The rollout settled
  # everything it did into a checkpoint, and the requeue stores it, so
  # the next claim continues from it on a live node: no step runs twice,
  # whatever the effect fence says. (A drain that killed a call that may
  # have acted never gets here: the rollout ends it Interrupted, the one
  # sanctioned runner-side interrupt.) The requeue carries the trace of
  # what this execution did, and the stamper's cursor, so the events the
  # continuation emits number on from this execution's.
  defp requeue(lease, continuation, recorder) do
    case Protocol.requeue(lease, :drain, [trace: Recorder.pending(recorder)] ++ continuation) do
      {:ok, facts} -> {:finished, facts}
      {:error, :lost_lease} -> {:discard, :lost_lease}
      {:error, reason} -> {:error, reason}
    end
  end
end
