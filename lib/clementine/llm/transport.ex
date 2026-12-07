defmodule Clementine.LLM.Transport do
  @moduledoc false
  # The HTTP edge every provider client sends through, and what makes a
  # failed request's reason safe to leave the client.
  #
  # A request carries its platform's credential in a header
  # (`Clementine.Platform.auth_headers/2`), and three things could hand
  # that value on:
  #
  # - A transport exception's message. Mint's for an invalid header
  #   quotes the header's value (`{:invalid_header_value, name, value}`),
  #   so a reason names a transport exception by its reason's atom only.
  # - The provider's answer. A proxy or a misconfigured endpoint can echo
  #   the request's headers into an error body or a stream's error event,
  #   so every credential value the request sent is scrubbed from the
  #   reason, wherever in it it sits.
  # - A redirect. Req follows one by default and strips only
  #   `authorization` when the host changes, so `x-api-key` and `api-key`
  #   would go to the new host. No provider API redirects, so no request
  #   follows one: a 3xx is the request's answer.
  #
  # Nothing here holds a `Req.Request`, whose `inspect` redacts only
  # `authorization`: the clients pass headers in, and get back a response
  # (which holds none) or a reason made safe here.
  #
  # A credential is scrubbed whole, before anything is cut: an
  # exception is scrubbed before its message is computed (`inspect`
  # inside a message cuts long values), and a chunk that fails to parse
  # is named by where it failed, never quoted. A provider that quotes a
  # masked form of a key (OpenAI's 401 shows its first and last
  # characters) is left as it is; no part of a key Clementine cut could
  # be.

  alias Clementine.LLM.Error

  @transport_errors [Req.TransportError, Req.HTTPError, Mint.TransportError, Mint.HTTPError]
  @redacted "**redacted**"

  @doc false
  # `Req.post/2` with the options every provider request carries.
  @spec post(String.t(), [{String.t(), String.t()}], keyword()) ::
          {:ok, Req.Response.t()} | {:error, Exception.t()}
  def post(url, headers, opts) do
    Req.post(url, [headers: headers, redirect: false] ++ opts)
  end

  @doc false
  # Runs a synchronous request sent with `headers` and makes its failure
  # safe (`failure/2`). A raise, throw, or exit inside it is an
  # `{:llm_exception, info}`, as `Clementine.LLM.call/5`'s rescue makes
  # one, scrubbed the same way. A stream's request gets the same from
  # `Clementine.LLM.ProviderStream`.
  @spec safely([{String.t(), String.t()}], (-> {:ok, term()} | {:error, term()})) ::
          {:ok, term()} | {:error, term()}
  def safely(headers, request) do
    case request.() do
      {:error, reason} -> {:error, failure(reason, secrets(headers))}
      ok -> ok
    end
  rescue
    exception -> {:error, raised(:error, exception, secrets(headers))}
  catch
    kind, reason -> {:error, raised(kind, reason, secrets(headers))}
  end

  @doc false
  # A raise, throw, or exit on a provider path as an `{:llm_exception,
  # info}`. A raise is named by its module only (a transport exception by
  # its reason too), never its message or fields: a message built from
  # the provider's answer may already be cut where `inspect` stopped,
  # leaving part of a key no scrub can find. A throw's or exit's term is
  # scrubbed of `secrets`.
  @spec raised(:error | :exit | :throw, term(), [String.t()]) :: term()
  def raised(:error, exception, _secrets) do
    if transport_exception?(exception) do
      Error.normalize_exception(:error, exception)
    else
      module = exception.__struct__
      {:llm_exception, %{kind: :error, exception: module, message: "raised #{inspect(module)}"}}
    end
  end

  def raised(kind, reason, secrets),
    do: failure(Error.normalize_exception(kind, scrub(reason, secrets)), secrets)

  @doc false
  # The credential values a request's headers carry: `x-api-key`'s and
  # `api-key`'s, and the token in a bearer `authorization`.
  @spec secrets([{String.t(), String.t()}]) :: [String.t()]
  def secrets(headers) do
    for {name, value} <- headers,
        secret = secret(String.downcase(name), value),
        secret not in [nil, ""],
        uniq: true,
        do: secret
  end

  defp secret(name, value) when name in ["x-api-key", "api-key"], do: value
  defp secret("authorization", "Bearer " <> token), do: token
  defp secret("authorization", value), do: value
  defp secret(_name, _value), do: nil

  @doc false
  # A failed request's reason as it may leave the client: a transport
  # exception as its reason's atom, and every one of `secrets` scrubbed
  # from the rest.
  #
  # A 3xx keeps no body: no request follows it, and its body names where
  # it points, which can carry a token. A streamed error body arrives raw
  # (`decode_body: false`), so it is decoded first where it is JSON: an
  # escaped key (`\/` in a base64 one) is scrubbed as the key it
  # decodes to, and the error reads the provider's message.
  @spec failure(term(), [String.t()]) :: term()
  def failure({:request_failed, reason}, _secrets), do: {:request_failed, reason_name(reason)}

  def failure({:api_error, status, _body}, _secrets) when status in 300..399,
    do: {:api_error, status, nil}

  def failure({:api_error, status, body}, secrets) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> {:api_error, status, scrub(decoded, secrets)}
      {:error, _not_json} -> {:api_error, status, scrub(body, secrets)}
    end
  end

  def failure(reason, secrets), do: scrub(reason, secrets)

  @doc false
  # An exception's message as Clementine may show it: a transport
  # exception by its module and reason's atom, any other by its message.
  @spec message(Exception.t()) :: String.t()
  def message(exception) do
    if transport_exception?(exception) do
      safe = safe_exception(exception)
      "#{inspect(safe.__struct__)}: #{safe.reason}"
    else
      Exception.message(exception)
    end
  end

  @doc false
  # `term` with every transport exception in it cut to its reason's atom
  # (`safe_exception/1`), for a term Clementine inspects into a message
  # or a log: an exit's reason, a tool's or a host's exception.
  @spec safe(term()) :: term()
  def safe(term) do
    cond do
      transport_exception?(term) -> safe_exception(term)
      is_list(term) -> safe_list(term)
      is_tuple(term) -> term |> Tuple.to_list() |> Enum.map(&safe/1) |> List.to_tuple()
      is_map(term) -> :maps.map(fn _key, value -> safe(value) end, term)
      true -> term
    end
  end

  defp safe_list([head | tail]), do: [safe(head) | safe_list(tail)]
  defp safe_list([]), do: []
  defp safe_list(tail), do: safe(tail)

  @doc false
  # Why a provider's chunk is not JSON, by where it failed: never the
  # chunk, which `Jason.DecodeError`'s message and `inspect` quote (and
  # cut), and which can echo the request.
  @spec json_failure(term()) :: String.t()
  def json_failure({:json_decode, reason}), do: json_failure(reason)

  def json_failure(%Jason.DecodeError{position: position, token: token})
      when is_binary(token) and byte_size(token) <= 16,
      do: "invalid JSON at byte #{position}, unexpected #{inspect(token)}"

  def json_failure(%Jason.DecodeError{position: position}),
    do: "invalid JSON at byte #{position}"

  def json_failure(_reason), do: "invalid JSON"

  @doc false
  # Whether `term` is a transport exception, whose message can quote a
  # header's value.
  @spec transport_exception?(term()) :: boolean()
  def transport_exception?(%{__struct__: struct}) when struct in @transport_errors, do: true
  def transport_exception?(_term), do: false

  @doc false
  # A transport failure by name, never its message: a transport
  # exception's reason atom (`:econnrefused`, `:timeout`, and
  # `:invalid_header_value` for Mint's `{:invalid_header_value, name,
  # value}`), an atom reason as it is, and any other exception by its
  # module.
  @spec reason_name(term()) :: atom()
  def reason_name(%{__struct__: struct, reason: reason}) when struct in @transport_errors,
    do: atom_of(reason)

  def reason_name(%{__struct__: struct, __exception__: true}), do: struct
  def reason_name(reason), do: atom_of(reason)

  defp atom_of(reason) when is_atom(reason), do: reason
  defp atom_of(reason) when is_tuple(reason) and is_atom(elem(reason, 0)), do: elem(reason, 0)
  defp atom_of(_reason), do: :transport_error

  @doc false
  # A transport exception with its reason cut to that atom, so the struct
  # still says what failed and holds no header's value.
  @spec safe_exception(Exception.t()) :: Exception.t()
  def safe_exception(exception) do
    if transport_exception?(exception),
      do: %{exception | reason: reason_name(exception)},
      else: exception
  end

  @doc false
  # `term` with every one of `secrets` replaced in every binary it holds:
  # in a map's keys and values (a struct's values), lists, tuples, and an
  # exception's fields. A secret under 8 bytes is no key or token, and is
  # left alone: replacing it would mangle every word it is part of
  # (`"error"`, `"message"`), as `Clementine.Platform.scrub/2` does.
  @spec scrub(term(), [String.t()]) :: term()
  def scrub(term, secrets) do
    case secrets
         |> Enum.filter(&(is_binary(&1) and byte_size(&1) >= 8))
         |> Enum.uniq() do
      [] -> term
      secrets -> do_scrub(term, Enum.sort_by(secrets, &(-byte_size(&1))))
    end
  end

  defp do_scrub(binary, secrets) when is_binary(binary),
    do: Enum.reduce(secrets, binary, &:binary.replace(&2, &1, @redacted, [:global]))

  defp do_scrub(list, secrets) when is_list(list), do: scrub_list(list, secrets)

  defp do_scrub(tuple, secrets) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> Enum.map(&do_scrub(&1, secrets)) |> List.to_tuple()

  defp do_scrub(%{__struct__: _} = struct, secrets),
    do: :maps.map(fn _field, value -> do_scrub(value, secrets) end, struct)

  defp do_scrub(map, secrets) when is_map(map),
    do: Map.new(map, fn {key, value} -> {do_scrub(key, secrets), do_scrub(value, secrets)} end)

  defp do_scrub(other, _secrets), do: other

  # An improper list's tail is no element.
  defp scrub_list([head | tail], secrets),
    do: [do_scrub(head, secrets) | scrub_list(tail, secrets)]

  defp scrub_list([], _secrets), do: []
  defp scrub_list(tail, secrets), do: do_scrub(tail, secrets)
end
