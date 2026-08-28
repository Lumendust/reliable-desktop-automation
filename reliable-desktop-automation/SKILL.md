---
name: reliable-desktop-automation
description: Build reliable automations for Windows desktop applications when no suitable API exists and a human can complete the task through the UI. Use this skill to investigate intermittent desktop workflows, define success evidence, model UI and process states, add bounded retries and clean restarts, validate final files, and combine computer control with deterministic scripts.
---

# Reliable Desktop Automation

## Tool compatibility

This package is formatted for the Codex Skill system, so direct installation and automatic triggering are Codex-specific. The method itself is not tied to a Codex-private API, model, or computer-control implementation.

Use ChatGPT computer control, another desktop-control surface, or a human-assisted inspection step during discovery. Keep the reusable parts—success evidence, state transitions, clean recovery, bounded retries, logging, and final validation—independent from that control surface.

When adapting this Skill to another agent ecosystem, port the workflow and application adapter to that ecosystem's instruction format. Do not assume that importing the `.skill` archive alone will make another agent recognize it.

## Core principle

Treat desktop automation as a state machine with evidence, not as a sequence of clicks.

Do not mark a task successful because a button was clicked, a page opened, or a process exited. Define the business success signal and verify the final deliverable.

Keep application-specific details in an adapter layer. Keep the workflow, evidence, recovery, and validation rules reusable.

## Workflow

### 1. Define the task contract

Before writing automation code, record:

- Inputs: account, link, dates, parameters, and target directory.
- Output: files, records, exports, or other user-visible deliverables.
- Success oracle: the exact log text, UI state, file condition, or server result that proves success.
- Failure oracle: the exact error text or state that proves failure.
- Timeout: how long an unresolved attempt may remain active.
- Reset policy: whether failure requires a new process, a new session, or a full environment reset.
- Acceptance checks: what must be true before reporting completion.

If success cannot be stated precisely, pause implementation and collect more evidence.

### 2. Establish a manual baseline

Observe a human completing the task successfully. Record state transitions, not only gestures:

- Which processes and windows are open;
- Which controls are used and when they become available;
- Which fields are read back after being changed;
- What appears before, during, and after processing;
- Which logs or files change;
- What the operator does after a failure;
- Which source and destination directories contain the result.

When behavior is intermittent, repeat the manual task and vary one factor at a time. Do not promote one lucky gesture into a mandatory rule.

### 3. Choose the control surface

Use the most stable interface available:

1. Application API or command line, when officially available and sufficient.
2. Accessibility/UI Automation controls with stable names, roles, or identifiers.
3. Win32 or native automation APIs for process and window lifecycle.
4. Real foreground mouse and keyboard input only where the application requires it.
5. Coordinates or image matching only as a last resort, with explicit verification.

Use computer control during discovery and validation to inspect the real desktop, focus, overlays, loading states, and unexpected dialogs. When the platform requires permission, enable computer control for the applications in scope.

Do not assume that a visible page, a focused field, or a sent key means the application accepted the action. Read back the resulting state.

### 4. Implement a deterministic lifecycle

Structure the executor as explicit states, for example:

~~~text
Prepare environment
  -> Start process with the required working directory
  -> Discover the intended window and controls
  -> Set inputs and read them back
  -> Trigger the operation
  -> Observe UI and file logs
  -> Succeeded | Failed | Timed out
  -> Validate deliverables
~~~

Record the process path, working directory, process ID, window identity, attempt number, and timestamps.

Use absolute paths for source and destination roots. Never let a relative path silently resolve against the shell's current directory.

### 5. Define evidence and diagnostics

Prefer exact, machine-readable evidence:

- Success and failure log tokens;
- Stable UI text or control state;
- Process exit status, when meaningful;
- Expected output files and counts;
- File timestamps, names, sizes, or date-range checks;
- A run manifest describing inputs, attempts, states, and artifacts.

Write timestamped JSONL or equivalent diagnostics for each attempt. Capture enough context to distinguish:

- Action accepted;
- UI transition completed;
- Business operation succeeded;
- Files were produced;
- Final archive and manifest were written.

### 6. Recover from failure cleanly

Differentiate three terminal outcomes:

- Success: the success oracle is observed and acceptance checks pass.
- Failure: the failure oracle is observed.
- Timeout: no terminal oracle appears within the result window.

When the application has a poisoned or single-use failure state, stop interacting with that instance. Close it, confirm termination, start a fresh instance with the required working directory, and repeat from a clean baseline.

Use a bounded retry count. Never create an infinite click loop. Preserve the evidence from every attempt and report the attempt history.

Do not retry in the same process merely because a second click works in a different manual run. Confirm the application's reset semantics first.

### 7. Validate the final deliverable

Do not stop at a successful intermediate state. Verify:

- Expected files exist in the real source directory;
- Files meet the requested date, account, or content filters;
- Files are copied or moved to the intended directory named by the full public account name;
- No unintended files are included;
- Manifest or checkpoint data is written successfully;
- The executor returns a status consistent with the artifacts.

If any final check fails, report the run as failed even if an earlier step succeeded.

### 8. Separate the generic engine from the application adapter

Keep reusable control logic separate from application-specific configuration:

~~~text
Generic engine:
  state machine, evidence, timeout, retry, reset, logging, validation

Application adapter:
  executable path, working directory, window selectors, control selectors
  input mapping, success/failure tokens, source directory, archive rules
~~~

This separation allows the same method to serve downloaders, ERP systems, finance tools, browser back offices, and legacy internal applications.

### 9. Use an evidence-driven collaboration loop

When working with a human operator:

1. Ask for the exact manual action and observed result.
2. Convert the observation into a testable hypothesis.
3. Change one variable.
4. Run the smallest useful test.
5. Compare UI, logs, process state, and files.
6. Update the adapter or state machine.
7. Run offline checks before another real test.

State conclusions with confidence levels. Distinguish confirmed conditions from plausible timing effects and unresolved hypotheses.

### 10. Respect operational boundaries

Expect foreground input, login state, permissions, screen locking, application versions, network behavior, and third-party terms to affect the result.

If the executor occupies the user's desktop, use a separate Windows session, virtual machine, or dedicated computer when isolation is required.

Do not package credentials, cookies, personal paths, private account data, or third-party binaries in a public Skill. Follow the target application's terms, access permissions, copyright rules, and automation policies.

## Acceptance checklist

Before declaring a desktop automation complete, confirm:

- The manual baseline is documented.
- Success, failure, and timeout are distinct.
- The required working directory and permissions are explicit.
- The executor reads evidence instead of relying on sleeps alone.
- Failure recovery starts from the correct clean state.
- Retries are bounded and diagnosable.
- Final files and manifests are validated.
- Application-specific selectors and rules are isolated from generic logic.
