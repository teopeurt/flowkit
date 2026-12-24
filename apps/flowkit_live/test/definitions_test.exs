defmodule FlowkitLive.DefinitionsTest do
  use ExUnit.Case, async: false

  alias FlowkitLive.Definitions

  @durable_fixture Path.expand(
                     "../../../test/conformance/fixtures/portable-approval.json",
                     __DIR__
                   )
  @canary "INSPECTOR_PRIVATE_CANARY_DEFINITIONS"

  setup do
    previous = Application.fetch_env(:flowkit_live, :definitions)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:flowkit_live, :definitions, value)
        :error -> Application.delete_env(:flowkit_live, :definitions)
      end
    end)

    :ok
  end

  defp kernel_definition do
    %{
      "id" => "review-flow",
      "version" => 1,
      "initialStage" => "draft",
      "input" => %{"secretInput" => "#{@canary}_INPUT_VALUE"},
      "inputTemplate" => %{"body" => "#{@canary}_TEMPLATE_VALUE"},
      "secret" => "#{@canary}_SECRET_VALUE",
      "actions" => %{
        "escalate" => %{
          "to" => "review",
          "kind" => "system",
          "status" => "escalated",
          "notify" => %{
            "template" => "#{@canary}_GLOBAL_NOTIFY",
            "channels" => ["email"],
            "to" => ["supervisor"]
          }
        }
      },
      "tracks" => %{
        "visibility" => %{"initial" => "private", "values" => ["private", "public"]}
      },
      "stages" => %{
        "draft" => %{
          "pendingRole" => "author",
          "steady" => true,
          "entryNotify" => %{"template" => "#{@canary}_ENTRY_NOTIFY", "channels" => ["email"]},
          "entry" => [
            %{"kind" => "system", "ref" => "prepareDraft"},
            %{"kind" => "ai", "ref" => "reviewDraft", "gate" => "human"},
            %{"kind" => "orchestrate", "ref" => "fanOut", "gate" => "human"}
          ],
          "actions" => %{
            "submit" => %{
              "to" => "review",
              "kind" => "human",
              "status" => "submitted",
              "pendingRole" => "reviewer",
              "policy" => "authorOnly",
              "guards" => ["hasContent"],
              "tracks" => %{"visibility" => "private"},
              "notify" => %{
                "template" => "#{@canary}_ACTION_NOTIFY",
                "channels" => ["email"]
              }
            },
            "touch" => %{"to" => "draft", "kind" => "human"},
            "broken" => %{
              "to" => "review",
              "kind" => %{},
              "guards" => ["ok", 7],
              "tracks" => %{"visibility" => "private", "bad" => %{}}
            }
          }
        },
        "review" => %{
          "pendingRole" => "reviewer",
          "sla" => %{
            "after" => "72h",
            "escalate" => %{"action" => "escalate", "notify" => "supervisor"}
          },
          "actions" => %{
            "publish" => %{
              "to" => "published",
              "kind" => "system",
              "status" => "approved"
            }
          }
        },
        "published" => %{"final" => true},
        "untaken" => %{"entry" => []}
      }
    }
  end

  defp durable_fixture do
    @durable_fixture |> File.read!() |> Jason.decode!()
  end

  test "catalogue fails closed for unset, non-function and invalid entries" do
    Application.delete_env(:flowkit_live, :definitions)
    assert Definitions.catalogue() == []

    Application.put_env(:flowkit_live, :definitions, [
      %{key: "review-flow", label: "Review flow", definition: kernel_definition()}
    ])

    assert Definitions.catalogue() == []

    Application.put_env(:flowkit_live, :definitions, fn _ -> [] end)
    assert Definitions.catalogue() == []

    Application.put_env(:flowkit_live, :definitions, fn -> %{} end)
    assert Definitions.catalogue() == []

    Application.put_env(:flowkit_live, :definitions, fn -> raise "boom" end)
    assert Definitions.catalogue() == []

    Application.put_env(:flowkit_live, :definitions, fn -> throw(:boom) end)
    assert Definitions.catalogue() == []

    valid = %{key: "review-flow", label: "Review flow", definition: kernel_definition()}
    extra = %{key: "extra", label: "Extra", definition: %{}, surprise: "drop"}

    invalid = [
      nil,
      "review-flow",
      %{},
      %{key: "missing-label", definition: %{}},
      %{label: "missing-key", definition: %{}},
      %{key: "missing-definition", label: "Missing definition"},
      %{key: 123, label: "Bad key", definition: %{}},
      %{key: "bad-label", label: :review, definition: %{}},
      %{key: "bad-definition", label: "Bad definition", definition: []}
    ]

    Application.put_env(:flowkit_live, :definitions, fn ->
      [nil, valid, extra, "nope" | invalid]
    end)

    catalogue = Definitions.catalogue()
    assert Enum.map(catalogue, & &1.key) == ["review-flow", "extra"]
    assert Enum.all?(catalogue, &(Map.keys(&1) |> Enum.sort() == [:definition, :key, :label]))
    assert hd(catalogue) == valid
    assert {:ok, ^valid} = Definitions.fetch("review-flow")
    assert {:ok, %{key: "extra", label: "Extra", definition: %{}}} = Definitions.fetch("extra")
    assert :error = Definitions.fetch("missing")
    assert :error = Definitions.fetch(nil)
    assert :error = Definitions.fetch(:review)
  end

  test "statechart projects kernel stages, actions, guards, sla and tracks" do
    assert {:ok, model} = Definitions.statechart(kernel_definition())
    assert model.kind == :kernel
    assert model.initial == "draft"

    ids = Enum.map(model.stages, & &1.id)
    assert Enum.sort(ids) == ["draft", "published", "review", "untaken"]

    draft = Enum.find(model.stages, &(&1.id == "draft"))
    assert draft.initial?
    refute draft.final?
    assert draft.pending_role == "author"
    assert draft.steady?

    assert draft.entry == [
             %{kind: "system", ref: "prepareDraft", gate: nil},
             %{kind: "ai", ref: "reviewDraft", gate: "human"},
             %{kind: "orchestrate", ref: "fanOut", gate: "human"}
           ]

    assert draft.actions |> Enum.map(& &1.name) |> Enum.sort() == ["broken", "submit", "touch"]

    assert Enum.find(draft.actions, &(&1.name == "submit")) == %{
             name: "submit",
             to: "review",
             kind: "human",
             status: "submitted",
             policy: "authorOnly",
             pending_role: "reviewer",
             guards: ["hasContent"],
             tracks: %{"visibility" => "private"},
             self_loop: false
           }

    assert Enum.find(draft.actions, &(&1.name == "touch")).self_loop

    broken = Enum.find(draft.actions, &(&1.name == "broken"))
    assert broken.kind == nil
    assert broken.status == nil
    assert broken.policy == nil
    assert broken.pending_role == nil
    assert broken.guards == ["ok"]
    assert broken.tracks == %{"visibility" => "private"}
    refute broken.self_loop

    review = Enum.find(model.stages, &(&1.id == "review"))
    refute review.initial?
    refute review.final?
    assert review.pending_role == "reviewer"
    assert review.entry == []
    assert review.sla == %{after: "72h", action: "escalate", notify: "supervisor"}

    assert Enum.find(review.actions, &(&1.name == "publish")) == %{
             name: "publish",
             to: "published",
             kind: "system",
             status: "approved",
             policy: nil,
             pending_role: nil,
             guards: [],
             tracks: %{},
             self_loop: false
           }

    published = Enum.find(model.stages, &(&1.id == "published"))
    assert published.final?
    refute published.initial?
    assert published.pending_role == nil
    refute published.steady?
    assert published.entry == []
    assert published.actions == []
    assert published.sla == nil

    untaken = Enum.find(model.stages, &(&1.id == "untaken"))
    refute untaken.initial?
    refute untaken.final?
    refute untaken.steady?
    assert untaken.entry == []
    assert untaken.actions == []

    assert model.global_actions == [
             %{
               name: "escalate",
               to: "review",
               kind: "system",
               status: "escalated",
               policy: nil,
               pending_role: nil,
               guards: [],
               tracks: %{},
               self_loop: false
             }
           ]

    assert model.tracks == [
             %{name: "visibility", initial: "private", values: ["private", "public"]}
           ]
  end

  test "workflow projects kernel entry, action and orchestrate steps" do
    assert {:ok, model} = Definitions.workflow(kernel_definition())
    assert model.kind == :kernel
    assert model.initial == "draft"

    draft = Enum.find(model.stages, &(&1.id == "draft"))
    assert draft.initial?
    refute draft.terminal?
    assert draft.sla == nil

    assert draft.actions |> Enum.map(& &1.name) |> Enum.sort() == ["broken", "submit", "touch"]

    assert draft.steps |> Enum.map(& &1.kind) |> Enum.sort() ==
             ["action", "action", "action", "ai", "orchestrate", "system"]

    assert length(draft.steps) == 6

    assert Enum.find(draft.steps, &(&1.kind == "system")) == %{
             kind: "system",
             ref: "prepareDraft",
             gate: nil
           }

    assert Enum.find(draft.steps, &(&1.kind == "ai")) == %{
             kind: "ai",
             ref: "reviewDraft",
             gate: "human"
           }

    assert Enum.find(draft.steps, &(&1.kind == "orchestrate")) == %{
             kind: "orchestrate",
             ref: "fanOut",
             gate: "human",
             tasks: :dynamic
           }

    assert Enum.find(draft.steps, &(&1.kind == "action" and &1.name == "submit")) == %{
             kind: "action",
             name: "submit",
             action_kind: "human",
             to: "review"
           }

    assert Enum.find(draft.steps, &(&1.kind == "action" and &1.name == "touch")) == %{
             kind: "action",
             name: "touch",
             action_kind: "human",
             to: "draft"
           }

    assert Enum.find(draft.steps, &(&1.kind == "action" and &1.name == "broken")) == %{
             kind: "action",
             name: "broken",
             action_kind: nil,
             to: "review"
           }

    review = Enum.find(model.stages, &(&1.id == "review"))
    assert review.sla == %{after: "72h", action: "escalate", notify: "supervisor"}

    assert review.steps == [
             %{
               kind: "action",
               name: "publish",
               action_kind: "system",
               to: "published"
             }
           ]

    published = Enum.find(model.stages, &(&1.id == "published"))
    assert published.terminal?
    refute published.initial?
    assert published.steps == []
    assert published.actions == []
    assert published.sla == nil

    untaken = Enum.find(model.stages, &(&1.id == "untaken"))
    refute untaken.terminal?
    refute untaken.initial?
    assert untaken.steps == []
    assert untaken.actions == []

    assert model.global_actions == [
             %{
               name: "escalate",
               to: "review",
               kind: "system",
               status: "escalated",
               policy: nil,
               pending_role: nil,
               guards: [],
               tracks: %{},
               self_loop: false
             }
           ]

    assert model.tracks == [
             %{name: "visibility", initial: "private", values: ["private", "public"]}
           ]
  end

  test "kernel detection accepts initial_stage alias" do
    definition = %{
      "initial_stage" => "start",
      "stages" => %{
        "start" => %{"entry" => [%{"kind" => "rule", "ref" => "check"}]},
        "done" => %{"final" => true}
      }
    }

    assert {:ok, statechart} = Definitions.statechart(definition)
    assert statechart.kind == :kernel
    assert statechart.initial == "start"
    assert Enum.any?(statechart.stages, &(&1.id == "start" and &1.initial?))

    assert {:ok, workflow} = Definitions.workflow(definition)
    assert workflow.kind == :kernel
    assert workflow.initial == "start"
    start = Enum.find(workflow.stages, &(&1.id == "start"))
    assert start.steps == [%{kind: "rule", ref: "check", gate: nil}]
    done = Enum.find(workflow.stages, &(&1.id == "done"))
    assert done.terminal?
  end

  test "unsupported formats and malformed definitions fail closed" do
    cases = [
      nil,
      "not a definition",
      [],
      %{},
      %{"stages" => %{}},
      %{"initialStage" => "draft"},
      %{"stages" => "draft", "initialStage" => "draft"},
      %{"stages" => %{"draft" => []}, "initialStage" => "draft"},
      %{
        "format" => "flowkit.durable/v2",
        "initialStage" => "prepare",
        "stages" => %{"prepare" => %{}}
      },
      %{"format" => "flowkit.durable/v1"},
      %{"format" => "flowkit.durable/v1", "stages" => "prepare", "initialStage" => "prepare"},
      %{
        "format" => "flowkit.durable/v1",
        "stages" => %{"prepare" => []},
        "initialStage" => "prepare"
      },
      %{"format" => "flowkit.durable/v1", "stages" => %{}, "initialStage" => 42},
      %{"format" => 42, "initialStage" => "draft", "stages" => %{}},
      %{"format" => nil, "initialStage" => "draft", "stages" => %{}},
      %{"initialStage" => 42, "stages" => %{}},
      %{"initial_stage" => %{}, "stages" => %{}}
    ]

    for definition <- cases do
      assert Definitions.statechart(definition) == {:error, :unsupported}
      assert Definitions.workflow(definition) == {:error, :unsupported}
    end
  end

  test "durable fixture renders workflow operations and rejects statechart" do
    definition = durable_fixture()
    assert {:error, :unsupported} = Definitions.statechart(definition)
    assert {:ok, model} = Definitions.workflow(definition)
    assert model.kind == :durable
    assert model.initial == "prepare"

    assert model.stages |> Enum.map(& &1.id) |> Enum.sort() ==
             ["expired", "prepare", "publish", "sleep"]

    prepare = Enum.find(model.stages, &(&1.id == "prepare"))
    assert prepare.initial?
    refute prepare.terminal?
    assert prepare.actions == []
    assert prepare.sla == nil

    assert prepare.steps == [
             %{
               kind: "activity",
               id: "prepare",
               handler: "prepare.v1",
               next: nil,
               retry: %{max_attempts: 2, backoff_ms: 100, max_backoff_ms: 1000},
               timeout_ms: 5000
             },
             %{
               kind: "waitForEvent",
               id: "approval",
               event_type: "approval.received",
               deadline_ms: 60_000,
               on_success: "sleep",
               on_expiry: "expired"
             }
           ]

    sleep = Enum.find(model.stages, &(&1.id == "sleep"))
    refute sleep.initial?
    refute sleep.terminal?

    assert sleep.steps == [
             %{kind: "sleep", id: "cooldown", duration_ms: 1000, next: "publish"}
           ]

    publish = Enum.find(model.stages, &(&1.id == "publish"))
    refute publish.initial?
    assert publish.terminal?

    assert publish.steps == [
             %{
               kind: "activity",
               id: "publish",
               handler: "publish.v1",
               next: nil,
               retry: %{max_attempts: 1, backoff_ms: 0, max_backoff_ms: 0},
               timeout_ms: 5000
             }
           ]

    expired = Enum.find(model.stages, &(&1.id == "expired"))
    assert expired.terminal?
    refute expired.initial?
    assert expired.steps == []

    assert model.global_actions == []
    assert model.tracks == []

    rendered = inspect(model)
    refute rendered =~ "$.input.request"
    refute rendered =~ "$.run.runId"
    refute rendered =~ "$.activities.prepare.result"
  end

  test "durable unknown operation kinds become explicit placeholders" do
    definition = %{
      "format" => "flowkit.durable/v1",
      "workflowId" => "signals",
      "definitionId" => "signals-v1",
      "version" => 1,
      "initialStage" => "start",
      "input" => %{"secret" => "#{@canary}_DURABLE_INPUT"},
      "inputTemplate" => "#{@canary}_DURABLE_TEMPLATE",
      "secret" => "#{@canary}_DURABLE_SECRET",
      "stages" => %{
        "start" => %{
          "operations" => [
            %{
              "kind" => "signal",
              "id" => "cancel",
              "payload" => %{"body" => "#{@canary}_UNKNOWN_OP_PAYLOAD"}
            },
            %{
              "kind" => "mystery",
              "id" => "m",
              "input" => %{"value" => "#{@canary}_MYSTERY_INPUT"}
            },
            %{
              "kind" => "sleepUntil",
              "id" => "wake",
              "deadlineMs" => 5000,
              "next" => "done",
              "until" => %{"ref" => "#{@canary}_UNTIL_REF"}
            }
          ]
        },
        "done" => %{"terminal" => true}
      }
    }

    assert {:ok, model} = Definitions.workflow(definition)
    assert model.initial == "start"

    start = Enum.find(model.stages, &(&1.id == "start"))
    assert start.initial?
    refute start.terminal?

    assert start.steps == [
             %{kind: "unknown"},
             %{kind: "unknown"},
             %{kind: "sleepUntil", id: "wake", deadline_ms: 5000, next: "done"}
           ]

    refute inspect(model) =~ @canary
  end

  test "payload, template, secret and notify canaries never reach projected models" do
    definition = kernel_definition()

    assert {:ok, statechart} = Definitions.statechart(definition)
    assert {:ok, workflow} = Definitions.workflow(definition)

    for model <- [statechart, workflow] do
      rendered = inspect(model)
      refute rendered =~ @canary
      refute rendered =~ "secretInput"
      refute rendered =~ "inputTemplate"
      refute rendered =~ "template"
    end

    assert inspect(statechart) =~ "visibility"
    assert inspect(workflow) =~ "reviewDraft"
  end
end
