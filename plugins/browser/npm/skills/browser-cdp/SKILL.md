---
name: browser-cdp
description: Route Browser CDP work to the smallest specialist workflow for navigation, interaction, observation, network diagnostics, or file transfer while preserving the task-owned browser session.
metadata:
  chatos.role: router
  chatos.related-skills: "browser-navigation,browser-interaction,browser-observation-verification,browser-network-debugging,browser-file-transfer"
---

# Browser CDP

Use Browser CDP for goal-oriented work in a real or managed Chrome session. Users describe outcomes; do not ask them to translate the request into tool calls.

## Runtime invariants

- Open or reuse the task-owned session with `browser_session_open`. Never invent or pass a browser session ID; the plugin binds it as program state.
- Read the returned top-level `mode`. The default uses paired Chrome (`chrome_extension`) when available. Task tab groups share the profile's cookies, site storage and logins.
- For a fresh profile, including clean login, OAuth or multi-account tests, call `browser_session_open` with `{"isolated":true}` when the schema offers it. Verify `mode` is `managed` before navigating. Close the previous session before switching and preserve isolation on retries. If isolation is unavailable, stop and report the limitation. Leave Chrome pairing and personal site data unchanged.
- A navigation, tab switch, reload, modal transition, or DOM-changing action invalidates old element refs. Acquire a fresh snapshot.
- Prefer high-level tools. Use raw CDP only when a high-level operation cannot express the requested read or interaction.
- Verify meaningful outcomes. A successful click or navigation response is not proof that the intended page state exists.

## Route only what is needed

- Activate `browser-navigation` for URL selection, search, redirects, tabs, clicking observed navigation links/menus, and recovery. Never infer article URLs from titles or snippets.
- Activate `browser-interaction` for typing, forms, consequential clicks, scrolling, and stale-ref recovery. Ordinary link navigation does not require an additional interaction leaf.
- Activate `browser-observation-verification` for snapshots, screenshots, extraction, and completion evidence.
- Activate `browser-network-debugging` for console, requests, WebSocket, HAR, interception, or raw CDP diagnostics.
- Activate `browser-file-transfer` for uploads, downloads, chooser handling, and artifact delivery.

Activate only leaves that change the execution decisions for the current request. ChatOS associates them with this router internally.

## Platform Skill protocol

1. Activate this router through the host's advertised Skill tool using its catalog `skill_ref`. In Main Chat and Task Execution, use `agent_skill_activate`.
2. Choose the smallest leaf from the routing list above and activate it.
3. Call Browser tools with navigation, observation, interaction, or diagnostic arguments only. ChatOS validates active Skills and supplies user, project, device, workspace, browser-session, and authentication context internally.
4. In Main Chat and Task Execution, use the resource paths returned by activation and read only a relevant leaf reference through `agent_skill_read_resource` with the same exact `skill_ref` and a declared `relative_path`. If the activation result is unavailable after resume, activate the same exact ref again. Activation evidence is host-managed; never invent it or call an unadvertised alias. Other host surfaces use their advertised Skill tools and schemas.

## MCP tool directory

- Session lifecycle: `browser_session_open`, `browser_session_status`, and `browser_session_close` create, inspect, and end the task-owned browser session.
- Tabs and navigation: `browser_tabs`, `browser_tab_new`, `browser_tab_switch`, `browser_tab_close`, and `browser_navigate` manage destinations and invalidate stale refs after changes.
- Observation: `browser_snapshot`, `browser_find`, `browser_screenshot`, and `browser_wait` locate current state and gather completion evidence.
- Interaction: `browser_click`, `browser_type`, `browser_fill_form`, `browser_press`, `browser_scroll`, and `browser_handle_dialog` act only on freshly observed state.
- Files: `browser_upload` supplies an authorized workspace file; `browser_downloads` observes and returns completed download artifacts.
- Console and network: `browser_console`, `browser_network`, and `browser_network_request` inspect bounded diagnostics.
- HAR: `browser_har_start` begins a bounded capture and `browser_har_stop` returns and ends it.
- WebSocket: `browser_websocket_start`, `browser_websocket_events`, and `browser_websocket_stop` control a bounded frame stream.
- Request routing: `browser_route_add`, `browser_route_list`, `browser_route_remove`, and `browser_route_clear` manage explicit temporary interception rules and must be cleaned up.
- Raw CDP: `browser_cdp_targets`, `browser_cdp_attach`, `browser_cdp_detach`, `browser_cdp_send`, `browser_cdp_subscribe`, `browser_cdp_events`, and `browser_cdp_unsubscribe` are last-resort protocol tools; detach and unsubscribe when finished.

## Completion

Continue until the requested visible or data outcome is verified. Close the session when no further browser work is expected. On a recoverable session failure, reopen once and replay from the last verified state; do not create an unbounded retry loop.
