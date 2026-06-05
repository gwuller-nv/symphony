defmodule SymphonyElixir.LiveE2ETest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Plane.Client

  @moduletag :live_e2e
  @moduletag timeout: 120_000

  @live_e2e_skip_reason if(System.get_env("SYMPHONY_RUN_LIVE_E2E") != "1",
                          do: "set SYMPHONY_RUN_LIVE_E2E=1 to enable the real Plane API smoke test"
                        )

  @tag skip: @live_e2e_skip_reason
  test "connects to Plane and polls configured project work items" do
    require_env!("PLANE_API_KEY")
    workspace_slug = require_env!("PLANE_WORKSPACE_SLUG")
    project_id = require_env!("PLANE_PROJECT_ID")
    project_identifier = System.get_env("PLANE_PROJECT_IDENTIFIER") || "PLANE"

    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_api_token: "$PLANE_API_KEY",
      tracker_workspace_slug: workspace_slug,
      tracker_project_id: project_id,
      tracker_project_identifier: project_identifier
    )

    assert {:ok, %{status: 200, body: %{"id" => user_id}}} = Client.request("GET", "/users/me/")
    assert is_binary(user_id)

    assert {:ok, issues} = Client.fetch_candidate_issues()
    assert is_list(issues)
  end

  defp require_env!(name) when is_binary(name) do
    case System.get_env(name) do
      value when is_binary(value) and value != "" -> value
      _ -> flunk("expected #{name} to be set for live Plane API smoke test")
    end
  end
end
