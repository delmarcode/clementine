defmodule Clementine.LLM.Error do
  @moduledoc false

  alias Clementine.LLM.Transport

  # A transport exception's message can quote a header's value (Mint's
  # `{:invalid_header_value, name, value}`), so one is named by its
  # reason's atom and kept with its reason cut to that atom.
  def normalize_exception(:error, exception) do
    if Transport.transport_exception?(exception) do
      safe = Transport.safe_exception(exception)

      {:llm_exception,
       %{kind: :error, exception: safe, message: "#{inspect(safe.__struct__)}: #{safe.reason}"}}
    else
      {:llm_exception,
       %{kind: :error, exception: exception, message: Exception.message(exception)}}
    end
  end

  def normalize_exception(kind, reason) do
    {:llm_exception, %{kind: kind, reason: reason}}
  end
end
