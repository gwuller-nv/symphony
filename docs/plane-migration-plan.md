# Plane Migration Plan

## Summary

Replace Linear as Symphony's reference tracker with Plane REST API support. Keep the scheduler/orchestrator contract intact, but swap the tracker adapter, config defaults, dynamic tool, spec text, and user docs from Linear GraphQL concepts to Plane work items.

Plane API sources reviewed:

- Intro/auth/pagination: https://developers.plane.so/api-reference/introduction
- Projects: https://developers.plane.so/api-reference/project/list-projects
- Work items: https://developers.plane.so/api-reference/issue/list-issues
- Work item by ID/identifier: https://developers.plane.so/api-reference/issue/get-issue-detail and https://developers.plane.so/api-reference/issue/get-issue-sequence-id
- States/labels/comments/update/user: https://developers.plane.so/api-reference/state/list-states, https://developers.plane.so/api-reference/label/list-labels, https://developers.plane.so/api-reference/issue-comment/add-issue-comment, https://developers.plane.so/api-reference/issue/update-issue-detail, https://developers.plane.so/api-reference/user/get-current-user

## Linear to Plane Mapping

| Symphony Need | Linear API | Plane API Equivalent | Implementation Decision |
|---|---|---|---|
| Auth check/current user | `viewer` GraphQL query | `GET /api/v1/users/me/` with `X-API-Key` | Use as smoke-test/docs check only; not needed for every poll. |
| Project selection | `project.slugId` filter | `workspace_slug` + `project_id` path params | Require both `tracker.workspace_slug` and `tracker.project_id`; stop using `project_slug`. |
| Candidate issues | `issues(filter: {project, state})` | `GET /workspaces/{workspace_slug}/projects/{project_id}/work-items/` | Page through all project work items with `per_page=100`, `expand=state,labels,assignees`; filter active states client-side by expanded state name. |
| Refresh running issues | `issues(filter: {id: {in: [...]}})` | `GET /workspaces/{workspace_slug}/projects/{project_id}/work-items/{resource_id}/` per ID | Batch by issuing bounded sequential requests; preserve requested ID ordering. |
| Terminal cleanup | Same issue query with terminal states | Same project work item list | Reuse paginated project list and client-side terminal-state filter. |
| Labels | `labels.nodes[].name` | `labels` expansion or IDs plus project label lookup | Build a label ID-to-name cache from `GET /labels/`; normalize names to lowercase for `required_labels`. |
| Assignee routing | `assignee.id` and `viewer.id` | work item `assignees` plus `GET /users/me/` | Support assignee by UUID or `me`; compare against expanded/returned assignee IDs. |
| State transition | Resolve Linear state ID, then `issueUpdate` | `GET /states/` then `PATCH /work-items/{id}/` with `"state": state_id` | Resolve configured state name to Plane state UUID before update. |
| Comment creation | `commentCreate` mutation body markdown | `POST /work-items/{id}/comments/` with `comment_html` | Convert plain/markdown-ish text to escaped HTML paragraph/pre content; do not send raw unescaped HTML from agent text. |
| Issue identifier | `identifier`, e.g. `MT-123` | project identifier + `sequence_id`, e.g. `PROJ-123` | Normalize `identifier` as `project_identifier-sequence_id`; cache project identifier from `GET /projects/` or configured `project_identifier`. |
| Priority | Linear integer | Plane string: `urgent/high/medium/low/none` | Store normalized `priority` as string or `nil`; update spec/type from integer-only. |
| Blockers | Linear inverse relation `blocks` | No documented equivalent in reviewed Plane API | Disable blocker enforcement for Plane v1; `blocked_by` is always `[]`. Teams should use non-active states to pause work. |
| Dynamic tool | `linear_graphql` | Plane REST endpoints | Replace with `plane_api`, a constrained REST tool using configured auth/base URL. |

## Implementation Changes

- Replace Linear-specific modules with Plane equivalents:
  - Create `SymphonyElixir.Plane.Client` for REST requests, pagination, auth headers, response/error mapping, and normalization.
  - Create `SymphonyElixir.Plane.Adapter` implementing the existing `Tracker` behavior.
  - Rename the normalized issue struct to a tracker-neutral module, e.g. `SymphonyElixir.Tracker.Issue`, and update orchestrator/prompt code to use it.
- Update config:
  - Supported tracker kinds: `plane`, `memory`.
  - Default endpoint for Plane: `https://api.plane.so/api/v1`, normalized to avoid duplicate/trailing slashes.
  - Required Plane fields: `tracker.api_key`, `tracker.workspace_slug`, `tracker.project_id`.
  - Optional Plane fields: `tracker.project_identifier`, `tracker.assignee`, `tracker.required_labels`, `tracker.active_states`, `tracker.terminal_states`.
  - Canonical env vars: `PLANE_API_KEY`, `PLANE_WORKSPACE_SLUG`, `PLANE_PROJECT_ID`, optional `PLANE_PROJECT_IDENTIFIER`, optional `PLANE_ASSIGNEE`.
- Update adapter behavior:
  - `fetch_candidate_issues/0`: list paginated project work items, expand `state,labels,assignees`, normalize, filter active states, labels, and assignee locally.
  - `fetch_issues_by_states/1`: same paginated list, filter by requested state names.
  - `fetch_issue_states_by_ids/1`: fetch each work item by UUID, normalize, sort by requested ID order.
  - `create_comment/2`: POST escaped `comment_html`.
  - `update_issue_state/2`: resolve state name through `GET /states/`, then PATCH work item `state`.
- Replace `linear_graphql`:
  - Advertise `plane_api` with input `{ "method": "GET|POST|PATCH|DELETE", "path": "/workspaces/... relative to /api/v1", "query": {}, "body": {} }`.
  - Reject absolute URLs, paths outside `/workspaces/` and `/users/me/`, unsupported methods, and non-object query/body.
  - Return structured success/error JSON using the same dynamic tool response shape.
- Update spec/docs:
  - Rewrite tracker sections from "Linear-compatible" to "Plane-backed REST".
  - Document Plane's `work-items` terminology and note deprecated `/issues/` paths should not be used.
  - Update README/demo language from Linear board to Plane project work items.

## User Documentation

Add a Plane getting-started guide covering:

- Plane setup:
  - Create or identify a Plane workspace and project.
  - Generate a personal access token in Profile Settings and export `PLANE_API_KEY`.
  - Find `workspace_slug` from the Plane URL and `project_id` from Plane API project listing.
- Minimal `WORKFLOW.md` tracker config:

```yaml
tracker:
  kind: plane
  endpoint: $PLANE_API_ENDPOINT
  api_key: $PLANE_API_KEY
  workspace_slug: $PLANE_WORKSPACE_SLUG
  project_id: $PLANE_PROJECT_ID
  project_identifier: ENG
  active_states: ["Todo", "In Progress"]
  terminal_states: ["Done", "Cancelled"]
  required_labels: ["symphony"]
```

- Operational differences from Linear:
  - Plane uses REST and `X-API-Key`; Linear used GraphQL and an authorization token.
  - Plane work items use UUID IDs plus readable `PROJECT-123` identifiers derived from project identifier and sequence ID.
  - Plane state transitions require resolving a state UUID by name.
  - Plane labels may appear as IDs unless expanded/resolved, so Symphony resolves names internally.
  - Linear-style blocker dependencies are not enforced in Plane v1; move blocked work to a non-active state.
  - The agent tool is `plane_api`, not `linear_graphql`.

## Test Plan

- Unit tests:
  - Plane auth header, endpoint normalization, pagination, and error mapping.
  - Work item normalization for expanded and ID-only `state`, `labels`, and `assignees`.
  - State-name resolution and PATCH body for `update_issue_state/2`.
  - Comment HTML escaping and POST body for `create_comment/2`.
  - Config validation for missing `api_key`, `workspace_slug`, and `project_id`.
  - Dynamic tool validation and response formatting for `plane_api`.
- Orchestrator/config tests:
  - `tracker.kind == "plane"` selects Plane adapter.
  - Candidate polling filters active states, required labels, and assignee.
  - Terminal cleanup uses Plane states and removes matching workspaces.
  - Blocker enforcement does not stop Plane work items because `blocked_by` is empty.
- Documentation/spec checks:
  - Update spec assertions expecting `linear` to expect `plane`.
  - Update tests and fixtures containing `linear_graphql`, `LINEAR_API_KEY`, or Linear project URLs.
- Optional live smoke test:
  - With `plane.env`, call `GET /users/me/`, list project work items for configured workspace/project, and fetch one work item by ID if available.

## Assumptions

- Linear is removed as the reference implementation, while the in-memory tracker remains for tests.
- Plane blocker/dependency enforcement is disabled for v1 because no documented blocker relation endpoint was found in the reviewed Plane API docs.
- Plane work item filtering by active/terminal state is done client-side after listing project work items, because the documented list endpoint does not specify state-name filter parameters.
- User-facing docs will use Plane `work-items` endpoints only, not deprecated `/issues/` endpoints.
