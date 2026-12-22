# Third-Party Notices

This repository integrates third-party open-source software that remains governed by its own license terms.

## Harness Open Source

- Source: https://github.com/leeoohoo/harness.git
- Local checkout: `harness/`
- Docker image used by the Chat OS Docker stack: `harness/harness`
- License: Apache License 2.0
- Copyright notice: Copyright 2024 Harness, Inc.

The `harness/` directory is kept as an independent Git checkout and is intentionally ignored by this repository's parent Git configuration. Its upstream license and notice files are preserved at:

- `harness/LICENSE`
- `harness/NOTICE`

Harness's `NOTICE` file also identifies software developed by Harbor, Distribution, and GitLab Container Registry projects, each under the Apache License 2.0.

## SwiftTerm

- Source: https://github.com/migueldeicaza/SwiftTerm
- Version: 1.20.0
- Used by: ChatOS macOS native local and remote terminal rendering and PTY transport
- License: MIT

The complete SwiftTerm license text is preserved at:

- `clients/macos/Support/ThirdParty/SwiftTerm/LICENSE`

## Mermaid

The macOS Markdown reader uses [Mermaid 11.17.2](https://www.npmjs.com/package/mermaid/v/11.17.2)
for offline diagram rendering. The unmodified browser distribution and its MIT license
are included in `clients/macos/Sources/ChatOSApp/vendor/Mermaid/`.
The SHA-256 of `dist/mermaid.min.js` is `581ed7d74bd9048d0e3a91363927d72ef22942d7722546b27f7cc29e35390eb8`.

## PostgreSQL

ChatOS desktop packages include PostgreSQL 18.7, libpq and their runtime dependencies.
The [PostgreSQL License](crates/chatos_desktop_postgres/notices/PostgreSQL.txt)
and [runtime notices](crates/chatos_desktop_postgres/notices/README.txt) accompany each build.
The [packaging script](scripts/prepare-desktop-postgres.py) pins the platform archives by SHA-256.
