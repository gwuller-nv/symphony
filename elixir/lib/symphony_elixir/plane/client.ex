defmodule SymphonyElixir.Plane.Client do
  @moduledoc """
  Plane REST client for polling and mutating project work items.
  """

  require Logger
  alias SymphonyElixir.{Config, Tracker.Issue}

  @page_size 100
  @work_item_expand "state,labels,assignees,project"
  @max_error_body_log_bytes 1_000
  @allowed_dynamic_methods ~w(GET POST PATCH DELETE)

  @type request_result :: {:ok, %{status: non_neg_integer(), body: term()}} | {:error, term()}

  @spec fetch_candidate_issues() :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_candidate_issues, do: fetch_candidate_issues([])

  @spec fetch_candidate_issues(keyword()) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_candidate_issues(opts) when is_list(opts) do
    tracker = Config.settings!().tracker

    with :ok <- validate_tracker_settings(tracker),
         {:ok, context} <- normalization_context(tracker, opts, resolve_assignee?: true),
         {:ok, issues} <- fetch_project_work_items(tracker, opts),
         active_states <- state_set(tracker.active_states) do
      issues
      |> Enum.map(&normalize_work_item(&1, context))
      |> Enum.reject(&is_nil/1)
      |> Enum.filter(&state_member?(&1.state, active_states))
      |> then(&{:ok, &1})
    end
  end

  @spec fetch_issues_by_states([String.t()]) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issues_by_states(state_names), do: fetch_issues_by_states(state_names, [])

  @spec fetch_issues_by_states([String.t()], keyword()) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issues_by_states(state_names, opts) when is_list(state_names) and is_list(opts) do
    requested_states =
      state_names
      |> Enum.map(&to_string/1)
      |> Enum.uniq()

    if requested_states == [] do
      {:ok, []}
    else
      tracker = Config.settings!().tracker

      with :ok <- validate_tracker_settings(tracker),
           {:ok, context} <- normalization_context(tracker, opts, resolve_assignee?: false),
           {:ok, issues} <- fetch_project_work_items(tracker, opts),
           requested_state_set <- state_set(requested_states) do
        issues
        |> Enum.map(&normalize_work_item(&1, context))
        |> Enum.reject(&is_nil/1)
        |> Enum.filter(&state_member?(&1.state, requested_state_set))
        |> then(&{:ok, &1})
      end
    end
  end

  @spec fetch_issue_states_by_ids([String.t()]) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issue_states_by_ids(issue_ids), do: fetch_issue_states_by_ids(issue_ids, [])

  @spec fetch_issue_states_by_ids([String.t()], keyword()) :: {:ok, [Issue.t()]} | {:error, term()}
  def fetch_issue_states_by_ids(issue_ids, opts) when is_list(issue_ids) and is_list(opts) do
    ids = Enum.uniq(issue_ids)

    case ids do
      [] ->
        {:ok, []}

      ids ->
        tracker = Config.settings!().tracker

        with :ok <- validate_tracker_settings(tracker),
             {:ok, context} <- normalization_context(tracker, opts, resolve_assignee?: true),
             {:ok, issues} <- fetch_work_items_by_ids(tracker, ids, context, opts) do
          issues
          |> sort_issues_by_requested_ids(issue_order_index(ids))
          |> then(&{:ok, &1})
        end
    end
  end

  @spec create_comment(String.t(), String.t()) :: :ok | {:error, term()}
  def create_comment(issue_id, body), do: create_comment(issue_id, body, [])

  @spec create_comment(String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def create_comment(issue_id, body, opts)
      when is_binary(issue_id) and is_binary(body) and is_list(opts) do
    tracker = Config.settings!().tracker

    with :ok <- validate_tracker_settings(tracker),
         path <- project_path(tracker, "/work-items/#{encode_path_segment(issue_id)}/comments/"),
         {:ok, _response} <-
           request(
             "POST",
             path,
             Keyword.merge(opts,
               body: %{
                 "comment_html" => body_to_comment_html(body)
               }
             )
           ) do
      :ok
    end
  end

  @spec update_issue_state(String.t(), String.t()) :: :ok | {:error, term()}
  def update_issue_state(issue_id, state_name), do: update_issue_state(issue_id, state_name, [])

  @spec update_issue_state(String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def update_issue_state(issue_id, state_name, opts)
      when is_binary(issue_id) and is_binary(state_name) and is_list(opts) do
    tracker = Config.settings!().tracker

    with :ok <- validate_tracker_settings(tracker),
         {:ok, state_id} <- resolve_state_id(tracker, state_name, opts),
         {:ok, _response} <-
           request("PATCH", project_path(tracker, "/work-items/#{encode_path_segment(issue_id)}/"), Keyword.merge(opts, body: %{"state" => state_id})) do
      :ok
    end
  end

  @spec request(String.t(), String.t(), keyword()) :: request_result()
  def request(method, path, opts \\ [])
      when is_binary(method) and is_binary(path) and is_list(opts) do
    method = String.upcase(method)

    if method in @allowed_dynamic_methods do
      do_request(method, path, opts)
    else
      {:error, {:unsupported_plane_method, method}}
    end
  end

  @doc false
  @spec normalize_work_item_for_test(map(), map()) :: Issue.t() | nil
  def normalize_work_item_for_test(work_item, context \\ %{}) when is_map(work_item) and is_map(context) do
    defaults = %{
      assignee_filter: nil,
      label_map: %{},
      state_map: %{},
      project_identifier: "TEST",
      tracker: nil
    }

    normalize_work_item(work_item, Map.merge(defaults, context))
  end

  @doc false
  @spec next_page_cursor_for_test(map()) :: {:ok, String.t()} | :done | {:error, term()}
  def next_page_cursor_for_test(page_info) when is_map(page_info), do: next_page_cursor(page_info)

  @doc false
  @spec merge_issue_pages_for_test([[Issue.t()]]) :: [Issue.t()]
  def merge_issue_pages_for_test(issue_pages) when is_list(issue_pages) do
    issue_pages
    |> Enum.reduce([], &prepend_page_issues/2)
    |> finalize_paginated_issues()
  end

  defp do_request(method, path, opts) do
    request_fun = Keyword.get(opts, :request_fun, &Req.request/1)

    with {:ok, headers} <- rest_headers(),
         {:ok, url} <- build_url(path),
         {:ok, req_opts} <- build_req_opts(method, url, headers, opts),
         {:ok, %{status: status, body: body}} <- request_fun.(req_opts) do
      if status in 200..299 do
        {:ok, %{status: status, body: body}}
      else
        Logger.error("Plane API request failed status=#{status} method=#{method} path=#{path} body=#{summarize_error_body(body)}")
        {:error, {:plane_api_status, status}}
      end
    else
      {:error, reason}
      when reason in [
             :missing_plane_api_key,
             :absolute_plane_api_path,
             :invalid_plane_api_path,
             :invalid_plane_request_body
           ] ->
        {:error, reason}

      {:error, reason} ->
        Logger.error("Plane API request failed method=#{method} path=#{path}: #{inspect(reason)}")
        {:error, {:plane_api_request, reason}}
    end
  end

  defp build_req_opts(method, url, headers, opts) do
    base_opts = [
      method: method |> String.downcase() |> String.to_atom(),
      url: url,
      headers: headers,
      params: Keyword.get(opts, :query, %{}),
      connect_options: [timeout: 30_000]
    ]

    case Keyword.get(opts, :body) do
      nil -> {:ok, base_opts}
      body when is_map(body) -> {:ok, Keyword.put(base_opts, :json, body)}
      _body -> {:error, :invalid_plane_request_body}
    end
  end

  defp rest_headers do
    case Config.settings!().tracker.api_key do
      nil ->
        {:error, :missing_plane_api_key}

      token ->
        {:ok,
         [
           {"X-API-Key", token},
           {"Content-Type", "application/json"}
         ]}
    end
  end

  defp build_url(path) when is_binary(path) do
    cond do
      String.starts_with?(path, "http://") or String.starts_with?(path, "https://") ->
        {:error, :absolute_plane_api_path}

      not String.starts_with?(path, "/") ->
        {:error, :invalid_plane_api_path}

      true ->
        {:ok, normalize_endpoint(Config.settings!().tracker.endpoint) <> path}
    end
  end

  defp normalize_endpoint(endpoint) when is_binary(endpoint) do
    endpoint
    |> String.trim()
    |> String.trim_trailing("/")
  end

  defp validate_tracker_settings(tracker) do
    cond do
      not is_binary(tracker.api_key) ->
        {:error, :missing_plane_api_key}

      not present?(tracker.workspace_slug) ->
        {:error, :missing_plane_workspace_slug}

      not present?(tracker.project_id) ->
        {:error, :missing_plane_project_id}

      true ->
        :ok
    end
  end

  defp fetch_project_work_items(tracker, opts) do
    fetch_paginated(
      project_path(tracker, "/work-items/"),
      %{"per_page" => @page_size, "expand" => @work_item_expand},
      opts
    )
  end

  defp fetch_work_items_by_ids(tracker, ids, context, opts) do
    Enum.reduce_while(ids, {:ok, []}, fn id, {:ok, acc} ->
      tracker
      |> fetch_work_item_by_id(id, context, opts)
      |> reduce_fetched_work_item(acc)
    end)
    |> case do
      {:ok, issues} -> {:ok, Enum.reverse(issues)}
      error -> error
    end
  end

  defp fetch_work_item_by_id(tracker, id, context, opts) do
    path = project_path(tracker, "/work-items/#{encode_path_segment(id)}/")

    case request("GET", path, Keyword.merge(opts, query: %{"expand" => @work_item_expand})) do
      {:ok, %{body: work_item}} when is_map(work_item) ->
        {:ok, normalize_work_item(work_item, context)}

      {:error, {:plane_api_status, 404}} ->
        {:ok, nil}

      {:error, reason} ->
        {:error, reason}

      _unknown ->
        {:error, :plane_unknown_payload}
    end
  end

  defp reduce_fetched_work_item({:ok, %Issue{} = issue}, acc), do: {:cont, {:ok, [issue | acc]}}
  defp reduce_fetched_work_item({:ok, nil}, acc), do: {:cont, {:ok, acc}}
  defp reduce_fetched_work_item({:error, reason}, _acc), do: {:halt, {:error, reason}}

  defp fetch_paginated(path, base_query, opts, cursor \\ nil, acc_issues \\ []) do
    query =
      base_query
      |> maybe_put_query_value("cursor", cursor)

    with {:ok, %{body: body}} <- request("GET", path, Keyword.merge(opts, query: query)),
         {:ok, issues, page_info} <- decode_page_response(body) do
      updated_acc = prepend_page_issues(issues, acc_issues)

      case next_page_cursor(page_info) do
        {:ok, next_cursor} ->
          fetch_paginated(path, base_query, opts, next_cursor, updated_acc)

        :done ->
          {:ok, finalize_paginated_issues(updated_acc)}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp decode_page_response(%{"results" => results} = page) when is_list(results) do
    {:ok, results,
     %{
       next_page_results: page["next_page_results"] == true,
       next_cursor: page["next_cursor"]
     }}
  end

  defp decode_page_response(results) when is_list(results) do
    {:ok, results, %{next_page_results: false, next_cursor: nil}}
  end

  defp decode_page_response(_unknown), do: {:error, :plane_unknown_payload}

  defp next_page_cursor(%{next_page_results: true, next_cursor: cursor})
       when is_binary(cursor) and byte_size(cursor) > 0 do
    {:ok, cursor}
  end

  defp next_page_cursor(%{next_page_results: true}), do: {:error, :plane_missing_next_cursor}
  defp next_page_cursor(_), do: :done

  defp prepend_page_issues(issues, acc_issues) when is_list(issues) and is_list(acc_issues) do
    Enum.reverse(issues, acc_issues)
  end

  defp finalize_paginated_issues(acc_issues) when is_list(acc_issues), do: Enum.reverse(acc_issues)

  defp normalization_context(tracker, opts, resolve_assignee?: resolve_assignee?) do
    with {:ok, state_map} <- fetch_state_map(tracker, opts),
         {:ok, label_map} <- fetch_label_map(tracker, opts),
         {:ok, project_identifier} <- resolve_project_identifier(tracker, opts),
         {:ok, assignee_filter} <- routing_assignee_filter(tracker, opts, resolve_assignee?) do
      {:ok,
       %{
         assignee_filter: assignee_filter,
         label_map: label_map,
         state_map: state_map,
         project_identifier: project_identifier,
         tracker: tracker
       }}
    end
  end

  defp fetch_state_map(tracker, opts) do
    with {:ok, states} <- fetch_paginated(project_path(tracker, "/states/"), %{"per_page" => @page_size}, opts) do
      {:ok, Map.new(states, fn state -> {state["id"], state["name"]} end)}
    end
  end

  defp fetch_label_map(tracker, opts) do
    with {:ok, labels} <- fetch_paginated(project_path(tracker, "/labels/"), %{"per_page" => @page_size}, opts) do
      {:ok, Map.new(labels, fn label -> {label["id"], label["name"]} end)}
    end
  end

  defp resolve_project_identifier(%{project_identifier: identifier}, _opts) when is_binary(identifier) and identifier != "" do
    {:ok, identifier}
  end

  defp resolve_project_identifier(tracker, opts) do
    case request("GET", project_path(tracker, "/"), opts) do
      {:ok, %{body: %{"identifier" => identifier}}} when is_binary(identifier) and identifier != "" ->
        {:ok, identifier}

      {:ok, _body} ->
        {:ok, nil}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp routing_assignee_filter(_tracker, _opts, false), do: {:ok, nil}

  defp routing_assignee_filter(tracker, opts, true) do
    case tracker.assignee do
      nil ->
        {:ok, nil}

      assignee ->
        build_assignee_filter(assignee, opts)
    end
  end

  defp build_assignee_filter(assignee, opts) when is_binary(assignee) do
    case normalize_match_value(assignee) do
      nil ->
        {:ok, nil}

      "me" ->
        resolve_current_user_assignee_filter(opts)

      normalized ->
        {:ok, %{configured_assignee: assignee, match_values: MapSet.new([normalized])}}
    end
  end

  defp resolve_current_user_assignee_filter(opts) do
    case request("GET", "/users/me/", opts) do
      {:ok, %{body: %{"id" => user_id}}} when is_binary(user_id) and user_id != "" ->
        {:ok, %{configured_assignee: "me", match_values: MapSet.new([user_id])}}

      {:ok, _body} ->
        {:error, :missing_plane_current_user_identity}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp normalize_work_item(work_item, context) when is_map(work_item) do
    assignees = Map.get(work_item, "assignees")

    %Issue{
      id: work_item["id"],
      identifier: work_item_identifier(work_item, context),
      title: work_item["name"],
      description: work_item["description_stripped"] || work_item["description_html"],
      priority: parse_priority(work_item["priority"]),
      state: state_name(work_item["state"], context.state_map),
      branch_name: nil,
      url: work_item["url"] || work_item_api_url(work_item, context),
      assignee_id: assignees |> assignee_ids() |> List.first(),
      blocked_by: [],
      labels: label_names(work_item["labels"], context.label_map),
      assigned_to_worker: assigned_to_worker?(assignees, context.assignee_filter),
      created_at: parse_datetime(work_item["created_at"]),
      updated_at: parse_datetime(work_item["updated_at"])
    }
  end

  defp normalize_work_item(_work_item, _context), do: nil

  defp work_item_identifier(%{"identifier" => identifier}, _context) when is_binary(identifier) and identifier != "" do
    identifier
  end

  defp work_item_identifier(%{"sequence_id" => sequence_id} = work_item, context)
       when is_integer(sequence_id) or is_binary(sequence_id) do
    case project_identifier(work_item, context) do
      identifier when is_binary(identifier) and identifier != "" -> "#{identifier}-#{sequence_id}"
      _ -> to_string(sequence_id)
    end
  end

  defp work_item_identifier(%{"id" => id}, _context), do: id
  defp work_item_identifier(_work_item, _context), do: nil

  defp project_identifier(%{"project" => %{"identifier" => identifier}}, _context), do: identifier
  defp project_identifier(_work_item, %{project_identifier: identifier}), do: identifier

  defp work_item_api_url(%{"id" => id}, %{tracker: tracker}) when is_binary(id) and is_map(tracker) do
    normalize_endpoint(tracker.endpoint) <> project_path(tracker, "/work-items/#{encode_path_segment(id)}/")
  end

  defp work_item_api_url(_work_item, _context), do: nil

  defp state_name(%{"name" => name}, _state_map), do: name

  defp state_name(state_id, state_map) when is_binary(state_id) and is_map(state_map) do
    Map.get(state_map, state_id, state_id)
  end

  defp state_name(_state, _state_map), do: nil

  defp label_names(labels, label_map) when is_list(labels) do
    labels
    |> Enum.map(&label_name(&1, label_map))
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&(String.trim(&1) |> String.downcase()))
  end

  defp label_names(_labels, _label_map), do: []

  defp label_name(%{"name" => name}, _label_map) when is_binary(name), do: name
  defp label_name(label_id, label_map) when is_binary(label_id) and is_map(label_map), do: Map.get(label_map, label_id, label_id)
  defp label_name(_label, _label_map), do: nil

  defp assignee_ids(assignees) when is_list(assignees) do
    assignees
    |> Enum.map(&assignee_id/1)
    |> Enum.reject(&is_nil/1)
  end

  defp assignee_ids(_assignees), do: []

  defp assignee_id(%{"id" => id}) when is_binary(id), do: id
  defp assignee_id(id) when is_binary(id), do: id
  defp assignee_id(_assignee), do: nil

  defp assignee_match_values(%{} = assignee) do
    [assignee["id"], assignee["email"]]
    |> Enum.map(&normalize_match_value/1)
    |> Enum.reject(&is_nil/1)
  end

  defp assignee_match_values(value) when is_binary(value) do
    case normalize_match_value(value) do
      nil -> []
      normalized -> [normalized]
    end
  end

  defp assignee_match_values(_assignee), do: []

  defp assigned_to_worker?(_assignees, nil), do: true

  defp assigned_to_worker?(assignees, %{match_values: match_values})
       when is_list(assignees) and is_struct(match_values, MapSet) do
    Enum.any?(assignees, fn assignee ->
      assignee
      |> assignee_match_values()
      |> Enum.any?(&MapSet.member?(match_values, &1))
    end)
  end

  defp assigned_to_worker?(_assignees, _assignee_filter), do: false

  defp resolve_state_id(tracker, state_name, opts) do
    normalized_state_name = normalize_state(state_name)

    with {:ok, states} <- fetch_paginated(project_path(tracker, "/states/"), %{"per_page" => @page_size}, opts) do
      states
      |> Enum.find(fn %{"name" => name} -> normalize_state(name) == normalized_state_name end)
      |> case do
        %{"id" => state_id} when is_binary(state_id) -> {:ok, state_id}
        _ -> {:error, :plane_state_not_found}
      end
    end
  end

  defp issue_order_index(ids) when is_list(ids) do
    ids
    |> Enum.with_index()
    |> Map.new()
  end

  defp sort_issues_by_requested_ids(issues, issue_order_index)
       when is_list(issues) and is_map(issue_order_index) do
    fallback_index = map_size(issue_order_index)

    Enum.sort_by(issues, fn
      %Issue{id: issue_id} -> Map.get(issue_order_index, issue_id, fallback_index)
      _ -> fallback_index
    end)
  end

  defp state_set(state_names) do
    state_names
    |> Enum.map(&normalize_state/1)
    |> MapSet.new()
  end

  defp state_member?(state_name, state_set) when is_binary(state_name) and is_struct(state_set, MapSet) do
    MapSet.member?(state_set, normalize_state(state_name))
  end

  defp state_member?(_state_name, _state_set), do: false

  defp parse_datetime(nil), do: nil

  defp parse_datetime(raw) do
    case DateTime.from_iso8601(raw) do
      {:ok, dt, _offset} -> dt
      _ -> nil
    end
  end

  defp parse_priority(priority) when priority in ["urgent", "high", "medium", "low", "none"], do: priority
  defp parse_priority(_priority), do: nil

  defp body_to_comment_html(body) when is_binary(body) do
    "<pre>" <> html_escape(body) <> "</pre>"
  end

  defp html_escape(value) when is_binary(value) do
    value
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
    |> String.replace("'", "&#39;")
  end

  defp project_path(tracker, suffix) when is_binary(suffix) do
    "/workspaces/#{encode_path_segment(tracker.workspace_slug)}/projects/#{encode_path_segment(tracker.project_id)}#{suffix}"
  end

  defp encode_path_segment(value) when is_binary(value), do: URI.encode(value, &unreserved_path_char?/1)

  defp unreserved_path_char?(char)
       when char in ?A..?Z or char in ?a..?z or char in ?0..?9 or char in [?-, ?., ?_, ?~],
       do: true

  defp unreserved_path_char?(_char), do: false

  defp normalize_match_value(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      normalized -> normalized
    end
  end

  defp normalize_match_value(_value), do: nil

  defp normalize_state(state_name) when is_binary(state_name) do
    state_name
    |> String.trim()
    |> String.downcase()
  end

  defp normalize_state(_state_name), do: ""

  defp maybe_put_query_value(query, _key, nil), do: query
  defp maybe_put_query_value(query, key, value), do: Map.put(query, key, value)

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(_value), do: false

  defp summarize_error_body(body) when is_binary(body) do
    body
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> truncate_error_body()
    |> inspect()
  end

  defp summarize_error_body(body) do
    body
    |> inspect(limit: 20, printable_limit: @max_error_body_log_bytes)
    |> truncate_error_body()
  end

  defp truncate_error_body(body) when is_binary(body) do
    if byte_size(body) > @max_error_body_log_bytes do
      binary_part(body, 0, @max_error_body_log_bytes) <> "...<truncated>"
    else
      body
    end
  end
end
