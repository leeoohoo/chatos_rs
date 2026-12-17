#!/usr/bin/env python3
# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
# Required Notice: Copyright (c) 2025 AI Chat Team

from __future__ import annotations

import argparse
import os
import sys
from pathlib import Path

from code_quality_common import (
    collect_added_lines,
    is_owned_source,
    is_production_source,
    iter_repository_files,
    read_source_lines,
    resolve_git_comparison,
)


DEFAULT_WARN_LINES = 500
DEFAULT_HARD_LINES = 800


def evaluate_source_sizes(
    line_counts: dict[str, int],
    *,
    warn_lines: int = DEFAULT_WARN_LINES,
    hard_lines: int = DEFAULT_HARD_LINES,
    warning_paths: set[str] | None = None,
) -> tuple[list[str], list[str]]:
    warnings, errors = [], []
    for path, count in sorted(line_counts.items(), key=lambda item: (-item[1], item[0])):
        if count >= hard_lines:
            errors.append(f"{path}: {count} lines reaches hard limit {hard_lines}")
        elif count > warn_lines and (warning_paths is None or path in warning_paths):
            warnings.append(f"{path}: {count} lines (warning threshold {warn_lines})")
    return warnings, errors


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Warn above 500 lines in new files and reject all files with 800 lines or more."
    )
    parser.add_argument("--warn-lines", type=int, default=DEFAULT_WARN_LINES)
    parser.add_argument("--hard-lines", type=int, default=DEFAULT_HARD_LINES)
    parser.add_argument(
        "--scope",
        choices=("production", "owned"),
        default="production",
        help="Use 'owned' to include first-party tests and executable scripts.",
    )
    parser.add_argument("--base", default=os.environ.get("CODE_QUALITY_DIFF_BASE"))
    parser.add_argument("--head", default=os.environ.get("CODE_QUALITY_DIFF_HEAD"))
    return parser.parse_args()


def main() -> int:
    args = parse_args()
    if args.warn_lines < 1 or args.hard_lines <= args.warn_lines:
        print("hard-lines must be greater than warn-lines, and both must be positive", file=sys.stderr)
        return 2
    root = Path(__file__).resolve().parent.parent
    owned_scope = args.scope == "owned"
    source_predicate = is_owned_source if owned_scope else is_production_source
    base_revision, head_revision, comparison_warning = resolve_git_comparison(
        root, args.base, args.head
    )
    if comparison_warning:
        print(f"Warning: {comparison_warning}")
    line_counts = {
        relative_path: len(read_source_lines(root, relative_path))
        for relative_path in iter_repository_files(root)
        if source_predicate(relative_path) and (root / relative_path).is_file()
    }
    added_lines = collect_added_lines(
        root,
        base_revision=base_revision,
        head_revision=head_revision,
    )
    new_file_paths = {
        relative_path
        for relative_path, line_numbers in added_lines.items()
        if relative_path in line_counts
        and line_numbers == set(range(1, line_counts[relative_path] + 1))
    }
    warnings, errors = evaluate_source_sizes(
        line_counts, warn_lines=args.warn_lines, hard_lines=args.hard_lines,
        warning_paths=new_file_paths,
    )
    print(
        f"{args.scope.capitalize()} source size policy: {len(line_counts)} files, "
        f"warn for new files > {args.warn_lines}, reject all files >= {args.hard_lines}"
    )
    if warnings:
        print("Warnings:")
        for warning in warnings:
            print(f"  - {warning}")
    else:
        print("Warnings: none")

    if errors:
        print("Violations:", file=sys.stderr)
        for error in errors:
            print(f"  - {error}", file=sys.stderr)
        return 1
    print("Violations: none")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
