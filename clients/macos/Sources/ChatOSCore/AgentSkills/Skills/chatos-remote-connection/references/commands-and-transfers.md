# Remote commands and transfers

## Program-bound connection

The run already selects one remote connection. Tool schemas intentionally hide its internal ID and all credentials. If the selected connection is unavailable, report that state; do not ask the Human to disclose secrets or invent an identifier.

## Read and inspect

Good: list a narrow directory, then read the specific text file needed for the task with a bounded byte limit.

Bad: recursively enumerate unrelated paths, read likely secret stores, or execute `find /` when a direct path is available.

Use `stat_file` to inspect a regular file. For non-sensitive UTF-8 text, `read_file_range` uses zero-based byte offsets or zero-based line offsets when `lines` is present. Keep the unit unchanged and use `next_offset` for the next call. An oversized line requires byte ranges. Directory pages follow the same cursor convention. Refresh a page if the directory changes.

`download_file` with `encoding=base64` returns at most 256 KiB of raw input as encoded text in a durable record. This is suitable only for small non-sensitive content. A size-limit failure is a reason to narrow the request or use private staging.

## Private transfers

- For an existing remote regular file use `download_to_staging` with `path`. SHA-256 is checked before a file ID becomes available. Interrupted file reads can resume twice within the same job. A changed source fails verification.
- For an explicitly authorized PostgreSQL table use `export_to_staging` with `database`, `schema` (defaults to public) and `table`. The remote account must already have non-interactive psql access. This reads the entire table using binary COPY. No SQL, passwords or connection URLs are accepted.
- Both start a job. The default limit is 1 GiB per file, configurable up to 8 GiB with `max_bytes`. Poll `job_status` with the original `job_id` and `wait_seconds` up to 20. Check `status`, `error_code`, `size_bytes`, `total_bytes` when known, `bytes_per_second`, `eta_seconds` and `resume_count`. Only `completed` with an `artifact_id` is ready for import.
- `import_staged_file` accepts a PostgreSQL binary COPY artifact, a full `container_id`, `database`, `schema` and `table`. It appends to a compatible existing table in an already running, network-disabled, project-owned local container without bind mounts. Requires project write and terminal access. Confirm the destination and permission to append. The import preserves original values. Any required anonymization and verification are separate operations. Do not infer that staging completed an import.
- Artifacts are private to one run, expire two hours after creation and disappear on successful import, run teardown or app exit. `cancel_job` releases unwanted jobs and data. Never reconstruct private bytes via other tools. If an importer is unavailable or incompatible, report the precise limitation.
- `start_command` runs for at most one hour and discards output. Use `job_status` to verify its exit code. Cancellation or a lost connection can leave remote effects unknown. Reconcile before retrying.

## Run a command

Prefer one non-interactive command with a realistic `timeout_seconds` and bounded output. A successful SSH transport does not imply command success: inspect `exit_code`, `timed_out`, `truncated`, stdout, and stderr.

Good: run a read-only status command in the known application directory and report its exit status.

Bad: start an interactive shell, launch an unobserved long-running process, concatenate unrelated mutations, or retry a timed-out mutation whose remote effect is unknown.

Set `allow_dangerous=true` only when the Human explicitly authorized the exact risky operation and its target. The flag acknowledges a narrow decision; it is not permission to widen scope.

## Upload and overwrite

`upload_project_file` transfers an existing file directly from the current project workspace. Prefer it for build outputs, archives, binaries, or any content already saved on disk. Pass `local_path` as a project-relative path and `path` as the exact remote destination. Do not run `base64` and copy the output through the model.

`upload_file` sends small, model-provided content to the remote path. Confirm the destination and encoding. Use `overwrite=false` when creating a new artifact or when replacement was not explicitly requested. If the destination already exists, inspect or ask rather than silently replacing it.

For binary bytes, use valid Base64 and declare `encoding=base64`. Do not label plain text as Base64 or paste encoded binary into `read_file` workflows.

## Recovery

- Connection test fails: report the failure and stop remote mutations.
- Command times out: inspect returned evidence; do not assume rollback or completion.
- Output is truncated: narrow the command or request a smaller range rather than increasing output without bound.
- Upload result is uncertain: inspect the exact destination before retrying, especially when overwrite was enabled.
- Permission or path error: preserve the selected connection and requested boundary; do not switch hosts or escape to broader paths.
