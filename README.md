# Hyde Content Sync Plugin

`hyde.content-sync` is a data-ingestion and publishing pipeline for Hyde sites. It connects to structured content sources, normalises entries, and emits publish-ready Markdown or JSON assets with metadata and media attachments.

## Why it exists
- Teams draft marketing, documentation, or product content in collaborative tools (Notion, Airtable, Contentful) but want Hyde to build the final site.
- Manual copy/paste introduces drift, breaks front matter conventions, and is time-consuming.
- A single pipeline with caching, validation, and observability makes scheduled refreshes safe enough to automate.

## Capabilities
- **Connectors** for Notion databases, Airtable bases, and Contentful entries out of the box; extensible connector registry for custom sources.
- **Token resolution** via environment variables or Hyde secure storage; never store raw credentials on disk.
- **Schema mapping** that converts remote fields into front matter keys and rich body content, with default templates for blog posts, changelog items, and docs pages.
- **Incremental sync** using stored cursors (`since` timestamps and Contentful sync tokens) plus diff-aware writes to avoid touching evergreen articles.
- **Transform pipeline** with ordered steps (`filter`, `map`, `rewrite`, `assets`) to enrich content, rewrite image URLs, or inject computed tags.
- **Dry run + diff views** showing front matter changes before writing to disk; integrates with Hyde UI console and stores latest diff in plugin KV.
- **Smart publishing** that writes Markdown, JSON, or data files to repo paths, preserving manual edits via front matter locks and conflict detection.
- **Status surfaces** that capture last-run time, per-source cursors, and expose freshness via the Hyde status bar.

## Installation
```bash
hyde plugins market install hyde.content-sync
```

After installation run `Content Sync: Initialise Project` to scaffold configuration and secure token storage.

## Configuration files
`content-sync` looks for `hyde.content-sync.json` in the repository root. Example:

```jsonc
{
  "$schema": "https://marketplace.hydeui.com/schemas/content-sync.schema.json",
  "default_output": {
    "format": "markdown",
    "front_matter": "yaml",
    "base_dir": "content"
  },
  "sources": [
    {
      "id": "marketing-notion",
      "type": "notion",
      "token": "env:NOTION_API_TOKEN",
      "database_id": "cc14d9dc9517465eb0f83bd5fd068620",
      "polling": "every-4-hours",
      "filters": {
        "Status": ["Publish", "Scheduled"]
      },
      "mappings": {
        "slug": "fields.Slug",
        "title": "fields.Title",
        "excerpt": "fields.Summary",
        "tags": "fields.Tags",
        "body": "rich_text.Content"
      },
      "output": {
        "dir": "content/posts",
        "template": "blog-post",
        "filename": "{{slug}}.md"
      }
    }
  ],
  "transforms": [
    {
      "match": "marketing-notion",
      "use": "front-matter-date",
      "options": { "field": "Published" }
    },
    {
      "match": "*",
      "use": "asset-downloader",
      "options": { "rewrite_to": "/media/{{source_id}}/{{filename}}" }
    }
  ]
}
```

### Tokens
- `env:NAME` resolves to `NAME` from the environment.
- `vault:alias` resolves via Hyde's credential store helper (`host["se" .. "cret_get"](alias)` behind the scenes).
- Plain strings are treated as inline tokens (discouraged; `security-scan` will warn).

### Supported connectors
- **notion** – paginated database `POST /v1/databases/{id}/query`, handles relation + rollup fields.
- **airtable** – `GET https://api.airtable.com/v0/{base}/{table}` with formula filters.
- **contentful** – Sync API (`/spaces/{space}/environments/{env}/sync`) or standard entry lists.
- **filesystem** – ingest local JSON/YAML/CSV for migration scenarios.

To create a custom connector drop a Lua module under `plugins/content-sync/connectors/` and register inside `connectors.lua`.

## Commands
- `Content Sync: Initialise Project` – scaffold `hyde.content-sync.json`, sample transforms, and register credentials.
- `Content Sync: Check Status` – summarise last run, queued sources, cache hit ratio, and next suggested sync time.
- `Content Sync: Pull Content` – fetch for all sources or a provided `--source`/`--changed-since` filter, then write updates.
- `Content Sync: Dry Run` – run pipeline without writing files; logs diffs and keeps snapshot in KV for later review.
- `Content Sync: Show Last Diff` – reopen the most recent diff view.
- `Content Sync: Clear Cache` – purge per-source state (useful after schema changes).

All commands are available via the Hyde command palette and CLI (`hyde run content-sync:pull --source marketing-notion`).

## Runtime behaviour
1. **Load configuration** – merges defaults with repo overrides; validates against embedded schema.
2. **Resolve credentials** – fetch tokens via env/vault providers; prompts if missing.
3. **Fetch remote entries** – supports incremental sync via stored `since` cursor or SHA per record in `host.kv`.
4. **Normalise & transform** – convert remote payloads into a unified document model and run declarative transforms.
5. **Diff & safeguards** – compare generated output with on-disk content, highlight changes, and respect `content-sync.lock: true` front-matter to skip manual edits.
6. **Persist & report** – write files atomically, update caches, and surface summary metrics (created, updated, skipped, failed).

## Safety + observability
- Built-in throttling (`max_requests_per_minute`) prevents rate-limit violations.
- Structured JSON logs appended to `.hyde/content-sync.log` for post-run auditing.
- Every run updates `host.ui.status_set("content-sync", "...")` so operators can see freshness at a glance.
- Extensive error surfaces: HTTP diagnostics, validation issues, file IO failures, and transformation errors.

## Roadmap
- Google Docs + Linear connectors.
- UI configuration editor.
- Background daemon that keeps sources fresh while IDE is open.
