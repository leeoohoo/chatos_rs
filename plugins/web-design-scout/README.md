# Web Design Scout

Web Design Scout maintains a reference library for web design and a project design library. Its Skill guides AI through researching real examples, producing original designs, and reviewing the rendered result.

The **灵感库** tab shows the bundled catalog and saved sources. Login, subscription and other access conditions describe the source. The AI can use visual references it can legitimately view. Observe the asset-specific license when incorporating material.

The **设计结果** tab shows SVG board sets and static sites. Open a board independently or navigate a site that includes local styles, scripts and assets. AI can save a draft in stages, and a delivered version remains available while the next draft changes. Use a card to attach a page and version to a project conversation for editing or implementation.

## Storage and Host

The Host supplies account and project context. The plugin stores designs under its own data directory in `results-v2`, with a separate index and content storage for each project. A fresh install or an upgrade from 0.1.5 starts with an empty design library. The inspiration catalog remains available.

The macOS Host integration supplies private version and page bindings, handles card actions, and uses an isolated WebKit renderer for actual previews. Browser tools are used to inspect inspiration sites.

## Development

```sh
npm install
npm run typecheck
npm run pack:verify
```

The Host launches `chatos-web-design-scout mcp` and `chatos-web-design-scout settings`.
