defmodule FlowkitLang.ProfileTest do
  use ExUnit.Case, async: true

  alias FlowkitLang.{Canonical, Fixtures, Profile}

  @approval_pin "sha256:5927d5656bcaf75b783a92c0d9dedac0d9aba005c4aa65b4dfd27d29fed34076"

  defp vectors, do: Fixtures.load!("kernel-profiles.json")

  defp decode_case(case) do
    input =
      case case do
        %{"inputJson" => raw} -> Jason.decode!(raw)
        %{"input" => input} -> input
      end

    Profile.decode(input)
  end

  defp accepted_cases, do: Enum.filter(vectors()["cases"], & &1["expect"]["ok"])
  defp rejected_cases, do: Enum.reject(vectors()["cases"], & &1["expect"]["ok"])

  test "portable approval pin is unchanged" do
    assert {:ok, @approval_pin} =
             "portable-approval.json" |> Fixtures.load!() |> Canonical.sha256_pin()
  end

  test "every accepted kernel-profile vector pins the exact canonical bytes and hash" do
    assert accepted_cases() != []

    for case <- accepted_cases() do
      assert {:ok, decoded} = decode_case(case), "case #{case["id"]} must decode"
      assert Atom.to_string(decoded.profile) == case["expect"]["profile"]
      assert decoded.canonical == case["expect"]["canonical"], "canonical bytes for #{case["id"]}"
      assert decoded.pin == case["expect"]["hash"], "pin for #{case["id"]}"
      assert is_map(decoded.definition)
    end
  end

  test "every rejected kernel-profile vector is classified exactly as TS/Rust" do
    assert rejected_cases() != []

    for case <- rejected_cases() do
      assert {:error, error} = decode_case(case), "case #{case["id"]} must be rejected"
      assert error[:ok] == false
      assert error[:kind] == case["expect"]["kind"], "kind for #{case["id"]}: #{inspect(error)}"
      assert error[:code] == case["expect"]["code"], "code for #{case["id"]}: #{inspect(error)}"
      assert error[:path] == case["expect"]["path"], "path for #{case["id"]}: #{inspect(error)}"
    end
  end

  test "omitted and explicit-null optional fields hash distinctly" do
    by_id = Map.new(vectors()["cases"], &{&1["id"], &1})
    assert {:ok, omitted} = by_id |> Map.fetch!("full-omitted-optional") |> decode_case()
    assert {:ok, explicit} = by_id |> Map.fetch!("full-explicit-null") |> decode_case()

    refute omitted.canonical == explicit.canonical
    refute omitted.pin == explicit.pin
  end

  test "tagged-input envelope errors are path-specific" do
    assert {:error, error} = Profile.decode(42)
    assert error.path == "<root>"
    assert error.code == "INVALID_PROFILE_INPUT"

    assert {:error, error} = Profile.decode(%{"profile" => "full"})
    assert error.path == "definition"
    assert error.code == "INVALID_PROFILE_INPUT"

    assert {:error, error} = Profile.decode(%{"definition" => %{"id" => "x"}})
    assert error.path == "profile"
    assert error.code == "INVALID_PROFILE_INPUT"

    assert {:error, error} =
             Profile.decode(%{"profile" => "full", "definition" => %{"id" => "x"}, "extra" => 1})

    assert error.path == "extra"
    assert error.code == "INVALID_PROFILE_INPUT"

    assert {:error, error} = Profile.decode(%{"profile" => "portable", "definition" => %{}})
    assert error.path == "profile"
    assert error.code == "INVALID_PROFILE_INPUT"
  end

  test "a nested unknown field loses to a coexisting parent-level unknown sibling" do
    input = %{
      "profile" => "full",
      "definition" => %{
        "id" => "precedence",
        "version" => 1,
        "roles" => ["author"],
        "initialStage" => "draft",
        "stages" => %{
          "draft" => %{
            "actions" => %{"finish" => %{"to" => "done", "zzzNestedUnknown" => 1}},
            "aaaParentUnknown" => true
          },
          "done" => %{"final" => true}
        }
      }
    }

    assert {:error, error} = Profile.decode(input)
    assert error.kind == "malformed"
    assert error.code == "UNKNOWN_FIELD"
    assert error.path == "stages.draft.aaaParentUnknown"
  end

  test "unknown fields win over a coexisting type-invalid sibling" do
    base = %{
      "id" => "precedence",
      "version" => 1,
      "roles" => ["author"],
      "initialStage" => "draft",
      "stages" => %{
        "draft" => %{"final" => "not-a-boolean", "zzzUnknown" => true, "aaaUnknown" => 1},
        "done" => %{"final" => true}
      }
    }

    assert {:error, error} = Profile.decode(%{"profile" => "full", "definition" => base})
    assert error.code == "UNKNOWN_FIELD"
    assert error.path == "stages.draft.aaaUnknown"

    without_unknowns =
      put_in(base, ["stages", "draft"], %{
        "final" => "not-a-boolean",
        "actions" => %{"finish" => %{"to" => "done"}}
      })

    assert {:error, error} =
             Profile.decode(%{"profile" => "full", "definition" => without_unknowns})

    assert error.code == "INVALID_DEFINITION"
    assert error.path == "stages.draft.final"
  end

  test "root-level unknown field wins over a stage-level unknown field" do
    input = %{
      "profile" => "full",
      "definition" => %{
        "id" => "precedence",
        "version" => 1,
        "roles" => ["author"],
        "initialStage" => "draft",
        "stages" => %{"draft" => %{"steaddy" => true}, "done" => %{"final" => true}},
        "unexpectedRoot" => true
      }
    }

    assert {:error, error} = Profile.decode(input)
    assert error.code == "UNKNOWN_FIELD"
    assert error.path == "unexpectedRoot"
  end

  test "validated full definitions keep the structure later executor stages need" do
    case = Enum.find(vectors()["cases"], &(&1["id"] == "full-entry-and-sla"))
    assert {:ok, decoded} = decode_case(case)
    definition = decoded.definition

    assert definition.id == "profile-entry-sla"
    assert definition.version == 1
    assert definition.initial_stage == "draft"
    assert definition.initial_status == "pending"
    assert Map.has_key?(definition.tracks, "visibility")

    stage = definition.stages["draft"]
    assert stage.steady == true
    assert [first, second | _] = stage.entry
    assert first.kind == :system
    assert first.ref == "prepareDraft"
    assert second.kind == :ai
    assert second.gate == :auto
    assert second.decide == "approveRule"

    assert stage.entry_notify == %{template: "stageEntered", channels: ["email"], to: ["author"]}

    submit = stage.actions["submit"]
    assert submit.to == "review"
    assert submit.kind == :human
    assert submit.pending_role == "reviewer"
    assert submit.guards == ["hasContent"]
    assert submit.policy == "authorOnly"

    assert submit.notify == [
             %{template: "reviewRequested", channels: ["email"], to: ["reviewer"]}
           ]

    review = definition.stages["review"]
    assert review.sla.after == "72h"
    assert review.sla.escalate == %{notify: "supervisor", action: "publish"}
  end

  test "validated reduced definitions omit full-only constructs" do
    case = Enum.find(vectors()["cases"], &(&1["id"] == "reduced-valid-minimal"))
    assert {:ok, decoded} = decode_case(case)
    assert decoded.profile == :reduced

    stage = decoded.definition.stages["draft"]
    assert Map.has_key?(stage.actions, "finish")
    refute Map.has_key?(stage, :entry)
    refute Map.has_key?(stage, :sla)
    assert decoded.definition.version == 1
  end

  test "legacy FlowState envelope decodes and drops unknown fields" do
    assert {:ok, decoded} = vectors()["wireEnvelopes"]["state"] |> Profile.decode_state()

    assert decoded == %{stage: "draft", status: "pending", pending_role: nil, tracks: %{}}
  end

  test "legacy FlowCommand envelope preserves the JSON payload verbatim" do
    command = vectors()["wireEnvelopes"]["command"]
    assert {:ok, decoded} = Profile.decode_command(command)

    assert decoded.action == "submit"
    assert decoded.actor_id == "author-1"
    assert decoded.comment == "please review"
    assert decoded.payload == command["payload"]
    refute Map.has_key?(decoded, :attachments)

    assert Canonical.encode!(decoded.payload) == vectors()["wireEnvelopes"]["payloadCanonical"]

    assert Canonical.sha256_pin(decoded.payload) ==
             {:ok, vectors()["wireEnvelopes"]["payloadHash"]}
  end

  test "legacy envelope errors are path-specific" do
    assert {:error, error} =
             Profile.decode_state(%{"stage" => 1, "status" => "x", "tracks" => %{}})

    assert error.path == "stage"

    assert {:error, error} = Profile.decode_state(%{"stage" => "s", "status" => "x"})
    assert error.path == "tracks"

    assert {:error, error} =
             Profile.decode_state(%{"stage" => "s", "status" => "x", "tracks" => %{"t" => 1}})

    assert error.path == "tracks.t"

    assert {:error, error} = Profile.decode_command(%{"action" => "submit", "payload" => 1})
    assert error.path == "payload"

    assert {:ok, command} =
             Profile.decode_command(%{"action" => "submit", "actorId" => nil, "payload" => nil})

    assert command.actor_id == nil
    assert command.payload == nil
  end

  test "input strings never become atoms" do
    input = %{
      "profile" => "full",
      "definition" => %{
        "id" => "atoms",
        "version" => 1,
        "roles" => ["weird role ✓"],
        "initialStage" => "weird stage ✓",
        "stages" => %{
          "weird stage ✓" => %{"actions" => %{"fin!sh" => %{"to" => "weird stage ✓"}}},
          "done" => %{"final" => true}
        }
      }
    }

    assert {:ok, decoded} = Profile.decode(input)
    assert Map.has_key?(decoded.definition.stages, "weird stage ✓")
    assert decoded.definition.stages["weird stage ✓"].pending_role == :omitted

    tampered =
      put_in(
        input,
        [
          "definition",
          "stages",
          "weird stage ✓",
          "actions",
          "fin!sh",
          "n0t-atom-⟨⟩"
        ],
        1
      )

    assert {:error, error} = Profile.decode(tampered)
    assert error.code == "UNKNOWN_FIELD"
    assert error.path == "stages.weird stage ✓.actions.fin!sh.n0t-atom-⟨⟩"
    assert is_binary(error.path)
  end
end
