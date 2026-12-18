# Web Design Scout

Web Design Scout maintains a reference library for web design and a project design library. Its Skill guides AI through researching real examples, producing original designs, and reviewing the rendered result.

The **灵感库** tab shows the bundled catalog and saved sources. Login, subscription and other access conditions describe the source. The AI can use visual references it can legitimately view. Observe the asset-specific license when incorporating material.

The **设计结果** tab shows SVG board sets and static sites. Open a board independently or navigate a site that includes local styles, scripts and assets. AI can save a draft in stages, and a delivered version remains available while the next draft changes. Use a card to attach a page and version to a project conversation for editing or implementation.

## Choosing a direction

For an open brief the agent starts with one screen and saves two or three rendered compositions at the same viewport. Ask to choose if you want the agent to pause. In **设计结果**, open a comparison image to see it at full size. **选用此方案** restores the chosen files to the draft. Other studies retain their captions and available screenshots only. Use **让 AI 修改** to keep working. A single requested concept, a settled layout, a file import or a targeted edit can skip exploration.

Search reports missing concepts in the best match. With external discovery enabled, the Skill guides the agent to use Browser to inspect specific works. The library search itself stays local.

The updated macOS Host can generate a JPEG for a site or send a preview and short brief for a separate vision critique. Both operations use the Host approval policy and can incur charges. They use the first enabled, configured compatible model in the ChatOS media catalog for each task. Image generation requires a provider returning image bytes. Local assets and direct review remain available without these services.

Before delivery the agent checks each required preview and records a visual review. The updated Host samples a 32 × 24 grid for blank frames, similarities and motion. Mark important elements with `data-scout-focus` to check clipping. Check background crops, quality and interactions by eye. Similarity is a prompt for review, and timed changes can also come from ordinary content updates. The review records the agent's decision separately from the user's choice.

## Storage and Host

The Host supplies account and project context. The plugin stores designs under its own data directory in `results-v2`, with a separate index and content storage for each project. A fresh install or an upgrade from 0.1.5 starts with an empty design library. The inspiration catalog remains available.

Version 0.3.0 reuses 0.2.0 project designs. The macOS Host integration supplies private version and page bindings, handles card actions, and uses an isolated WebKit renderer for actual previews. Earlier Hosts may lack comparison images, visual measurements and model services. An unmeasured preview needs manual inspection.

## Development

```sh
npm install
npm run typecheck
npm run pack:verify
```

The Host launches `chatos-web-design-scout mcp` and `chatos-web-design-scout settings`.

To run the packaged macOS integration tests from this directory with fixture models and a temporary project, use the following commands.

```sh
scratch="$(mktemp -d)"
npm pack --pack-destination "$scratch"
tar -xzf "$scratch"/chatos-web-design-scout-*.tgz -C "$scratch"
cd ../../clients/macos
swift build --product ChatOSMediaWorker
CHATOS_MEDIA_WORKER_PATH="$PWD/.build/debug/ChatOSMediaWorker" \
  CHATOS_SCOUT_ACCEPTANCE_PACKAGE="$scratch/package" swift test --filter NativeDesignScout
```
