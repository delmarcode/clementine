defmodule Clementine.Test.CredentialLeak do
  @moduledoc false
  # Asserts that a term, or a string, carries no part of a credential.
  # The canary goes in a key as two fragments (`"sk-ant-" <> a <> bad <>
  # b`), so a key split or escaped around a bad character is still
  # caught. A term is searched as it inspects in full and as its external
  # term format, whose binaries hold their bytes as they are: a key
  # inside a stored error's ETF, or in a binary `inspect` prints as
  # bytes, is found there.

  import ExUnit.Assertions

  @fragments ["Zq7LEAKa", "Wx9CANARYb"]

  @doc "A key around `middle`, made of the canary's fragments."
  def key(middle \\ "-"), do: "sk-ant-" <> Enum.join(@fragments, middle)

  def fragments, do: @fragments

  def refute_leak(term) when is_binary(term) do
    for fragment <- @fragments do
      refute String.contains?(term, fragment), "the credential leaked into: #{term}"
    end

    term
  end

  def refute_leak(term) do
    text = inspect(term, limit: :infinity, printable_limit: :infinity)
    bytes = :erlang.term_to_binary(term)

    for fragment <- @fragments do
      refute String.contains?(text, fragment), "the credential leaked into: #{text}"
      assert :binary.match(bytes, fragment) == :nomatch, "the credential leaked into: #{text}"
    end

    term
  end
end
