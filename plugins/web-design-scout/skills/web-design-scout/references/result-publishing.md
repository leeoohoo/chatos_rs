# Result publishing

Read this only after the design has been created and visibly verified. Publishing is the final delivery stage, not a substitute for writing the user's project files or checking the result.

Call `design_scout_save_result` once for the final selected result set. Put every page that belongs to the same website/design direction in `pages`:

```json
{
  "title": "Product landing page",
  "summary": "Responsive dark product website with a focused conversion path.",
  "sourceIds": ["builtin:land-book", "builtin:font-in-use"],
  "pages": [
    { "title": "Home", "path": "index.html", "format": "html", "content": "<!doctype html><html>...</html>" },
    { "title": "Pricing", "path": "pricing.html", "format": "html", "content": "<!doctype html><html>...</html>" }
  ]
}
```

Rules:

- Save 1–20 pages in one result set. A single-page design is a set with one `pages` item; do not split one website's pages into unrelated result cards.
- Each page has a user-facing title, optional logical project-relative `path`, `format`, complete content, and optional summary. HTML paths end in `.html`; SVG paths end in `.svg`; paths must be unique in the set.
- For SVG, pass the complete parseable `<svg>` document. For a static site, keep the normal project files, then publish each page as self-contained HTML with required CSS and small JavaScript inlined.
- Keep each page at or below 1 MB and the combined result set at or below 5 MB. Use local inline markup, CSS, SVG, and `data:` assets. Do not publish secrets, tokens, local paths, private source material, or third-party code copied from a reference.
- `sourceIds` is optional and contains at most five source IDs actually used during research.
- Do not pass project ID, workspace ID, output path, data path, or session ID. The Host injects the current scope.
- The tool returns result-set metadata plus page IDs, paths, formats, sizes, and created time. The settings page obtains per-page preview/download URLs from its own local API; later conversations can list the set and read pages through `design_scout_list_results` and `design_scout_read_result_page`.
- If publishing fails, keep the project files and report the failure accurately; do not claim the result is visible in the plugin.
