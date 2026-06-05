# Getting Started With Plane And Symphony

This guide explains how to connect Symphony to Plane and what changes compared with the earlier Linear-based workflow.

## Plane Setup

1. Create or choose a Plane workspace and project.
2. Create a Plane personal access token from your Plane profile settings.
3. Export the required environment variables:

```bash
export PLANE_API_ENDPOINT="https://api.plane.so/api/v1"
export PLANE_API_KEY="plane_api_..."
export PLANE_WORKSPACE_SLUG="your-workspace"
export PLANE_PROJECT_ID="your-project-uuid"
export PLANE_PROJECT_IDENTIFIER="ENG"
```

For self-hosted Plane, set `PLANE_API_ENDPOINT` to the self-hosted API base, including `/api/v1`.

You can verify auth with:

```bash
curl -H "X-API-Key: $PLANE_API_KEY" "$PLANE_API_ENDPOINT/users/me/"
```

## Symphony Workflow Config

Add Plane tracker settings to `WORKFLOW.md`:

```yaml
tracker:
  kind: plane
  endpoint: $PLANE_API_ENDPOINT
  api_key: $PLANE_API_KEY
  workspace_slug: $PLANE_WORKSPACE_SLUG
  project_id: $PLANE_PROJECT_ID
  project_identifier: $PLANE_PROJECT_IDENTIFIER
  active_states: ["Todo", "In Progress"]
  terminal_states: ["Done", "Cancelled"]
  required_labels: ["symphony"]
```

Symphony polls Plane work items in the configured project, filters them by active state, required labels, and optional assignee, then launches one Codex run per eligible work item.

## Differences From Linear

- Plane uses REST with `X-API-Key`; Linear used GraphQL.
- Plane project selection uses `workspace_slug` and `project_id`; Linear used `project_slug`.
- Plane work items have UUID IDs plus readable identifiers derived from `project_identifier` and `sequence_id`, such as `ENG-123`.
- Plane state updates require Symphony to resolve a state name to a Plane state UUID before PATCHing the work item.
- Plane labels may arrive as IDs, so Symphony resolves project labels before applying `required_labels`.
- Plane blocker/dependency enforcement is disabled in Symphony v1 because the reviewed Plane API docs do not expose an equivalent blocker relation endpoint. Move blocked work to a non-active state so Symphony skips it.
- The Codex app-server dynamic tool is `plane_api`, not `linear_graphql`.

## Agent Tool

When available, `plane_api` accepts constrained requests relative to `/api/v1`:

```json
{
  "method": "GET",
  "path": "/workspaces/your-workspace/projects/your-project-uuid/work-items/",
  "query": {
    "expand": "state,labels,assignees"
  }
}
```

The tool uses Symphony's configured Plane auth. Agents should not read raw Plane tokens from disk.
