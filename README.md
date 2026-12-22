<img align="right" src="./official_website_service/frontend/public/brand/jiguli-logo.png" width="86" alt="Chatterfox">

# ChatOS

English · [简体中文](./README.zh-CN.md)　|　[Website](https://jgoool.com/) · [macOS screenshots](./clients/macos/docs/screenshots/README.md) · [Run from source](#run-from-source)

ChatOS is a desktop app for working with AI agents in a local project folder. Ask one agent to read code, edit documentation, and run tests, or assemble a team to split up development, writing, and review. You can follow each task, inspect Git diffs, and open the files the team delivers without leaving the project.

Project files and task history stay on your computer. The desktop app calls your chosen model provider directly. Requests can include file excerpts and command output. See [Data and permissions](#data-and-permissions).

## Your first project

The website offers an invitation-only preview under the name **Chatterfox (叽咕狸)**. [Register](https://jgoool.com/#register) with your invitation code and email verification code, then check the [download page](https://jgoool.com/#download) for a macOS build. If no installer is listed, ask the person who invited you for a test build. You can build the Windows client from source. Public Windows downloads are pending.

These steps follow the current macOS source. Preview builds may differ.

1. **Connect a model.** Sign in and open **Settings → AI Models → Manage Providers**. Enter the provider’s Base URL and API key. Save the connection and check that models appear. For the example below, pick a chat model that supports tool calls.
2. **Choose a project folder.** Select **New Project** and navigate to a folder in an authorized workspace. That folder becomes the project root. If you want a separate directory, create it and enter it first.
3. **Send a request.** Open **Messages** in the project and select a model. Try this in a repository that already has a README.

> Check the startup commands in the README against the build scripts and CI configuration. List any outdated commands and show the evidence. Wait for my confirmation before editing. Change only the README, then show the Git diff and tell me which commands you actually ran.

Check the scripts the agent cites before you approve edits. While it works, you can add instructions, respond to approval requests, or stop the run. Inspect the Git diff in **Project Files**. For work tracked as tasks, open **Delivery Center** to compare files, results, and evidence against the acceptance criteria. You can accept the work or change the requirements.

## What you can do

| Goal | Workflow |
| --- | --- |
| Maintain a codebase | Search files and symbols, jump to definitions and references, run terminal commands, and save project run configurations with live logs. |
| Collect reference material | Use global search, clipboard history, scrolling screenshots, image annotations, and screen recording on macOS. |
| Organize a team | Create a team for a project in **Agent**. The **Project Delivery Team** template sets up a project manager, developer, technical writer, and reviewer. You can also choose the members yourself. |
| Follow a long task | Open the dependency graph from a message, find a blocked step, inspect tool calls and run history, and retry failed tasks with new instructions. |
| Create media | Generate images and videos, then organize characters, scenes, keyframes, and clips in Story Mode. Your provider must offer the relevant models. |
| Talk to an agent | Start a [voice call](./clients/voice_worker/README.md) on an Apple silicon Mac. Speech recognition and playback run locally. Tasks submitted during the call can continue after you hang up. |
| Check in from your phone | Pair [WeChat Companion](./clients/wechat-miniprogram/README.md) in **Settings → WeChat Companion**. While the desktop is online, read conversations, answer questions, add instructions, or stop a run. |

### Extend the workspace

Inspect installed tools and permissions in **Settings → Plugins & Skills**. The [first-party plugins](./plugins/README.md) in this repository can provide MCP tools, instructions for agents, and local application interfaces.

- [Browser](./plugins/browser/README.md) operates a managed browser or Chrome tabs you explicitly share. [Computer Use](./plugins/computer-use/README.md) interacts with desktop apps using screenshots.
- [Document](./plugins/document/README.md) works with Word, Excel, PowerPoint, and PDF files. [Diagram Studio](./plugins/diagram-studio/README.md) edits structured diagrams and supports PlantUML.
- [Solution Studio](./plugins/solution-studio/README.md) turns requirements into designs and tasks with dependencies. [Plan Loop](./plugins/plan-loop/README.md) helps agents execute and review an approved plan.
- [Web Design Scout](./plugins/web-design-scout/README.md) organizes design references and drafts. [Web Design Studio](./plugins/web-design-studio/README.md) provides editable artboards for responsive sites.

## Data and permissions

```mermaid
flowchart LR
    subgraph device["Your computer"]
        app["Desktop client"] <--> host["Local Agent Host"]
        host <--> db[("Local PostgreSQL")]
        app <--> connector["Local Connector"]
        connector --> tools["Files, Git, terminals and plugins"]
    end
    host --> model["Your model provider"]
    app -.-> sync["Optional encrypted memory sync"]
    app <--> relay["Companion Relay"] <--> phone["WeChat Companion"]
```

- **Local execution.** The Rust [Local Agent Host](./clients/local_agent_host/ARCHITECTURE.md) schedules tasks and records conversations and tool calls. The desktop app uses the Local Connector to access device resources. If the computer goes offline, the cloud cannot take over local commands.
- **Access control.** Review file access and approval policies in **Settings → Access Control**. For a first run, try **Read only** and **On request** with **User** as the reviewer. Projects can override the defaults. Check the directory before granting write access.
- **Model requests.** The client stores API keys in macOS Keychain or Windows Credential Manager. Both chat and memory summaries can incur provider charges. Check which project data you can share before using an online model.
- **Memory and sync.** [Bundled PostgreSQL](./crates/chatos_desktop_postgres/README.md) stores conversations, summaries, and project facts. Conversation text is stored in plaintext. Optional end-to-end encrypted sync covers memory and its source records. Attachments, task progress, permissions, and model keys stay on the original device. Save the recovery code offline before enabling sync. See [Device memory and recovery](./clients/local_agent_host/DEVICE_MEMORY.md).

## Run from source

Run these commands from the repository root. [rust-toolchain.toml](./rust-toolchain.toml) pins Rust 1.94.0. If you have an official preview build and account, you can skip the local deployment.

### 1. Start the local services

**For a fresh development database**, use `make local-dev`. Docker runs PostgreSQL, the gateway, and other infrastructure. The Rust backends and frontend dev servers run on the host. Install Docker Engine, Docker Compose v2 or later, Rust, Node.js with npm, Python 3, Bash, Make, curl, and OpenSSL. Use an isolated development environment because some services listen on all network interfaces.

```bash
test -f docker/bootstrap.conf || cp docker/bootstrap.conf.example docker/bootstrap.conf
make docker-config
make local-dev
make local-dev-status
curl -fsS http://127.0.0.1:9080/api/user/health
```

A response containing `"status":"ok"` confirms that the gateway can reach the user service. On an empty database, the [local development script](./scripts/local-dev-stack/environment.sh) allows initial admin creation by default. Sign in to the [local admin console](http://localhost:39200) with that environment’s admin account and create a regular account for the desktop app. Use `make local-dev-logs SERVICE=user-service-backend` to diagnose sign-in problems and `make local-dev-stop` to stop the host processes.

**For a Docker deployment with existing users**, run `make dev` to build the stack from source or `make docker-up` to pull prebuilt images. Both default to leaving initial admin creation disabled. Check status with `make docker-ps`, follow logs with `make docker-logs`, and stop services while preserving volumes with `make docker-down`. **`make docker-reset` deletes volumes, including databases.**

Use the sample credentials only for local development. Keep `docker/bootstrap.conf` out of Git. Production deployments require new credentials and separately provisioned service mTLS certificates. See the [installation guide](./INSTALL_GUIDE.zh-CN.md) and [deployment commands](./DEPLOY_COMMANDS.zh-CN.md) in Chinese.

### 2. Run a desktop client

**macOS** requires macOS 14+, Swift 6.2+, and the Xcode toolchain. The packaging script requires an Apple silicon Mac and a native arm64 shell. The first build downloads and verifies the speech runtime. The script also builds the Rust Host and helper processes.

```bash
./clients/macos/scripts/package-debug-app.sh
CHATOS_DEPLOYMENT_PROFILE=local ./clients/macos/.build/debug/ChatOS.app/Contents/MacOS/ChatOSSwift
```

Double-clicking the packaged app defaults to `production`. The command above selects `local` for both the API and Connector using the [deployment profiles](./clients/macos/Support/ChatOSSwift-Info.plist). The two environments keep their local state and credentials separate.

**Windows** uses Tauri 2, React, and TypeScript. On Windows, install Node.js 24, npm, the Rust MSVC toolchain, Visual Studio C++ Build Tools, and WebView2. Start the development app from PowerShell.

```powershell
npm --prefix clients/windows-react ci
$env:CHATOS_CONNECTOR_BASE_URL = "http://127.0.0.1:9080/api/connector"
npm --prefix clients/windows-react run tauri -- dev
```

The [Tauri startup hook](./clients/windows-react/src-tauri/tauri.conf.json) packages the Local Agent Host and [PostgreSQL 18](./crates/chatos_desktop_postgres/README.md). Running `npm --prefix clients/windows-react run dev` alone starts only the Vite frontend. To build a Windows installer, use `npm --prefix clients/windows-react run tauri -- build --bundles nsis`.

### 3. Verify your changes

Choose the checks that cover your changes. For the website and admin console, run `npm ci` in both `official_website_service/frontend` and `admin_console` first.

| Command | Coverage |
| --- | --- |
| `make smoke` | Repository rules, shell syntax, and Compose configuration. Requires Python 3 and Docker Compose. |
| `cargo test --locked -p chatos_local_agent_host` | Local tasks and conversation runtime |
| `make test-macos-client` | Swift client |
| `npm --prefix clients/windows-react test` | Windows frontend |
| `cargo test --locked --manifest-path clients/windows-react/src-tauri/Cargo.toml` | Tauri desktop layer |
| `make test` | Smoke checks, user service, connector service, and memory service |
| `make verify` | Code quality, Rust formatting, Clippy, Rust tests, website, and admin console |

See the [Makefile](./Makefile) and [CI workflow](./.github/workflows/ci.yml) for additional build and plugin checks.

## Repository map

| Area | Entry points |
| --- | --- |
| Desktop and mobile | [macOS](./clients/macos/README.md) · [Windows](./clients/windows-react/) · [WeChat Companion](./clients/wechat-miniprogram/README.md) |
| Tasks and models | [Local Agent Host](./clients/local_agent_host/) · [Shared protocols](./clients/contracts/local-agent/) · [Model runtime](./crates/chatos_ai_runtime/) · [Memory core](./crates/chatos_memory_core/) |
| Accounts and devices | [Authentication](./user_service/backend/) · [Device connections and Companion Relay](./local_connector_service/backend/) · [Encrypted memory sync](./memory_engine/backend/) |
| Configuration and distribution | [Configuration Center](./config_center_service/backend/) · [Plugin Marketplace](./plugin_management_service/backend/) · [Website and client releases](./official_website_service/README.md) |
| Operations | [Admin console](./admin_console/) · [Docker Compose](./docker/compose.yml) · [APISIX routes](./docker/apisix/apisix.yaml) |

The [root Cargo workspace](./Cargo.toml) includes the Local Agent Host, shared crates, and several backend services. The user service, memory service, and Windows Tauri app each maintain a separate Cargo workspace.

## License

The main repository is licensed for noncommercial use under [PolyForm Noncommercial 1.0.0](./LICENSE). Some plugins and third-party components have separate licenses. See their directories and [third-party notices](./THIRD_PARTY_NOTICES.md).
