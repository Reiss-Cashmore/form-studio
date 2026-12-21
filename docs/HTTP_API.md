# HTTP API

`form serve-api` serves Form Studio's tools over local HTTP. It is the MCP server's tool layer
(`form/mcp_server.py`) behind HTTP routes: every MCP tool is an endpoint automatically, with the same arguments,
results, refusals and gates. Nothing is re-implemented, so a tool added to MCP is in the API and its spec the next
time the server starts.

```
form serve-api                 # http://127.0.0.1:8765
form serve-api --port 9000
form serve-api --print-token   # the bearer token, then exit
```

On start it prints one JSON line with the URL, the docs, the spec and the token file.

## Authentication

Every `/v1` route needs `Authorization: Bearer <token>`. The token (256 bits) is made on first run and kept in
`<data folder>/http_api_token` with 0600 permissions; a file readable by others is set back to 0600. Delete the file
to make a new token. `/healthz`, `/openapi.json` and `/docs` need no token: they hold no design data.

```
TOKEN=$(form serve-api --print-token)
curl -s -H "Authorization: Bearer $TOKEN" http://127.0.0.1:8765/v1/tools | jq .count
```

## Routes

| Method and path | What it does |
|---|---|
| `GET /openapi.json` | The OpenAPI 3.1 document, generated from the tools' signatures and docstrings |
| `GET /docs` | A static page that reads the spec (served from `form/http_api_docs.html`, no CDN) |
| `GET /healthz` | Liveness |
| `GET /v1/tools` | Every tool with its summary and whether it only reads |
| `POST /v1/tools/{name}` | Call any tool; the body is its arguments as one JSON object. `?async=true` returns a job |
| `GET /v1/jobs/{id}` | Poll a background call (`?wait_s=` waits up to 300 s) |
| `GET /v1/jobs/{id}/events` | The same job as server-sent events: `state`, then `done` or `failed` |
| `GET /v1/overview` | `form_overview` |
| `GET /v1/search?query=` | `search_projects` |
| `POST /v1/projects` | `create_design` |
| `GET /v1/projects/{project}` | `get_project` |
| `POST /v1/projects/{project}/revisions` | `commit_change` (body: `values`, `expect_head`, ...) |
| `GET /v1/projects/{project}/revisions/{a}/diff/{b}` | `compare_revisions` |
| `PATCH /v1/projects/{project}/design` | `edit_design` (body: `ops`, ...) |
| `GET /v1/projects/{project}/render?view=&rev=&highlight=&upto=` | `render`; the PNG itself with `Accept: image/png` or `?format=png` |
| `POST /v1/projects/{project}/export` | `run_pipeline` (STEP, STL, checks) |
| `GET /v1/projects/{project}/jobs/{job}` and `.../events` | `get_job`, polled or streamed |
| `GET /v1/projects/{project}/exports` | The current export files with download URLs |
| `GET /v1/projects/{project}/exports/{key}/{file}` | Download one (`key`: `current` or an export key) |
| `POST /v1/projects/{project}/release-request` | `request_release`: a link a person opens; nothing is approved |

Each resource route is a row in `ALIASES` in `form/http_api.py`: a tool name and how the path, query and body fill
its arguments.

A tool's response is `{"result": ..., "notes": [...], "images": [{"mime_type", "data"}]}`: `result` is the tool's
JSON, `notes` the captions after it, `images` base64 PNGs (sheets, sections, renders).

## Errors

Errors are `{"error": {"code", "message", "hint", "details"}}`. The hint is the tool's own hint: the next call.

| Status | Code | When |
|---|---|---|
| 400 | `refused` | The tool refused (a gate, a constraint, a failing feature) |
| 400 | `invalid_json` | The body is not JSON |
| 401 | `unauthorized` | No or wrong token |
| 403 | `forbidden` | Approval, or CORS preflight from an origin that is not allowed |
| 404 | `unknown_tool`, `not_found` | No such tool, route, project, job or file |
| 413 | `too_large` | The body is over the limit |
| 421 | `bad_host` | The Host header does not name loopback on a loopback bind |
| 422 | `invalid_arguments` | The arguments do not match the tool's schema (`details` names each field) |
| 500 | `internal` | Anything else |

## Security model

- **Loopback only.** The server binds 127.0.0.1. Any other address is refused unless `--allow-remote` is given;
  the token is still required for every `/v1` call. There is no TLS: put a TLS proxy in front of a remote bind.
- **Host check.** On a loopback bind the `Host` header must name loopback, so a web page cannot reach the API through
  DNS rebinding.
- **CORS off.** No CORS headers are sent and preflights are refused. `--cors-origin https://example.test` allows one
  exact origin.
- **Body limit.** 8 MiB by default (`--max-body`); chunked bodies are refused.
- **The same gates as MCP.** The API calls the tools, so their refusals hold: no tool approves a release, and any tool name or path on `/v1` containing `approve` is refused with 403. **D11 (approved by the owner 2026-12-20):** a paired, authenticated client on `form serve` may approve a release, with every gate of `Studio.approve` holding (`override_failures` included); unauthenticated requests get 401, while `form serve-api`'s `/v1` keeps its 403 refusal of any `approve` path (AGENTS.md rule 6 is about agents).
- The token is never logged. `FORM_API_LOG=1` logs the method and path only.

## Limits

- One process, one Studio. The tools' own project locks keep it safe beside the app, MCP servers and the CLI.
- Background jobs started with `?async=true` live in memory (the last 200); pipeline jobs (`get_job`) are on disk.
- Tools that ask the person (`ask_user`, `ask_measurement`) cannot show a card over HTTP; they say so and the caller
  asks itself, as with an MCP client without forms.
- Tools that open windows on this computer (`open_bench`, `open_in`, `open_in_slicer`) do so on the machine running
  the server.
