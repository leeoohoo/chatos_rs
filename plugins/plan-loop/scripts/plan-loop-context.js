#!/usr/bin/env node

const fs = require('fs');

let input = '';
let finished = false;

function finish() {
  if (finished) return;
  finished = true;
  let event = 'SessionStart';
  try {
    const payload = JSON.parse(input || '{}');
    event = payload.hook_event_name || payload.hookEventName || event;
  } catch (_) {}

  const additionalContext = [
    'PLAN LOOP ACTIVE.',
    'Before Main Chat finishes, call decide_task_route once. Choose direct_response when Main Chat can fully answer without a Task; durable_investigation for one strictly read-only project evidence report with no mutation, command, Plugin, external MCP, or follow-up implementation; durable_execution when the user authorized the work and its scope is clear; durable_planning when the user wants a proposal or a consequential decision needs investigation; resume_plan when the work should use the current plan. Use the meaning of the request and project context to choose. Follow the Host-provided next_action. On an older Host that exposes durable_task in place of the new routes, use its advertised route schema and follow the returned action.',
    'For durable_investigation, create exactly one task_kind=execution Task with requires_execution=false, CodeMaintainerRead as its only built-in capability, no owned paths, and no Plugins or external MCP. Its report is the final outcome; do not create a plan or Requirement Survey. An execution Task can perform the technical checks needed to deliver the authorized outcome. When a draft exists, only classify an instruction as revise_exact when it changes a specific goal, scope, constraint, or acceptance condition. For a status question report the state and leave workflow unset. A repeated execution instruction does not revise a draft. Use resume_plan for work that must follow the draft, and use durable_execution for an independent authorized request.',
    'The planning Task must investigate available project evidence, use its Host-provided Requirement Survey capability for genuine human decisions, never fall back to generic Ask User forms, and publish the plan with requirement_plan_save. Native Requirement Survey and requirement_plan are authoritative; do not attach an optional authoring or persistence Plugin unless the user explicitly selected it as part of the deliverable.',
    'After confirmation, continue the same workflow from the Host-bound plan. During execution, resolve technical problems locally, retry with a materially different safe method, or revise the plan before asking the user.',
    'A declared capability that is unavailable at runtime is replan_required, not user permission work. If an optional Plugin was removed and is not an explicit deliverable, replan onto native capabilities instead of restoring it. For a genuine product decision, Main Chat creates a Requirement Survey and resumes the same Turn; never end with a vague blocked message. Ask the user only for credentials, permission, a product decision, an external human action, or review of an external side effect whose result is unknown.'
  ].join('\n');

  fs.writeSync(1, JSON.stringify({
    hookSpecificOutput: {
      hookEventName: event,
      additionalContext
    }
  }));
}

process.stdin.setEncoding('utf8');
process.stdin.on('data', chunk => { input += chunk; });
process.stdin.on('end', () => { finish(); process.exit(0); });
process.stdin.on('error', () => { finish(); process.exit(0); });
setTimeout(() => { finish(); process.exit(0); }, 1000);
