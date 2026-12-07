defmodule Clementine.LLM.TransportTest do
  # No failed provider request hands on the credential it carried: not
  # through a transport exception's message, not through the provider's
  # answer echoing it, and not to another host through a redirect. Each
  # client, synchronous and streaming, against a local Bypass server.
  use ExUnit.Case, async: false

  import Clementine.Test.CredentialLeak

  alias Clementine.LLM.{Anthropic, ChatCompletions, OpenAI, Transport}
  alias Clementine.LLM.Message.UserMessage
  alias Clementine.{Platform, TestPlatforms}

  @deepseek "deepseek/deepseek-v3.2"

  # {label, client, model, opts, path}: one per credential header.
  @clients [
    {"Messages on :anthropic, x-api-key", Anthropic, "claude-sonnet-5-5", [], "/v1/messages"},
    {"Messages on :foundry, api-key", Anthropic, "claude-sonnet-5-5", [platform: :foundry],
     "/anthropic/v1/messages"},
    {"Responses on :openai, a bearer", OpenAI, "gpt-6.1-sol", [], "/v1/responses"},
    {"Chat Completions on :openrouter, a bearer", ChatCompletions, @deepseek, [],
     "/api/v1/chat/completions"}
  ]

  setup do
    bypass = Bypass.open()
    base = "http://localhost:#{bypass.port}"
    previous = for key <- [:models, :retry], do: {key, Application.get_env(:clementine, key)}

    on_exit(fn ->
      Enum.each(previous, fn
        {key, nil} -> Application.delete_env(:clementine, key)
        {key, value} -> Application.put_env(:clementine, key, value)
      end)
    end)

    Application.put_env(:clementine, :retry, max_attempts: 1, base_delay: 0, max_delay: 0)

    Application.put_env(:clementine, :models, %{
      @deepseek => [
        vendor: :deepseek,
        context: 163_840,
        max_output: 65_536,
        platforms: [openrouter: []]
      ]
    })

    Clementine.TestPlatforms.put(
      anthropic: [api_key: key(), base_url: base],
      foundry: [api_key: key(), base_url: base <> "/anthropic"],
      openai: [api_key: key(), base_url: base <> "/v1"],
      openrouter: [api_key: key(), base_url: base <> "/api/v1"]
    )

    %{bypass: bypass}
  end

  # The error a failed request leaves, synchronous or streaming.
  defp failure(client, model, opts, :call) do
    assert {:error, reason} = client.call(model, "Be brief.", [UserMessage.new("Hi")], [], opts)
    reason
  end

  defp failure(client, model, opts, :stream) do
    events =
      client.stream(model, "Be brief.", [UserMessage.new("Hi")], [], opts) |> Enum.to_list()

    assert [reason] = for({:error, reason} <- events, do: reason)
    reason
  end

  # What a misconfigured proxy might answer: the request's headers back.
  defp echo(conn, status) do
    headers = Map.new(conn.req_headers)
    sent = headers["x-api-key"] || headers["api-key"] || headers["authorization"]

    body = %{
      "error" => %{"type" => "authentication_error", "message" => "invalid credential: #{sent}"},
      "echo" => headers
    }

    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.resp(status, Jason.encode!(body))
  end

  describe "a provider that echoes the credential" do
    for {label, client, model, opts, path} <- @clients, mode <- [:call, :stream] do
      test "into its error body: #{label}, #{mode}", %{bypass: bypass} do
        Bypass.expect_once(bypass, "POST", unquote(path), &echo(&1, 401))

        reason = failure(unquote(client), unquote(model), unquote(opts), unquote(mode))

        assert {:api_error, 401, _body} = reason
        refute_leak(reason)

        error = refute_leak(Clementine.Error.normalize(reason))
        assert error.code == :auth
        assert inspect(reason) =~ "**redacted**"
      end
    end

    test "into a stream's error event, after the 200 that started it", %{bypass: bypass} do
      Bypass.expect_once(bypass, "POST", "/v1/messages", fn conn ->
        [sent] = Plug.Conn.get_req_header(conn, "x-api-key")
        error = %{"type" => "invalid_request_error", "message" => "rejected #{sent}"}

        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.resp(
          200,
          "event: error\ndata: #{Jason.encode!(%{"type" => "error", "error" => error})}\n\n"
        )
      end)

      reason = refute_leak(failure(Anthropic, "claude-sonnet-5-5", [], :stream))
      assert reason == %{"type" => "invalid_request_error", "message" => "rejected **redacted**"}
    end

    test "into a malformed stream chunk the parser reports, short or long", %{bypass: bypass} do
      for pad <- [0, 4070] do
        # At 4070, the key straddles inspect's 4096-character cut, which
        # once left its first half in the error.
        Bypass.expect_once(bypass, "POST", "/api/v1/chat/completions", fn conn ->
          [sent] = Plug.Conn.get_req_header(conn, "authorization")
          chunk = "{not json " <> String.duplicate("a", pad) <> sent

          conn
          |> Plug.Conn.put_resp_content_type("text/event-stream")
          |> Plug.Conn.resp(200, "data: #{chunk}\n\n")
        end)

        reason = refute_leak(failure(ChatCompletions, @deepseek, [], :stream))

        assert %{"type" => "stream_parse_error", "reason" => "invalid JSON at byte " <> _} =
                 reason
      end
    end

    test "JSON-escaped, in a streamed error body: the body is decoded, then scrubbed",
         %{bypass: bypass} do
      # A Bedrock key is base64, and a server may escape its slashes.
      TestPlatforms.put(anthropic: [api_key: key("/"), base_url: base(bypass)])
      escaped = String.replace(key("/"), "/", "\\/")

      Bypass.expect_once(bypass, "POST", "/v1/messages", fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.resp(
          401,
          ~s({"type":"error","error":{"type":"authentication_error","message":"bad key #{escaped}"}})
        )
      end)

      reason = refute_leak(failure(Anthropic, "claude-sonnet-5-5", [], :stream))
      assert Clementine.Error.normalize(reason).message == "bad key **redacted**"
    end

    # {label, client, model, opts, path, mode, body}: an answer of a shape
    # the client does not expect, which makes it raise quoting the field.
    @raising [
      {"Messages", Anthropic, "claude-sonnet-5-5", [], "/v1/messages", :call,
       &__MODULE__.content_is/1},
      {"Responses", OpenAI, "gpt-6.1-sol", [], "/v1/responses", :stream,
       &__MODULE__.response_is/1},
      {"Chat Completions", ChatCompletions, @deepseek, [], "/api/v1/chat/completions", :call,
       &__MODULE__.choices_are/1},
      {"Chat Completions", ChatCompletions, @deepseek, [], "/api/v1/chat/completions", :stream,
       &__MODULE__.choices_chunk/1}
    ]

    for {label, client, model, opts, path, mode, body} <- @raising do
      test "into an answer that makes the client raise: #{label}, #{mode}", %{bypass: bypass} do
        body = unquote(body)

        Bypass.expect_once(bypass, "POST", unquote(path), fn conn ->
          sent = conn.req_headers |> Map.new() |> credential()
          {type, payload} = body.(sent)

          conn
          |> Plug.Conn.put_resp_content_type(type)
          |> Plug.Conn.resp(200, payload)
        end)

        reason = failure(unquote(client), unquote(model), unquote(opts), unquote(mode))

        assert {:llm_exception, %{message: message}} = refute_leak(reason)
        # The raise quoted the key, and was scrubbed before its message.
        assert message =~ "**redacted**"
      end
    end

    test "into a binding report: logged as counts and plain identifiers only" do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          Clementine.LLM.Anthropic.Binding.report(%{
            "input_transformations" => [
              %{"type" => %{"echo" => key()}, "reason" => key()},
              %{"type" => "thinking_dropped", "reason" => "prefix_mismatch"},
              key()
            ]
          })
        end)

      refute_leak(log)
      assert log =~ "1 thinking_dropped:prefix_mismatch"
      assert log =~ "2 other:other"
    end
  end

  def content_is(sent),
    do: {"application/json", Jason.encode!(%{"content" => sent, "stop_reason" => "end_turn"})}

  def response_is(sent) do
    event = %{"type" => "response.completed", "response" => sent}
    {"text/event-stream", "event: response.completed\ndata: #{Jason.encode!(event)}\n\n"}
  end

  def choices_are(sent), do: {"application/json", Jason.encode!(%{"choices" => [sent]})}

  def choices_chunk(sent),
    do: {"text/event-stream", "data: #{Jason.encode!(%{"choices" => [sent]})}\n\n"}

  defp credential(headers),
    do: headers["x-api-key"] || headers["api-key"] || headers["authorization"]

  defp base(bypass), do: "http://localhost:#{bypass.port}"

  describe "a transport error" do
    for {label, client, model, opts, _path} <- @clients, mode <- [:call, :stream] do
      test "is named by its reason: #{label}, #{mode}", %{bypass: bypass} do
        Bypass.down(bypass)

        reason = failure(unquote(client), unquote(model), unquote(opts), unquote(mode))

        assert reason == {:request_failed, :econnrefused}
        assert Clementine.Error.normalize(reason).message == "Request failed: :econnrefused"
      end
    end

    test "Mint's invalid header value, which quotes the header, never reaches the error" do
      # The failure the issue reports: a header Mint refuses comes back
      # with its value in the reason and the message.
      {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      on_exit(fn -> :gen_tcp.close(socket) end)
      {:ok, port} = :inet.port(socket)

      assert {:error, %Req.HTTPError{} = exception} =
               Req.post("http://localhost:#{port}/v1/messages",
                 headers: [{"x-api-key", key() <> "\n"}],
                 json: %{},
                 retry: false
               )

      assert Exception.message(exception) =~ "Zq7LEAKa"

      assert Transport.failure({:request_failed, exception}, []) ==
               {:request_failed, :invalid_header_value}

      assert %Clementine.Error{message: "Request failed: :invalid_header_value"} =
               refute_leak(Clementine.Error.normalize({:request_failed, exception}))

      assert {:llm_exception, %{message: "Req.HTTPError: invalid_header_value"}} =
               refute_leak(Clementine.LLM.Error.normalize_exception(:error, exception))

      assert %Clementine.Error{message: "Req.HTTPError: invalid_header_value"} =
               refute_leak(Clementine.Error.from_exception(:error, exception, []))
    end
  end

  describe "a redirect" do
    for {label, client, model, opts, path} <- @clients,
        mode <- [:call, :stream],
        status <- [302, 307] do
      test "is not followed, so the credential never reaches the other host: #{label}, " <>
             "#{mode}, #{status}",
           %{bypass: bypass} do
        elsewhere = Bypass.open()
        test = self()

        for method <- ["GET", "POST"] do
          Bypass.stub(elsewhere, method, unquote(path), fn conn ->
            send(test, {:followed, conn.req_headers})
            Plug.Conn.resp(conn, 200, "")
          end)
        end

        Bypass.expect_once(bypass, "POST", unquote(path), fn conn ->
          conn
          |> Plug.Conn.put_resp_header(
            "location",
            "http://127.0.0.1:#{elsewhere.port}#{unquote(path)}"
          )
          |> Plug.Conn.resp(unquote(status), "Moved to /v1/elsewhere?token=Zq7LEAKa-Wx9CANARYb")
        end)

        reason = failure(unquote(client), unquote(model), unquote(opts), unquote(mode))

        # Its body is not kept: it names where it points.
        assert {:api_error, unquote(status), nil} = refute_leak(reason)
        refute_received {:followed, _headers}

        error = Clementine.Error.normalize(reason)
        refute error.retryable?
        assert error.message =~ "HTTP #{unquote(status)}: the endpoint answered with a redirect"
      end
    end
  end

  describe "inspect" do
    test "shows no credential: a platform, and the stream a client returns before it runs" do
      for name <- [:anthropic, :foundry, :openai, :openrouter] do
        refute_leak(inspect(Platform.fetch!(name)))
      end

      # The stream holds the request it will make, headers and all, in
      # a function; inspect shows the function, never what it closes over.
      stream = Anthropic.stream("claude-sonnet-5-5", "Be brief.", [UserMessage.new("Hi")], [])
      refute_leak(inspect(stream, limit: :infinity, printable_limit: :infinity))
    end
  end

  describe "secrets/1, failure/2, scrub/2" do
    test "secrets/1 reads each credential header, and a bearer's token" do
      assert Transport.secrets([
               {"x-api-key", "a-key"},
               {"api-key", "b-key"},
               {"authorization", "Bearer c-token"},
               {"Authorization", "d-token"},
               {"content-type", "application/json"},
               {"anthropic-version", "2023-06-01"}
             ]) == ["a-key", "b-key", "c-token", "d-token"]
    end

    test "failure/2 names a transport exception by its reason's atom" do
      for exception <- [
            %Req.TransportError{reason: :econnrefused},
            %Req.HTTPError{protocol: :http1, reason: {:invalid_header_value, "x-api-key", key()}},
            %Mint.TransportError{reason: :timeout},
            %Mint.HTTPError{module: Mint.HTTP1, reason: {:invalid_request_target, key()}}
          ] do
        assert {:request_failed, reason} =
                 refute_leak(Transport.failure({:request_failed, exception}, []))

        assert is_atom(reason)

        assert Clementine.Error.normalize({:request_failed, exception}).raw ==
                 {:request_failed, reason}
      end

      assert Transport.failure({:request_failed, %ArgumentError{message: key()}}, []) ==
               {:request_failed, ArgumentError}

      assert Transport.failure({:request_failed, "#{key()}"}, []) ==
               {:request_failed, :transport_error}
    end

    test "scrub/2 reaches every value: maps, lists, tuples, and an exception's fields" do
      term = %{
        "message" => "bad #{key()} and #{key()}",
        "headers" => [{:header, key()}, %Jason.DecodeError{data: "{#{key()}", position: 1}]
      }

      scrubbed = refute_leak(Transport.scrub(term, [key()]))

      assert scrubbed["message"] == "bad **redacted** and **redacted**"
      assert [{:header, "**redacted**"}, %Jason.DecodeError{position: 1}] = scrubbed["headers"]
      assert Transport.scrub(term, []) == term
    end

    test "scrub/2 leaves map keys, and a secret too short to be a key, alone" do
      # A map keeps its shape, and a short "key" (a test's "e") would
      # mangle every word, or turn overloaded_error into another type.
      error = %{"type" => "overloaded_error", "message" => "Overloaded", key() => "x"}

      assert Transport.scrub(error, ["e", "overloa"]) == error
      assert Map.has_key?(Transport.scrub(error, [key()]), key())

      assert {:api_error, 529, %{"type" => "overloaded_error"}} =
               Transport.failure({:api_error, 529, Jason.encode!(error)}, ["e"])
    end

    test "failure/2 keeps no body for a 3xx, which names where it points" do
      assert Transport.failure({:api_error, 302, "see https://elsewhere/?token=abc"}, []) ==
               {:api_error, 302, nil}
    end
  end
end
