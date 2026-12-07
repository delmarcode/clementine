defmodule Clementine.LLM.ProviderStream do
  @moduledoc false

  alias Clementine.LLM.Transport

  @idle_timeout 300_000

  # `parser` is a parser module, which starts from its `new/0`, or
  # `{module, state}` for a parser that needs more than that to start. A
  # retried request starts it over from the same state. Options:
  #
  # - `idle_timeout:` how long the stream waits for the provider's next
  #   chunk.
  # - `secrets:` the credential values the request carries
  #   (`Clementine.LLM.Transport.secrets/1`). Every event the stream
  #   emits is scrubbed of them before it leaves, not only its errors
  #   (`Transport.failure/2`): text, thinking, a tool call's id, a stop's
  #   details. What the parser returns reaches the engine, which may
  #   raise on a value of an unexpected shape, or store it, outside
  #   anything that knows the credential. A raise in the request or in
  #   the parser is named by its module (`Transport.raised/3`).
  def new(parser, request_fun, opts \\ []) when is_function(request_fun, 2) do
    {parser_module, initial} =
      case parser do
        {module, state} when is_atom(module) -> {module, state}
        module when is_atom(module) -> {module, module.new()}
      end

    idle_timeout = Keyword.get(opts, :idle_timeout, @idle_timeout)
    secrets = Keyword.get(opts, :secrets, [])

    Stream.resource(
      fn -> start(initial, request_fun, secrets) end,
      &receive_chunk(&1, parser_module, initial, idle_timeout, secrets),
      &cleanup/1
    )
  end

  defp start(initial, request_fun, secrets) do
    parent = self()
    ref = make_ref()

    pid =
      spawn_link(fn ->
        run_request(request_fun, parent, ref, secrets)
      end)

    {ref, pid, initial}
  end

  defp run_request(request_fun, parent, ref, secrets) do
    request_fun.(parent, ref)
  rescue
    e -> send(parent, {ref, {:error, Transport.raised(:error, e, secrets)}})
  catch
    kind, reason -> send(parent, {ref, {:error, Transport.raised(kind, reason, secrets)}})
  end

  defp receive_chunk({ref, pid, parser}, parser_module, initial, idle_timeout, secrets) do
    receive do
      {^ref, {:data, data}} ->
        case parse(parser_module, parser, data, secrets) do
          {:ok, events, new_parser} -> {events, {ref, pid, new_parser}}
          {:error, reason} -> {[{:error, reason}], {:halting, pid}}
        end

      {^ref, :retry_reset} ->
        {[], {ref, pid, initial}}

      {^ref, :done} ->
        {:halt, :done}

      {^ref, {:error, reason}} ->
        {[{:error, Transport.failure(reason, secrets)}], {:halting, pid}}

      # Runner-directed signals (lease lost, drain, cancel push) must be able
      # to interrupt a blocked stream consumer; halting kills the request
      # process, aborting the in-flight HTTP stream.
      {:clementine, _} = signal ->
        {[{:signal, signal}], {:halting, pid}}

      {:clementine, _, _} = signal ->
        {[{:signal, signal}], {:halting, pid}}
    after
      # A provider that stalls is a timeout the same request may get
      # past (Clementine.Error), as an HTTP 408 or a timeout_error is.
      idle_timeout ->
        {[{:error, {:stream_timeout, idle_timeout}}], {:halting, pid}}
    end
  end

  defp receive_chunk({:halting, pid}, _parser_module, _initial, _idle_timeout, _secrets) do
    {:halt, {:halting, pid}}
  end

  # A parser that raises on what the provider sent (a field of a shape
  # it does not expect, which could hold the request's headers) ends the
  # stream with that raise as its error, scrubbed.
  defp parse(parser_module, parser, data, secrets) do
    {events, new_parser} = parser_module.parse(parser, data)
    {:ok, Enum.map(events, &safe(&1, secrets)), new_parser}
  rescue
    exception -> {:error, Transport.raised(:error, exception, secrets)}
  catch
    kind, reason -> {:error, Transport.raised(kind, reason, secrets)}
  end

  defp safe({:error, reason}, secrets), do: {:error, Transport.failure(reason, secrets)}
  defp safe(event, secrets), do: Transport.scrub(event, secrets)

  defp cleanup({_ref, pid, _parser}), do: stop(pid)
  defp cleanup({:halting, pid}), do: stop(pid)
  defp cleanup(_state), do: :ok

  defp stop(pid) do
    Process.unlink(pid)
    Process.exit(pid, :shutdown)
    :ok
  end
end
