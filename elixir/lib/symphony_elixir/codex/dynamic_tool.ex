defmodule SymphonyElixir.Codex.DynamicTool do
  @moduledoc """
  Executes client-side tool calls requested by Codex app-server turns.
  """

  alias SymphonyElixir.Plane.Client

  @plane_api_tool "plane_api"
  @plane_api_description """
  Execute a constrained REST request against Plane using Symphony's configured auth.
  """
  @plane_api_input_schema %{
    "type" => "object",
    "additionalProperties" => false,
    "required" => ["method", "path"],
    "properties" => %{
      "method" => %{
        "type" => "string",
        "enum" => ["GET", "POST", "PATCH", "DELETE"],
        "description" => "HTTP method for the Plane API request."
      },
      "path" => %{
        "type" => "string",
        "description" => "Path relative to /api/v1, such as /users/me/ or /workspaces/{slug}/projects/{id}/work-items/."
      },
      "query" => %{
        "type" => ["object", "null"],
        "description" => "Optional query parameters.",
        "additionalProperties" => true
      },
      "body" => %{
        "type" => ["object", "null"],
        "description" => "Optional JSON request body.",
        "additionalProperties" => true
      }
    }
  }

  @allowed_methods ~w(GET POST PATCH DELETE)

  @spec execute(String.t() | nil, term(), keyword()) :: map()
  def execute(tool, arguments, opts \\ []) do
    case tool do
      @plane_api_tool ->
        execute_plane_api(arguments, opts)

      other ->
        failure_response(%{
          "error" => %{
            "message" => "Unsupported dynamic tool: #{inspect(other)}.",
            "supportedTools" => supported_tool_names()
          }
        })
    end
  end

  @spec tool_specs() :: [map()]
  def tool_specs do
    [
      %{
        "name" => @plane_api_tool,
        "description" => @plane_api_description,
        "inputSchema" => @plane_api_input_schema
      }
    ]
  end

  defp execute_plane_api(arguments, opts) do
    plane_client = Keyword.get(opts, :plane_client, &Client.request/3)

    with {:ok, method, path, query, body} <- normalize_plane_api_arguments(arguments),
         {:ok, response} <- plane_client.(method, path, query: query, body: body) do
      api_response(response)
    else
      {:error, reason} ->
        failure_response(tool_error_payload(reason))
    end
  end

  defp normalize_plane_api_arguments(arguments) when is_map(arguments) do
    with {:ok, method} <- normalize_method(Map.get(arguments, "method") || Map.get(arguments, :method)),
         {:ok, path} <- normalize_path(Map.get(arguments, "path") || Map.get(arguments, :path)),
         {:ok, query} <- normalize_optional_map(arguments, "query", :query, %{}),
         {:ok, body} <- normalize_optional_map(arguments, "body", :body, nil) do
      {:ok, method, path, query, body}
    end
  end

  defp normalize_plane_api_arguments(_arguments), do: {:error, :invalid_arguments}

  defp normalize_method(method) when is_binary(method) do
    method = String.upcase(String.trim(method))

    if method in @allowed_methods do
      {:ok, method}
    else
      {:error, :invalid_method}
    end
  end

  defp normalize_method(_method), do: {:error, :invalid_method}

  defp normalize_path(path) when is_binary(path) do
    path = String.trim(path)

    cond do
      path == "" ->
        {:error, :missing_path}

      String.starts_with?(path, "http://") or String.starts_with?(path, "https://") ->
        {:error, :invalid_path}

      not String.starts_with?(path, "/") ->
        {:error, :invalid_path}

      allowed_path?(path) ->
        {:ok, path}

      true ->
        {:error, :unsupported_path}
    end
  end

  defp normalize_path(_path), do: {:error, :missing_path}

  defp allowed_path?("/users/me"), do: true
  defp allowed_path?("/users/me/"), do: true
  defp allowed_path?(path), do: String.starts_with?(path, "/workspaces/")

  defp normalize_optional_map(arguments, string_key, atom_key, default) do
    case optional_argument(arguments, string_key, atom_key, default) do
      value when is_map(value) -> {:ok, value}
      nil -> {:ok, nil}
      _value -> {:error, {:invalid_map_argument, string_key}}
    end
  end

  defp optional_argument(arguments, string_key, atom_key, default) do
    cond do
      Map.has_key?(arguments, string_key) -> Map.get(arguments, string_key)
      Map.has_key?(arguments, atom_key) -> Map.get(arguments, atom_key)
      true -> default
    end
  end

  defp api_response(%{status: status, body: body}) when is_integer(status) do
    dynamic_tool_response(true, encode_payload(%{"status" => status, "body" => body}))
  end

  defp api_response(body) do
    dynamic_tool_response(true, encode_payload(body))
  end

  defp failure_response(payload) do
    dynamic_tool_response(false, encode_payload(payload))
  end

  defp dynamic_tool_response(success, output) when is_boolean(success) and is_binary(output) do
    %{
      "success" => success,
      "output" => output,
      "contentItems" => [
        %{
          "type" => "inputText",
          "text" => output
        }
      ]
    }
  end

  defp encode_payload(payload) when is_map(payload) or is_list(payload) do
    Jason.encode!(payload, pretty: true)
  end

  defp encode_payload(payload), do: inspect(payload)

  defp tool_error_payload(:invalid_arguments) do
    %{
      "error" => %{
        "message" => "`plane_api` expects an object with `method`, `path`, and optional `query`/`body` objects."
      }
    }
  end

  defp tool_error_payload(:invalid_method) do
    %{
      "error" => %{
        "message" => "`plane_api.method` must be one of GET, POST, PATCH, or DELETE."
      }
    }
  end

  defp tool_error_payload(:missing_path) do
    %{
      "error" => %{
        "message" => "`plane_api.path` must be a non-empty path relative to /api/v1."
      }
    }
  end

  defp tool_error_payload(:invalid_path) do
    %{
      "error" => %{
        "message" => "`plane_api.path` must be a relative path starting with `/`."
      }
    }
  end

  defp tool_error_payload(:unsupported_path) do
    %{
      "error" => %{
        "message" => "`plane_api.path` is limited to `/users/me/` and `/workspaces/...` paths."
      }
    }
  end

  defp tool_error_payload({:invalid_map_argument, name}) do
    %{
      "error" => %{
        "message" => "`plane_api.#{name}` must be a JSON object when provided."
      }
    }
  end

  defp tool_error_payload(:missing_plane_api_key) do
    %{
      "error" => %{
        "message" => "Symphony is missing Plane auth. Set `tracker.api_key` in `WORKFLOW.md` or export `PLANE_API_KEY`."
      }
    }
  end

  defp tool_error_payload({:plane_api_status, status}) do
    %{
      "error" => %{
        "message" => "Plane API request failed with HTTP #{status}.",
        "status" => status
      }
    }
  end

  defp tool_error_payload({:plane_api_request, reason}) do
    %{
      "error" => %{
        "message" => "Plane API request failed before receiving a successful response.",
        "reason" => inspect(reason)
      }
    }
  end

  defp tool_error_payload(reason) do
    %{
      "error" => %{
        "message" => "Plane API tool execution failed.",
        "reason" => inspect(reason)
      }
    }
  end

  defp supported_tool_names do
    Enum.map(tool_specs(), & &1["name"])
  end
end
