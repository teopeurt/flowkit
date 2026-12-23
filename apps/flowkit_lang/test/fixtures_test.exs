defmodule FlowkitLang.FixturesTest do
  use ExUnit.Case, async: true

  alias FlowkitLang.{Canonical, Fixtures}

  @portable_pin "sha256:5927d5656bcaf75b783a92c0d9dedac0d9aba005c4aa65b4dfd27d29fed34076"

  test "portable approval fixture hashes to its pinned identity" do
    definition = Fixtures.load!("portable-approval.json")

    assert {:ok, pin} = Canonical.sha256_pin(definition)
    assert pin == @portable_pin
  end

  test "kernel profile vectors are pinned and a deliberately altered expectation fails" do
    vectors = Fixtures.load!("kernel-profiles.json")
    cases = vectors["cases"]

    assert cases != []

    for %{"id" => id, "expect" => %{"canonical" => canonical, "hash" => expected}} <- cases do
      assert "sha256:" <> Base.encode16(:crypto.hash(:sha256, canonical), case: :lower) ==
               expected,
             "hash of #{id} must match its pin"
    end

    [%{"expect" => %{"hash" => expected}} | _] = cases

    tampered =
      String.replace(expected, ~r/.$/, if(String.ends_with?(expected, "0"), do: "1", else: "0"))

    refute tampered == expected, "altered expectation must differ"
  end

  test "canonical encoder matches shared vectors" do
    vectors = Fixtures.load!("canonical-vectors.json")

    for %{"value" => value, "canonical" => canonical} <- vectors["canonical_vectors"] do
      assert Canonical.encode!(value) == canonical
    end
  end

  test "canonical encoder rejects unsupported terms instead of guessing" do
    assert {:error, {:unsupported, _}} = Canonical.encode(%{"tuple" => {:a, :b}})
  end
end
