defmodule FlowkitExec.FlowDefinition.OrderedJson do
  @moduledoc """
  Order-preserving JSON decoding for definition envelopes.

  The TypeScript kernel publishes definition snapshots through canonical JSON
  (sorted keys), so declaration order — the order `getDeclaredActions` and
  `getActionSourceStages` iterate — is exactly the key order of the fixture
  document. `Jason`/`:json` decode objects into unordered maps, so the parity
  harness parses with this small strict decoder: JSON objects become plain
  string-keyed maps and every object's key order is recorded under its key
  path (`["stages", "draft", "actions"]` → `["submit"]`).

  Strictness matches the kernel: duplicate object keys, trailing content and
  malformed escapes are errors.
  """

  @type orders :: %{list(String.t()) => [String.t()]}

  @spec decode!(String.t()) :: {term(), orders()}
  def decode!(binary) when is_binary(binary) do
    {value, index, orders} = value(binary, 0, [], %{})
    rest = skip_ws_index(binary, index)

    if rest != byte_size(binary) do
      raise ArgumentError, "trailing content after JSON document"
    end

    {value, orders}
  end

  defp value(binary, index, path, orders) do
    index = skip_ws_index(binary, index)
    char = byte_at!(binary, index)

    cond do
      char == ?{ ->
        object(binary, index + 1, path, orders)

      char == ?[ ->
        array(binary, index + 1, path, orders, [])

      char == ?" ->
        {text, index} = string(binary, index + 1)
        {text, index, orders}

      char == ?t ->
        expect(binary, index, "true", true, orders)

      char == ?f ->
        expect(binary, index, "false", false, orders)

      char == ?n ->
        expect(binary, index, "null", nil, orders)

      char == ?- or (char >= ?0 and char <= ?9) ->
        number(binary, index, orders)

      true ->
        raise ArgumentError, "unexpected character #{inspect(<<char>>)} at byte #{index}"
    end
  end

  defp object(binary, index, path, orders) do
    index = skip_ws_index(binary, index)
    char = byte_at!(binary, index)

    if char == ?} do
      {%{}, index + 1, Map.put(orders, path, [])}
    else
      do_object(binary, index, path, orders, [])
    end
  end

  defp do_object(binary, index, path, orders, acc) do
    index = skip_ws_index(binary, index)
    char = byte_at!(binary, index)

    unless char == ?" do
      raise ArgumentError, "expected object key at byte #{index}"
    end

    {key, index} = string(binary, index + 1)
    index = skip_ws_index(binary, index)
    char = byte_at!(binary, index)

    unless char == ?: do
      raise ArgumentError, "expected ':' after key at byte #{index}"
    end

    index = skip_ws_index(binary, index + 1)
    {value, index, orders} = value(binary, index, path ++ [key], orders)
    acc = [{key, value} | acc]
    index = skip_ws_index(binary, index)
    char = byte_at!(binary, index)

    case char do
      ?, ->
        do_object(binary, index + 1, path, orders, acc)

      ?} ->
        keys = for {key, _} <- Enum.reverse(acc), do: key
        {Map.new(acc), index + 1, Map.put(orders, path, keys)}

      _ ->
        raise ArgumentError, "expected ',' or '}' at byte #{index}"
    end
  end

  defp array(binary, index, path, orders, acc) do
    index = skip_ws_index(binary, index)
    char = byte_at!(binary, index)

    if char == ?] do
      {Enum.reverse(acc), index + 1, orders}
    else
      do_array(binary, index, path, orders, acc)
    end
  end

  defp do_array(binary, index, path, orders, acc, element \\ 0)

  defp do_array(binary, index, path, orders, acc, element) do
    {value, index, orders} = value(binary, index, path ++ [Integer.to_string(element)], orders)
    acc = [value | acc]
    index = skip_ws_index(binary, index)
    char = byte_at!(binary, index)

    case char do
      ?, -> do_array(binary, index + 1, path, orders, acc, element + 1)
      ?] -> {Enum.reverse(acc), index + 1, orders}
      _ -> raise ArgumentError, "expected ',' or ']' at byte #{index}"
    end
  end

  defp string(binary, index), do: do_string(binary, index, [])

  defp do_string(binary, index, acc) do
    char = byte_at!(binary, index)

    case char do
      ?" ->
        {IO.iodata_to_binary(Enum.reverse(acc)), index + 1}

      ?\\ ->
        {escaped, index} = escape(binary, index + 1)
        do_string(binary, index, [escaped | acc])

      byte ->
        length = utf8_length(byte)
        do_string(binary, index + length, [:binary.part(binary, index, length) | acc])
    end
  end

  defp escape(binary, index) do
    char = byte_at!(binary, index)

    case char do
      ?" -> {<<?">>, index + 1}
      ?\\ -> {<<"\\">>, index + 1}
      ?/ -> {<<?/>>, index + 1}
      ?b -> {<<"\b">>, index + 1}
      ?f -> {<<"\f">>, index + 1}
      ?n -> {<<"\n">>, index + 1}
      ?r -> {<<"\r">>, index + 1}
      ?t -> {<<"\t">>, index + 1}
      ?u -> unicode_escape(binary, index + 1)
      _ -> raise ArgumentError, "invalid escape at byte #{index}"
    end
  end

  defp unicode_escape(binary, index) do
    {code, index} = hex4(binary, index)

    if code >= 0xD800 and code <= 0xDBFF do
      unless byte_at!(binary, index) == ?\\ do
        raise ArgumentError, "unpaired surrogate escape at byte #{index}"
      end

      unless byte_at!(binary, index + 1) == ?u do
        raise ArgumentError, "unpaired surrogate escape at byte #{index}"
      end

      {low, index} = hex4(binary, index + 2)
      codepoint = 0x10000 + (code - 0xD800) * 0x400 + (low - 0xDC00)
      {<<codepoint::utf8>>, index}
    else
      {<<code::utf8>>, index}
    end
  end

  defp hex4(binary, index) do
    digits = binary_part(binary, index, 4)

    case Integer.parse(digits, 16) do
      {value, ""} -> {value, index + 4}
      _ -> raise ArgumentError, "invalid \\u escape at byte #{index}"
    end
  end

  defp number(binary, index, orders) do
    length = number_length(binary, index, byte_size(binary))
    text = binary_part(binary, index, length)

    value =
      if text =~ "." or text =~ "e" or text =~ "E" do
        {float, ""} = Float.parse(text)
        float
      else
        {integer, ""} = Integer.parse(text)
        integer
      end

    {value, index + length, orders}
  end

  defp number_length(binary, index, size, length \\ 0)

  defp number_length(binary, index, size, length) do
    if index + length < size do
      char = :binary.at(binary, index + length)

      if char in [?0, ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?-, ?+, ?., ?e, ?E] do
        number_length(binary, index, size, length + 1)
      else
        length
      end
    else
      length
    end
  end

  defp expect(binary, index, expected, value, orders) do
    if binary_part(binary, index, byte_size(expected)) == expected do
      {value, index + byte_size(expected), orders}
    else
      raise ArgumentError, "invalid literal at byte #{index}"
    end
  end

  @doc """
  Rebases the orders of an enclosing document onto a nested value, dropping
  every path outside the prefix. Used to hand a scenario array element its own
  definition-level order map.
  """
  @spec subtree(orders(), [String.t()]) :: orders()
  def subtree(orders, prefix) do
    Enum.reduce(orders, %{}, fn {path, keys}, acc ->
      case drop_prefix(path, prefix) do
        nil -> acc
        remaining -> Map.put(acc, remaining, keys)
      end
    end)
  end

  defp drop_prefix(path, prefix) do
    if path |> Enum.take(length(prefix)) == prefix do
      Enum.drop(path, length(prefix))
    end
  end

  defp byte_at!(binary, index) do
    if index < byte_size(binary) do
      :binary.at(binary, index)
    else
      raise ArgumentError, "unexpected end of JSON at byte #{index}"
    end
  end

  defp utf8_length(byte) when byte < 0x80, do: 1
  defp utf8_length(byte) when byte < 0xE0, do: 2
  defp utf8_length(byte) when byte < 0xF0, do: 3
  defp utf8_length(_byte), do: 4

  defp skip_ws_index(binary, index, size \\ nil)

  defp skip_ws_index(binary, index, nil), do: skip_ws_index(binary, index, byte_size(binary))

  defp skip_ws_index(binary, index, size) when index < size do
    case :binary.at(binary, index) do
      char when char in [?\s, ?\t, ?\n, ?\r] -> skip_ws_index(binary, index + 1, size)
      _ -> index
    end
  end

  defp skip_ws_index(_binary, index, size) when index >= size, do: size
end
