defmodule Clementine.Thread do
  @moduledoc """
  The thread controller that ships with the runtime: a loop that owns a
  conversation and answers each message with one turn of its agent, one
  turn at a time.

  Start one per thread when the thread is created, feed it each message,
  and read the turns back as runs:

      {:ok, loop} =
        Clementine.Runs.start_loop(Clementine.Thread, %{"agent" => "chat"},
          subject: {"conversation", conversation.id},
          actor: {"user", user.id}
        )

      {:ok, :appended} =
        Clementine.Runs.send(
          loop.id,
          %{"prompt" => content, "id" => message.id, "metadata" => %{"message_id" => message.id}},
          dedup_key: message.id
        )

      Clementine.Runs.child(loop.id, {:turn, message.id})   # the message's turn, while it runs
      Clementine.Runs.turns(loop.id)                         # every turn, newest first

  A message starts a turn: a run of the agent the args name, on the
  loop's subject and with its actor, under the tag `{:turn, id}`. The
  turn reads the thread through the agent's `c:Clementine.Agent.history/1`
  and the host stores what it said in `c:Clementine.Host.run_finished/2`;
  the thread itself holds the policy, the message whose turn is in
  flight, and the messages waiting behind it, never a transcript.

  ## Args

  - `"agent"` (required): the key of the turn agent, as the child spec
    lists it.
  - `"busy"`: what a message does while a turn runs. `"queue"` (the
    default) answers it once the turn ends. `"interrupt"` cancels the
    running turn and answers the message once the cancel completes; a
    turn waiting on a retry is dropped for it instead, since nothing is
    running. Messages queue in arrival order either way.
  - `"on_failure"`: `"retry"` (the default) continues a turn whose error
    is retryable after `"retry_after_ms"` (default `60000`, a minute).
    `"surface"` moves on from every failed turn; the host saw its
    `Clementine.Result.Failed`.
  - `"retry_interrupted"`: `true` (the default) continues a turn whose
    node died before it had effects, at once, when the reaper's
    `Clementine.Result.Interrupted` arrives.

  ## Retries continue

  A retry continues the turn from what its earlier attempt kept: the
  same tag, so `Clementine.Runs.child/2` finds it where it found the
  first attempt, and the same message. The retry reads the thread
  before the message (`c:Clementine.Agent.history/1`), then the message,
  then the steps the attempt kept (its result's `messages`), and its
  model goes on from the last tool result, with no prompt of its own.
  It sees every tool call that ran and what it answered, so it repeats
  none of them: an email sent before the provider failed is sent once,
  and the customer still gets the reply. With no steps kept, the retry
  starts from the message, as the first attempt did. The retry's own
  result holds only its own steps, so a host that stores every attempt's
  `messages` in the order the attempts ended, after the message, holds
  each step once (`guides/runtime.md`).

  The thread retries:

  - a failed turn whose error is retryable (`Clementine.Error`'s
    `retryable?`: an overloaded or rate-limited provider, an outage, the
    network, a stalled stream), with or without effects. Only a provider
    call fails that way, and the engine makes one only after every tool
    call before it settled, so the kept steps show every effect;
  - an interrupted turn with no effects (`effects?: false`: no tool that
    is not `retry: :safe` ran). The reaper's interrupt carries no steps,
    so its retry starts from the message, which repeats nothing that
    acted.

  It moves on from everything else. A refused, cut-off, or empty turn,
  an answer that did not decode, and a turn out of iterations or time
  would get the same answer again. A cancel asked the turn to stop; the
  next message's turn reads what it kept. A turn reaped after it had
  effects kept no steps, so a retry could repeat them. A turn is retried
  at most once, whichever policy asked: the messages queued behind it
  wait while it does, and a provider still failing a minute later is an
  outage the host surfaces. The provider client retries only 429, 529,
  and transport errors itself, so a 500 or a mid-stream overload reaches
  the thread at once and costs the minute. Under `"queue"` the retry
  answers its message without the messages sent during the wait; they
  get their own turns after it. Args outside this contract end the loop
  `failed` in its first step, with the reason in the run's error.

  The thread stores its policy when it starts, so a changed default
  reaches only threads started after the deploy; a standing thread keeps
  the one it started with.

  ## Messages

  A message is a map with `"prompt"`, the turn's prompt, and optionally:

  - `"id"`: the turn's tag id (a nonblank string or an integer; the
    message's own id, usually). Without one the thread counts.
  - `"metadata"`: a plain-JSON map stored on the turn's row, as `start/3`
    stores it.
  - `"actor"`: `[type, id]`, both nonblank, whose authority this one turn
    acts with; the loop's actor otherwise.

  `%{"stop" => id}` is no message to answer but a stop ("Stopping",
  below).

  A message outside this contract fails its step and walks the poison
  path: dead-lettered at the threshold, the thread informed, the next
  message answered. The check is the turn row's own, made at the
  message, so a message the row would refuse never waits in the queue
  behind a turn whose completion would then take the blame.

  `waiting/1` lists the messages the thread holds but has not answered,
  in the order it will: the queue behind the current turn, then the inbox
  no step has drained. The current turn is `Clementine.Runs.child/2`'s.

  ## Stopping

  `Clementine.Runs.cancel/1` on a turn stops that turn; the thread hears
  its `Cancelled` completion and answers the next message. On the loop,
  it ends the thread: the turn in flight is cancelled and the messages
  still waiting are kept as dead letters.

  A turn waiting out its retry delay has no run to cancel. Send the
  thread `%{"stop" => id}` (`Clementine.Runs.send/3`), `id` the turn's
  message id: a turn waiting on its retry is dropped, so no retry
  starts, and the thread answers the next message; a running turn is
  cancelled, as `Clementine.Runs.cancel/1` on it would, and is not
  retried whatever its end. So a host's stop button can send it
  whatever the turn is doing. A stop for a message whose turn is not
  in flight changes nothing.
  """

  use Clementine.Loop, key: "thread", state_version: 1, vocabulary: [:turn, :retry]

  alias Clementine.Loop.Codec
  alias Clementine.{Error, Result}

  @busy ~w(queue interrupt)
  @on_failure ~w(retry surface)
  @default_retry_after_ms :timer.minutes(1)

  @impl Clementine.Loop
  def init(args) when is_map(args) do
    case policy(args) do
      {:ok, policy} ->
        {:ok, Map.merge(policy, %{"turn" => nil, "queue" => [], "seq" => 0}), []}

      {:error, message} ->
        {:halt, Result.failed(%Error{kind: :runtime, code: :invalid_args, message: message})}
    end
  end

  @impl Clementine.Loop
  # A stop for the turn in flight: a running turn is cancelled, and one
  # waiting on its retry is dropped. Anything else is no stop of this
  # thread's.
  def handle({:message, %{"stop" => id} = stop}, state) do
    unless map_size(stop) == 1 and nonblank?(id) do
      raise ArgumentError,
            "a thread stop is %{\"stop\" => id}, the id of the message whose turn to " <>
              "stop, got: #{inspect(stop)}"
    end

    case state["turn"] do
      %{"id" => ^id, "phase" => "running"} ->
        {:ok, put_phase(state, "stopping"), [{:cancel, {:turn, id}}]}

      %{"id" => ^id, "phase" => "retry_wait"} ->
        {:ok, state, actions} = advance(state)
        {:ok, state, [{:cancel_timer, {:retry, id}} | actions]}

      _not_in_flight ->
        {:ok, state, []}
    end
  end

  def handle({:message, message}, state) do
    message = message!(message)
    {state, message} = identify(state, message)

    case {state["turn"], state["busy"]} do
      {nil, _busy} ->
        start_turn(state, message)

      # Cancel the running turn, and start this one on its completion
      # (the lane holds until the turn ends). Two phases, whether the
      # turn is running or still queued.
      {%{"phase" => "running", "id" => current}, "interrupt"} ->
        state = state |> enqueue(message) |> put_phase("interrupting")
        {:ok, state, [{:cancel, {:turn, current}}]}

      # Nothing runs while a turn waits on its retry: drop the retry and
      # answer this message now.
      {%{"phase" => "retry_wait", "id" => current}, "interrupt"} ->
        {:ok, state, actions} = start_turn(%{state | "turn" => nil}, message)
        {:ok, state, [{:cancel_timer, {:retry, current}} | actions]}

      # Queueing, or a cancel already in flight.
      {%{}, _busy} ->
        {:ok, enqueue(state, message), []}
    end
  end

  def handle({:completed, {:turn, id}, result}, %{"turn" => %{"id" => id} = turn} = state) do
    # A turn cancelled for the message at the head of the queue, or
    # stopped, is over, and so is one retried once already.
    retry = if turn["phase"] == "running" and not turn["retried"], do: retry(result, state)

    case retry do
      :later ->
        turn = %{turn | "phase" => "retry_wait", "retried" => true}
        {:ok, put_turn(state, turn), [{:timer, {:retry, id}, state["retry_after_ms"]}]}

      :now ->
        turn = %{turn | "phase" => "running", "retried" => true}
        {:ok, put_turn(state, turn), [run(state, turn)]}

      nil ->
        advance(state)
    end
  end

  # A turn this thread no longer tracks: nothing to decide.
  def handle({:completed, {:turn, _other}, _result}, state), do: {:ok, state, []}

  def handle(
        {:elapsed, {:retry, id}},
        %{"turn" => %{"id" => id, "phase" => "retry_wait"}} = state
      ) do
    turn = %{state["turn"] | "phase" => "running"}
    {:ok, put_turn(state, turn), [run(state, turn)]}
  end

  # A fire that lost its race with an interrupt or a cancel.
  def handle({:elapsed, {:retry, _id}}, state), do: {:ok, state, []}

  # Poison evidence: a message without a prompt burned its attempts and
  # was dead-lettered. The mailbox never jams; nothing to decide.
  def handle({:input_failed, _ref, _error}, state), do: {:ok, state, []}

  # A turn runs again only when that repeats nothing; the worker
  # continues it from the steps earlier attempts kept. A failure's error
  # is one the same request can get past (`retryable?`), which only a
  # provider call raises, after every batch before it settled, so its
  # kept steps show every effect. An interrupt's may not (the reaper's
  # keeps none, a drain's drops the call it killed), so it needs no
  # effects: `false`, the fence a drain's requeue reads, and never nil,
  # which is a lifecycle that did not say.
  defp retry(%Result.Failed{error: %Error{retryable?: true}}, state),
    do: if(state["on_failure"] == "retry", do: :later)

  defp retry(%Result.Interrupted{effects?: false}, state),
    do: if(state["retry_interrupted"], do: :now)

  defp retry(_result, _state), do: nil

  ## The policy

  defp policy(args) do
    with :ok <- known_keys(args),
         {:ok, agent} <- agent(args),
         {:ok, busy} <- choice(args, "busy", @busy, "queue"),
         {:ok, on_failure} <- choice(args, "on_failure", @on_failure, "retry"),
         {:ok, retry_after_ms} <- retry_after_ms(args),
         {:ok, retry_interrupted} <- retry_interrupted(args) do
      {:ok,
       %{
         "agent" => agent,
         "busy" => busy,
         "on_failure" => on_failure,
         "retry_after_ms" => retry_after_ms,
         "retry_interrupted" => retry_interrupted
       }}
    end
  end

  @keys ~w(agent busy on_failure retry_after_ms retry_interrupted)

  defp known_keys(args) do
    case Enum.reject(Map.keys(args), &(&1 in @keys)) do
      [] -> :ok
      unknown -> {:error, "unknown thread args: #{inspect(unknown)} (known: #{inspect(@keys)})"}
    end
  end

  defp agent(args) do
    case Map.get(args, "agent") do
      agent when is_binary(agent) and agent != "" ->
        {:ok, agent}

      other ->
        {:error, "a thread needs an \"agent\" key naming its turn agent, got: #{inspect(other)}"}
    end
  end

  defp choice(args, key, choices, default) do
    value = Map.get(args, key, default)

    if value in choices do
      {:ok, value}
    else
      {:error, "#{inspect(key)} must be one of #{inspect(choices)}, got: #{inspect(value)}"}
    end
  end

  defp retry_after_ms(args) do
    case Map.get(args, "retry_after_ms", @default_retry_after_ms) do
      ms when is_integer(ms) and ms >= 0 ->
        {:ok, ms}

      other ->
        {:error, "\"retry_after_ms\" must be a non-negative integer, got: #{inspect(other)}"}
    end
  end

  defp retry_interrupted(args) do
    case Map.get(args, "retry_interrupted", true) do
      flag when is_boolean(flag) -> {:ok, flag}
      other -> {:error, "\"retry_interrupted\" must be a boolean, got: #{inspect(other)}"}
    end
  end

  ## Messages

  # A message outside the contract raises here, toward the poison path,
  # before any of it reaches the state. The checks are the turn row's
  # own refusals — a blank prompt, a blank tag id, an actor with a blank
  # type or id, metadata that is not plain JSON — and not the looser "is
  # a string, is a map": the inbox codec round-trips the loop's
  # vocabulary and Ecto's cast turns "" into NULL, so a message the row
  # would refuse reaches here whole, and one accepted into the queue
  # would fail only at its own {:run, ...}, in the drain that folds the
  # running turn's completion, blaming that innocent input and wedging
  # the thread behind its dead letter.
  defp message!(%{"prompt" => prompt} = message) when is_binary(prompt) do
    unless nonblank?(prompt) do
      raise ArgumentError, "a thread message needs a \"prompt\", got a blank one"
    end

    id = Map.get(message, "id")

    unless is_nil(id) or nonblank?(id) do
      raise ArgumentError,
            "a thread message's \"id\" is a nonblank string or an integer, got: #{inspect(id)}"
    end

    Codec.validate_json_map!(Map.get(message, "metadata", %{}), "a thread message's \"metadata\"")

    actor = Map.get(message, "actor")

    unless is_nil(actor) or actor?(actor) do
      raise ArgumentError,
            "a thread message's \"actor\" is [type, id], both nonblank, got: #{inspect(actor)}"
    end

    message
  end

  defp message!(other) do
    raise ArgumentError,
          "a thread message is a map with a \"prompt\" string, got: #{inspect(other)}"
  end

  defp actor?([type, id]) when is_binary(type), do: nonblank?(type) and nonblank?(id)
  defp actor?(_other), do: false

  defp nonblank?(value) when is_integer(value), do: true
  defp nonblank?(value) when is_binary(value), do: String.trim(value) != ""
  defp nonblank?(_other), do: false

  defp identify(state, %{"id" => id} = message) when not is_nil(id), do: {state, message}

  defp identify(%{"seq" => seq} = state, message) do
    {%{state | "seq" => seq + 1}, Map.put(message, "id", seq + 1)}
  end

  defp enqueue(state, message), do: Map.update!(state, "queue", &(&1 ++ [message]))

  defp start_turn(state, message) do
    turn = %{
      "id" => message["id"],
      "message" => message,
      "phase" => "running",
      "retried" => false
    }

    {:ok, put_turn(state, turn), [run(state, turn)]}
  end

  defp advance(%{"queue" => []} = state), do: {:ok, %{state | "turn" => nil}, []}

  defp advance(%{"queue" => [next | rest]} = state),
    do: start_turn(%{state | "queue" => rest}, next)

  defp put_turn(state, turn), do: %{state | "turn" => turn}
  defp put_phase(state, phase), do: put_turn(state, %{state["turn"] | "phase" => phase})

  # The child: the agent, the prompt, the message's metadata on the row,
  # and its actor when it names one. Subject and actor otherwise default
  # to the loop's own. A retry continues from what the attempt before it
  # kept.
  defp run(state, %{"id" => id, "message" => message} = turn) do
    child = %{
      "agent" => state["agent"],
      "prompt" => message["prompt"],
      "metadata" => Map.get(message, "metadata", %{})
    }

    child = if turn["retried"], do: Map.put(child, "continue", true), else: child

    child =
      case Map.get(message, "actor") do
        nil -> child
        actor -> Map.put(child, "actor", actor)
      end

    {:run, {:turn, id}, child}
  end

  ## What the thread holds

  @doc false
  # The ids of the messages queued behind the current turn, in order, from
  # a decoded state (nil before the first step). The current turn is not
  # among them whatever its phase — running, cancelled for the next, or
  # waiting out its retry delay: a retry is that turn again under its own
  # id, not a message awaiting its first.
  def queued_ids(nil), do: []
  def queued_ids(%{"queue" => queue}), do: Enum.map(queue, & &1["id"])

  if Code.ensure_loaded?(Oban) and Code.ensure_loaded?(Ecto.Query) do
    alias Clementine.Runs.AgentRun

    @pending_window 10_000

    @doc """
    The ids of the messages the thread holds but has not started a turn
    for, in the order it will answer them: the queue behind the current
    turn, then what no step has drained from the inbox yet. A message
    sent without an `"id"` is listed under the counter id the thread will
    give it. Not in it: the current turn's message, running or cancelled
    for the next (`Clementine.Runs.child/2` has the turn), and a failed
    turn waiting out its retry delay, which is that turn retried under its
    own id, not a message awaiting its first. A thread that is ending
    (cancelled, its cascade in flight) or has ended answers nothing more
    and holds nothing: `{:ok, []}`.

    `{:error, :not_found}` for no such run; `{:error, :not_a_thread}` for
    a run that is not a `Clementine.Thread` loop. Reads committed state: a
    step in flight may be moving a message from the inbox into the queue,
    or from the queue into a turn. `Clementine.Runs.pending/2` is the raw
    inbox and empties as steps drain it.
    """
    @spec waiting(String.t()) ::
            {:ok, [String.t() | integer()]} | {:error, :not_found | :not_a_thread}
    def waiting(loop_id) do
      case Clementine.Runs.get(loop_id) do
        nil ->
          {:error, :not_found}

        %AgentRun{kind: "loop", agent_key: agent_key} = loop ->
          cond do
            agent_key != key() ->
              {:error, :not_a_thread}

            AgentRun.terminal?(loop) or loop.cancel != nil ->
              {:ok, []}

            true ->
              state = stored_state(loop)
              seq = (state && state["seq"]) || 0
              {:ok, queued_ids(state) ++ pending_ids(loop.id, seq)}
          end

        %AgentRun{} ->
          {:error, :not_a_thread}
      end
    end

    defp stop?(%{"stop" => _id}), do: true
    defp stop?(_message), do: false

    defp stored_state(%AgentRun{envelope: nil}), do: nil

    defp stored_state(%AgentRun{envelope: data}) do
      case Clementine.Loop.Envelope.decode(data) do
        {:ok, %Clementine.Loop.Envelope{state: state}} when is_map(state) ->
          Clementine.Loop.Codec.decode(state, vocabulary: __loop__(:vocabulary))

        _none_or_undecodable ->
          nil
      end
    end

    # The inbox's messages, in order, each under its id or the counter id
    # the thread will give it when it drains them.
    defp pending_ids(loop_id, seq) do
      loop_id
      |> Clementine.Runs.pending(limit: @pending_window)
      |> Enum.filter(&(&1.input.kind == :message and not stop?(&1.input.payload)))
      |> Enum.map_reduce(seq, fn stored, seq ->
        case stored.input.payload do
          %{"id" => id} when not is_nil(id) -> {id, seq}
          _counted -> {seq + 1, seq + 1}
        end
      end)
      |> elem(0)
    end
  end
end
