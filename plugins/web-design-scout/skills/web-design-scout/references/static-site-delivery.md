# Static sites

A site is a tree of files with an HTML entry and independently navigable HTML routes. Use meaningful names such as `index.html`, `collection/index.html`, `styles/site.css`, `scripts/site.js` and `images/cover.webp`. Use local relative or site-root URLs for site resources. Include a viewport meta tag and sensible semantic landmarks.

1. Use `create_design` with `kind: "static-site"` to start. For an existing site, `select_design` and then `start_edit`.
2. Use `save_site_files` to commit a coherent batch in the draft. Its `changes` can write text, move a path, or remove a file. Change `entry` in the same batch when needed. A draft can have incomplete links while subsequent batches add its pages and resources. The user can import binary assets through the plugin's file picker.
3. In exploration mode, first compare compositions on the entry alone as described in [art direction](design-synthesis.md). After selection, refine the entry, shared styles and one meaningful user flow. Render it in the desktop and mobile views. Inspect interactions and resolve errors. Evaluate [design quality](design-quality.md) before building the remaining routes.
4. For updates, use `list_site_files` to find the relevant files, then `read_site_file` on those paths. Batch changes across files when they depend on each other. When removing or moving a route, update navigation and relative references.
5. Call `open_design_preview` with each route and required viewport. Use `inspect_design_preview` to scroll or click an observed control in the open preview. Check actual content, page width, local resource errors, transitions and the next screen. Use realistic synthetic data in mock account and payment interactions.
6. Run `check_design` after edits. A site-file change invalidates its prior render records. Render the final version and follow [visual verification](visual-verification.md) including `review_design` before delivery.

The site preview serves HTML, CSS, scripts and assets from the chosen version. Keep server, database and deployment work for a separate implementation task when requested.
