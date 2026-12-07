defmodule Clementine.CredentialLeakDurableTest do
  @moduledoc """
  A malformed credential, or an endpoint that echoes one back, leaves no
  part of it in a durable run: not in the stored row (`agent_runs.error`,
  its raw term decoded from storage, and every other column), the trace,
  what the host's `run_finished/2` hears, the logs
  (`Clementine.Telemetry.Logger`), or the telemetry metadata. The run
  goes through the real client to a local Bypass server.
  `Clementine.CredentialLeakTest` has the same in process.
  """
  use Clementine.RunsCase

  import ExUnit.CaptureLog
  import Clementine.Test.CredentialLeak

  alias Clementine.Lifecycle.Ecto.Codec
  alias Clementine.Runs.Lifecycle

  defmodule Screener do
    @moduledoc false
    use Clementine.Agent,
      key: "credential_leak_durable_screener",
      model: "claude-sonnet-5-5",
      instructions: "Screen the message."
  end

  @env "CLEMENTINE_CREDENTIAL_LEAK_DURABLE_TEST_KEY"
  @events [
    [:clementine, :rollout, :exception],
    [:clementine, :llm, :exception],
    [:clementine, :llm, :usage],
    [:clementine, :run, :claimed],
    [:clementine, :run, :finished]
  ]

  @moduletag runtime: false

  setup do
    bypass = Bypass.open()
    base = "http://localhost:#{bypass.port}"
    previous = for key <- [:retry, :llm_client], do: {key, Application.get_env(:clementine, key)}

    on_exit(fn ->
      System.delete_env(@env)

      Enum.each(previous, fn
        {key, nil} -> Application.delete_env(:clementine, key)
        {key, value} -> Application.put_env(:clementine, key, value)
      end)
    end)

    # The real client: boot checks the platform's credential, and every
    # request goes over HTTP.
    Application.put_env(:clementine, :llm_client, Clementine.LLM.Router)
    Application.put_env(:clementine, :retry, max_attempts: 1, base_delay: 0, max_delay: 0)
    Clementine.TestPlatforms.put(anthropic: [api_key: {:system, @env}, base_url: base])

    Process.register(self(), :clementine_runs_test)

    start_supervised!(
      {Clementine, repo: TestRepo, agents: [Screener], host: Clementine.RunsCase.Host}
    )

    test = self()
    handler = "credential-leak-durable-#{System.unique_integer([:positive])}"
    :telemetry.attach_many(handler, @events, &__MODULE__.forward/4, test)
    on_exit(fn -> :telemetry.detach(handler) end)

    :ok = Clementine.Telemetry.Logger.install()
    on_exit(fn -> :telemetry.detach("clementine-logger") end)

    %{bypass: bypass}
  end

  def forward(event, measurements, metadata, test),
    do: send(test, {:telemetry, event, measurements, metadata})

  defp mailbox do
    receive do
      message -> [message | mailbox()]
    after
      0 -> []
    end
  end

  # Runs the job, then searches everything the run left for the
  # credential, and returns the stored error and the log.
  defp run_and_search do
    {:ok, run} = Runs.start(Screener, "Hi")
    log = capture_log(fn -> assert :ok = perform_job(Worker, %{"run_id" => run.id}) end)

    row = Runs.get(run.id)
    assert %AgentRun{status: "failed"} = row

    # The row as stored, every column, and its error's raw term as the
    # codec decodes it (stored as Base64 ETF, which hides a key from a
    # text search).
    %{rows: [[stored]]} =
      TestRepo.query!("SELECT row_to_json(r)::text FROM agent_runs r WHERE id = $1", [
        Ecto.UUID.dump!(run.id)
      ])

    refute_leak(stored)
    error = refute_leak(Codec.decode_error(Jason.decode!(stored)["error"]))
    refute_leak(row)
    refute_leak(Lifecycle.terminal_result(row))
    refute_leak(Runs.trace(run.id))
    refute_leak(log)

    # What the host heard and the telemetry carried.
    messages = mailbox()
    assert Enum.any?(messages, &match?({:run_finished, _run, %Clementine.Result.Failed{}}, &1))
    assert Enum.any?(messages, &match?({:telemetry, [:clementine, :llm, :exception], _, _}, &1))
    Enum.each(messages, &refute_leak/1)

    assert log =~ "[Clementine] LLM call failed"
    {error, log}
  end

  test "a key with a trailing newline that the endpoint echoes back", %{bypass: bypass} do
    System.put_env(@env, key() <> "\n")

    Bypass.expect(bypass, "POST", "/v1/messages", fn conn ->
      [sent] = Plug.Conn.get_req_header(conn, "x-api-key")
      # Trimmed: the newline never reached the header.
      assert sent == key()

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(
        401,
        Jason.encode!(%{
          "error" => %{"type" => "authentication_error", "message" => "bad key #{sent}"},
          "echo" => Map.new(conn.req_headers)
        })
      )
    end)

    {error, _log} = run_and_search()

    assert %Clementine.Error{kind: :provider, code: :auth} = error
    assert inspect(error.raw) =~ "bad key **redacted**"
  end

  for bad <- ["\r\n", "\a", "é"] do
    test "a key with #{inspect(bad)} inside is refused before anything is sent",
         %{bypass: bypass} do
      test = self()

      Bypass.stub(bypass, "POST", "/v1/messages", fn conn ->
        send(test, :sent)
        Plug.Conn.resp(conn, 500, "")
      end)

      System.put_env(@env, key(unquote(bad)))

      {error, _log} = run_and_search()

      assert error.message ==
               "config :clementine, :platforms, anthropic: [api_key: ...] has non-printable " <>
                 "characters in the environment variable #{@env}: a credential is printable " <>
                 "ASCII with no spaces once its ends are trimmed"

      refute_received :sent
    end
  end

  # The fresh review's durable probes (PR 98): an answer echoing the key
  # in a field of an unexpected shape, or as an object key.
  defp sse(type, data), do: "event: #{type}\ndata: #{Jason.encode!(data)}\n\n"

  defp start do
    message = %{
      "id" => "m",
      "type" => "message",
      "role" => "assistant",
      "content" => [],
      "model" => "claude-sonnet-5-5",
      "usage" => %{"input_tokens" => 3}
    }

    sse("message_start", %{"type" => "message_start", "message" => message})
  end

  defp block_start(block),
    do:
      sse("content_block_start", %{
        "type" => "content_block_start",
        "index" => 0,
        "content_block" => block
      })

  for {label, body} <- [
        {"text_delta's text",
         quote(
           do:
             block_start(%{"type" => "text", "text" => ""}) <>
               sse("content_block_delta", %{
                 "type" => "content_block_delta",
                 "index" => 0,
                 "delta" => %{"type" => "text_delta", "text" => %{"echo" => key()}}
               })
         )},
        {"redacted_thinking's data",
         quote(do: block_start(%{"type" => "redacted_thinking", "data" => %{"echo" => key()}}))},
        {"an error event's object key",
         quote(
           do:
             sse("error", %{
               "type" => "error",
               "error" => %{"type" => "api_error", "message" => "x", "echo" => %{key() => true}}
             })
         )}
      ] do
    test "an answer echoing the key in #{label}", %{bypass: bypass} do
      System.put_env(@env, key())
      body = start() <> unquote(body)

      Bypass.stub(bypass, "POST", "/v1/messages", fn conn ->
        conn |> Plug.Conn.put_resp_content_type("text/event-stream") |> Plug.Conn.resp(200, body)
      end)

      run_and_search()
    end
  end

  test "a 401 echoing the key as an object key", %{bypass: bypass} do
    System.put_env(@env, key())

    Bypass.stub(bypass, "POST", "/v1/messages", fn conn ->
      [sent] = Plug.Conn.get_req_header(conn, "x-api-key")

      body = %{
        "error" => %{"type" => "authentication_error", "message" => "revoked"},
        "keys" => %{sent => "revoked"}
      }

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(401, Jason.encode!(body))
    end)

    {error, _log} = run_and_search()
    assert %Clementine.Error{code: :auth, message: "revoked"} = error
  end
end
