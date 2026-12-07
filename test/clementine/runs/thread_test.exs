defmodule Clementine.Runs.ThreadTest do
  @moduledoc """
  `Clementine.Thread` on the durable runtime, and the step `send/3` runs
  inline: a thread end to end on Postgres (two messages, two turns in
  order, the first cancelled mid-run, the second answered; the same with
  an interrupt), a failed turn's retry (never one whose tool, or whose
  delegate's tool, had effects, nor a refusal; a retryable failure with
  none, yes) and the steps it kept, then the inline step against its
  backstop job, the send inside a caller's transaction, a task that dies
  mid-step, and Oban's `:manual` mode, where nothing steps inline.
  """

  use Clementine.RunsCase

  import Ecto.Query, only: [from: 2]

  alias Clementine.LLM.Anthropic.Fake
  alias Clementine.LLM.Message
  alias Clementine.LLM.Message.{AssistantMessage, Content, ToolResultMessage, UserMessage}
  alias Clementine.LLM.ProviderStream
  alias Clementine.LoopCase.Battery.Passthrough
  alias Clementine.Lifecycle.Protocol
  alias Clementine.Loop.Codec
  alias Clementine.Runs.{Config, Reaper, StepSupervisor, StepWorker, TimerWorker}
  alias Clementine.{Error, Result, Thread}

  defmodule Mailer do
    @moduledoc false
    # A turn agent whose one tool has effects and needs no approval, as
    # Meli's email reply does. Its history is the turn's metadata
    # "history", which the test fills from what run_finished/2 heard, as
    # a host stores it.
    use Clementine.Agent,
      key: "test_thread_mailer",
      turn: true,
      model: "claude-sonnet-5-5",
      instructions: "Reply by email.",
      tools: [Clementine.Test.Tools.Echo]

    @impl true
    def history(run), do: Enum.map(Map.get(run.metadata, "history", []), &Message.from_map/1)
  end

  defmodule SendAndStop do
    @moduledoc false
    # An effectful tool whose user presses stop while it sends: it flags
    # its own run's cancel, then answers. The cancel lets it run out.
    use Clementine.Tool,
      name: "send_and_stop",
      description: "Sends the reply.",
      parameters: []

    @impl true
    def run(_args, context) do
      {:ok, _flagged} = Clementine.Runs.cancel(context.run_id)
      send(:clementine_runs_test, :sent)
      {:ok, "sent"}
    end
  end

  defmodule StoppedMailer do
    @moduledoc false
    # Mailer, with the tool its user stops.
    use Clementine.Agent,
      key: "test_thread_stopped_mailer",
      turn: true,
      model: "claude-sonnet-5-5",
      instructions: "Reply by email.",
      tools: [Clementine.Runs.ThreadTest.SendAndStop]

    @impl true
    def history(run), do: Enum.map(Map.get(run.metadata, "history", []), &Message.from_map/1)
  end

  defmodule SendEmail do
    @moduledoc false
    # Meli's email reply: effectful, no idempotency key. Each call tells
    # the test, so a repeat shows.
    use Clementine.Tool,
      name: "send_email",
      description: "Sends the reply.",
      parameters: [body: [type: :string, required: true, description: "The reply."]]

    @impl true
    def run(%{body: body}, _context) do
      send(:clementine_runs_test, {:sent, body})
      {:ok, "sent"}
    end
  end

  defmodule FlagEmergency do
    @moduledoc false
    # yakky's flag: it commits a care request as it runs.
    use Clementine.Tool,
      name: "flag_emergency",
      description: "Flags the patient's message as an emergency.",
      parameters: [reason: [type: :string, required: true, description: "Why."]]

    @impl true
    def run(%{reason: reason}, _context) do
      send(:clementine_runs_test, {:flagged, reason})
      {:ok, "Flagged. Staff are paged."}
    end
  end

  defmodule LookUp do
    @moduledoc false
    # A read: `retry: :safe`, so it raises no fence.
    use Clementine.Tool,
      name: "look_up",
      description: "Looks up the order.",
      retry: :safe,
      parameters: []

    @impl true
    def run(_args, _context), do: {:ok, "Order 7: shipped."}
  end

  defmodule Assistant do
    @moduledoc false
    # A turn agent with the tools the continuation tests call, its
    # history the turn's metadata "history", as Mailer's.
    use Clementine.Agent,
      key: "test_thread_assistant",
      turn: true,
      model: "claude-sonnet-5-5",
      instructions: "Help the customer.",
      tools: [
        Clementine.Runs.ThreadTest.SendEmail,
        Clementine.Runs.ThreadTest.FlagEmergency,
        Clementine.Runs.ThreadTest.LookUp
      ]

    @impl true
    def history(run), do: Enum.map(Map.get(run.metadata, "history", []), &Message.from_map/1)
  end

  defmodule DrainingSend do
    @moduledoc false
    # Meli's email reply, sent as the deploy drains the node: it tells
    # the run's process (the test's, which performs the job) to drain,
    # then sends.
    use Clementine.Tool,
      name: "draining_send",
      description: "Sends the reply.",
      parameters: [body: [type: :string, required: true, description: "The reply."]]

    @impl true
    def run(%{body: body}, _context) do
      send(:clementine_runs_test, {:clementine, :drain})
      Process.sleep(20)
      send(:clementine_runs_test, {:sent, body})
      {:ok, "sent"}
    end
  end

  defmodule Operator do
    @moduledoc false
    # A turn agent that sends, sends while the node drains, and deploys
    # with approval, its history the turn's metadata "history".
    use Clementine.Agent,
      key: "test_thread_operator",
      turn: true,
      model: "claude-sonnet-5-5",
      instructions: "Help the customer.",
      tools: [
        Clementine.Runs.ThreadTest.SendEmail,
        Clementine.Runs.ThreadTest.DrainingSend,
        Clementine.Test.Tools.GatedDeploy
      ]

    @impl true
    def history(run), do: Enum.map(Map.get(run.metadata, "history", []), &Message.from_map/1)
  end

  defmodule Rearm do
    @moduledoc false
    # A controller that runs whatever child a message names, under the
    # message's tag: a tag re-armed for new work, or for a retry.
    use Clementine.Loop, key: "test_rearm", vocabulary: [:job]

    def init(_args), do: {:ok, %{}, []}

    def handle({:message, %{"tag" => id, "child" => child}}, state),
      do: {:ok, state, [{:run, {:job, id}, child}]}

    def handle(_input, state), do: {:ok, state, []}
  end

  defmodule Sender do
    @moduledoc false
    # A task whose one tool has effects: what a turn asks to send.
    use Clementine.Agent,
      key: "test_thread_sender",
      model: "claude-sonnet-5-5",
      instructions: "Send what you are asked to.",
      tools: [Clementine.Test.Tools.Echo]
  end

  defmodule Delegator do
    @moduledoc false
    # A turn agent with no tool of its own, which asks Sender.
    use Clementine.Agent,
      key: "test_thread_delegator",
      turn: true,
      model: "claude-sonnet-5-5",
      instructions: "Have replies sent.",
      delegates: [Clementine.Runs.ThreadTest.Sender]

    @impl true
    def history(_run), do: []
  end

  defmodule Blocking do
    @moduledoc false
    # A controller whose step blocks until the test lets it go: the one
    # way to catch a step task mid-step and kill it.
    use Clementine.Loop, key: "test_blocking"

    def init(_args), do: {:ok, %{"log" => []}, []}

    def handle({:message, %{"block" => true} = payload}, state) do
      send(:clementine_runs_test, {:blocking, self()})

      receive do
        :go -> {:ok, Map.update!(state, "log", &(&1 ++ ["message:#{payload["id"]}"])), []}
      end
    end

    def handle(_input, state), do: {:ok, state, []}
  end

  @agents [Clementine.RunsCase.Chat, Clementine.RunsCase.Echo, Thread, Blocking]

  setup do
    Process.register(self(), :clementine_runs_test)
    :ok
  end

  describe "a thread on the runtime" do
    @describetag runtime: false

    setup do
      start_supervised!(
        {Clementine, repo: TestRepo, agents: @agents, host: Clementine.RunsCase.Host}
      )

      :ok
    end

    test "two messages are two turns in order; the first cancelled mid-run, the second still answers" do
      {:ok, loop} =
        Runs.start_loop(Thread, %{"agent" => "test_chat"},
          subject: {"conversation", 1},
          actor: {"user", "u-1"}
        )

      assert {:ok, :appended} =
               Runs.send(loop.id, %{"prompt" => "one", "id" => "m1"}, dedup_key: "m1")

      assert {:ok, :appended} =
               Runs.send(loop.id, %{"prompt" => "two", "id" => "m2"}, dedup_key: "m2")

      assert {:ok, :duplicate} =
               Runs.send(loop.id, %{"prompt" => "two", "id" => "m2"}, dedup_key: "m2")

      # The first step runs init and drains both: one turn starts, the
      # other waits in the thread's state.
      assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})

      assert {:ok, %AgentRun{turn: true, agent_key: "test_chat"} = first} =
               Runs.child(loop.id, {:turn, "m1"})

      assert first.subject_id == "1"
      assert first.actor_id == "u-1"
      assert first.tag_kind == "turn" and first.tag_id == "m1"
      assert {:error, :no_child} = Runs.child(loop.id, {:turn, "m2"})
      assert state(loop)["queue"] |> Enum.map(& &1["id"]) == ["m2"]

      # The first turn streams a long answer; the user stops it.
      long_answer(words: 50, every: 100)
      worker = Task.async(fn -> perform_job(Worker, %{"run_id" => first.id}) end)
      assert_receive {:model_answering, _request}, 5_000
      assert {:ok, :flagged} = Runs.cancel(first.id)
      assert :ok = Task.await(worker)
      assert %AgentRun{status: "cancelled"} = Runs.get(first.id)

      # Its completion woke the thread, which starts the second turn.
      assert %AgentRun{status: "queued"} = Runs.get(loop.id)
      assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})
      assert {:ok, %AgentRun{} = second} = Runs.child(loop.id, {:turn, "m2"})
      assert state(loop)["queue"] == []

      expect_turn(text_events("Two."))
      assert :ok = perform_job(Worker, %{"run_id" => second.id})
      assert %AgentRun{status: "completed", result: %{"output" => "Two."}} = Runs.get(second.id)

      assert_received {:history, %AgentRun{id: id, input: %{"prompt" => "two"}}}
                      when id == second.id

      # The thread folds the completion and parks idle.
      assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})
      assert %AgentRun{status: "waiting"} = Runs.get(loop.id)
      assert state(loop)["turn"] == nil

      assert Runs.turns(loop.id) |> Enum.map(&{&1.tag_id, &1.status}) ==
               [{"m2", "completed"}, {"m1", "cancelled"}]

      assert Runs.active({"conversation", 1}) == nil
      assert Runs.active({"conversation", 1}, kind: :loop).id == loop.id
    end

    test "interrupt: a message during a running turn cancels it, and its own turn starts on the completion" do
      {:ok, loop} =
        Runs.start_loop(Thread, %{"agent" => "test_chat", "busy" => "interrupt"},
          subject: {"conversation", 2}
        )

      {:ok, :appended} = Runs.send(loop.id, %{"prompt" => "one", "id" => "m1"})
      assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})
      {:ok, first} = Runs.child(loop.id, {:turn, "m1"})

      long_answer(words: 50, every: 100)
      worker = Task.async(fn -> perform_job(Worker, %{"run_id" => first.id}) end)
      assert_receive {:model_answering, _request}, 5_000

      # The second message: the thread flags the running turn, the relay
      # pushes the flag to its runner, and the turn ends cancelled.
      {:ok, :appended} = Runs.send(loop.id, %{"prompt" => "two", "id" => "m2"})
      assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})
      assert state(loop)["turn"]["phase"] == "interrupting"

      assert_receive {:run_committed, %AgentRun{id: id, status: "cancelled"},
                      %Result.Cancelled{reason: %{"code" => "loop_cancel"}}, _in_transaction?}
                     when id == first.id,
                     2_000

      assert :ok = Task.await(worker)

      # The Cancelled completion starts the second turn.
      assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})
      assert {:ok, %AgentRun{status: "queued"} = second} = Runs.child(loop.id, {:turn, "m2"})
      assert state(loop)["turn"]["phase"] == "running"

      expect_turn(text_events("Two."))
      assert :ok = perform_job(Worker, %{"run_id" => second.id})
      assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})
      assert state(loop)["turn"] == nil

      assert Runs.turns(loop.id) |> Enum.map(&{&1.tag_id, &1.status}) ==
               [{"m2", "completed"}, {"m1", "cancelled"}]
    end

    test "bad args end the thread failed in its first step, with the reason on the row" do
      {:ok, loop} =
        Runs.start_loop(Thread, %{"agent" => "test_chat", "busy" => "drop"},
          subject: {"conversation", 3}
        )

      assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})

      assert %AgentRun{status: "failed", error: %{"code" => "invalid_args", "message" => message}} =
               Runs.get(loop.id)

      assert message =~ ~s("busy" must be one of)

      assert_received {:run_finished, %AgentRun{id: id}, %Result.Failed{}} when id == loop.id
    end

    test "under Oban's :manual testing mode nothing steps inline" do
      refute Config.fetch!().inline_steps

      {:ok, loop} =
        Runs.start_loop(Thread, %{"agent" => "test_chat"}, subject: {"conversation", 4})

      assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})
      assert %AgentRun{status: "waiting"} = Runs.get(loop.id)

      assert {:ok, :appended} = Runs.send(loop.id, %{"prompt" => "one", "id" => "m1"})
      assert Task.Supervisor.children(StepSupervisor) == []
      Process.sleep(50)
      assert %AgentRun{status: "queued"} = Runs.get(loop.id)
      assert {:error, :no_child} = Runs.child(loop.id, {:turn, "m1"})
    end
  end

  describe "a failed turn on the runtime" do
    @describetag runtime: false

    setup do
      start_supervised!(
        {Clementine,
         repo: TestRepo,
         agents: [Mailer, StoppedMailer, Sender, Delegator, Thread],
         host: Clementine.RunsCase.Host}
      )

      :ok
    end

    test "a turn that sent its reply and was then cut off keeps the send, is not retried, and replays valid" do
      loop = retrying_thread(21)
      turn = start_turn(loop, "m1", "Reply to the customer.")

      claude_turn(
        [
          {:thinking, "I should reply."},
          {:tool_use, "toolu_1", "echo", %{"message" => "Your order shipped."}}
        ],
        []
      )

      claude_turn([{:text, "I replied, and"}], stop_reason: "max_tokens")
      assert :ok = perform_job(Worker, %{"run_id" => turn.id})

      # The host hears the steps the turn completed: the send and its
      # result, closed by an empty turn in place of the cut one.
      turn_id = turn.id

      assert_received {:run_finished, %AgentRun{id: ^turn_id, effects: true},
                       %Result.Failed{error: %Error{code: :truncated}, effects?: true} = failed}

      assert [
               %AssistantMessage{content: [%Content.Thinking{}, %Content.ToolUse{id: "toolu_1"}]},
               %ToolResultMessage{},
               %AssistantMessage{content: []}
             ] = failed.messages

      # The thread hears the failure and the fence, never the transcript;
      # the row reads back the same way (a lost completion's stand-in).
      assert [%{input: %{kind: :completed, result: %Result.Failed{} = heard}}] =
               Runs.pending(loop.id)

      assert %Result.Failed{effects?: true, messages: [], input_message: nil} = heard

      assert %Result.Failed{effects?: true, messages: []} =
               Clementine.Runs.Lifecycle.terminal_result(Runs.get(turn.id))

      # The thread moves on: a retry would send the reply again.
      assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})
      assert state(loop)["turn"] == nil
      refute_enqueued(worker: TimerWorker)
      assert Runs.turns(loop.id) |> Enum.map(&{&1.tag_id, &1.status}) == [{"m1", "failed"}]

      # The next turn reads what the host stored, through JSON, and the
      # strict fake passes it: the kept turn's thinking still holds.
      stored = Enum.map([UserMessage.new("Reply to the customer.") | failed.messages], &stored/1)
      second = start_turn(loop, "m2", "Did it go?", %{"history" => stored})

      claude_turn([{:text, "It went."}], [])
      assert :ok = perform_job(Worker, %{"run_id" => second.id})

      assert %AgentRun{status: "completed", result: %{"output" => "It went."}} =
               Runs.get(second.id)
    end

    test "a refused turn is not retried, steps kept or not: the same request is refused again" do
      loop = retrying_thread(22)
      turn = start_turn(loop, "m1", "Something it will not do.")

      claude_turn([{:tool_use, "toolu_1", "echo", %{"message" => "Looking."}}], [])
      claude_turn([{:text, "I can't"}], stop_reason: "refusal")
      assert :ok = perform_job(Worker, %{"run_id" => turn.id})

      turn_id = turn.id

      assert_received {:run_finished, %AgentRun{id: ^turn_id},
                       %Result.Failed{error: %Error{code: :refused}, messages: [_, _, _]}}

      assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})
      assert state(loop)["turn"] == nil
      refute_enqueued(worker: TimerWorker)
      assert Runs.turns(loop.id) |> Enum.map(&{&1.tag_id, &1.status}) == [{"m1", "failed"}]
    end

    test "a retryable failure with no effects is still retried, under the same tag, after the delay" do
      loop = retrying_thread(23)
      turn = start_turn(loop, "m1", "Reply to the customer.")

      claude_turn([{:error, "overloaded_error"}], [])
      assert :ok = perform_job(Worker, %{"run_id" => turn.id})
      assert %AgentRun{status: "failed", effects: false, result: nil} = Runs.get(turn.id)

      retry = retry!(loop, "m1", turn)

      claude_turn([{:text, "Replied."}], [])
      assert :ok = perform_job(Worker, %{"run_id" => retry.id})
      assert %AgentRun{status: "completed"} = Runs.get(retry.id)
    end

    test "a turn whose delegate sent the reply continues when its provider then fails: the " <>
           "child's answer is in the kept steps, and nothing asks it again" do
      loop = retrying_thread(24, "test_thread_delegator")
      turn = delegated_send!(loop)

      # The resumed turn's provider is overloaded: retryable, and the
      # turn's delegate already sent.
      claude_turn([{:error, "overloaded_error"}], [])
      assert :ok = perform_job(Worker, %{"run_id" => turn.id})

      turn_id = turn.id

      assert_received {:run_finished, %AgentRun{id: ^turn_id},
                       %Result.Failed{error: %Error{code: :overloaded}, effects?: true}}

      # The retry reads the delegate call and the child's answer, and
      # answers without asking again.
      retry = retry!(loop, "m1", turn)
      claude_turn_seen([{:text, "Your reply went out."}])
      assert :ok = perform_job(Worker, %{"run_id" => retry.id})

      assert_received {:request,
                       [
                         %UserMessage{content: "Have the reply sent."},
                         %AssistantMessage{content: [%Content.ToolUse{name: "delegate"}]},
                         %ToolResultMessage{},
                         %AssistantMessage{content: []}
                       ]}

      assert %AgentRun{status: "completed"} = Runs.get(retry.id)
      assert [%AgentRun{agent_key: "test_thread_sender"}] = Runs.list(parent: turn.id)
      assert [] = Runs.list(parent: retry.id)
    end

    test "nor is one whose node died after its delegate sent the reply" do
      loop = retrying_thread(25, "test_thread_delegator")
      turn = delegated_send!(loop)

      # The resumed turn's node dies as it runs, and the reaper ends it.
      {:ok, _lease} = Protocol.claim(Clementine.Runs.Lifecycle, turn.id, executor: "dead")
      {:ok, facts} = Clementine.Runs.Lifecycle.fetch(turn.id, nil)
      reason = Clementine.InterruptReason.new(:lease_expired)
      {:ok, _facts} = Protocol.interrupt(Clementine.Runs.Lifecycle, facts, reason, nil)

      turn_id = turn.id

      assert_received {:run_finished, %AgentRun{id: ^turn_id},
                       %Result.Interrupted{effects?: true}}

      # retry_interrupted is on, and the thread moves on all the same.
      assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})
      assert state(loop)["turn"] == nil
      assert Runs.turns(loop.id) |> Enum.map(&{&1.tag_id, &1.status}) == [{"m1", "interrupted"}]
    end
  end

  describe "a turn stopped after an effect" do
    @describetag runtime: false

    setup do
      start_supervised!(
        {Clementine,
         repo: TestRepo, agents: [Mailer, StoppedMailer, Thread], host: Clementine.RunsCase.Host}
      )

      :ok
    end

    test "a drain after the send continues the turn from its steps: one send, one answer, " <>
           "and the next turn replays it" do
      loop = retrying_thread(31)
      turn = start_turn(loop, "m1", "Reply to the customer.")

      claude_turn(
        [
          {:thinking, "I should reply."},
          {:tool_use, "toolu_1", "echo", %{"message" => "Your order shipped."}}
        ],
        []
      )

      # The deploy drains the node while the model answers after the send.
      expect(Clementine.LLM.MockClient, :stream, fn _model, _system, _messages, _tools, _opts ->
        [{:text_delta, "I re"}, {:signal, {:clementine, :drain}}]
      end)

      assert :ok = perform_job(Worker, %{"run_id" => turn.id})

      # Not an end: the turn is queued again, holding what it settled.
      assert %AgentRun{status: "queued", effects: true, suspension: %{}} = Runs.get(turn.id)
      refute_received {:run_finished, %AgentRun{}, _result}

      # A live node continues it: the strict fake sees the send's turn
      # and result replayed, thinking included, and no second prompt.
      claude_turn([{:text, "I replied."}], [])
      assert :ok = perform_job(Worker, %{"run_id" => turn.id})

      turn_id = turn.id

      assert_received {:run_finished, %AgentRun{id: ^turn_id},
                       %Result.Completed{output: "I replied."} = completed}

      assert [
               %AssistantMessage{content: [%Content.Thinking{}, %Content.ToolUse{id: "toolu_1"}]},
               %ToolResultMessage{},
               %AssistantMessage{}
             ] = completed.messages

      # The thread hears a completed turn, and the next turn replays it.
      assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})
      assert state(loop)["turn"] == nil

      stored =
        Enum.map([UserMessage.new("Reply to the customer.") | completed.messages], &stored/1)

      second = start_turn(loop, "m2", "Did it go?", %{"history" => stored})
      claude_turn([{:text, "It went."}], [])
      assert :ok = perform_job(Worker, %{"run_id" => second.id})
      assert %AgentRun{status: "completed"} = Runs.get(second.id)
    end

    test "a cancel during the send keeps it: the host stores the steps, and the next turn " <>
           "replays them" do
      loop = retrying_thread(32, "test_thread_stopped_mailer")
      turn = start_turn(loop, "m1", "Reply to the customer.")

      claude_turn(
        [{:thinking, "I should reply."}, {:tool_use, "toolu_1", "send_and_stop", %{}}],
        []
      )

      assert :ok = perform_job(Worker, %{"run_id" => turn.id})
      assert_received :sent

      turn_id = turn.id

      assert_received {:run_finished, %AgentRun{id: ^turn_id, status: "cancelled"},
                       %Result.Cancelled{} = cancelled}

      assert [
               %AssistantMessage{content: [%Content.Thinking{}, %Content.ToolUse{id: "toolu_1"}]},
               %ToolResultMessage{
                 content: [%Content.ToolResult{content: "sent", is_error: false}]
               },
               %AssistantMessage{content: []}
             ] = cancelled.messages

      # The thread hears the cancel, never the transcript, and moves on:
      # a cancel asked the turn to stop, so it does not continue.
      assert [%{input: %{kind: :completed, result: %Result.Cancelled{messages: []}}}] =
               Runs.pending(loop.id)

      assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})
      assert state(loop)["turn"] == nil
      refute_enqueued(worker: TimerWorker)

      assert Runs.turns(loop.id) |> Enum.map(&{&1.tag_id, &1.status}) == [
               {"m1", "cancelled"}
             ]

      stored =
        Enum.map([UserMessage.new("Reply to the customer.") | cancelled.messages], &stored/1)

      second = start_turn(loop, "m2", "Did it go?", %{"history" => stored})
      claude_turn([{:text, "It went."}], [])
      assert :ok = perform_job(Worker, %{"run_id" => second.id})
      assert %AgentRun{status: "completed"} = Runs.get(second.id)
    end

    test "a turn reaped after its effect hands over no steps, and is not run again" do
      loop = retrying_thread(33)
      turn = start_turn(loop, "m1", "Reply to the customer.")
      reap!(turn, effects?: true)

      turn_id = turn.id

      # Its steps lived in the process that died.
      assert_received {:run_finished, %AgentRun{id: ^turn_id},
                       %Result.Interrupted{effects?: true, messages: []}}

      assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})
      assert state(loop)["turn"] == nil
      assert Runs.turns(loop.id) |> Enum.map(&{&1.tag_id, &1.status}) == [{"m1", "interrupted"}]
    end

    test "a turn reaped before any effect is still run again, under the same tag" do
      loop = retrying_thread(34)
      turn = start_turn(loop, "m1", "Reply to the customer.")
      reap!(turn, effects?: false)

      turn_id = turn.id

      assert_received {:run_finished, %AgentRun{id: ^turn_id},
                       %Result.Interrupted{effects?: false}}

      assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})
      assert {:ok, %AgentRun{status: "queued"} = again} = Runs.child(loop.id, {:turn, "m1"})
      assert again.id != turn.id
    end
  end

  describe "a retry continues the turn" do
    @describetag runtime: false

    setup do
      start_supervised!(
        {Clementine,
         repo: TestRepo, agents: [Assistant, Thread, Rearm], host: Clementine.RunsCase.Host}
      )

      :ok
    end

    test "Meli: a send, then a provider 500: the retry continues from the send, which goes " <>
           "once, and the customer is answered" do
      loop = retrying_thread(41, "test_thread_assistant")
      turn = start_turn(loop, "m1", "Where is my order?")

      claude_turn(
        [
          {:thinking, "Reply by email."},
          {:tool_use, "toolu_1", "send_email", %{"body" => "It shipped."}}
        ],
        []
      )

      claude_turn([], api_errors: [500])
      assert :ok = perform_job(Worker, %{"run_id" => turn.id})
      assert_received {:sent, "It shipped."}

      turn_id = turn.id

      assert_received {:run_finished, %AgentRun{id: ^turn_id},
                       %Result.Failed{error: %Error{retryable?: true}, effects?: true} = failed}

      # The row keeps the steps for the retry to continue from, and the
      # retry's row says it continues.
      assert %AgentRun{result: %{"messages" => [_, _, _]}} = Runs.get(turn.id)

      # The retry's request is the message, then the send and its result,
      # closed by the attempt's empty turn: no second prompt. The strict
      # fake passes it, the send's thinking replayed.
      retry = retry!(loop, "m1", turn)
      assert %AgentRun{input: %{"continue" => true}} = retry
      claude_turn_seen([{:thinking, "Sent already."}, {:text, "I emailed you: it shipped."}])
      assert :ok = perform_job(Worker, %{"run_id" => retry.id})
      refute_received {:sent, _again}

      assert_received {:request,
                       [
                         %UserMessage{content: "Where is my order?"},
                         %AssistantMessage{content: [_thinking, %Content.ToolUse{id: "toolu_1"}]},
                         %ToolResultMessage{content: [%Content.ToolResult{content: "sent"}]},
                         %AssistantMessage{content: []}
                       ]}

      retry_id = retry.id

      # The retry's result holds its own step only.
      assert_received {:run_finished, %AgentRun{id: ^retry_id},
                       %Result.Completed{output: "I emailed you: it shipped."} = completed}

      assert [%AssistantMessage{content: [%Content.Thinking{}, %Content.Text{}]}] =
               completed.messages

      assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})
      assert state(loop)["turn"] == nil

      # The host stores each run's messages in the order they ended, after
      # the message, and the next turn replays them under the strict fake.
      history = host_history("Where is my order?", [failed, completed])
      assert [_send] = tool_uses(history)
      next_turn!(loop, history)
    end

    test "yakky: flag_emergency, then an overloaded provider: the flag is kept, the retry " <>
           "answers the patient, and there is one flag" do
      loop = retrying_thread(42, "test_thread_assistant")
      turn = start_turn(loop, "m1", "I have chest pain.")

      claude_turn(
        [
          {:thinking, "This is an emergency."},
          {:tool_use, "toolu_1", "flag_emergency", %{"reason" => "chest pain"}}
        ],
        []
      )

      # The advice is cut off by the overloaded provider.
      claude_turn([{:thinking, "Advise."}, {:text, "Call 911"}, {:error, "overloaded_error"}], [])
      assert :ok = perform_job(Worker, %{"run_id" => turn.id})
      assert_received {:flagged, "chest pain"}

      turn_id = turn.id

      assert_received {:run_finished, %AgentRun{id: ^turn_id},
                       %Result.Failed{error: %Error{code: :overloaded}, effects?: true} = failed}

      # The flag is kept; the cut-off advice is not.
      assert [
               %AssistantMessage{content: [_, %Content.ToolUse{name: "flag_emergency"}]},
               %ToolResultMessage{},
               %AssistantMessage{content: []}
             ] = failed.messages

      retry = retry!(loop, "m1", turn)
      claude_turn([{:thinking, "Advise now."}, {:text, "Call 911 now. Staff are paged."}], [])
      assert :ok = perform_job(Worker, %{"run_id" => retry.id})
      refute_received {:flagged, _again}

      retry_id = retry.id

      assert_received {:run_finished, %AgentRun{id: ^retry_id},
                       %Result.Completed{output: "Call 911 now. Staff are paged."} = completed}

      assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})
      history = host_history("I have chest pain.", [failed, completed])
      assert [%Content.ToolUse{name: "flag_emergency"}] = tool_uses(history)
      next_turn!(loop, history)
    end

    test "a lookup, then a provider 500: no effects, and the retry still continues; the " <>
           "host's history holds each step once" do
      loop = retrying_thread(43, "test_thread_assistant")
      turn = start_turn(loop, "m1", "Where is my order?")

      claude_turn([{:thinking, "Look it up."}, {:tool_use, "toolu_1", "look_up", %{}}], [])
      claude_turn([], api_errors: [500])
      assert :ok = perform_job(Worker, %{"run_id" => turn.id})

      turn_id = turn.id

      assert_received {:run_finished, %AgentRun{id: ^turn_id},
                       %Result.Failed{effects?: false, messages: [_, _, _]} = failed}

      retry = retry!(loop, "m1", turn)
      claude_turn_seen([{:thinking, "Found it."}, {:text, "It shipped."}])
      assert :ok = perform_job(Worker, %{"run_id" => retry.id})

      # The retry read the lookup, and did not look it up again.
      assert_received {:request, [_message, _lookup, %ToolResultMessage{}, _closed]}

      retry_id = retry.id
      assert_received {:run_finished, %AgentRun{id: ^retry_id}, %Result.Completed{} = completed}
      assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})

      # Each attempt's messages, stored in order: the lookup once, its
      # result once, and the answer.
      history = host_history("Where is my order?", [failed, completed])
      assert [_lookup] = tool_uses(history)

      assert [_result] =
               for(%ToolResultMessage{} = m <- Enum.map(history, &Message.from_map/1), do: m)

      next_turn!(loop, history)
    end

    test "a loop's child under a re-armed tag starts fresh unless it says \"continue\", " <>
           "and a retry continues only its own work" do
      {:ok, loop} = Runs.start_loop(Rearm, %{}, subject: {"conversation", 45})

      # Work A sends, then the provider fails it; its retry reads the send.
      work_a = rearm!(loop, child("Send the reply."))
      claude_turn([{:tool_use, "toolu_1", "send_email", %{"body" => "Hi."}}], [])
      claude_turn([], api_errors: [500])
      assert :ok = perform_job(Worker, %{"run_id" => work_a.id})
      assert_received {:sent, "Hi."}
      assert %AgentRun{status: "failed", result: %{"messages" => [_, _, _]}} = Runs.get(work_a.id)
      assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})

      retry_a = rearm!(loop, child("Send the reply.", continue: true))
      claude_turn_seen([{:text, "Sent before."}])
      assert :ok = perform_job(Worker, %{"run_id" => retry_a.id})
      refute_received {:sent, _again}

      assert_received {:request,
                       [
                         %UserMessage{content: "Send the reply."},
                         %AssistantMessage{content: [%Content.ToolUse{id: "toolu_1"}]},
                         %ToolResultMessage{},
                         %AssistantMessage{content: []}
                       ]}

      assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})

      # New work under the same tag reads none of it.
      work_b = rearm!(loop, child("Find order 7."))
      claude_turn_seen([{:tool_use, "toolu_2", "look_up", %{}}])
      claude_turn([], api_errors: [500])
      assert :ok = perform_job(Worker, %{"run_id" => work_b.id})
      assert_received {:request, [%UserMessage{content: "Find order 7."}]}
      assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})

      # B's retry continues B alone: its lookup, never A's send.
      retry_b = rearm!(loop, child("Find order 7.", continue: true))
      claude_turn_seen([{:text, "It shipped."}])
      assert :ok = perform_job(Worker, %{"run_id" => retry_b.id})

      assert_received {:request,
                       [
                         %UserMessage{content: "Find order 7."},
                         %AssistantMessage{content: [%Content.ToolUse{id: "toolu_2"}]},
                         %ToolResultMessage{},
                         %AssistantMessage{content: []}
                       ]}
    end

    test "a send whose row an older version ended keeps no steps: the retry fails " <>
           ":continuation_unavailable, sends nothing, and the thread moves on" do
      loop = retrying_thread(45, "test_thread_assistant")
      turn = start_turn(loop, "m1", "Where is my order?")

      claude_turn(
        [{:thinking, "Reply."}, {:tool_use, "toolu_1", "send_email", %{"body" => "Shipped."}}],
        []
      )

      claude_turn([], api_errors: [500])
      assert :ok = perform_job(Worker, %{"run_id" => turn.id})
      assert_received {:sent, "Shipped."}

      # An old node ended it, mid-deploy: it stores no kept steps.
      TestRepo.update_all(from(r in AgentRun, where: r.id == ^turn.id), set: [result: nil])

      # No model call: continuing without the send would send it again.
      retry = retry!(loop, "m1", turn)
      assert :ok = perform_job(Worker, %{"run_id" => retry.id})
      refute_received {:sent, _again}
      retry_id = retry.id

      assert_received {:run_finished, %AgentRun{id: ^retry_id, status: "failed"},
                       %Result.Failed{
                         error: %Error{code: :continuation_unavailable, retryable?: false},
                         input_message: %UserMessage{content: "Where is my order?"},
                         messages: []
                       }}

      assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})
      assert state(loop)["turn"] == nil
      assert Runs.turns(loop.id) |> Enum.map(& &1.status) == ["failed", "failed"]
    end

    test "a retry the deploy drains continues again from its checkpoint, and its result " <>
           "still holds only its own steps" do
      loop = retrying_thread(44, "test_thread_assistant")
      turn = start_turn(loop, "m1", "Where is my order?")

      claude_turn(
        [{:thinking, "Reply."}, {:tool_use, "toolu_1", "send_email", %{"body" => "Shipped."}}],
        []
      )

      claude_turn([], api_errors: [500])
      assert :ok = perform_job(Worker, %{"run_id" => turn.id})
      assert_received {:sent, "Shipped."}
      assert_received {:run_finished, %AgentRun{}, %Result.Failed{} = failed}

      # The retry looks the order up, then the deploy drains it as the
      # model answers.
      retry = retry!(loop, "m1", turn)
      claude_turn([{:thinking, "Check."}, {:tool_use, "toolu_2", "look_up", %{}}], [])

      expect(Clementine.LLM.MockClient, :stream, fn _model, _system, _messages, _tools, _opts ->
        [{:text_delta, "It sh"}, {:signal, {:clementine, :drain}}]
      end)

      assert :ok = perform_job(Worker, %{"run_id" => retry.id})
      assert %AgentRun{status: "queued", suspension: %{}} = Runs.get(retry.id)

      # A live node continues it from the checkpoint.
      claude_turn([{:thinking, "Done."}, {:text, "It shipped, and I emailed you."}], [])
      assert :ok = perform_job(Worker, %{"run_id" => retry.id})
      refute_received {:sent, _again}

      retry_id = retry.id
      assert_received {:run_finished, %AgentRun{id: ^retry_id}, %Result.Completed{} = completed}

      assert [
               %AssistantMessage{content: [_, %Content.ToolUse{id: "toolu_2"}]},
               %ToolResultMessage{},
               %AssistantMessage{}
             ] = completed.messages

      assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})
      history = host_history("Where is my order?", [failed, completed])
      assert ["send_email", "look_up"] = Enum.map(tool_uses(history), & &1.name)
      next_turn!(loop, history)
    end
  end

  describe "a stopped turn no execution holds" do
    @describetag runtime: false

    setup do
      start_supervised!(
        {Clementine,
         repo: TestRepo,
         agents: [Mailer, Assistant, Operator, Thread],
         host: Clementine.RunsCase.Host}
      )

      :ok
    end

    test "a stop drops a turn waiting on its retry: no retry starts, and the thread is " <>
           "idle; the waiting list never shows the stop" do
      loop = retrying_thread(56, "test_thread_assistant")
      turn = start_turn(loop, "m1", "Where is my order?")
      claude_turn([], api_errors: [500])
      assert :ok = perform_job(Worker, %{"run_id" => turn.id})
      assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})
      assert state(loop)["turn"]["phase"] == "retry_wait"

      # Nothing runs to cancel.
      assert {:error, :no_child} = Runs.child(loop.id, {:turn, "m1"})
      assert {:ok, :appended} = Runs.send(loop.id, %{"stop" => "m1"})
      assert {:ok, []} = Thread.waiting(loop.id)
      assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})
      assert state(loop)["turn"] == nil

      # The retry's timer was cancelled, and a late fire starts nothing.
      assert [] = all_enqueued(worker: TimerWorker, args: %{"run_id" => loop.id})
      assert Runs.turns(loop.id) |> Enum.map(&{&1.tag_id, &1.status}) == [{"m1", "failed"}]
    end

    test "a drained turn cancelled while it waits for a node keeps the send: the host stores " <>
           "it, and the next turn replays it" do
      loop = retrying_thread(51)
      turn = start_turn(loop, "m1", "Reply to the customer.")

      claude_turn(
        [{:thinking, "Reply."}, {:tool_use, "toolu_1", "echo", %{"message" => "Shipped."}}],
        []
      )

      expect(Clementine.LLM.MockClient, :stream, fn _model, _system, _messages, _tools, _opts ->
        [{:text_delta, "I re"}, {:signal, {:clementine, :drain}}]
      end)

      assert :ok = perform_job(Worker, %{"run_id" => turn.id})
      assert %AgentRun{status: "queued", effects: true, suspension: %{}} = Runs.get(turn.id)

      # The user stops it before a node picks it up.
      assert {:ok, :finished} = Runs.cancel(turn.id)
      turn_id = turn.id

      assert_received {:run_finished, %AgentRun{id: ^turn_id, status: "cancelled"},
                       %Result.Cancelled{} = cancelled}

      assert %UserMessage{content: "Reply to the customer."} = cancelled.input_message

      assert [
               %AssistantMessage{content: [%Content.Thinking{}, %Content.ToolUse{id: "toolu_1"}]},
               %ToolResultMessage{content: [%Content.ToolResult{content: "Echo: Shipped."}]},
               %AssistantMessage{content: []}
             ] = cancelled.messages

      assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})
      next_turn!(loop, host_history("Reply to the customer.", [cancelled]))
    end

    test "a drained retry cancelled while it waits hands over only its own steps" do
      loop = retrying_thread(52, "test_thread_assistant")
      turn = start_turn(loop, "m1", "Where is my order?")

      claude_turn(
        [{:thinking, "Reply."}, {:tool_use, "toolu_1", "send_email", %{"body" => "Shipped."}}],
        []
      )

      claude_turn([], api_errors: [500])
      assert :ok = perform_job(Worker, %{"run_id" => turn.id})
      assert_received {:run_finished, %AgentRun{}, %Result.Failed{} = failed}

      retry = retry!(loop, "m1", turn)
      claude_turn([{:thinking, "Check."}, {:tool_use, "toolu_2", "look_up", %{}}], [])

      expect(Clementine.LLM.MockClient, :stream, fn _model, _system, _messages, _tools, _opts ->
        [{:text_delta, "It sh"}, {:signal, {:clementine, :drain}}]
      end)

      assert :ok = perform_job(Worker, %{"run_id" => retry.id})
      assert %AgentRun{status: "queued", suspension: %{}} = Runs.get(retry.id)

      assert {:ok, :finished} = Runs.cancel(retry.id)
      retry_id = retry.id
      assert_received {:run_finished, %AgentRun{id: ^retry_id}, %Result.Cancelled{} = cancelled}

      # The send is the failed attempt's, which the host stored already.
      assert [
               %AssistantMessage{content: [_, %Content.ToolUse{id: "toolu_2"}]},
               %ToolResultMessage{},
               %AssistantMessage{content: []}
             ] = cancelled.messages

      assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})
      history = host_history("Where is my order?", [failed, cancelled])
      assert ["send_email", "look_up"] = Enum.map(tool_uses(history), & &1.name)
      next_turn!(loop, history)
    end

    test "a drain during the send lets it finish: the turn continues, with one send, and " <>
           "answers" do
      loop = retrying_thread(53, "test_thread_operator")
      turn = start_turn(loop, "m1", "Reply to the customer.")

      claude_turn(
        [
          {:thinking, "Reply."},
          {:tool_use, "toolu_1", "draining_send", %{"body" => "Shipped."}}
        ],
        []
      )

      assert :ok = perform_job(Worker, %{"run_id" => turn.id})
      assert_received {:sent, "Shipped."}

      # Not an end: the send finished inside the drain's grace, so the
      # turn is queued again, holding it.
      assert %AgentRun{status: "queued", effects: true, suspension: %{}} = Runs.get(turn.id)
      refute_received {:run_finished, %AgentRun{}, _result}

      claude_turn([{:text, "I replied."}], [])
      assert :ok = perform_job(Worker, %{"run_id" => turn.id})
      refute_received {:sent, _again}

      turn_id = turn.id

      assert_received {:run_finished, %AgentRun{id: ^turn_id},
                       %Result.Completed{output: "I replied."} = completed}

      assert [
               %AssistantMessage{content: [_, %Content.ToolUse{id: "toolu_1"}]},
               %ToolResultMessage{content: [%Content.ToolResult{content: "sent"}]},
               %AssistantMessage{}
             ] = completed.messages

      assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})
      next_turn!(loop, host_history("Reply to the customer.", [completed]))
    end

    test "a send before an approval park survives a cancel of the parked turn, and the wait " <>
           "ceiling" do
      for {conversation, stop} <- [{54, :cancel}, {55, :ceiling}] do
        loop = retrying_thread(conversation, "test_thread_operator")
        turn = start_turn(loop, "m1", "Reply, then deploy.")

        claude_turn(
          [
            {:thinking, "Both."},
            {:tool_use, "toolu_1", "send_email", %{"body" => "Shipped."}},
            {:tool_use, "toolu_2", "gated_deploy", %{"env" => "prod"}}
          ],
          []
        )

        assert :ok = perform_job(Worker, %{"run_id" => turn.id})
        assert_received {:sent, "Shipped."}
        assert %AgentRun{status: "waiting"} = Runs.get(turn.id)

        case stop do
          :cancel ->
            assert {:ok, :finished} = Runs.cancel(turn.id)

          :ceiling ->
            reason = Clementine.InterruptReason.new(:suspension_expired)
            facts = Clementine.Runs.Lifecycle.fetch(turn.id, nil) |> elem(1)
            assert {:ok, _} = Protocol.interrupt(Clementine.Runs.Lifecycle, facts, reason, nil)
        end

        turn_id = turn.id
        assert_received {:run_finished, %AgentRun{id: ^turn_id}, result}

        assert [
                 %AssistantMessage{content: [_, %Content.ToolUse{}, %Content.ToolUse{}]},
                 %ToolResultMessage{
                   content: [
                     %Content.ToolResult{tool_use_id: "toolu_1", content: "sent"},
                     %Content.ToolResult{
                       tool_use_id: "toolu_2",
                       content: "Not run: the run stopped before this call started.",
                       is_error: true
                     }
                   ]
                 },
                 %AssistantMessage{content: []}
               ] = result.messages

        assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})
        next_turn!(loop, host_history("Reply, then deploy.", [result]))
      end
    end
  end

  describe "the inline step" do
    # Oban's testing mode disabled, as in production: the runtime steps
    # inline (and would sweep). With no queues configured, the jobs the
    # runtime inserts stay available, so each is this test's to perform.
    @describetag runtime: false
    @describetag oban: [testing: :disabled]

    setup do
      start_supervised!(
        {Clementine, repo: TestRepo, agents: @agents, host: Clementine.RunsCase.Host}
      )

      assert Config.fetch!().inline_steps
      :ok
    end

    test "send/3 steps the loop at once; the backstop job then discards on the lost claim" do
      loop = parked_thread(5)

      assert {:ok, :appended} = Runs.send(loop.id, %{"prompt" => "one", "id" => "m1"})

      # The task claimed, drained, and committed the turn's start; send/3
      # had already returned.
      assert {:ok, %AgentRun{status: "queued"} = first} = await_child(loop, {:turn, "m1"})
      assert first.parent_id == loop.id
      assert await_settled(loop) == "waiting"

      # The host heard the task's claim (the first :claimed in the mailbox
      # is the init step's, performed by hand above).
      loop_id = loop.id

      assert_received {:run_transition,
                       %AgentRun{id: ^loop_id, kind: "loop", executor_id: "inline:" <> _},
                       :claimed, false}

      # The wake enqueued the step job as the backstop; its claim finds a
      # parked loop and the job cancels itself.
      assert %Oban.Job{} = job = newest_step_job(loop)

      assert {:cancel, reason} =
               perform(job)

      assert reason =~ "not_claimable"
      assert {:ok, %AgentRun{id: id}} = Runs.child(loop.id, {:turn, "m1"})
      assert id == first.id
    end

    test "inside the caller's transaction nothing steps inline; the job steps the loop at the commit" do
      loop = parked_thread(6)

      {:ok, {:ok, :appended}} =
        TestRepo.transaction(fn ->
          {:ok, :appended} = result = Runs.send(loop.id, %{"prompt" => "one", "id" => "m1"})
          assert Task.Supervisor.children(StepSupervisor) == []
          result
        end)

      # Committed: the input and the step job, and no claim from a task.
      assert Task.Supervisor.children(StepSupervisor) == []
      Process.sleep(100)
      assert %AgentRun{status: "queued", executor_id: nil} = Runs.get(loop.id)
      assert {:error, :no_child} = Runs.child(loop.id, {:turn, "m1"})
      assert [%{input: %{kind: :message}}] = Runs.pending(loop.id)
      refute_received {:run_transition, %AgentRun{id: _}, :resumed, _}

      # The job is what steps it.
      assert :ok = perform(newest_step_job(loop))
      assert {:ok, %AgentRun{status: "queued"}} = Runs.child(loop.id, {:turn, "m1"})
      assert %AgentRun{status: "waiting"} = Runs.get(loop.id)
    end

    test "a task that dies mid-step leaves the loop running under a stale claim, which the loop sweep requeues" do
      {:ok, loop} = Runs.start_loop(Blocking, %{}, subject: {"blocking", 7})
      assert :ok = perform(newest_step_job(loop))
      assert %AgentRun{status: "waiting"} = Runs.get(loop.id)

      {:ok, :appended} = Runs.send(loop.id, %{"id" => "b1", "block" => true})
      assert_receive {:blocking, task}, 2_000
      assert [^task] = Task.Supervisor.children(StepSupervisor)
      assert %AgentRun{status: "running"} = Runs.get(loop.id)

      # The node dies under the step: the claim goes stale.
      ref = Process.monitor(task)
      Process.exit(task, :kill)
      assert_receive {:DOWN, ^ref, :process, ^task, :killed}
      assert %AgentRun{status: "running"} = Runs.get(loop.id)
      assert [%{input: %{kind: :message}}] = Runs.pending(loop.id)

      long_ago = DateTime.add(DateTime.utc_now(), -2, :hour)

      TestRepo.update_all(from(r in AgentRun, where: r.id == ^loop.id),
        set: [heartbeat_at: long_ago]
      )

      assert %{requeue: 1} = Reaper.loop_sweep()
      assert %AgentRun{status: "queued"} = Runs.get(loop.id)

      # The replayed step drains the same input: this time it is let go.
      send(self(), :go)
      assert :ok = perform(newest_step_job(loop))
      assert %AgentRun{status: "waiting"} = Runs.get(loop.id)
      assert Runs.pending(loop.id) == []
      assert state(loop, [])["log"] == ["message:b1"]
    end
  end

  ## Helpers

  # A thread started and parked by hand: with no Oban queues running, the
  # first step's job is this test's to perform.
  defp parked_thread(n) do
    {:ok, loop} = Runs.start_loop(Thread, %{"agent" => "test_chat"}, subject: {"conversation", n})
    assert :ok = perform(newest_step_job(loop))
    assert %AgentRun{status: "waiting"} = Runs.get(loop.id)
    loop
  end

  defp await_child(loop, tag, tries \\ 100) do
    case Runs.child(loop.id, tag) do
      {:ok, child} ->
        {:ok, child}

      {:error, :no_child} when tries > 0 ->
        Process.sleep(20)
        await_child(loop, tag, tries - 1)

      error ->
        error
    end
  end

  # The inline task's status after it has returned: no child of the step
  # supervisor left, and the loop out of :running.
  defp await_settled(loop, tries \\ 100) do
    case {Task.Supervisor.children(StepSupervisor), Runs.get(loop.id).status} do
      {[], status} when status != "running" ->
        status

      _busy when tries > 0 ->
        Process.sleep(20)
        await_settled(loop, tries - 1)

      {_tasks, status} ->
        status
    end
  end

  defp newest_step_job(%AgentRun{id: id}) do
    TestRepo.one!(
      from(j in Oban.Job,
        where: j.worker == "Clementine.Runs.StepWorker",
        where: fragment("?->>'run_id' = ?", j.args, ^id),
        order_by: [desc: j.id],
        limit: 1
      )
    )
  end

  # A job read back from the table, performed as Oban would: attempted
  # now, on its first attempt.
  defp perform(%Oban.Job{} = job) do
    Oban.Testing.perform_job(%{job | attempt: 1, attempted_at: DateTime.utc_now()},
      repo: TestRepo
    )
  end

  # An email thread under the default policy: a failed turn is retried,
  # when a retry may be.
  defp retrying_thread(conversation, agent \\ "test_thread_mailer") do
    {:ok, loop} =
      Runs.start_loop(Thread, %{"agent" => agent}, subject: {"conversation", conversation})

    loop
  end

  # The thread hears the failed turn, waits out the delay, and starts its
  # retry under the same tag: a new row, queued.
  defp retry!(loop, id, first) do
    assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})
    assert state(loop)["turn"]["phase"] == "retry_wait"

    [timer] = all_enqueued(worker: TimerWorker, args: %{"run_id" => loop.id})
    assert :ok = perform(timer)
    assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})

    assert {:ok, %AgentRun{status: "queued"} = retry} = Runs.child(loop.id, {:turn, id})
    assert retry.id != first.id
    retry
  end

  defp child(prompt, opts \\ []) do
    child = %{"agent" => "test_thread_assistant", "prompt" => prompt}
    if opts[:continue], do: Map.put(child, "continue", true), else: child
  end

  # Has the Rearm loop run `child` under {:job, "1"}: its row, queued.
  defp rearm!(loop, child) do
    {:ok, :appended} = Runs.send(loop.id, %{"tag" => "1", "child" => child})
    assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})
    {:ok, %AgentRun{status: "queued"} = run} = Runs.child(loop.id, {:job, "1"})
    run
  end

  # The thread as a host stores it: the user's message, then each run's
  # messages in the order the runs ended, through JSON.
  defp host_history(prompt, results) do
    Enum.map([UserMessage.new(prompt) | Enum.flat_map(results, & &1.messages)], &stored/1)
  end

  defp tool_uses(history) do
    for %AssistantMessage{} = message <- Enum.map(history, &Message.from_map/1),
        %Content.ToolUse{} = use <- message.content,
        do: use
  end

  # The next message's turn replays the stored thread under the strict
  # fake, and answers.
  defp next_turn!(loop, history) do
    second = start_turn(loop, "m2", "Thanks.", %{"history" => history})
    claude_turn([{:text, "You're welcome."}], [])
    assert :ok = perform_job(Worker, %{"run_id" => second.id})
    assert %AgentRun{status: "completed"} = Runs.get(second.id)
  end

  # A Delegator turn that asks Sender, whose run sends and answers: the
  # turn, resumed and queued again.
  defp delegated_send!(loop) do
    turn = start_turn(loop, "m1", "Have the reply sent.")
    ask = %{"agent" => "test_thread_sender", "prompt" => "Send: your order shipped."}
    claude_turn([{:tool_use, "toolu_1", "delegate", ask}], [])
    assert :ok = perform_job(Worker, %{"run_id" => turn.id})
    assert %AgentRun{status: "waiting", effects: false} = Runs.get(turn.id)
    [sender] = Runs.list(parent: turn.id)

    claude_turn([{:tool_use, "toolu_2", "echo", %{"message" => "Your order shipped."}}], [])
    claude_turn([{:text, "Sent."}], [])
    assert :ok = perform_job(Worker, %{"run_id" => sender.id})
    assert %AgentRun{status: "completed", effects: true} = Runs.get(sender.id)

    # The child's end raised the turn's fence, as it resumed it.
    assert %AgentRun{status: "queued", effects: true} = Runs.get(turn.id)
    turn
  end

  # The turn's node claims it, maybe raises its fence, and dies: its
  # heartbeat goes stale, and the reaper's sweep interrupts it.
  defp reap!(turn, effects?: effects?) do
    {:ok, lease} = Protocol.claim(Clementine.Runs.Lifecycle, turn.id, executor: "dead")
    if effects?, do: :ok = Protocol.mark_effects(lease)
    long_ago = DateTime.add(DateTime.utc_now(), -2, :hour)

    TestRepo.update_all(from(r in AgentRun, where: r.id == ^turn.id),
      set: [heartbeat_at: long_ago]
    )

    assert %{interrupted: 1} = Reaper.sweep()
  end

  # Sends a message and steps the thread: its turn, queued.
  defp start_turn(loop, id, prompt, metadata \\ %{}) do
    message = %{"prompt" => prompt, "id" => id, "metadata" => metadata}
    {:ok, :appended} = Runs.send(loop.id, message)
    assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})
    {:ok, %AgentRun{} = turn} = Runs.child(loop.id, {:turn, id})
    turn
  end

  defp claude_turn(script, fake_opts) do
    expect(Clementine.LLM.MockClient, :stream, fn model, system, messages, tools, opts ->
      Fake.stream(model, system, messages, tools, opts, script, fake_opts)
    end)
  end

  # claude_turn/2, telling the test the request's messages.
  defp claude_turn_seen(script) do
    test = self()

    expect(Clementine.LLM.MockClient, :stream, fn model, system, messages, tools, opts ->
      send(test, {:request, messages})
      Fake.stream(model, system, messages, tools, opts, script, [])
    end)
  end

  # A message as a host's jsonb column gives it back.
  defp stored(message), do: message |> Message.to_map() |> Jason.encode!() |> Jason.decode!()

  # The thread's committed state.
  defp state(%AgentRun{id: id}, vocabulary \\ Thread.__loop__(:vocabulary)) do
    %AgentRun{envelope: %{"state" => stored}} = Runs.get(id)
    Codec.decode(stored, vocabulary: vocabulary)
  end

  # A model turn that streams `words` words, one every `every` ms, from a
  # request process of its own; the test hears {:model_answering, pid}.
  defp long_answer(words: words, every: every) do
    test = self()

    Mox.expect(Clementine.LLM.MockClient, :stream, fn _model, _system, _messages, _tools, _opts ->
      ProviderStream.new(Passthrough, fn parent, ref ->
        send(test, {:model_answering, self()})

        for n <- 1..words do
          send(parent, {ref, {:data, {:text_delta, "word#{n} "}}})
          Process.sleep(every)
        end

        usage = %{"input_tokens" => 10, "output_tokens" => words}
        send(parent, {ref, {:data, {:message_delta, %{"stop_reason" => "end_turn"}, usage}}})
        send(parent, {ref, :done})
      end)
    end)
  end
end
