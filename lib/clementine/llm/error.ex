defmodule Clementine.LLM.Error do
  @moduledoc false

  alias Clementine.LLM.Transport

  # A transport exception's message can quote a header's value (Mint's
  # `{:invalid_header_value, name, value}`), so one is named by its
  # reason's atom and kept with its reason cut to that atom.
  def normalize_exception(:error, exception) do
    {:llm_exception,
     %{
       kind: :error,
       exception: Transport.safe_exception(exception),
       message: Transport.message(exception)
     }}
  end

  def normalize_exception(kind, reason) do
    {:llm_exception, %{kind: kind, reason: Transport.safe(reason)}}
  end
end
