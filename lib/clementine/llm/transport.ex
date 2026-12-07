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
    exception ->
      {:error, failure(Error.normalize_exception(:error, exception), secrets(headers))}
  catch
    kind, reason -> {:error, failure(Error.normalize_exception(kind, reason), secrets(headers))}
  end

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
  @spec failure(term(), [String.t()]) :: term()
  def failure({:request_failed, reason}, _secrets), do: {:request_failed, reason_name(reason)}
  def failure(reason, secrets), do: scrub(reason, secrets)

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
  # in maps, lists, tuples, and structs, an exception's fields included.
  @spec scrub(term(), [String.t()]) :: term()
  def scrub(term, secrets) do
    case secrets |> Enum.reject(&(&1 in [nil, ""])) |> Enum.uniq() do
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

  defp do_scrub(map, secrets) when is_map(map) do
    map
    |> Map.to_list()
    |> Map.new(fn {key, value} -> {do_scrub(key, secrets), do_scrub(value, secrets)} end)
  end

  defp do_scrub(other, _secrets), do: other

  # An improper list's tail is no element.
  defp scrub_list([head | tail], secrets),
    do: [do_scrub(head, secrets) | scrub_list(tail, secrets)]

  defp scrub_list([], _secrets), do: []
  defp scrub_list(tail, secrets), do: do_scrub(tail, secrets)
end
