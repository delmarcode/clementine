defmodule Clementine.LLM.ChatCompletionsStreamParser do
  @moduledoc false

  # Parses OpenAI Chat Completions SSE streams (OpenRouter, Bedrock, Vertex
  # MaaS, and self-hosted OpenAI-compatible servers) into Clementine's
  # provider event tuples. Chunks carry `choices[0].delta`; tool call
  # arguments arrive as string fragments keyed by `index`; the stream closes
  # with a `data: [DONE]` sentinel. SSE comment payloads (OpenRouter
  # keep-alives) carry no data lines and are ignored. A refusal streams as
  # `delta.refusal`: it becomes the turn's text, and the stop reason
  # "refusal". Usage, which the stream reports in its last chunk, leaves
  # in the keys `Clementine.Usage` reads
  # (`Clementine.LLM.ProviderUsage.chat_completions/1`).

  alias Clementine.LLM.ProviderUsage

  defmodule State do
    @moduledoc false
    defstruct buffer: "",
              index_call_ids: %{},
              started_calls: [],
              finish_reason: nil,
              usage: %{},
              refused: false,
              done: false,
              usage_meta: %{}
  end

  # `usage_meta` names the provider and model for the usage normalizer's
  # telemetry; the client passes it.
  def new(usage_meta \\ %{}) do
    %State{usage_meta: usage_meta}
  end

  def parse(%State{buffer: buffer} = state, data) when is_binary(data) do
    full_data = buffer <> data
    {events_data, remaining} = split_events(full_data)
    state = %{state | buffer: remaining}

    Enum.map_reduce(events_data, state, &parse_event/2)
    |> then(fn {event_lists, new_state} -> {List.flatten(event_lists), new_state} end)
  end

  defp parse_event(event_str, state) do
    event_str = String.trim(event_str)

    if event_str == "" do
      {[], state}
    else
      case parse_sse_event(event_str) do
        {:ok, data} ->
          convert_chunk(data, state)

        :done ->
          finish(state)

        :ignore ->
          {[], state}

        {:error, reason} ->
          {[{:error, parse_error("Malformed SSE JSON", reason)}], state}
      end
    end
  end

  defp parse_error(message, reason) do
    %{
      "type" => "stream_parse_error",
      "message" => message,
      "reason" => Clementine.LLM.Transport.json_failure(reason)
    }
  end

  defp split_events(data) do
    parts = String.split(data, "\n\n")

    case parts do
      [] ->
        {[], ""}

      [single] ->
        if String.ends_with?(data, "\n\n") do
          {[single], ""}
        else
          {[], single}
        end

      multiple ->
        if String.ends_with?(data, "\n\n") do
          {multiple, ""}
        else
          {Enum.drop(multiple, -1), List.last(multiple)}
        end
    end
  end

  defp parse_sse_event(event_str) do
    data_lines =
      event_str
      |> String.split("\n")
      |> Enum.filter(&String.starts_with?(&1, "data: "))
      |> Enum.map(&String.replace_prefix(&1, "data: ", ""))

    if data_lines == [] do
      :ignore
    else
      json_str = Enum.join(data_lines, "\n")

      if String.trim(json_str) == "[DONE]" do
        :done
      else
        case Jason.decode(json_str) do
          {:ok, data} -> {:ok, data}
          {:error, reason} -> {:error, {:json_decode, reason}}
        end
      end
    end
  end

  defp convert_chunk(%{"error" => error}, state) when is_map(error) do
    {[{:error, error}], state}
  end

  defp convert_chunk(data, state) do
    state = remember_usage(state, Map.get(data, "usage"))

    case Map.get(data, "choices") do
      [choice | _] ->
        delta = Map.get(choice, "delta") || %{}

        {text_events, state} = text_events(delta, state)
        {tool_events, state} = tool_call_events(Map.get(delta, "tool_calls"), state)
        state = remember_finish_reason(state, Map.get(choice, "finish_reason"))

        {text_events ++ tool_events, state}

      _ ->
        {[], state}
    end
  end

  defp text_events(delta, state) do
    case delta do
      %{"content" => text} when is_binary(text) and text != "" ->
        {[{:text_delta, text}], state}

      %{"refusal" => text} when is_binary(text) and text != "" ->
        {[{:text_delta, text}], %{state | refused: true}}

      _other ->
        {[], state}
    end
  end

  defp tool_call_events(nil, state), do: {[], state}

  defp tool_call_events(tool_calls, state) when is_list(tool_calls) do
    Enum.map_reduce(tool_calls, state, &tool_call_event/2)
    |> then(fn {event_lists, state} -> {List.flatten(event_lists), state} end)
  end

  defp tool_call_events(_other, state), do: {[], state}

  defp string_or(value, _default) when is_binary(value) and value != "", do: value
  defp string_or(_value, default), do: default

  defp tool_call_event(call, state) do
    index = Map.get(call, "index", 0)
    function = Map.get(call, "function") || %{}
    arguments = Map.get(function, "arguments")

    {start_events, state} =
      case Map.get(state.index_call_ids, index) do
        nil ->
          # Only a string id or name is kept: anything else in them is not
          # the API's, and would reach the engine as it stands.
          call_id = string_or(Map.get(call, "id"), "tool_call_#{index}")
          name = string_or(Map.get(function, "name"), "unknown")

          {[{:tool_use_start, call_id, name}],
           %{
             state
             | index_call_ids: Map.put(state.index_call_ids, index, call_id),
               started_calls: state.started_calls ++ [{index, call_id}]
           }}

        _call_id ->
          {[], state}
      end

    call_id = Map.fetch!(state.index_call_ids, index)

    argument_events =
      if is_binary(arguments) and arguments != "" do
        [{:input_json_delta, call_id, arguments}]
      else
        []
      end

    {start_events ++ argument_events, state}
  end

  defp remember_finish_reason(state, reason) when is_binary(reason) do
    %{state | finish_reason: reason}
  end

  defp remember_finish_reason(state, _reason), do: state

  defp remember_usage(state, usage) when is_map(usage), do: %{state | usage: usage}
  defp remember_usage(state, _usage), do: state

  # The [DONE] sentinel closes the message: open tool calls get their
  # content_block_stop, then stop_reason and usage flush in message_delta.
  # A cut answer's last call is the one the cut fell in (a call's
  # arguments end only where the next call or the turn does), so it never
  # closes, and the engine fails the turn on its cut instead of running
  # half a call. A retried stream resets parser state, so `done` only
  # guards duplicate sentinels within one attempt.
  defp finish(%State{done: true} = state), do: {[], state}

  defp finish(state) do
    stop_reason = turn_stop(state)

    closing =
      if stop_reason in ["max_tokens", "incomplete"],
        do: Enum.drop(state.started_calls, -1),
        else: state.started_calls

    stop_events = Enum.map(closing, fn {index, _call_id} -> {:content_block_stop, index} end)

    events =
      stop_events ++
        [
          {:message_delta, delta(stop_reason, state),
           ProviderUsage.chat_completions(state.usage, state.usage_meta)},
          {:message_stop}
        ]

    {events, %{state | done: true}}
  end

  # A reason Clementine does not know keeps its name in the stop details.
  defp delta("incomplete", %State{finish_reason: reason}) when is_binary(reason),
    do: %{"stop_reason" => "incomplete", "stop_details" => %{"finish_reason" => reason}}

  defp delta(stop_reason, _state), do: %{"stop_reason" => stop_reason}

  defp turn_stop(%State{refused: true}), do: "refusal"
  defp turn_stop(%State{finish_reason: reason}) when is_binary(reason), do: stop_reason(reason)
  defp turn_stop(%State{started_calls: started}) when started != [], do: "tool_use"
  defp turn_stop(_state), do: "end_turn"

  @doc false
  # The stop reason a finish reason names (`call/5` reads it too). One
  # Clementine does not know (OpenRouter's "error", a server's own) is
  # "incomplete": never a whole answer, so a final turn that ends on it
  # fails :truncated (Clementine.Error.stopped/2).
  def stop_reason("stop"), do: "end_turn"
  def stop_reason(reason) when reason in ["tool_calls", "function_call"], do: "tool_use"
  def stop_reason("length"), do: "max_tokens"
  def stop_reason("content_filter"), do: "content_filter"
  def stop_reason(reason) when is_binary(reason), do: "incomplete"
end
