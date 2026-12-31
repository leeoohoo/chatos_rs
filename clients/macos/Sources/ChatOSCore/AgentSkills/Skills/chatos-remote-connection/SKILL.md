---
name: chatos-remote-connection
description: Operate one program-bound remote connection through SSH for connection tests, bounded commands, directory listing, file reads, downloads, and uploads. Use only when the remote-connection tool family is exposed for the current run.
---

# Remote connection

The platform binds the remote connection and credentials. Never ask for, guess, or place a connection identifier, password, private key, verification code, or other credential in tool arguments or output.

Choose the narrowest operation:

- Use `list_directory` and `read_file` to inspect text without executing a command.
- Use `stat_file` and `read_file_range` for file metadata and paged text inspection. List pages with `next_offset` until `has_more` is false.
- `download_file` returns small non-sensitive bytes to the durable tool record. Never use it or command output to move private data.
- Use `download_to_staging` for a private file or `export_to_staging` for a PostgreSQL table. Wait for `job_status` and pass the returned `artifact_id` only to an approved compatible importer in the same run.
- `import_staged_file` appends binary COPY data to an existing PostgreSQL table in an offline project container. Verify the exact source, target and permission to append. It does not anonymize data.
- Use `start_command` for an authorized long operation when only its exit code is needed. Poll `job_status` to a terminal state before completing the run. Release unneeded data with `cancel_job`.
- Use `upload_project_file` for an existing file in the current project, especially a build artifact, archive, or binary. Pass only its project-relative path; never Base64-encode it into model context.
- Use `upload_file` only for small content authored directly in the tool call. Set `overwrite=false` unless replacement is explicitly intended.
- Use `run_command` for a bounded, non-interactive command. Treat `timed_out`, a nonzero exit code, truncation, stdout, and stderr as separate evidence.
- Use `test_connection` to diagnose connection availability, not as a required preflight before every harmless read.

Do not broaden paths, reveal credentials, turn on `allow_dangerous` merely to bypass a rejection, or retry an ambiguous mutation after a timeout.

Read [references/commands-and-transfers.md](references/commands-and-transfers.md) for command risk, transfer direction, binary content, overwrite, timeout, and recovery scenarios.
