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

    test "a refused turn with no effects is not retried: the same request is refused again" do
      loop = retrying_thread(22)
      turn = start_turn(loop, "m1", "Something it will not do.")

      claude_turn([{:text, "I can't"}], stop_reason: "refusal")
      assert :ok = perform_job(Worker, %{"run_id" => turn.id})

      turn_id = turn.id

      assert_received {:run_finished, %AgentRun{id: ^turn_id},
                       %Result.Failed{
                         error: %Error{code: :refused},
                         effects?: false,
                         messages: []
                       }}

      assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})
      assert state(loop)["turn"] == nil
      refute_enqueued(worker: TimerWorker)
    end

    test "a retryable failure with no effects is still retried, under the same tag, after the delay" do
      loop = retrying_thread(23)
      turn = start_turn(loop, "m1", "Reply to the customer.")

      claude_turn([{:error, "overloaded_error"}], [])
      assert :ok = perform_job(Worker, %{"run_id" => turn.id})
      assert %AgentRun{status: "failed", effects: false} = Runs.get(turn.id)

      assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})
      assert state(loop)["turn"]["phase"] == "retry_wait"

      [timer] = all_enqueued(worker: TimerWorker, args: %{"run_id" => loop.id})
      assert :ok = perform(timer)
      assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})

      assert {:ok, %AgentRun{status: "queued"} = retry} = Runs.child(loop.id, {:turn, "m1"})
      assert retry.id != turn.id

      claude_turn([{:text, "Replied."}], [])
      assert :ok = perform_job(Worker, %{"run_id" => retry.id})
      assert %AgentRun{status: "completed"} = Runs.get(retry.id)
    end

    test "a turn whose delegate sent the reply is not retried when it then fails: the " <>
           "child's effects are the turn's" do
      loop = retrying_thread(24, "test_thread_delegator")
      turn = delegated_send!(loop)

      # The resumed turn's provider is overloaded: retryable, but the
      # turn's delegate already sent.
      claude_turn([{:error, "overloaded_error"}], [])
      assert :ok = perform_job(Worker, %{"run_id" => turn.id})

      turn_id = turn.id

      assert_received {:run_finished, %AgentRun{id: ^turn_id},
                       %Result.Failed{error: %Error{code: :overloaded}, effects?: true}}

      assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})
      assert state(loop)["turn"] == nil
      refute_enqueued(worker: TimerWorker)
      assert [%AgentRun{agent_key: "test_thread_sender"}] = Runs.list(parent: turn.id)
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

      # The thread hears the cancel, never the transcript, and moves on.
      assert [%{input: %{kind: :completed, result: %Result.Cancelled{messages: []}}}] =
               Runs.pending(loop.id)

      assert :ok = perform_job(StepWorker, %{"run_id" => loop.id})
      assert state(loop)["turn"] == nil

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

  # An email thread: a failed turn is retried, when a retry may be.
  defp retrying_thread(conversation, agent \\ "test_thread_mailer") do
    {:ok, loop} =
      Runs.start_loop(Thread, %{"agent" => agent, "on_failure" => "retry"},
        subject: {"conversation", conversation}
      )

    loop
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
