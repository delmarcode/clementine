defmodule Clementine do
  @moduledoc """
  Clementine - an agent framework for Elixir.

  Clementine models agent work as inert definitions animated by explicit
  execution machinery: an `Clementine.Agent` is a capability definition, a
  `Clementine.Rollout` is one execution spec (the model–tool cycle), a
  `Clementine.Run` is one durable attempt, and a `Clementine.Runner` turns
  the crank against the host's `Clementine.Lifecycle`.

  ## Quick Start

  The simplest consumption is one line — the same nouns production uses,
  animated by an in-memory lifecycle:

      agent =
        Clementine.Agent.new(
          model: "claude-sonnet-5-5",
          instructions: "You are a helpful assistant.",
          tools: [MyApp.Tools.ReadFile]
        )

      {:ok, %Clementine.Result.Completed{} = result} =
        Clementine.run(agent, "Summarize README.md")

      result.output

  ## The durable runtime

  Production apps run agents durably on Postgres and Oban: a child after
  Oban in the supervision tree, one migration, and `use Clementine.Agent`
  modules (`mix clementine.install` writes the glue):

      {Clementine, repo: MyApp.Repo, agents: [MyApp.Agents.Weather]}

      {:ok, run} = Clementine.Runs.start(MyApp.Agents.Weather, "Is it sunny?")

  See `Clementine.Runs` and `Clementine.Host`; coding agents working in
  such an app read [`usage-rules.md`](usage-rules.md). Apps with their own
  run tables use the nouns explicitly instead: build a `Clementine.Run`
  and call `Clementine.Runner.execute/2` from a worker with a durable
  `Clementine.Lifecycle` implementation. See the durable execution RFC in
  `docs/DURABLE_EXECUTION_RFC.md`.

  ## Core Concepts

  ### Tools

  Tools are functions the agent can call. Define them with `Clementine.Tool`:

      defmodule MyApp.Tools.Echo do
        use Clementine.Tool,
          name: "echo",
          description: "Echoes the input",
          parameters: [
            message: [type: :string, required: true, description: "Message to echo"]
          ]

        @impl true
        def run(%{message: msg}, _context) do
          {:ok, msg}
        end
      end

  ### Verifiers

  Verification is an outer-control concern, not part of the model–tool
  cycle: judge a completed result and retry with feedback one floor above
  the rollout. See `Clementine.Verifier` for the judge-function shape.

      {:ok, result} = Clementine.run(agent, "Refactor the parser")
      :ok = Clementine.Verifier.run_all([MyApp.Verifiers.TestsPassing], result, context)

  ### Interactive agent processes

  `Clementine.AgentServer` wraps the same machinery in a GenServer for
  interactive local use — a porch, not the house. `run_async/2`, `await/3`,
  `status/2`, `get_history/1`, `clear_history/1`, and `fork/3` below
  operate on those processes.

  ## Configuration

      # config/config.exs
      config :clementine, :platforms,
        anthropic: [api_key: {:system, "ANTHROPIC_API_KEY"}],
        openai: [api_key: {:system, "OPENAI_API_KEY"}]

  Each platform a model is served on (the Claude API, OpenAI, Bedrock,
  Foundry, OpenRouter, an OpenAI-compatible server) has its endpoint and
  credential there (`Clementine.Platform`), and an agent picks one with
  `platform:`.

  An agent names its model by the vendor's id (`"claude-sonnet-5-5"`).
  Clementine ships a fact sheet for each current Anthropic and OpenAI
  model (`Clementine.Models`); an app overrides a fact or declares a
  model it does not ship under `config :clementine, :models`, a map from
  id to facts (`docs/MODELS.md`). Open models and fine-tunes served over
  the OpenAI-compatible Chat Completions dialect (OpenRouter, AWS
  Bedrock, GCP Vertex, Tinker, self-hosted vLLM) route through
  `Clementine.LLM.ChatCompletions`; `Clementine.Platform` has every
  platform's endpoint and credential. `:retry` tunes provider retries.
  """

  alias Clementine.{AgentServer, Events, Result, Rollout, Run, Runner}
  alias Clementine.Lifecycle.{Ephemeral, Facts}

  @doc """
  The durable runtime's child spec. Start it after Oban:

      children = [
        MyApp.Repo,
        {Oban, Application.fetch_env!(:my_app, Oban)},
        {Clementine, repo: MyApp.Repo, agents: [MyApp.Agents.Weather]}
      ]

  See `Clementine.Runs` for the options. It needs the optional `oban` and
  `ecto_sql` dependencies.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) when is_list(opts) do
    unless Code.ensure_loaded?(Clementine.Runs.Supervisor) do
      raise ArgumentError,
            "Clementine's durable runtime needs the oban and ecto_sql dependencies"
    end

    %{
      id: __MODULE__,
      start: {Clementine.Runs.Supervisor, :start_link, [opts]},
      type: :supervisor
    }
  end

  @doc """
  Runs one rollout to a terminal result, in-process.

  The one-line script path: under it sit the same nouns production uses —
  a `Clementine.Rollout` built from the agent and prompt, a
  `Clementine.Run`, the `Clementine.Runner`, and the ephemeral in-memory
  lifecycle. Deadline (`max_duration:`) and `max_iterations:` limits are
  enforced exactly as in production; there is no heartbeat and no reaper
  because a single process cannot lose a lease, and a crash is the
  caller's crash.

  ## Options

  - `:messages` - starting message history (default `[]`)
  - `:continues` - the steps an earlier attempt at this prompt kept (its
    `Clementine.Result.Failed`'s `messages`, say): the run goes on from
    them instead of starting over (`Clementine.Rollout.new/1`)
  - `:context` - context map passed to tools (default `%{}`)
  - `:limits` - `[max_iterations: n, max_duration: ms]`; unset keys fall
    back to the agent's defaults
  - `:events` - a `Clementine.Events` sink for execution events (default
    `Clementine.Events.Null`)
  - `:run` - with an agent module, the run its `c:Clementine.Agent.agent/1`
    builds for (default: a row with only the agent's key and `turn`)

  `agent` is a `Clementine.Agent` struct, or a `use Clementine.Agent`
  module, whose `c:Clementine.Agent.agent/1` builds the agent and whose
  `use` completes it as the durable runtime does. Either is checked
  against its model's sheet before anything runs, and an agent with no
  model, or a choice the sheet refuses, raises `ArgumentError`.

  ## Returns

  - `{:ok, %Clementine.Result.Completed{}}` — final output, generated
    messages, and usage
  - `{:error, result}` — the other terminal `Clementine.Result` variants
    (`Failed`, `Cancelled`, `Interrupted`), each carrying usage

  ## Example

      {:ok, %Clementine.Result.Completed{} = result} =
        Clementine.run(agent, "What is 6 x 7?")

      result.output
  """
  @spec run(Clementine.Agent.t() | module(), String.t(), keyword()) ::
          {:ok, Result.Completed.t()}
          | {:error, Result.Failed.t() | Result.Cancelled.t() | Result.Interrupted.t()}
  def run(agent, prompt, opts \\ []) when is_binary(prompt) do
    agent = for_run!(agent, opts, "Clementine.run/3")
    {ref, ctx} = Ephemeral.create()
    run = Run.new(ref: ref, rollout: build_rollout(agent, prompt, opts))

    try do
      case execute_ephemeral(run, ctx, Keyword.get(opts, :events, Events.Null)) do
        %Result.Completed{} = completed -> {:ok, completed}
        other -> {:error, other}
      end
    after
      Ephemeral.delete(ctx)
    end
  end

  @doc """
  Runs one rollout, streaming its execution events.

  Returns a lazy enumerable of `Clementine.Event` structs in `(epoch, seq)`
  order, ending with `{:result, result}` carrying the terminal
  `Clementine.Result` (any variant). The stream is caller-owned
  deliberately: a script is the rightful owner of its execution — consuming
  it runs the rollout, and abandoning it aborts the run.

  Options are as in `run/3`, minus `:events` — this stream is the event
  sink.

  ## Example

      Clementine.stream(agent, "Explain this code")
      |> Enum.each(fn
        %Clementine.Event{type: :text_delta, payload: %{content: text}} -> IO.write(text)
        {:result, %Clementine.Result.Completed{}} -> IO.puts("\\n[done]")
        _ -> :ok
      end)
  """
  @spec stream(Clementine.Agent.t() | module(), String.t(), keyword()) :: Enumerable.t()
  def stream(agent, prompt, opts \\ []) when is_binary(prompt) do
    agent = for_run!(agent, opts, "Clementine.stream/3")

    Stream.resource(
      fn -> start_stream(agent, prompt, opts) end,
      &next_stream_event/1,
      &cleanup_stream/1
    )
  end

  # An agent module's model warns once in the node, on its first run
  # (Clementine.Models.Warnings), as the runtime's agents do at its start.
  defp for_run!(agent, opts, caller) do
    built = Clementine.Agent.for_run!(agent, opts[:run], caller)
    if is_atom(agent), do: Clementine.Models.Warnings.log_first_run(agent)
    built
  end

  defp build_rollout(agent, prompt, opts) do
    Rollout.new(
      agent: agent,
      input: prompt,
      messages: Keyword.get(opts, :messages, []),
      continues: Keyword.get(opts, :continues, []),
      context: Keyword.get(opts, :context, %{}),
      limits: Keyword.get(opts, :limits, [])
    )
  end

  # The ephemeral translation of the worker contract: a drain requeue means
  # "re-enqueue", which in a single process is simply running it again;
  # any terminal reads the result the projection captured. The remaining
  # runner outcomes are unreachable here by construction — a single-writer
  # claim cannot lose, in-memory writes cannot fail transiently, and no
  # in-scope rollout parks — so they fail loud instead of leaking a shape.
  # Public for `Clementine.AgentServer`, the other ephemeral-path consumer;
  # not host API.
  @doc false
  def execute_ephemeral(run, ctx, sink) do
    outcome =
      Runner.execute(run,
        lifecycle: Ephemeral,
        ctx: ctx,
        events: sink,
        executor_id: "ephemeral:#{inspect(self())}",
        heartbeat: false
      )

    case outcome do
      {:finished, %Facts{status: :queued}} ->
        execute_ephemeral(run, ctx, sink)

      {:finished, %Facts{}} ->
        Ephemeral.result(ctx)

      {:suspended, _token} ->
        raise "ephemeral runs cannot park: approval-gated tools are not " <>
                "supported by Clementine.run/3 and Clementine.stream/3"

      other ->
        raise "ephemeral runner invariant violated: #{inspect(other)}"
    end
  end

  # The tag pins event delivery to this enumerable: two streams consumed by
  # the same process (Stream.zip, nested enumeration) must not cross-deliver
  # or cross-flush each other's events. The result path is pinned by the
  # task ref already; events need their own identity because the run ref is
  # minted inside the task.
  defp start_stream(agent, prompt, opts) do
    owner = self()
    tag = make_ref()

    task =
      Task.async(fn ->
        {ref, ctx} = Ephemeral.create(forward_to: {owner, tag})
        run = Run.new(ref: ref, rollout: build_rollout(agent, prompt, opts))
        execute_ephemeral(run, ctx, Events.Forwarder)
      end)

    %{task: task, tag: tag, done: false}
  end

  defp next_stream_event(%{done: true} = state), do: {:halt, state}

  defp next_stream_event(%{task: %Task{ref: ref}, tag: tag} = state) do
    receive do
      {:clementine_stream_event, ^tag, %Clementine.Event{} = event} ->
        {[event], state}

      {^ref, result} ->
        Process.demonitor(ref, [:flush])
        {[{:result, result}], %{state | done: true}}

      {:DOWN, ^ref, :process, _pid, reason} ->
        # No reaper on the ephemeral path: a crash is the caller's crash.
        exit(reason)
    end
  end

  defp cleanup_stream(%{task: task, tag: tag, done: done}) do
    unless done, do: Task.shutdown(task, :brutal_kill)
    flush_stream_events(tag)
  end

  defp flush_stream_events(tag) do
    receive do
      {:clementine_stream_event, ^tag, _event} -> flush_stream_events(tag)
    after
      0 -> :ok
    end
  end

  @doc """
  Runs a prompt on an interactive `Clementine.AgentServer` asynchronously.

  Returns immediately with a task ID. Use `await/3` to get the result.
  Returns `{:error, {:agent_busy, task_ids}}` if another run is already active
  for the conversational agent.

  ## Example

      {:ok, task_id} = Clementine.run_async(agent, "Long running task")
      # ... do other things ...
      {:ok, %Clementine.Result.Completed{}} = Clementine.await(agent, task_id)

  """
  defdelegate run_async(agent, prompt), to: AgentServer

  @doc """
  Awaits the result of an async task.

  Blocks until the task completes or the timeout expires (default: 5000ms).
  Returns the same `{:ok, %Clementine.Result.Completed{}}` /
  `{:error, result_or_reason}` contract as `Clementine.AgentServer.run/2`.
  The task is removed from state after retrieval.

  ## Example

      {:ok, task_id} = Clementine.run_async(agent, "Long running task")
      {:ok, result} = Clementine.await(agent, task_id)

      # With custom timeout
      {:ok, result} = Clementine.await(agent, task_id, 30_000)

  """
  defdelegate await(agent, task_id, timeout \\ 5000), to: AgentServer

  @doc """
  Gets the status of an async task.

  Non-blocking, read-only check. Use `await/3` to retrieve results.

  ## Returns

  - `{:ok, :running}` - Task is still running
  - `{:ok, :completed}` - Task function returned (result may be ok or error)
  - `{:ok, :failed}` - Task process crashed (exception/exit)
  - `{:error, :not_found}` - Unknown task ID

  """
  defdelegate status(agent, task_id), to: AgentServer

  @doc """
  Gets the conversation history from an interactive agent process.

  The history is a list of messages in chronological order.
  """
  defdelegate get_history(agent), to: AgentServer

  @doc """
  Clears the conversation history.

  This starts a fresh conversation.
  Returns `{:error, {:agent_busy, task_ids}}` if an async run is active.
  """
  defdelegate clear_history(agent), to: AgentServer

  @doc """
  Forks an interactive agent process, creating a new one with the same
  history.

  This is useful for exploring different paths in a conversation.

  ## Example

      {:ok, forked} = Clementine.fork(agent, MyAgent)
      # forked has the same history as agent

  """
  defdelegate fork(agent, new_agent_module, opts \\ []), to: AgentServer

  @doc """
  Executes a tool directly without the LLM loop.

  This is useful for testing tools or running them manually.

  ## Example

      {:ok, %Clementine.ToolResult{content: content, is_error: false}} =
        Clementine.tool_run(MyApp.Tools.ReadFile, %{path: "README.md"})

  """
  def tool_run(tool_module, args, context \\ %{}) do
    tool_module.execute(args, context)
  end
end
