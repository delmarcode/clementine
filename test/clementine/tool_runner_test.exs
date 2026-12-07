defmodule Clementine.ToolRunnerTest do
  use ExUnit.Case, async: true

  alias Clementine.LLM.Message.Content
  alias Clementine.ToolResult
  alias Clementine.ToolRunner

  # Import test tools
  alias Clementine.Test.Tools.{
    Echo,
    Add,
    Crash,
    Slow,
    Fail,
    TrackedSlow,
    InspectObject,
    InspectDeclaredObject
  }

  @tools [Echo, Add, Crash, Slow, Fail, TrackedSlow, InspectObject, InspectDeclaredObject]

  defmodule Answer do
    @moduledoc false
    # A call that answers in the instant a signal lands: it suspends the
    # batch's caller, sends it the signal (or sleeps past its timeout),
    # and answers; the caller resumes once the call has exited, with the
    # signal ahead of the reply in its mailbox.
    def as_signal_lands(args, %{runner: runner}) do
      :erlang.suspend_process(runner)

      case args.signal do
        "drain" -> send(runner, {:clementine, :drain})
        "cancel" -> send(runner, {:clementine, :cancel, :late})
        "none" -> :ok
      end

      if ms = args[:sleep_ms], do: Process.sleep(ms)
      call = self()

      spawn(fn ->
        ref = Process.monitor(call)

        receive do
          {:DOWN, ^ref, :process, _pid, _reason} -> :erlang.resume_process(runner)
        end
      end)

      {:ok, "answered"}
    end
  end

  defmodule SafeAnswer do
    @moduledoc false
    use Clementine.Tool,
      name: "safe_answer",
      description: "Answers as a signal lands",
      retry: :safe,
      parameters: [signal: [type: :string, required: true], sleep_ms: [type: :integer]]

    @impl true
    def run(args, context), do: Answer.as_signal_lands(args, context)
  end

  defmodule UnsafeAnswer do
    @moduledoc false
    use Clementine.Tool,
      name: "unsafe_answer",
      description: "Answers as a signal lands, with an effect",
      retry: :unsafe,
      parameters: [signal: [type: :string, required: true], sleep_ms: [type: :integer]]

    @impl true
    def run(args, context), do: Answer.as_signal_lands(args, context)
  end

  setup do
    # The TaskSupervisor is started by the application
    :ok
  end

  describe "execute_single/3" do
    test "executes a successful tool" do
      call = %{name: "echo", input: %{"message" => "hello"}}

      result = ToolRunner.execute_single(@tools, call, %{})

      assert {:ok, %ToolResult{content: "Echo: hello", is_error: false}} = result
    end

    test "executes a tool with numeric args" do
      call = %{name: "add", input: %{"a" => 5, "b" => 3}}

      result = ToolRunner.execute_single(@tools, call, %{})

      assert {:ok, %ToolResult{content: "8", is_error: false}} = result
    end

    test "returns error for unknown tool" do
      call = %{name: "unknown_tool", input: %{}}

      result = ToolRunner.execute_single(@tools, call, %{})

      assert {:error, "Unknown tool: unknown_tool"} = result
    end

    test "handles tool that returns error" do
      call = %{name: "fail", input: %{"reason" => "something broke"}}

      result = ToolRunner.execute_single(@tools, call, %{})

      assert {:error, "something broke"} = result
    end

    test "handles tool crash" do
      call = %{name: "crash", input: %{}}

      result = ToolRunner.execute_single(@tools, call, %{})

      assert {:error, message} = result
      assert message =~ "crashed" or message =~ "failed"
    end

    test "drops unknown keys from input instead of creating atoms" do
      # Keys not in the tool's parameter schema should be silently dropped,
      # not converted to atoms (which would be a DoS vector).
      random_key = "unknown_key_#{System.unique_integer([:positive])}"
      call = %{name: "echo", input: %{"message" => "hello", random_key => "injected"}}

      # The tool should still execute successfully with the known key
      assert {:ok, %ToolResult{content: "Echo: hello", is_error: false}} =
               ToolRunner.execute_single(@tools, call, %{})

      # Verify the random key was NOT turned into an atom
      refute String.to_existing_atom(random_key)
    rescue
      ArgumentError ->
        # Expected: the atom does not exist, confirming it was never created
        :ok
    end
  end

  describe "execute_single/3 input validation" do
    test "wrong type argument returns validation error" do
      call = %{name: "echo", input: %{"message" => 123}}

      assert {:error, message} = ToolRunner.execute_single(@tools, call, %{})
      assert message =~ "Invalid arguments"
      assert message =~ "expected message to be a string, got: integer"
    end

    test "invalid non-string tool content becomes an invocation error" do
      defmodule NonStringResult do
        use Clementine.Tool,
          name: "non_string_result",
          description: "Returns an invalid success shape",
          parameters: []

        @impl true
        def run(_args, _context), do: {:ok, %{content: "not valid"}}
      end

      call = %{name: "non_string_result", input: %{}}

      assert {:error, message} = ToolRunner.execute_single([NonStringResult], call, %{})
      assert message =~ "Invalid tool result"
      assert message =~ "content to be a string"
    end

    test "validation error formatted as is_error tool result" do
      results = [
        {"call_1", {:error, "Invalid arguments: expected message to be a string, got: integer"}}
      ]

      formatted = ToolRunner.format_results(results)

      assert [
               %Content.ToolResult{
                 tool_use_id: "call_1",
                 content:
                   "Error: Invalid arguments: expected message to be a string, got: integer",
                 is_error: true
               }
             ] = formatted
    end
  end

  describe "execute_single/3 object passthrough" do
    test "object without properties preserves string-keyed data" do
      call = %{name: "inspect_object", input: %{"data" => %{"foo" => "bar"}}}

      assert {:ok, %ToolResult{content: "string_keys", is_error: false}} =
               ToolRunner.execute_single(@tools, call, %{})
    end

    test "object with empty properties preserves string-keyed data" do
      defmodule EmptyPropsObject do
        use Clementine.Tool,
          name: "empty_props_object",
          description: "Object with properties: []",
          parameters: [
            data: [type: :object, required: true, properties: []]
          ]

        @impl true
        def run(%{data: data}, _context) when is_map(data) do
          cond do
            data == %{} -> {:ok, "empty"}
            Enum.all?(data, fn {k, _} -> is_binary(k) end) -> {:ok, "string_keys"}
            Enum.all?(data, fn {k, _} -> is_atom(k) end) -> {:ok, "atom_keys"}
            true -> {:ok, "mixed_keys"}
          end
        end
      end

      call = %{name: "empty_props_object", input: %{"data" => %{"foo" => "bar"}}}

      assert {:ok, %ToolResult{content: "string_keys", is_error: false}} =
               ToolRunner.execute_single([EmptyPropsObject], call, %{})
    end

    test "object with declared properties atomizes keys" do
      call = %{name: "inspect_declared_object", input: %{"data" => %{"host" => "localhost"}}}

      assert {:ok, %ToolResult{content: "atom_keys", is_error: false}} =
               ToolRunner.execute_single(@tools, call, %{})
    end
  end

  describe "execute/4" do
    test "executes multiple tools in parallel" do
      calls = [
        %{id: "call_1", name: "echo", input: %{"message" => "first"}},
        %{id: "call_2", name: "echo", input: %{"message" => "second"}}
      ]

      results = ToolRunner.execute(@tools, calls, %{})

      assert length(results) == 2

      result_map = Map.new(results)
      assert {:ok, %ToolResult{content: "Echo: first", is_error: false}} = result_map["call_1"]
      assert {:ok, %ToolResult{content: "Echo: second", is_error: false}} = result_map["call_2"]
    end

    test "handles timeout" do
      calls = [
        %{id: "call_1", name: "slow", input: %{"delay_ms" => 5000}}
      ]

      results = ToolRunner.execute(@tools, calls, %{}, timeout: 100)

      assert [{"call_1", {:error, message}}] = results
      assert message =~ "timed out"
    end

    test "timeout telemetry duration is emitted in native units" do
      handler_id = "tool-timeout-test-#{System.unique_integer([:positive])}"
      parent = self()

      :telemetry.attach(
        handler_id,
        [:clementine, :tool, :exception],
        fn _event, measurements, metadata, _config ->
          send(parent, {:tool_exception, measurements, metadata})
        end,
        %{}
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      timeout_ms = 50

      calls = [
        %{id: "call_1", name: "slow", input: %{"delay_ms" => 5000}}
      ]

      _ = ToolRunner.execute(@tools, calls, %{}, timeout: timeout_ms)

      expected_duration = System.convert_time_unit(timeout_ms, :millisecond, :native)

      assert_receive {:tool_exception, %{duration: ^expected_duration},
                      %{tool_call_id: "call_1", reason: :timeout}}
    end

    test "isolates tool crashes" do
      calls = [
        %{id: "call_1", name: "crash", input: %{}},
        %{id: "call_2", name: "echo", input: %{"message" => "hello"}}
      ]

      results = ToolRunner.execute(@tools, calls, %{})

      result_map = Map.new(results)

      # Crash tool should return error
      assert {:error, _} = result_map["call_1"]

      # Echo tool should succeed despite the crash
      assert {:ok, %ToolResult{content: "Echo: hello", is_error: false}} = result_map["call_2"]
    end

    test "preserves order of results" do
      calls = [
        %{id: "call_1", name: "echo", input: %{"message" => "1"}},
        %{id: "call_2", name: "echo", input: %{"message" => "2"}},
        %{id: "call_3", name: "echo", input: %{"message" => "3"}}
      ]

      results = ToolRunner.execute(@tools, calls, %{})
      ids = Enum.map(results, fn {id, _} -> id end)

      assert ids == ["call_1", "call_2", "call_3"]
    end

    test "max_concurrency: 1 serialises execution" do
      tracker = start_supervised!({Agent, fn -> {0, 0} end})
      context = %{concurrency_tracker: tracker}

      calls = [
        %{id: "call_1", name: "tracked_slow", input: %{"delay_ms" => 50}},
        %{id: "call_2", name: "tracked_slow", input: %{"delay_ms" => 50}},
        %{id: "call_3", name: "tracked_slow", input: %{"delay_ms" => 50}}
      ]

      results = ToolRunner.execute(@tools, calls, context, max_concurrency: 1)

      assert length(results) == 3
      assert Enum.all?(results, fn {_, result} -> match?({:ok, %ToolResult{}}, result) end)

      {_, peak} = Agent.get(tracker, & &1)
      assert peak == 1
    end

    test "default (unlimited) concurrency runs in parallel" do
      tracker = start_supervised!({Agent, fn -> {0, 0} end})
      context = %{concurrency_tracker: tracker}

      calls = [
        %{id: "call_1", name: "tracked_slow", input: %{"delay_ms" => 50}},
        %{id: "call_2", name: "tracked_slow", input: %{"delay_ms" => 50}},
        %{id: "call_3", name: "tracked_slow", input: %{"delay_ms" => 50}}
      ]

      results = ToolRunner.execute(@tools, calls, context)

      assert length(results) == 3
      assert Enum.all?(results, fn {_, result} -> match?({:ok, %ToolResult{}}, result) end)

      {_, peak} = Agent.get(tracker, & &1)
      assert peak > 1
    end

    test "all results returned with max_concurrency limit" do
      calls = [
        %{id: "call_1", name: "echo", input: %{"message" => "a"}},
        %{id: "call_2", name: "echo", input: %{"message" => "b"}},
        %{id: "call_3", name: "echo", input: %{"message" => "c"}},
        %{id: "call_4", name: "echo", input: %{"message" => "d"}}
      ]

      results = ToolRunner.execute(@tools, calls, %{}, max_concurrency: 2)

      assert length(results) == 4
      result_map = Map.new(results)
      assert {:ok, %ToolResult{content: "Echo: a", is_error: false}} = result_map["call_1"]
      assert {:ok, %ToolResult{content: "Echo: b", is_error: false}} = result_map["call_2"]
      assert {:ok, %ToolResult{content: "Echo: c", is_error: false}} = result_map["call_3"]
      assert {:ok, %ToolResult{content: "Echo: d", is_error: false}} = result_map["call_4"]
    end
  end

  describe "run_batch/4" do
    alias Clementine.Test.Tools.{SafePush, UnsafeSlow}

    defp pairs(results), do: Map.new(results, fn {id, result, _ms} -> {id, result} end)

    @batch_tools @tools ++ [SafePush, UnsafeSlow]

    test "with no signal, matches execute/4: parallel, ordered, crash-isolated" do
      calls = [
        %{id: "call_1", name: "echo", input: %{"message" => "first"}},
        %{id: "call_2", name: "crash", input: %{}},
        %{id: "call_3", name: "echo", input: %{"message" => "third"}}
      ]

      assert {:ok, results} = ToolRunner.run_batch(@batch_tools, calls, %{})
      assert Enum.map(results, fn {id, _, _} -> id end) == ["call_1", "call_2", "call_3"]

      result_map = pairs(results)
      assert {:ok, %ToolResult{content: "Echo: first", is_error: false}} = result_map["call_1"]
      assert {:error, _} = result_map["call_2"]
      assert {:ok, %ToolResult{content: "Echo: third", is_error: false}} = result_map["call_3"]
    end

    test "a tool exceeding the timeout settles as a timeout error, batch unharmed" do
      calls = [
        %{id: "call_1", name: "slow", input: %{"delay_ms" => 5_000}},
        %{id: "call_2", name: "echo", input: %{"message" => "hello"}}
      ]

      assert {:ok, results} = ToolRunner.run_batch(@batch_tools, calls, %{}, timeout: 100)

      result_map = pairs(results)
      assert {:error, message} = result_map["call_1"]
      assert message =~ "timed out after 100ms"
      assert {:ok, %ToolResult{content: "Echo: hello"}} = result_map["call_2"]
    end

    test "each result carries how long its call took, from spawn to result" do
      calls = [
        %{id: "call_1", name: "slow", input: %{"delay_ms" => 60}},
        %{id: "call_2", name: "echo", input: %{"message" => "hello"}},
        %{id: "call_3", name: "slow", input: %{"delay_ms" => 5_000}}
      ]

      assert {:ok, [{"call_1", _, slow}, {"call_2", _, fast}, {"call_3", _, timed_out}]} =
               ToolRunner.run_batch(@batch_tools, calls, %{}, timeout: 200)

      assert slow >= 60 and slow < 200
      assert fast < slow
      assert timed_out >= 200
    end

    test "timeout telemetry matches execute/4's shape" do
      handler_id = "run-batch-timeout-#{System.unique_integer([:positive])}"
      parent = self()

      :telemetry.attach(
        handler_id,
        [:clementine, :tool, :exception],
        fn _event, measurements, metadata, _config ->
          send(parent, {:tool_exception, measurements, metadata})
        end,
        %{}
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      calls = [%{id: "call_1", name: "slow", input: %{"delay_ms" => 5_000}}]
      assert {:ok, _} = ToolRunner.run_batch(@batch_tools, calls, %{}, timeout: 50)

      expected_duration = System.convert_time_unit(50, :millisecond, :native)

      assert_receive {:tool_exception, %{duration: ^expected_duration},
                      %{tool_call_id: "call_1", reason: :timeout}}
    end

    test "a cancel push kills safe tools at once and lets unsafe ones run out" do
      calls = [
        %{id: "call_1", name: "safe_push", input: %{}},
        %{id: "call_2", name: "unsafe_slow", input: %{"delay_ms" => 80}}
      ]

      started = System.monotonic_time(:millisecond)

      assert {:cancelled, :mid_batch_stop, settled} =
               ToolRunner.run_batch(@batch_tools, calls, %{push_to: self(), notify: self()})

      # The unsafe tool ran to completion — its effect settled coherently,
      # and its result comes back for the record; the killed one is
      # accounted for as killed.
      assert_received {:unsafe_done, 80}
      assert [{"call_1", :killed, _killed_ms}, {"call_2", {:ok, %ToolResult{}}, ran_ms}] = settled
      assert ran_ms >= 80
      # The safe tool sleeps forever; returning at all proves the kill.
      assert System.monotonic_time(:millisecond) - started < 2_000
    end

    test "a cancel over an all-safe batch returns as soon as the kills land" do
      calls = [%{id: "call_1", name: "safe_push", input: %{}}]

      started = System.monotonic_time(:millisecond)

      assert {:cancelled, :mid_batch_stop, [{"call_1", :killed, _ms}]} =
               ToolRunner.run_batch(@batch_tools, calls, %{push_to: self()})

      assert System.monotonic_time(:millisecond) - started < 2_000
    end

    test "the first cancel reason wins when pushes stack" do
      send(self(), {:clementine, :cancel, :first})
      send(self(), {:clementine, :cancel, :second})

      calls = [%{id: "call_1", name: "echo", input: %{"message" => "hi"}}]

      assert {:cancelled, :first, [{"call_1", {:ok, %ToolResult{content: "Echo: hi"}}, _ms}]} =
               ToolRunner.run_batch(@batch_tools, calls, %{})
    end

    test "a drain kills the whole batch immediately, safe and unsafe alike" do
      runner = self()

      spawn(fn ->
        Process.sleep(30)
        send(runner, {:clementine, :drain})
      end)

      calls = [
        %{id: "call_1", name: "unsafe_slow", input: %{"delay_ms" => 5_000}},
        %{id: "call_2", name: "slow", input: %{"delay_ms" => 5_000}},
        %{id: "call_3", name: "echo", input: %{"message" => "done first"}}
      ]

      started = System.monotonic_time(:millisecond)

      # The call that finished before the drain comes back for the record,
      # and the killed ones as killed.
      assert {:drained,
              [
                {"call_1", :killed, _},
                {"call_2", :killed, _},
                {"call_3", {:ok, %ToolResult{content: "Echo: done first"}}, _}
              ]} = ToolRunner.run_batch(@batch_tools, calls, %{})

      assert System.monotonic_time(:millisecond) - started < 2_000
      refute_received {:unsafe_done, _}
    end

    test "under a grace, a drain kills safe calls at once and lets the others run out" do
      runner = self()

      spawn(fn ->
        Process.sleep(30)
        send(runner, {:clementine, :drain})
      end)

      calls = [
        %{id: "call_1", name: "unsafe_slow", input: %{"delay_ms" => 150}},
        %{id: "call_2", name: "slow", input: %{"delay_ms" => 150}},
        %{id: "call_3", name: "safe_push", input: %{}}
      ]

      # safe_push pushes a cancel too: the batch it ends with is still the
      # whole one, the unsafe call's effect settled.
      assert {:cancelled, :mid_batch_stop, settled} =
               ToolRunner.run_batch(@batch_tools, calls, %{push_to: self(), notify: self()},
                 drain_grace: 5_000
               )

      assert_received {:unsafe_done, 150}

      assert [
               {"call_1", {:ok, %ToolResult{}}, ran_ms},
               {"call_2", {:ok, %ToolResult{}}, _},
               {"call_3", :killed, _}
             ] = settled

      assert ran_ms >= 150

      calls = [
        %{id: "call_1", name: "unsafe_slow", input: %{"delay_ms" => 150}},
        %{id: "call_2", name: "safe_echo", input: %{"message" => "read"}}
      ]

      tools = @batch_tools ++ [Clementine.Test.Tools.SafeEcho]
      send(self(), {:clementine, :drain})

      assert {:drained, [{"call_1", {:ok, %ToolResult{}}, _}, {"call_2", _read_or_killed, _}]} =
               ToolRunner.run_batch(tools, calls, %{notify: self()}, drain_grace: 5_000)

      assert_received {:unsafe_done, 150}
      refute_received {_timer, :drain_grace, _ref}
    end

    test "a drain's grace that runs out kills what still runs" do
      send(self(), {:clementine, :drain})
      calls = [%{id: "call_1", name: "unsafe_slow", input: %{"delay_ms" => 5_000}}]
      started = System.monotonic_time(:millisecond)

      assert {:drained, [{"call_1", :killed, _}]} =
               ToolRunner.run_batch(@batch_tools, calls, %{notify: self()}, drain_grace: 50)

      assert System.monotonic_time(:millisecond) - started < 2_000
      refute_received {:unsafe_done, _}
    end

    test "a call that answers as a drain lands settles with its answer" do
      calls = [%{id: "call_1", name: "unsafe_answer", input: %{"signal" => "drain"}}]

      assert {:drained, [{"call_1", {:ok, %ToolResult{content: "answered"}}, _ms}]} =
               ToolRunner.run_batch([UnsafeAnswer], calls, %{runner: self()})
    end

    test "a safe call that answers as a cancel lands settles with its answer" do
      calls = [%{id: "call_1", name: "safe_answer", input: %{"signal" => "cancel"}}]

      assert {:cancelled, :late, [{"call_1", {:ok, %ToolResult{content: "answered"}}, _ms}]} =
               ToolRunner.run_batch([SafeAnswer], calls, %{runner: self()})
    end

    test "a call that answers as its timeout fires settles with its answer, not a timeout" do
      calls = [
        %{id: "call_1", name: "safe_answer", input: %{"signal" => "none", "sleep_ms" => 150}}
      ]

      assert {:ok, [{"call_1", {:ok, %ToolResult{content: "answered"}}, _ms}]} =
               ToolRunner.run_batch([SafeAnswer], calls, %{runner: self()}, timeout: 50)
    end

    test "a lost lease kills the whole batch immediately" do
      send(self(), {:clementine, :lease_lost, :fake_lease})

      calls = [%{id: "call_1", name: "slow", input: %{"delay_ms" => 5_000}}]

      started = System.monotonic_time(:millisecond)
      assert :lost_lease = ToolRunner.run_batch(@batch_tools, calls, %{})
      assert System.monotonic_time(:millisecond) - started < 2_000
    end

    test "leaves unrelated mailbox messages untouched" do
      send(self(), {:unrelated, :message})

      calls = [%{id: "call_1", name: "echo", input: %{"message" => "hi"}}]
      assert {:ok, _} = ToolRunner.run_batch(@batch_tools, calls, %{})

      assert_received {:unrelated, :message}
    end
  end

  describe "format_results/1" do
    test "formats successful results" do
      results = [
        {"call_1", {:ok, "success"}},
        {"call_2", {:ok, "also success"}}
      ]

      formatted = ToolRunner.format_results(results)

      assert [
               %Content.ToolResult{
                 tool_use_id: "call_1",
                 content: "success",
                 is_error: false
               },
               %Content.ToolResult{
                 tool_use_id: "call_2",
                 content: "also success",
                 is_error: false
               }
             ] = formatted
    end

    test "formats error results" do
      results = [
        {"call_1", {:error, "something went wrong"}}
      ]

      formatted = ToolRunner.format_results(results)

      assert [
               %Content.ToolResult{
                 tool_use_id: "call_1",
                 content: "Error: something went wrong",
                 is_error: true
               }
             ] = formatted
    end

    test "invalid raw results are formatted as invocation errors" do
      formatted = ToolRunner.format_results([{"call_1", {:ok, %{not: "binary"}}}])

      assert [
               %Content.ToolResult{
                 tool_use_id: "call_1",
                 content: "Error: Invalid tool result: " <> _,
                 is_error: true
               }
             ] = formatted
    end

    test "formats mixed results" do
      results = [
        {"call_1", {:ok, "success"}},
        {"call_2", {:error, "failure"}}
      ]

      formatted = ToolRunner.format_results(results)

      assert length(formatted) == 2
      assert Enum.at(formatted, 0).is_error == false
      assert Enum.at(formatted, 1).is_error == true
    end

    test "formats 3-tuple with is_error: true" do
      results = [
        {"call_1", {:ok, "Exit code: 1\n\nfailed", is_error: true}}
      ]

      formatted = ToolRunner.format_results(results)

      assert [
               %Content.ToolResult{
                 tool_use_id: "call_1",
                 content: "Exit code: 1\n\nfailed",
                 is_error: true
               }
             ] = formatted
    end

    test "formats 3-tuple with is_error: false" do
      results = [
        {"call_1", {:ok, "some output", is_error: false}}
      ]

      formatted = ToolRunner.format_results(results)

      assert [
               %Content.ToolResult{
                 tool_use_id: "call_1",
                 content: "some output",
                 is_error: false
               }
             ] = formatted
    end

    test "formats 3-tuple without is_error defaults to false" do
      results = [
        {"call_1", {:ok, "some output", []}}
      ]

      formatted = ToolRunner.format_results(results)

      assert [
               %Content.ToolResult{
                 tool_use_id: "call_1",
                 content: "some output",
                 is_error: false
               }
             ] = formatted
    end
  end

  describe "has_errors?/1" do
    test "returns false when no errors" do
      results = [
        {"call_1", {:ok, "success"}},
        {"call_2", {:ok, "also success"}}
      ]

      refute ToolRunner.has_errors?(results)
    end

    test "returns true when any error" do
      results = [
        {"call_1", {:ok, "success"}},
        {"call_2", {:error, "failure"}}
      ]

      assert ToolRunner.has_errors?(results)
    end

    test "returns true when 3-tuple has is_error: true" do
      results = [
        {"call_1", {:ok, "success"}},
        {"call_2", {:ok, "Exit code: 1\n\nfailed", is_error: true}}
      ]

      assert ToolRunner.has_errors?(results)
    end

    test "returns false when 3-tuple has is_error: false" do
      results = [
        {"call_1", {:ok, "success"}},
        {"call_2", {:ok, "output", is_error: false}}
      ]

      refute ToolRunner.has_errors?(results)
    end
  end

  describe "get_errors/1" do
    test "returns empty list when no errors" do
      results = [
        {"call_1", {:ok, "success"}}
      ]

      assert [] = ToolRunner.get_errors(results)
    end

    test "returns only errors" do
      results = [
        {"call_1", {:ok, "success"}},
        {"call_2", {:error, "error 1"}},
        {"call_3", {:error, "error 2"}}
      ]

      errors = ToolRunner.get_errors(results)

      assert length(errors) == 2
      assert {"call_2", "error 1"} in errors
      assert {"call_3", "error 2"} in errors
    end

    test "returns 3-tuple errors with is_error: true" do
      results = [
        {"call_1", {:ok, "success"}},
        {"call_2", {:ok, "Exit code: 1\n\nfailed", is_error: true}},
        {"call_3", {:error, "crash"}}
      ]

      errors = ToolRunner.get_errors(results)

      assert length(errors) == 2
      assert {"call_2", "Exit code: 1\n\nfailed"} in errors
      assert {"call_3", "crash"} in errors
    end
  end
end
