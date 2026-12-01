# Web Design Scout

Web Design Scout is an independent ChatOS plugin for maintaining a reusable design-reference library. Its Skill directs AI to inspect real websites with Host Browser capabilities, synthesize an original direction, and deliver either a self-contained SVG concept or a static HTML/CSS site.

The plugin itself does not crawl websites or generate designs. It provides nine MCP tools for source management, preferences, and publishing/listing/reading verified results, plus a local settings page. Project and workspace identity are injected by the Host and remain read-only; model inputs never accept local paths or project identifiers.

## Commands

```sh
npm install
npm run typecheck
npm test
npm run audit:skill-gates
npm run pack:verify
```

The Host launches `chatos-web-design-scout mcp` for MCP and `chatos-web-design-scout settings` for the settings UI. User data is stored under the Host-provided plugin data directory. Builtin catalog files are immutable; local edits to builtin metadata are saved as overrides. All 60 bundled sources are release-reviewed. Verified results are stored as one-page or multi-page design sets per Host-injected project/workspace. The settings page groups each set's SVG/self-contained HTML pages for preview and download, while later root-model conversations can list a set and read its pages individually for implementation or revision.

Users view published work in the settings UI's **设计结果** tab. Models use `design_scout_list_results` and `design_scout_read_result_page`; no user-provided result-library or preview URL is required.

## Data and access

Sources may be public, preview-only, login-gated, or paid. Access limits are metadata, not automatic exclusions: the Skill can use any legitimately visible design evidence without bypassing controls. Asset reuse remains subject to the current asset-specific license.
