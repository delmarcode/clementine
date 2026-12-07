defmodule Clementine.Telemetry.Logger do
  @moduledoc """
  A telemetry handler that logs Clementine events using Elixir's `Logger`.

  Follows the same pattern as `Phoenix.Logger`. Call `install/0` in your
  application startup to attach handlers for all Clementine telemetry events.

  Rollout, LLM, tool, run lifecycle, and loop events log at the
  configured level; heartbeats, per-input arrivals, and inbox gauge polls
  log at `:debug` (ticks, not news), and failures — exceptions, lease
  loss, reaps, failed steps, dead letters, the self-healing loop
  verdicts — log at `:error`/`:warning` regardless of the configured
  level.

  Rollout, LLM, and tool lines name what ran, as their events do
  (`Clementine.Telemetry`, "What a run names"): `agent=` (the agent key),
  `provider=` (the model's vendor), `platform=` (where its requests
  went), and `model=` (its id), each left out when the event has none.

  ## Usage

      # In your application.ex start/2:
      Clementine.Telemetry.Logger.install()

      # With custom log level:
      Clementine.Telemetry.Logger.install(level: :debug)

  """

  require Logger

  @handler_id "clementine-logger"

  @events [
    [:clementine, :rollout, :start],
    [:clementine, :rollout, :stop],
    [:clementine, :rollout, :exception],
    [:clementine, :llm, :start],
    [:clementine, :llm, :stop],
    [:clementine, :llm, :exception],
    [:clementine, :tool, :start],
    [:clementine, :tool, :stop],
    [:clementine, :tool, :exception],
    [:clementine, :tool, :input_repaired],
    [:clementine, :run, :claimed],
    [:clementine, :run, :heartbeat],
    [:clementine, :run, :suspended],
    [:clementine, :run, :resumed],
    [:clementine, :run, :finished],
    [:clementine, :run, :requeued],
    [:clementine, :run, :lease_lost],
    [:clementine, :run, :reaped],
    [:clementine, :runs, :purge],
    [:clementine, :loop, :verdict],
    [:clementine, :loop, :step],
    [:clementine, :loop, :step_failed],
    [:clementine, :loop, :spawned],
    [:clementine, :loop, :cascade],
    [:clementine, :loop, :input],
    [:clementine, :loop, :dead_letter],
    [:clementine, :loop, :inbox]
  ]

  @doc """
  Attaches telemetry handlers that log all Clementine events.

  ## Options

  - `:level` - The log level to use (default: `:info`)
  """
  def install(opts \\ []) do
    level = Keyword.get(opts, :level, :info)

    :telemetry.attach_many(
      @handler_id,
      @events,
      &__MODULE__.handle_event/4,
      %{level: level}
    )
  end

  @doc false
  def handle_event([:clementine, :rollout, :start], _measurements, metadata, config) do
    Logger.log(config.level, fn ->
      "[Clementine] Rollout started #{identity(metadata)} tools=#{metadata.tool_count} max_iterations=#{metadata.max_iterations}"
    end)
  end

  def handle_event([:clementine, :rollout, :stop], measurements, metadata, config) do
    Logger.log(config.level, fn ->
      "[Clementine] Rollout stopped #{identity(metadata)} status=#{metadata.status} duration=#{duration_ms(measurements)}ms iterations=#{measurements.iterations}"
    end)
  end

  def handle_event([:clementine, :rollout, :exception], measurements, metadata, config) do
    # A returned error carries an iteration count; a genuine raise does not.
    iterations =
      case Map.fetch(measurements, :iterations) do
        {:ok, iterations} -> " iterations=#{iterations}"
        :error -> ""
      end

    Logger.log(:error, fn ->
      "[Clementine] Rollout failed #{identity(metadata)} duration=#{duration_ms(measurements)}ms#{iterations} kind=#{metadata.kind} error_kind=#{metadata[:error_kind]} reason=#{inspect(Clementine.LLM.Transport.safe(metadata.reason))}"
    end)

    _ = config
  end

  def handle_event([:clementine, :llm, :start], _measurements, metadata, config) do
    Logger.log(config.level, fn ->
      streaming = if metadata.streaming, do: " streaming=true", else: ""

      "[Clementine] LLM call starting #{identity(metadata)} iteration=#{metadata.iteration} messages=#{metadata.message_count} tools=#{metadata.tool_count}#{streaming}"
    end)
  end

  def handle_event([:clementine, :llm, :stop], measurements, metadata, config) do
    Logger.log(config.level, fn ->
      streaming = if metadata.streaming, do: " streaming=true", else: ""

      "[Clementine] LLM call completed #{identity(metadata)} iteration=#{metadata.iteration} duration=#{duration_ms(measurements)}ms input_tokens=#{measurements.input_tokens} output_tokens=#{measurements.output_tokens}#{cost(measurements, metadata)} stop_reason=#{metadata.stop_reason}#{streaming}"
    end)
  end

  def handle_event([:clementine, :llm, :exception], measurements, metadata, config) do
    Logger.log(:error, fn ->
      "[Clementine] LLM call failed #{identity(metadata)} iteration=#{metadata.iteration} duration=#{duration_ms(measurements)}ms error_code=#{metadata[:error_code]} reason=#{inspect(Clementine.LLM.Transport.safe(metadata.reason))}"
    end)

    _ = config
  end

  def handle_event([:clementine, :tool, :start], _measurements, metadata, config) do
    Logger.log(config.level, fn ->
      "[Clementine] Tool executing #{tool_summary(metadata)}"
    end)
  end

  def handle_event([:clementine, :tool, :stop], measurements, metadata, config) do
    Logger.log(config.level, fn ->
      "[Clementine] Tool completed #{tool_summary(metadata)} duration=#{duration_ms(measurements)}ms status=#{metadata.result}"
    end)
  end

  def handle_event([:clementine, :tool, :exception], measurements, metadata, config) do
    Logger.log(:error, fn ->
      "[Clementine] Tool crashed #{tool_summary(metadata)} duration=#{duration_ms(measurements)}ms kind=#{metadata.kind} reason=#{inspect(Clementine.LLM.Transport.safe(metadata.reason))}"
    end)

    _ = config
  end

  def handle_event([:clementine, :tool, :input_repaired], _measurements, metadata, config) do
    Logger.log(:warning, fn ->
      "[Clementine] Tool input repaired #{tool_summary(metadata)} fields=#{Enum.join(metadata.fields, ",")}"
    end)

    _ = config
  end

  def handle_event([:clementine, :run, :claimed], measurements, metadata, config) do
    Logger.log(config.level, fn ->
      "[Clementine] Run claimed #{run_summary(metadata, measurements)} executor=#{metadata.executor_id}"
    end)
  end

  def handle_event([:clementine, :run, :heartbeat], _measurements, metadata, config) do
    Logger.log(:debug, fn ->
      "[Clementine] Run heartbeat #{run_summary(metadata)}"
    end)

    _ = config
  end

  def handle_event([:clementine, :run, :suspended], _measurements, metadata, config) do
    Logger.log(config.level, fn ->
      "[Clementine] Run suspended #{run_summary(metadata)} reason_type=#{metadata.reason_type}"
    end)
  end

  def handle_event([:clementine, :run, :resumed], _measurements, metadata, config) do
    Logger.log(config.level, fn ->
      "[Clementine] Run resumed #{run_summary(metadata)}"
    end)
  end

  def handle_event([:clementine, :run, :finished], measurements, metadata, config) do
    Logger.log(config.level, fn ->
      %Clementine.Usage{} = usage = metadata.usage

      "[Clementine] Run finished #{run_summary(metadata)} terminal=#{metadata.terminal} duration=#{duration_ms(measurements)}ms input_tokens=#{usage.input_tokens} output_tokens=#{usage.output_tokens} cache_read_tokens=#{usage.cache_read_tokens} cache_write_tokens=#{usage.cache_write_tokens}"
    end)
  end

  def handle_event([:clementine, :run, :requeued], _measurements, metadata, config) do
    Logger.log(config.level, fn ->
      "[Clementine] Run requeued #{run_summary(metadata)} reason=#{inspect(Clementine.LLM.Transport.safe(metadata.reason))}"
    end)
  end

  def handle_event([:clementine, :run, :lease_lost], _measurements, metadata, config) do
    Logger.log(:warning, fn ->
      "[Clementine] Run lease lost #{run_summary(metadata)}"
    end)

    _ = config
  end

  def handle_event([:clementine, :run, :reaped], _measurements, metadata, config) do
    Logger.log(:warning, fn ->
      "[Clementine] Run reaped #{run_summary(metadata)} code=#{inspect(metadata.code)}"
    end)

    _ = config
  end

  def handle_event([:clementine, :runs, :purge], %{count: count}, metadata, config) do
    Logger.log(config.level, fn ->
      "[Clementine] Runs purged subject=#{metadata.subject_type}:#{metadata.subject_id} " <>
        "count=#{count}"
    end)
  end

  # The self-healing pair is the alarm condition (should be ~zero on a
  # transactional substrate), so it logs at :warning regardless of level.
  def handle_event([:clementine, :loop, :verdict], _measurements, metadata, config) do
    level =
      if metadata.verdict in [:reconcile_children, :wake_pending],
        do: :warning,
        else: config.level

    Logger.log(level, fn ->
      "[Clementine] Loop verdict loop=#{inspect(metadata.loop_ref)} epoch=#{metadata.epoch} verdict=#{metadata.verdict} detail=#{inspect(metadata.detail)}"
    end)
  end

  def handle_event([:clementine, :loop, :step], measurements, metadata, config) do
    Logger.log(config.level, fn ->
      "[Clementine] Loop step #{loop_summary(metadata)} outcome=#{metadata.outcome} mode=#{metadata.mode} batch=#{metadata.batch} duration=#{duration_ms(measurements)}ms"
    end)
  end

  def handle_event([:clementine, :loop, :step_failed], _measurements, metadata, config) do
    Logger.log(:error, fn ->
      "[Clementine] Loop step failed #{loop_summary(metadata)} requeued=#{metadata.requeued} error=#{metadata.error.message}"
    end)

    _ = config
  end

  def handle_event([:clementine, :loop, :spawned], _measurements, metadata, config) do
    Logger.log(config.level, fn ->
      "[Clementine] Loop spawned child #{loop_summary(metadata)} tag=#{inspect(metadata.tag)}"
    end)
  end

  def handle_event([:clementine, :loop, :cascade], _measurements, metadata, config) do
    Logger.log(config.level, fn ->
      "[Clementine] Loop cascade entered #{loop_summary(metadata)} trigger=#{metadata.trigger} children=#{metadata.children}"
    end)
  end

  def handle_event([:clementine, :loop, :input], _measurements, metadata, config) do
    Logger.log(:debug, fn ->
      "[Clementine] Loop input loop=#{inspect(metadata.loop_ref)} kind=#{metadata.kind} outcome=#{metadata.outcome}"
    end)

    _ = config
  end

  # Retained evidence is always news: never a crash, never a jam, never
  # silent (LOOP_RFC Governing Invariant 11).
  def handle_event([:clementine, :loop, :dead_letter], measurements, metadata, config) do
    Logger.log(:warning, fn ->
      "[Clementine] Loop dead letter loop=#{inspect(metadata.loop_ref)} reason=#{metadata.reason} count=#{measurements.count}"
    end)

    _ = config
  end

  def handle_event([:clementine, :loop, :inbox], measurements, metadata, config) do
    Logger.log(:debug, fn ->
      "[Clementine] Loop inbox loop=#{inspect(metadata.loop_ref)} depth=#{measurements.depth} oldest_age=#{measurements.oldest_age_ms}ms"
    end)

    _ = config
  end

  defp run_summary(metadata, measurements \\ %{}) do
    epoch = Map.get(metadata, :epoch) || Map.get(measurements, :epoch)
    agent = if key = Map.get(metadata, :agent_key), do: " agent=#{key}", else: ""
    "run=#{inspect(metadata.run_ref)} epoch=#{epoch}#{agent}"
  end

  # The agent and the model a rollout, llm, or tool event names; a key the
  # event does not carry (a tool batch run outside a rollout) is left out.
  defp identity(metadata) do
    [agent: :agent_key, provider: :provider, platform: :platform, model: :model]
    |> Enum.flat_map(fn {label, key} ->
      case Map.get(metadata, key) do
        nil -> []
        value -> ["#{label}=#{value}"]
      end
    end)
    |> Enum.join(" ")
  end

  defp loop_summary(metadata) do
    "loop=#{inspect(metadata.loop_ref)} epoch=#{metadata.epoch}"
  end

  defp cost(%{cost_micros: micros}, %{currency: currency}),
    do: " cost_micros=#{micros} currency=#{currency}"

  defp cost(_measurements, _metadata), do: ""

  defp duration_ms(%{duration: duration}) do
    System.convert_time_unit(duration, :native, :millisecond)
  end

  defp tool_summary(metadata) do
    case identity(metadata) do
      "" -> tool_call(metadata)
      identity -> "#{tool_call(metadata)} #{identity}"
    end
  end

  defp tool_call(%{tool_module: module, args: args}) when not is_nil(module) do
    module.summarize(args)
  rescue
    _ -> "unknown"
  end

  defp tool_call(%{tool: name}), do: name
end
