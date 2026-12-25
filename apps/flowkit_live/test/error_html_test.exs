defmodule FlowkitLive.ErrorHTMLTest do
  use ExUnit.Case, async: true

  alias FlowkitLive.TestErrorHTML

  defp rendered(template) do
    assert {:safe, _} = safe = TestErrorHTML.render(template, %{})
    safe |> Phoenix.HTML.Safe.to_iodata() |> IO.iodata_to_binary()
  end

  test "renders a normal template name safely" do
    assert rendered("404.html") == "<p>Status 404.html</p>"
  end

  test "escapes hostile template strings instead of emitting markup" do
    escaped = rendered("<script>alert(1)</script>")

    assert escaped == "<p>Status &lt;script&gt;alert(1)&lt;/script&gt;</p>"
    refute escaped =~ "<script>"
  end
end
