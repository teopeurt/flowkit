defmodule FlowkitStore.TaskInputTemplateTest do
  use ExUnit.Case, async: true

  alias FlowkitStore.{Error, TaskInputTemplate}

  @template %{
    "version" => 2,
    "value" => %{"request" => "native-v2", "attempt" => %{"ref" => "$.run.attemptCount"}},
    "attemptSlots" => ["/attempt"]
  }

  test "validate accepts the versioned template with authored attempt slots" do
    assert :ok = TaskInputTemplate.validate(@template)
  end

  test "validate rejects unknown top-level fields (deny-unknown-fields parity)" do
    assert {:error, %Error{kind: :invalid_definition, message: message}} =
             TaskInputTemplate.validate(Map.put(@template, "extra", true))

    assert message =~ "unknown field"
  end

  test "materialized_input freezes authored attempt slots to zero" do
    assert {:ok, %{"request" => "native-v2", "attempt" => 0}} =
             TaskInputTemplate.materialized_input(@template)
  end

  test "materialize_for_attempt substitutes the one-based attempt" do
    assert {:ok, %{"request" => "native-v2", "attempt" => 3}} =
             TaskInputTemplate.materialize_for_attempt(@template, 3)
  end

  test "materialize_for_attempt rejects a zero attempt" do
    assert {:error, %Error{kind: :invalid_binding, message: message}} =
             TaskInputTemplate.materialize_for_attempt(@template, 0)

    assert message =~ "INVALID_ATTEMPT_COUNT"
  end
end
