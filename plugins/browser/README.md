# Chatos Browser CDP MCP

This repository implements the native Rust browser MCP described in
`docs/plans/browser-cdp-mcp-development-and-publishing-spec.zh-CN.md`.

## Current milestone: managed browser plus Browser MCP owned Extension Bridge transport

Implemented:

- JSON-lines JSON-RPC/MCP lifecycle: `initialize`, `notifications/initialized`, `ping`,
  `tools/list`, `tools/call`, cancellation, shutdown, and direct-`tools/list` compatibility.
- Chromiumoxide managed Chrome backend behind a backend/factory abstraction.
- Existing-Chrome backend over an authenticated, loopback-only Browser MCP owned Bridge,
  including target/session routing, raw CDP commands, bounded events, explicit capabilities, and
  fail-closed disconnect handling.
- Manifest v3 Chrome Extension using Native Messaging bootstrap, short-lived loopback WebSocket
  authentication, multi-Bridge discovery, explicit per-tab sharing, task-owned native Chrome tab
  groups, opaque identifiers, and isolated `chrome.debugger` routing for concurrent tasks in the
  same Chrome instance.
- Opaque browser, tab, CDP-session, element-reference, and artifact identifiers.
- Session/tab, navigation, snapshot/find, virtual-mouse click/type/fill, key/scroll/wait,
  screenshot, and raw CDP tools. Automated clicks move a visible in-page cursor and use native CDP
  mouse move/press/release events instead of synthetic DOM `click()` calls.
- Bounded sequence-based Console, Network, WebSocket, and supported raw CDP event subscriptions.
- Sensitive network header/body redaction, HAR 1.2 artifact export, and request lookup.
- Safe request routing limited to `abort` and fixed `mock_json` responses.
- JavaScript dialog handling, download capture, and artifact registration.
- Uploads through expiring, size- and SHA-256-bound Local Connector file grants only.
- Tool policy metadata, URL/CDP input bounds, output truncation, isolated profiles, artifact output,
  and cleanup on close.
- Cross-platform npm launcher and Manifest v3 development package.

Production distribution:

- [Chatos Browser Bridge](https://chromewebstore.google.com/detail/jooaepjckiofmpldinopgdgddcoaofil)
  is published in the Chrome Web Store. Release builds embed its fixed extension ID
  `jooaepjckiofmpldinopgdgddcoaofil`; the local staging script uses the same ID by default while
  still allowing an explicit development-extension override.

See [the Chinese user installation guide](docs/user-installation-guide.zh-CN.md) for the complete
first-run, update, troubleshooting, and publisher checklist.

## Development

```sh
cargo test --workspace
cargo run -p browser-cdp-cli -- doctor
cargo run -p browser-cdp-cli -- mcp
cd npm && npm test && npm pack --dry-run
cd ../extension && npm test
./scripts/stage-local-npm.sh
```

MCP mode writes only JSON-RPC messages to stdout. Diagnostics and logs go to stderr.

## Default browser behavior

`browser_session_open` uses paired Google Chrome by default. Task tab groups share that profile's
cookies and site logins. ChatOS uses a managed browser when Chrome is unpaired.

Starting in 0.1.31, pass `{"isolated":true}` to end the task's previous session and open a fresh
temporary managed profile even when Chrome is paired. A failed launch leaves no session bound.
Check for `mode: "managed"` before navigating. Close the session to remove the
temporary profile. Omitting `isolated` or setting it to `false` keeps the default selection.
The ChatOS host resolves the flag before evaluating permissions and requests `browser.managed.launch`.
Older hosts that drop this flag receive the original schema. Standalone MCP clients can use the
flag directly.

## Run with an existing Chrome profile

Build the Browser MCP and extension, then load `extension/dist` from `chrome://extensions` with
developer mode enabled. Copy the extension ID shown by Chrome. The Browser MCP binary starts the
Bridge itself and is also the Native Messaging Host executable.

```sh
cargo build -p browser-cdp-cli
cd extension && npm run build && cd ..
CHATOS_BROWSER_EXTENSION_ID=<extension-id> \
  ./target/debug/chatos-browser-cdp install-native-host <extension-id>
```

Start the MCP with the same development extension ID. Open the extension popup, select **Connect**,
then explicitly share the tab that the MCP may control:

```sh
CHATOS_BROWSER_EXTENSION_ID=<extension-id> \
  ./target/debug/chatos-browser-cdp mcp
```

In `chrome_extension` mode, `browser_session_open.session_name` becomes the native Chrome tab-group
title. Tabs created by the task join that group automatically. Explicitly shared user tabs are
never moved into it. Closing the browser session closes only the task-created tabs, which removes
their group without affecting user-owned tabs or another task's control catalog.

Browser plugin 0.1.23 with extension 0.1.6 supports multiple Browser tasks concurrently. Each MCP
process owns a distinct Bridge connection and each task can control only its own targets, tab group,
debugger sessions, and subscriptions. Older extension versions remain single-Bridge and must be
upgraded for concurrent existing-Chrome control.

Browser plugin 0.1.24 keeps clicks functional when another task moves its own tab to the foreground;
background task tabs no longer wait on animation frames that Chrome suspends.

Browser plugin 0.1.25 removes per-Bridge head-of-line blocking, continues the remaining native
mouse sequence after a lost CDP response, and retries read-only page observations once.

Browser plugin 0.1.26 avoids issuing the nonessential native `mouseMoved` command for background
extension tabs. Chrome can execute that command without resolving its debugger response while
another task owns the foreground tab; press/release still carry the target coordinates and remain
fully isolated per task.

Browser plugin 0.1.27 closes the Browser Bridge connection when session initialization fails, so a
transient Chrome tab-editing error does not leave retries blocked by a stale MCP client.

Production and local staged builds compile the fixed Chrome Web Store extension ID into the Browser
MCP binary. The MCP-owned Bridge creates a fresh, single-use credential for every MCP process and
cleans it up when the process exits. `CHATOS_BROWSER_EXTENSION_ID` can still override the store ID
for unpacked-extension development; `CHATOS_BROWSER_BRIDGE_*` remains an explicit bridge override.
