defmodule SymphonyElixir.Codex.DynamicToolTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Codex.DynamicTool

  test "tool_specs advertises the plane_api input contract" do
    assert [
             %{
               "description" => description,
               "inputSchema" => %{
                 "properties" => %{
                   "method" => _,
                   "path" => _,
                   "query" => _,
                   "body" => _
                 },
                 "required" => ["method", "path"],
                 "type" => "object"
               },
               "name" => "plane_api"
             }
           ] = DynamicTool.tool_specs()

    assert description =~ "Plane"
  end

  test "unsupported tools return a failure payload with the supported tool list" do
    response = DynamicTool.execute("not_a_real_tool", %{})

    assert response["success"] == false

    assert Jason.decode!(response["output"]) == %{
             "error" => %{
               "message" => ~s(Unsupported dynamic tool: "not_a_real_tool".),
               "supportedTools" => ["plane_api"]
             }
           }

    assert response["contentItems"] == [
             %{
               "type" => "inputText",
               "text" => response["output"]
             }
           ]
  end

  test "plane_api forwards validated REST requests and returns structured output" do
    test_pid = self()

    response =
      DynamicTool.execute(
        "plane_api",
        %{
          "method" => "get",
          "path" => "/workspaces/acme/projects/project-1/work-items/",
          "query" => %{"expand" => "state,labels"}
        },
        plane_client: fn method, path, opts ->
          send(test_pid, {:plane_client_called, method, path, opts})
          {:ok, %{status: 200, body: %{"results" => []}}}
        end
      )

    assert_received {:plane_client_called, "GET", "/workspaces/acme/projects/project-1/work-items/", [query: %{"expand" => "state,labels"}, body: nil]}

    assert response["success"] == true
    assert Jason.decode!(response["output"]) == %{"status" => 200, "body" => %{"results" => []}}
    assert response["contentItems"] == [%{"type" => "inputText", "text" => response["output"]}]
  end

  test "plane_api supports current user requests and JSON bodies" do
    test_pid = self()

    response =
      DynamicTool.execute(
        "plane_api",
        %{
          "method" => "POST",
          "path" => "/workspaces/acme/projects/project-1/work-items/item-1/comments/",
          "body" => %{"comment_html" => "<p>Done</p>"}
        },
        plane_client: fn method, path, opts ->
          send(test_pid, {:plane_client_called, method, path, opts})
          {:ok, %{status: 201, body: %{"id" => "comment-1"}}}
        end
      )

    assert_received {:plane_client_called, "POST", "/workspaces/acme/projects/project-1/work-items/item-1/comments/", [query: %{}, body: %{"comment_html" => "<p>Done</p>"}]}

    assert response["success"] == true
    assert Jason.decode!(response["output"]) == %{"status" => 201, "body" => %{"id" => "comment-1"}}
  end

  test "plane_api validates required arguments before calling Plane" do
    response =
      DynamicTool.execute(
        "plane_api",
        %{"path" => "/users/me/"},
        plane_client: fn _method, _path, _opts ->
          flunk("plane client should not be called when arguments are invalid")
        end
      )

    assert response["success"] == false

    assert Jason.decode!(response["output"]) == %{
             "error" => %{"message" => "`plane_api.method` must be one of GET, POST, PATCH, or DELETE."}
           }

    blank_path =
      DynamicTool.execute(
        "plane_api",
        %{"method" => "GET", "path" => "   "},
        plane_client: fn _method, _path, _opts ->
          flunk("plane client should not be called when path is blank")
        end
      )

    assert blank_path["success"] == false

    assert Jason.decode!(blank_path["output"]) == %{
             "error" => %{"message" => "`plane_api.path` must be a non-empty path relative to /api/v1."}
           }
  end

  test "plane_api rejects invalid path, query, and body values" do
    absolute_path = DynamicTool.execute("plane_api", %{"method" => "GET", "path" => "https://example.com/api/v1/users/me/"})

    assert Jason.decode!(absolute_path["output"]) == %{
             "error" => %{"message" => "`plane_api.path` must be a relative path starting with `/`."}
           }

    unsupported_path = DynamicTool.execute("plane_api", %{"method" => "GET", "path" => "/admin/"})

    assert Jason.decode!(unsupported_path["output"]) == %{
             "error" => %{"message" => "`plane_api.path` is limited to `/users/me/` and `/workspaces/...` paths."}
           }

    bad_query =
      DynamicTool.execute("plane_api", %{"method" => "GET", "path" => "/users/me/", "query" => ["bad"]})

    assert Jason.decode!(bad_query["output"]) == %{
             "error" => %{"message" => "`plane_api.query` must be a JSON object when provided."}
           }

    bad_body =
      DynamicTool.execute("plane_api", %{"method" => "POST", "path" => "/users/me/", "body" => ["bad"]})

    assert Jason.decode!(bad_body["output"]) == %{
             "error" => %{"message" => "`plane_api.body` must be a JSON object when provided."}
           }
  end

  test "plane_api formats transport and auth failures" do
    missing_token =
      DynamicTool.execute(
        "plane_api",
        %{"method" => "GET", "path" => "/users/me/"},
        plane_client: fn _method, _path, _opts -> {:error, :missing_plane_api_key} end
      )

    assert missing_token["success"] == false

    assert Jason.decode!(missing_token["output"]) == %{
             "error" => %{
               "message" => "Symphony is missing Plane auth. Set `tracker.api_key` in `WORKFLOW.md` or export `PLANE_API_KEY`."
             }
           }

    status_error =
      DynamicTool.execute(
        "plane_api",
        %{"method" => "GET", "path" => "/users/me/"},
        plane_client: fn _method, _path, _opts -> {:error, {:plane_api_status, 503}} end
      )

    assert Jason.decode!(status_error["output"]) == %{
             "error" => %{
               "message" => "Plane API request failed with HTTP 503.",
               "status" => 503
             }
           }

    request_error =
      DynamicTool.execute(
        "plane_api",
        %{"method" => "GET", "path" => "/users/me/"},
        plane_client: fn _method, _path, _opts -> {:error, {:plane_api_request, :timeout}} end
      )

    assert Jason.decode!(request_error["output"]) == %{
             "error" => %{
               "message" => "Plane API request failed before receiving a successful response.",
               "reason" => ":timeout"
             }
           }
  end

  test "plane_api formats unexpected failures from the client" do
    response =
      DynamicTool.execute(
        "plane_api",
        %{"method" => "GET", "path" => "/users/me/"},
        plane_client: fn _method, _path, _opts -> {:error, :boom} end
      )

    assert response["success"] == false

    assert Jason.decode!(response["output"]) == %{
             "error" => %{
               "message" => "Plane API tool execution failed.",
               "reason" => ":boom"
             }
           }
  end

  test "plane_api falls back to inspect for non-JSON payloads" do
    response =
      DynamicTool.execute(
        "plane_api",
        %{"method" => "GET", "path" => "/users/me/"},
        plane_client: fn _method, _path, _opts -> {:ok, :ok} end
      )

    assert response["success"] == true
    assert response["output"] == ":ok"
  end
end
