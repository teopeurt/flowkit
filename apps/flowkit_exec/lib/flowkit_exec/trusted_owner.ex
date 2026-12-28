defmodule FlowkitExec.TrustedOwner do
  @moduledoc """
  Trusted single-owner context for the private Deepkode human Update RPC.

  The private host authenticates with the activity token before any run
  disclosure; the executor then derives the only actor the single-owner host
  may assert: id/role `owner`, organization bound to the request project. Scope
  validation requires the persisted run subject to carry matching `projectId`,
  `cardId` and `organizationId = projectId`. Every failure is typed and fails
  closed; the token never enters this module's output.
  """

  alias FlowkitStore.Error

  @owner_id "owner"
  @owner_role "owner"
  @provenance_kind "private-human-update"

  @doc "The derived authenticated owner actor id."
  def owner_id, do: @owner_id

  @doc "The trusted owner actor for a validated project scope."
  def actor(project_id) when is_binary(project_id) and project_id != "" do
    %{
      "id" => @owner_id,
      "roles" => [@owner_role],
      "organizationId" => project_id
    }
  end

  @doc """
  The authenticated provenance persisted on a private human Update envelope,
  outside the user command: the validated project/card scope and derived owner
  actor. Generic command fields can never supply this value.
  """
  def provenance(project_id, card_id)
      when is_binary(project_id) and is_binary(card_id) do
    %{
      "kind" => @provenance_kind,
      "projectId" => project_id,
      "cardId" => card_id,
      "actor" => actor(project_id)
    }
  end

  @doc "The interpreter evaluation context for the trusted owner actor."
  def context(project_id) do
    %{
      "actor" => actor(project_id),
      "facts" => %{},
      "priorResult" => nil
    }
  end

  @doc """
  Validates the request scope against the run's persisted subject binding.
  Only an exact `projectId`/`cardId` match with `organizationId = projectId`
  passes; anything missing or mismatched fails closed as permission denied.
  """
  def validate_scope(subject, project_id, card_id)
      when is_map(subject) and is_binary(project_id) and is_binary(card_id) do
    organization_id = subject["organizationId"] || subject["organization_id"]

    cond do
      not nonempty?(project_id) or not nonempty?(card_id) ->
        {:error, permission_error("update project_id and card_id must be non-empty")}

      not nonempty?(subject["projectId"]) ->
        {:error, permission_error("run subject is not bound to a project")}

      subject["projectId"] != project_id ->
        {:error, permission_error("update project_id does not match the bound run subject")}

      not nonempty?(subject["cardId"]) ->
        {:error, permission_error("run subject is not bound to a card")}

      subject["cardId"] != card_id ->
        {:error, permission_error("update card_id does not match the bound run subject")}

      not nonempty?(organization_id) ->
        {:error, permission_error("run subject is not bound to an organization")}

      organization_id != project_id ->
        {:error, permission_error("run subject organizationId must equal projectId")}

      true ->
        :ok
    end
  end

  def validate_scope(_subject, _project_id, _card_id) do
    {:error, permission_error("run subject is not a bound scope map")}
  end

  @doc """
  Resolves the trusted owner evaluation context from a persisted run subject
  and the authenticated provenance persisted on a private queued envelope.
  Absent, malformed or mismatched provenance fails closed; the origin label or
  user command fields never grant owner.
  """
  def resolve_context(subject, %{"kind" => @provenance_kind} = provenance)
      when is_map(subject) do
    project_id = provenance["projectId"]
    card_id = provenance["cardId"]

    with true <- nonempty?(project_id) and nonempty?(card_id),
         :ok <- validate_scope(subject, project_id, card_id),
         true <- provenance["actor"] == actor(project_id) do
      {:ok, context(project_id)}
    else
      {:error, %Error{message: message}} ->
        {:error, message}

      _other ->
        {:error, "trusted owner provenance does not match the bound run scope"}
    end
  end

  def resolve_context(_subject, _provenance) do
    {:error, "trusted owner context requires authenticated provenance"}
  end

  def resolve_context(_subject) do
    {:error, "trusted owner context requires authenticated provenance"}
  end

  defp permission_error(message), do: %Error{kind: :permission_denied, message: message}

  defp nonempty?(value), do: is_binary(value) and String.trim(value) != ""
end
