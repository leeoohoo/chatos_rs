# Tool contracts

The names below use the `design_scout_` prefix. The Host attaches the account and project, selected design, version, board or route, and authorized attachments through private runtime context. Model arguments contain only domain fields.

## Design library

| Tool | Input | Output |
| --- | --- | --- |
| `list_designs` | Optional `query`, `kind`, `limit` (1–20) | `totalMatched` and matching title, kind, state, version, and board or route summaries |
| `select_design` | Optional exact design `title`, `kind`, `version` (`draft` or `delivered`). Omit title for the attached card. | `design` and attached target description when available |
| `create_design` | `title`, `kind` (`svg` or `static-site`), optional `summary` | The new selected draft |
| `start_edit` | Empty object | The draft and design inventory |
| `read_svg` | Optional board `title` and `variant` or the attached board | Title, variant, group and editable `svg` |
| `save_svg` | `mode` (`add` or `replace`), `svg`, optional `title`, `variant` and `group`. Add requires title. | Saved board and updated design inventory |
| `list_site_files` | Optional path `prefix`, `offset`, `limit` | Entry, selected route, routes, matched file paths, MIME types, byte counts and next offset |
| `read_site_file` | Site-relative `path` | Path, media type, size and text or supported visual image |
| `save_site_files` | `changes` (1–40), optional HTML `entry` | Affected paths, updated design inventory and local reference findings |
| `open_design_preview` | Optional board `title` and `variant` or site `route`, optional `viewport` (`desktop` or `mobile`) | Browser image, title and text, controls, viewport and page dimensions, and errors |
| `inspect_design_preview` | Optional `click` from a selector already seen in the preview, optional signed pixel `scroll` | Updated image and browser diagnostics for the open preview |
| `check_design` | Empty object | `findings`, `missing` revisions by board or route and viewport, and `ready` |
| `deliver_design` | Empty object | `delivered`, the delivered inventory or checks still outstanding |
| `delete_design` | `scope` (`design`, `draft`, `board`), optional board `title` and `variant` | Removed item and remaining inventory where applicable |

Each site change uses one of these forms:

- `{op: "write", path, text}` writes UTF-8 markup, styles, scripts or related text.
- `{op: "write", path, attachment}` writes the exact attachment name from the current message with Scout selected. The Host supplies authorized bytes.
- `{op: "move", path, to}` moves a site-relative file.
- `{op: "remove", path}` removes a file from the draft.

Save up to 1 MB per file and up to 5 MB of bodies per batch, using smaller batches when markup expands during JSON encoding. Local paths inside a site are case-sensitive and use forward slashes. Files selected locally can also be imported in the plugin. After a `WRITE_CONFLICT`, select the design again by its title, read the changed content and apply the needed update to that revision. A blank project returns an empty list. Delivery requires a current browser render for each required board or viewport.

## Sources and settings

- `search_sources` accepts filters such as `query`, `kinds`, `tags`, `industries`, `origins`, `visibility`, `enabledOnly` and `limit`. It returns the sources, store revision, preferences and safe context.
- `save_source` creates from `{mode: "create", source}` or updates from `{mode: "update", sourceId, expectedUpdatedAt, patch}`. Use the current detailed tool schema for the source fields.
- `set_source_enabled` accepts `sourceId` and `enabled`. `delete_source` accepts `sourceId` and `expectedUpdatedAt` for an explicitly requested custom source.
- `update_settings` accepts `expectedStoreRevision` and a preferences `patch`. Refresh state after a conflict.
