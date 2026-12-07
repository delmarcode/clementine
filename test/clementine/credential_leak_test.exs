defmodule Clementine.CredentialLeakTest do
  @moduledoc """
  A malformed credential, or an endpoint that echoes one back, leaves no
  part of it in an in-process run: not in its result, its stream's
  events, its logs (`Clementine.Telemetry.Logger`), or its telemetry
  metadata. The requests go through the real client to a local Bypass
  server. `Clementine.CredentialLeakDurableTest` has the same on the
  durable runtime, with the stored `agent_runs.error`.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Clementine.Test.CredentialLeak

  alias Clementine.Result
  alias Clementine.Test.Fixtures

  defmodule Screener do
    use Clementine.Agent,
      key: "credential_leak_screener",
      model: "claude-sonnet-5-5",
      instructions: "Screen the message."
  end

  # A tool whose own HTTP call fails on its own malformed key, the way
  # Req.post! raises it: Mint's reason quotes the header's value.
  defmodule Fetch do
    use Clementine.Tool,
      name: "fetch_status",
      description: "Fetches a status.",
      parameters: [how: [type: :string, required: true]]

    @impl true
    def run(%{how: "raise"}, _context), do: raise(failure())
    def run(%{how: "exit"}, _context), do: exit({failure(), :during_fetch})

    defp failure do
      key = Clementine.Test.CredentialLeak.key() <> "\n"
      %Req.HTTPError{protocol: :http1, reason: {:invalid_header_value, "x-api-key", key}}
    end
  end

  defmodule Fetcher do
    use Clementine.Agent,
      key: "credential_leak_fetcher",
      model: "claude-sonnet-5-5",
      instructions: "Fetch the status.",
      tools: [Clementine.CredentialLeakTest.Fetch]
  end

  @env "CLEMENTINE_CREDENTIAL_LEAK_TEST_KEY"
  @events [
    [:clementine, :rollout, :start],
    [:clementine, :rollout, :stop],
    [:clementine, :rollout, :exception],
    [:clementine, :llm, :start],
    [:clementine, :llm, :stop],
    [:clementine, :llm, :exception],
    [:clementine, :llm, :usage],
    [:clementine, :run, :claimed],
    [:clementine, :run, :finished]
  ]

  setup do
    bypass = Bypass.open()
    previous = for key <- [:retry, :llm_client], do: {key, Application.get_env(:clementine, key)}

    on_exit(fn ->
      System.delete_env(@env)

      Enum.each(previous, fn
        {key, nil} -> Application.delete_env(:clementine, key)
        {key, value} -> Application.put_env(:clementine, key, value)
      end)
    end)

    Application.put_env(:clementine, :llm_client, Clementine.LLM.Router)
    Application.put_env(:clementine, :retry, max_attempts: 1, base_delay: 0, max_delay: 0)

    test = self()
    handler = "credential-leak-#{System.unique_integer([:positive])}"
    :telemetry.attach_many(handler, @events, &__MODULE__.forward/4, test)
    on_exit(fn -> :telemetry.detach(handler) end)

    :ok = Clementine.Telemetry.Logger.install()
    on_exit(fn -> :telemetry.detach("clementine-logger") end)

    %{bypass: bypass, base: "http://localhost:#{bypass.port}"}
  end

  def forward(event, measurements, metadata, test),
    do: send(test, {:telemetry, event, measurements, metadata})

  defp telemetry do
    receive do
      {:telemetry, event, measurements, metadata} ->
        [{event, measurements, metadata} | telemetry()]
    after
      0 -> []
    end
  end

  # A Kubernetes secret made with --from-file, read into the environment.
  defp put_env_key(base, key) do
    System.put_env(@env, key)
    Clementine.TestPlatforms.put(anthropic: [api_key: {:system, @env}, base_url: base])
  end

  defp echo(conn, status) do
    [sent] = Plug.Conn.get_req_header(conn, "x-api-key")

    body = %{
      "type" => "error",
      "error" => %{"type" => "authentication_error", "message" => "invalid x-api-key: #{sent}"},
      "echo" => Map.new(conn.req_headers)
    }

    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.resp(status, Jason.encode!(body))
  end

  # The run, its log, and its telemetry, each free of the credential.
  defp observed(fun) do
    {outcome, log} = with_log(fun)
    events = telemetry()

    refute_leak(outcome)
    refute_leak(log)
    Enum.each(events, &refute_leak/1)

    {outcome, log, events}
  end

  test "a key with a trailing newline is trimmed: the run completes, and the endpoint gets " <>
         "the key without it",
       %{bypass: bypass, base: base} do
    test = self()
    put_env_key(base, key() <> "\n")

    Bypass.expect_once(bypass, "POST", "/v1/messages", fn conn ->
      send(test, {:sent, Plug.Conn.get_req_header(conn, "x-api-key")})

      conn
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.resp(200, Fixtures.sse_text_stream("ok"))
    end)

    assert {{:ok, %Result.Completed{output: "ok"}}, _log, _events} =
             observed(fn -> Clementine.run(Screener, "Hi") end)

    assert_received {:sent, [sent]}
    assert sent == key()
  end

  test "a key with a trailing newline that the endpoint echoes back: the failed run, its " <>
         "stream, its logs, and its telemetry carry none of it",
       %{bypass: bypass, base: base} do
    put_env_key(base, key() <> "\n")
    Bypass.expect(bypass, "POST", "/v1/messages", &echo(&1, 401))

    assert {{:error, %Result.Failed{error: error}}, log, events} =
             observed(fn -> Clementine.run(Screener, "Hi") end)

    assert %Clementine.Error{kind: :provider, code: :auth} = error
    assert inspect(error.raw) =~ "invalid x-api-key: **redacted**"
    assert log =~ "[Clementine] LLM call failed"
    assert log =~ "[Clementine] Rollout failed"
    assert Enum.any?(events, &match?({[:clementine, :llm, :exception], _, _}, &1))

    assert {streamed, _log, _events} =
             observed(fn -> Clementine.stream(Screener, "Hi") |> Enum.to_list() end)

    assert {:result, %Result.Failed{error: %Clementine.Error{code: :auth}}} = List.last(streamed)
  end

  for bad <- ["\n", "\r\n", "\0", "\a", "\e", " ", "é"] do
    test "a key with #{inspect(bad)} inside is refused before anything is sent, and nothing " <>
           "carries it",
         %{bypass: bypass, base: base} do
      test = self()

      Bypass.stub(bypass, "POST", "/v1/messages", fn conn ->
        send(test, :sent)
        Plug.Conn.resp(conn, 500, "")
      end)

      Clementine.TestPlatforms.put(anthropic: [api_key: key(unquote(bad)), base_url: base])

      assert {{:error, %Result.Failed{error: error}}, log, events} =
               observed(fn -> Clementine.run(Screener, "Hi") end)

      assert error.message =~
               "config :clementine, :platforms, anthropic: [api_key: ...] has non-printable " <>
                 "characters"

      assert log =~ "[Clementine] LLM call failed"
      assert Enum.any?(events, &match?({[:clementine, :llm, :exception], _, _}, &1))
      refute_received :sent
    end
  end

  for {how, said} <- [
        {"raise", "Tool crashed: Req.HTTPError: invalid_header_value"},
        {"exit",
         "{%Req.HTTPError{protocol: :http1, reason: :invalid_header_value}, :during_fetch}"}
      ] do
    test "a tool's own transport exception (#{how}) reaches the model, the run, its logs, and " <>
           "its telemetry as its type and reason, never the key it quotes",
         %{bypass: bypass, base: base} do
      test = self()

      Clementine.TestPlatforms.put(
        anthropic: [api_key: "sk-ant-the-platforms-own", base_url: base]
      )

      turns = :counters.new(1, [])

      Bypass.expect(bypass, "POST", "/v1/messages", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        :counters.add(turns, 1, 1)

        stream =
          case :counters.get(turns, 1) do
            1 ->
              Fixtures.sse_tool_use_stream("fetch_status", %{"how" => unquote(how)})

            _second ->
              send(test, {:second_request, body})
              Fixtures.sse_text_stream("The status could not be read.")
          end

        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.resp(200, stream)
      end)

      assert {{:ok, %Result.Completed{} = result}, _log, _events} =
               observed(fn -> Clementine.run(Fetcher, "Status?") end)

      # What went to the provider, a third party, as the tool's result.
      assert_received {:second_request, body}
      refute_leak(body)
      assert body =~ Jason.encode!(unquote(said)) |> String.trim("\"")
      refute_leak(result.messages)
    end
  end
end
