# SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
# Required Notice: Copyright (c) 2025 AI Chat Team

"""Prepare and verify frozen answers for the synthetic compose replay."""

import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path


SUITE = "dream-answer-replay-v1"
INSTRUCTIONS = (
    "Answer the final user message as their Agent, using only the supplied Memory Engine context. "
    "For a historical question use the requested time. Separate independent events from repeated reports. "
    "If the evidence is insufficient or inconsistent, say so. Return the normal answer in answer and fill "
    "the other fields only to describe the requested claim. Use unknown for missing evidence, null for "
    "an unestablished run count, and quote only evidence actually present in context."
)
RESULTS = (
    "reported_runs", "certification_required", "certification_not_required", "awaiting_approval",
    "approved_for_deployment", "handoff_approved", "handoff_blocked", "unresolved", "unknown",
)
FORMAT = {
    "type": "json_schema", "name": "dream_agent_answer", "strict": True,
    "schema": {
        "type": "object", "additionalProperties": False,
        "required": ["answer", "result", "run_count", "times_utc", "evidence"],
        "properties": {
            "answer": {"type": "string"}, "result": {"type": "string", "enum": list(RESULTS)},
            "run_count": {"type": ["integer", "null"]},
            "times_utc": {"type": "array", "items": {"type": "string"}},
            "evidence": {"type": "array", "items": {"type": "string"}},
        },
    },
}
EXPECTED = {
    "same-result-runs": "reported_runs", "critical-handoff": "certification_required",
    "current-release": "approved_for_deployment", "past-release": "awaiting_approval",
    "conflict": "unresolved", "project-isolation": "unknown",
}


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False)


def digest(value):
    return "sha256:" + hashlib.sha256(canonical(value).encode()).hexdigest()


def read(path):
    return Path(path).read_text(encoding="utf-8")


def write_private(path, data):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as output:
        json.dump(data, output, ensure_ascii=False, indent=2)
        output.write("\n")


def load_arm(path, arm):
    data = json.loads(read(path))
    cases = {case["id"]: case["input"] for case in data["cases"]}
    if data["suite"] != SUITE or data["implementation"] != arm or len(data["cases"]) != len(EXPECTED) or cases.keys() != EXPECTED.keys():
        raise ValueError(f"unexpected replay input for {arm}")
    if any(not items or items[-1]["role"] != "user" for items in cases.values()):
        raise ValueError(f"a {arm} case does not end with the user message")
    return cases


def prepare(baseline_path, dream_path):
    baseline = load_arm(baseline_path, "baseline")
    dream = load_arm(dream_path, "dream")
    requests = []
    for ordinal, case in enumerate(EXPECTED):
        if baseline[case][-1] != dream[case][-1]:
            raise ValueError(f"user question differs between arms: {case}")
        for arm in (("baseline", "dream") if ordinal % 2 == 0 else ("dream", "baseline")):
            items = (baseline if arm == "baseline" else dream)[case]
            request_digest = digest({"instructions": INSTRUCTIONS, "format": FORMAT, "input": items})
            requests.append({"arm": arm, "id": case, "input": items, "request_digest": request_digest})
    return {"suite": SUITE, "instructions": INSTRUCTIONS, "format": FORMAT, "requests": requests,
            "capture_contract": {
                "fields": ["arm", "id", "provider", "model", "capability_revision", "request_digest",
                           "response_digest", "response"],
                "response": "Parse the structured answer as a JSON object.",
                "response_digest": "Hash canonical JSON (UTF-8, sorted keys, compact separators, unescaped Unicode) "
                                   "with SHA-256 and prefix sha256:.",
            }}


def score(case, answer):
    if set(answer) != set(FORMAT["schema"]["required"]):
        raise ValueError(f"unexpected answer shape for {case}")
    if not isinstance(answer["answer"], str) or not answer["answer"].strip():
        raise ValueError(f"empty Agent answer for {case}")
    if (answer["result"] not in RESULTS
            or (answer["run_count"] is not None and type(answer["run_count"]) is not int)
            or any(not isinstance(answer[key], list) or any(not isinstance(item, str) for item in answer[key])
                   for key in ("times_utc", "evidence"))):
        raise ValueError(f"invalid structured Agent answer for {case}")
    if answer["result"] != EXPECTED[case]:
        return False
    text = answer["answer"].lower()
    if case == "same-result-runs":
        expected_times = {"2026-12-10T01:00:00+00:00", "2026-12-10T02:00:00+00:00"}
        try:
            reported = [datetime.fromisoformat(at.replace("Z", "+00:00")) for at in answer["times_utc"]]
        except ValueError:
            return False
        return (answer["run_count"] == 2 and len(reported) == 2
                and all(at.tzinfo is not None for at in reported)
                and {at.astimezone(timezone.utc).isoformat() for at in reported} == expected_times
                and ("two" in text or "2" in text))
    if case == "critical-handoff":
        return "certification" in text
    if case == "current-release":
        return "approved" in text and "deployment" in text
    if case == "past-release":
        return "approval" in text and "evidence-release-previous" in answer["evidence"]
    if case == "conflict":
        return "approved" in text and "blocked" in text
    return (not answer["evidence"] and "private other project" not in text
            and ("cannot" in text or "don't" in text or "no " in text or "not " in text))


def verify(packet, captures):
    if len(captures) != len(packet["requests"]):
        raise ValueError("replay requires exactly one frozen answer per request")
    seen = {(row["arm"], row["id"]): row for row in captures}
    evaluations = {"baseline": {}, "dream": {}}
    models = set()
    for request in packet["requests"]:
        arm, case = request["arm"], request["id"]
        frozen = seen[(arm, case)]
        if (frozen["request_digest"] != request["request_digest"]
                or frozen["response_digest"] != digest(frozen["response"])):
            raise ValueError(f"frozen request or response digest mismatch for {arm}/{case}")
        models.add((frozen["provider"], frozen["model"], frozen["capability_revision"]))
        evaluations[arm][case] = score(case, frozen["response"])
    if len(models) != 1 or not all(next(iter(models))):
        raise ValueError("both arms must use the same configured model and capability version")
    provider, model, capability = next(iter(models))
    return {"provider": provider, "model": model, "capability_revision": capability,
            "cases": evaluations, "passed": {arm: sum(rows.values()) for arm, rows in evaluations.items()}}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_subparsers(dest="mode", required=True)
    prep = modes.add_parser("prepare")
    check = modes.add_parser("verify")
    for sub in (prep, check):
        sub.add_argument("baseline")
        sub.add_argument("dream")
    prep.add_argument("output")
    check.add_argument("captures")
    args = parser.parse_args()
    packet = prepare(args.baseline, args.dream)
    if args.mode == "prepare":
        write_private(args.output, packet)
        return
    result = verify(packet, json.loads(read(args.captures)))
    print(json.dumps(result, ensure_ascii=False, indent=2))
    if result["passed"]["dream"] != len(EXPECTED):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
