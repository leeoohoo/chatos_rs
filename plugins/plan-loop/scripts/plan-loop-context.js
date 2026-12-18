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
    'Handle the current request directly. For status, read the current task state and report it. For clear authorized work, carry it out using the capabilities and Tasks appropriate to the scope. Use planning when the requested result is a proposal or a consequential decision needs investigation.',
    'Choose how to organize investigation or execution Tasks from the scope, capabilities, and dependencies. A draft for separate work can remain pending while independent work proceeds.',
    'For a plan that the user needs to confirm, save the proposal in Requirement Survey. When the Host resumes work from confirmation, use the exact confirmed revision. On a later request to carry out an existing confirmed plan, reference that version when creating the Task or graph.',
    'Use Requirement Survey for a consequential decision that genuinely needs the user. During execution, investigate technical problems and try a materially different safe method when supported by evidence.'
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
