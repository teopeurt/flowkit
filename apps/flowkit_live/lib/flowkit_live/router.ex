defmodule FlowkitLive.Router do
  @moduledoc """
  Host router integration for the optional FlowKit Inspector LiveView.

  Import `flowkit_live/1` and call it from a Phoenix browser scope after the
  host has configured its own scope and authorization policy.
  """

  defmacro flowkit_live(path) do
    quote do
      live unquote(path), FlowkitLive.Inspector, :index
      live unquote(path) <> "/definitions", FlowkitLive.Inspector, :definitions
    end
  end
end
