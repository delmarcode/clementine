defmodule Clementine.LLM.ProviderStreamTest do
  use ExUnit.Case, async: true

  alias Clementine.LLM.ProviderStream

  defmodule TestParser do
    def new, do: []

    def parse(parser, data) do
      {[{:chunk, data}], [data | parser]}
    end
  end

  # Raises on a chunk it cannot read, quoting it, as a parser meeting a
  # field of an unexpected shape does (a BadMapError on a string).
  defmodule RaisingParser do
    def new, do: []
    def parse(_parser, data), do: {[Map.fetch!(data, "type")], []}
  end

  test "starts the request worker lazily when the stream is consumed" do
    test = self()

    stream =
      ProviderStream.new(TestParser, fn consumer, ref ->
        send(test, :started)
        send(consumer, {ref, {:data, "first"}})
        send(consumer, {ref, :done})
      end)

    refute_receive :started, 20

    assert Enum.to_list(stream) == [{:chunk, "first"}]
    assert_receive :started
  end

  test "normalizes request worker exceptions into stream errors" do
    stream =
      ProviderStream.new(TestParser, fn _consumer, _ref ->
        raise "stream failed"
      end)

    assert [
             {:error,
              {:llm_exception,
               %{
                 kind: :error,
                 exception: RuntimeError,
                 message: "raised RuntimeError"
               }}}
           ] = Enum.to_list(stream)
  end

  test "stops the request worker when the consumer halts early" do
    test = self()

    stream =
      ProviderStream.new(TestParser, fn consumer, ref ->
        send(test, {:worker, self()})
        send(consumer, {ref, {:data, "first"}})

        receive do
          :finish -> :ok
        after
          5_000 -> :ok
        end
      end)

    assert Enum.take(stream, 1) == [{:chunk, "first"}]
    assert_receive {:worker, worker}

    monitor_ref = Process.monitor(worker)
    assert_receive {:DOWN, ^monitor_ref, :process, ^worker, _reason}, 500
  end

  test "terminates the request worker when the stream consumer exits" do
    test = self()

    stream =
      ProviderStream.new(TestParser, fn consumer, _ref ->
        send(test, {:worker_started, self(), consumer})

        receive do
          :finish -> :ok
        after
          5_000 -> :ok
        end
      end)

    consumer =
      spawn(fn ->
        Enum.take(stream, 1)
      end)

    assert_receive {:worker_started, worker, ^consumer}

    monitor_ref = Process.monitor(worker)
    Process.exit(consumer, :kill)

    assert_receive {:DOWN, ^monitor_ref, :process, ^worker, _reason}, 500
  end

  test "a runner-directed signal aborts the blocked stream and the in-flight request" do
    test = self()

    stream =
      ProviderStream.new(TestParser, fn _consumer, _ref ->
        send(test, {:worker, self()})
        Process.sleep(:infinity)
      end)

    task = Task.async(fn -> Enum.to_list(stream) end)

    # The request is provably in flight; now the signal lands in the blocked
    # consumer's mailbox.
    assert_receive {:worker, worker}
    send(task.pid, {:clementine, :drain})

    assert Task.await(task) == [{:signal, {:clementine, :drain}}]

    monitor_ref = Process.monitor(worker)
    assert_receive {:DOWN, ^monitor_ref, :process, ^worker, _reason}, 500
  end

  test "a provider that sends nothing for the idle timeout ends the stream with a stall the " <>
         "same request may get past" do
    test = self()

    stream =
      ProviderStream.new(
        TestParser,
        fn _consumer, _ref ->
          send(test, {:worker, self()})
          Process.sleep(:infinity)
        end,
        idle_timeout: 20
      )

    assert [{:error, {:stream_timeout, 20} = reason}] = Enum.to_list(stream)

    assert %Clementine.Error{code: :timeout, retryable?: true} =
             Clementine.Error.normalize(reason)

    assert_receive {:worker, worker}
    monitor_ref = Process.monitor(worker)
    assert_receive {:DOWN, ^monitor_ref, :process, ^worker, _reason}, 500
  end

  test "three-element signals (lease lost) surface the same way" do
    stream =
      ProviderStream.new(TestParser, fn _consumer, _ref ->
        Process.sleep(:infinity)
      end)

    task =
      Task.async(fn ->
        send(self(), {:clementine, :lease_lost, :fake_lease})
        Enum.to_list(stream)
      end)

    assert Task.await(task) == [{:signal, {:clementine, :lease_lost, :fake_lease}}]
  end

  test "a parser that raises on a chunk ends the stream with the raise, the credential " <>
         "scrubbed before its message is computed" do
    key = Clementine.Test.CredentialLeak.key()
    # Long enough that inspect inside the message would cut the key.
    chunk = String.duplicate("x", 5000) <> key

    stream =
      ProviderStream.new(
        RaisingParser,
        fn consumer, ref ->
          send(consumer, {ref, {:data, chunk}})
          Process.sleep(:infinity)
        end,
        secrets: [key]
      )

    assert [{:error, {:llm_exception, %{message: message}} = reason}] = Enum.to_list(stream)
    Clementine.Test.CredentialLeak.refute_leak(reason)
    # Named by its module only: the message would quote the chunk.
    assert message == "raised BadMapError"
  end

  test "a request that raises quoting the credential is scrubbed before its message" do
    key = Clementine.Test.CredentialLeak.key()

    stream =
      ProviderStream.new(
        TestParser,
        fn _consumer, _ref -> raise ArgumentError, String.duplicate("x", 5000) <> key end,
        secrets: [key]
      )

    assert [{:error, {:llm_exception, _info} = reason}] = Enum.to_list(stream)
    Clementine.Test.CredentialLeak.refute_leak(reason)
  end
end
