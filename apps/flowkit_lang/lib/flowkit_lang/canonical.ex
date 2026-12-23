defmodule FlowkitLang.Canonical do
  @moduledoc """
  Canonical JSON encoding matching FlowKit's TypeScript `canonicalizeJson`.

  - Object keys sorted lexicographically (by UTF-8 code points).
  - No insignificant whitespace.
  - Integral floats render as integers (`1.0` -> `1`), negative zero -> `0`.
  - Non-integral floats render in shortest round-trip form.
  - Strings escape `"`, `\\`, and control characters below 0x20 (`\\n`, `\\t`,
    `\\u00XX`), leaving all other Unicode literal.
  """

  @spec encode(term()) :: {:ok, String.t()} | {:error, term()}
  def encode(value) do
    {:ok, IO.iodata_to_binary(encode_value(value))}
  catch
    {:unsupported, term} -> {:error, {:unsupported, term}}
  end

  @spec encode!(term()) :: String.t()
  def encode!(value) do
    case encode(value) do
      {:ok, canonical} ->
        canonical

      {:error, reason} ->
        raise ArgumentError, "unsupported canonical JSON value: #{inspect(reason)}"
    end
  end

  defp encode_value(nil), do: "null"
  defp encode_value(true), do: "true"
  defp encode_value(false), do: "false"
  defp encode_value(value) when is_integer(value), do: Integer.to_string(value)

  defp encode_value(value) when is_float(value) do
    if value == :math.floor(value) and abs(value) < 9.007_199_254_740_992e15 do
      Integer.to_string(trunc(value))
    else
      float = :erlang.float_to_binary(value, [:short])
      # Elixir renders "1.0e7"-style shorts without a plus sign; JS keeps it.
      String.replace(float, "e", "e+", global: false)
      |> normalize_exponent()
    end
  end

  defp encode_value(value) when is_binary(value), do: encode_string(value)

  defp encode_value(value) when is_list(value) do
    ["[", value |> Enum.map(&encode_value/1) |> Enum.intersperse(","), "]"]
  end

  defp encode_value(%{} = value) when not is_struct(value) do
    entries =
      value
      |> Enum.map(fn {key, entry} when is_binary(key) -> {key, entry} end)
      |> Enum.sort_by(fn {key, _} -> key end)

    [
      "{",
      entries
      |> Enum.map(fn {key, entry} -> [encode_string(key), ":", encode_value(entry)] end)
      |> Enum.intersperse(","),
      "}"
    ]
  end

  defp encode_value(other), do: throw({:unsupported, other})

  defp normalize_exponent(float) do
    case String.split(float, "e") do
      [mantissa, exponent] ->
        sign = if String.starts_with?(exponent, "-"), do: "-", else: "+"

        digits =
          String.trim_leading(exponent, "-")
          |> String.trim_leading("+")
          |> String.trim_leading("0")

        digits = if digits == "", do: "0", else: digits
        mantissa <> "e" <> sign <> digits

      [mantissa] ->
        mantissa
    end
  end

  defp encode_string(value) do
    escaped =
      value
      |> :unicode.characters_to_list()
      |> Enum.map(&escape_char/1)

    [?", escaped, ?"]
  end

  defp escape_char(?"), do: "\\\""
  defp escape_char(?\\), do: "\\\\"
  defp escape_char(?\n), do: "\\n"
  defp escape_char(?\t), do: "\\t"
  defp escape_char(?\r), do: "\\r"
  defp escape_char(?\b), do: "\\b"
  defp escape_char(?\f), do: "\\f"

  defp escape_char(char) when char < 0x20 do
    "\\u" <> String.pad_leading(Integer.to_string(char, 16), 4, "0")
  end

  defp escape_char(char), do: <<char::utf8>>

  @spec sha256_pin(term()) :: {:ok, String.t()} | {:error, term()}
  def sha256_pin(value) do
    with {:ok, canonical} <- encode(value) do
      {:ok, "sha256:" <> Base.encode16(:crypto.hash(:sha256, canonical), case: :lower)}
    end
  end
end
