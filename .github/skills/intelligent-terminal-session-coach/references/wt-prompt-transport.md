# WT prompt transport

## Resolve the worker in Intelligent Terminal

Use bounded, read-only queries through the agent-owned shell. Verify the
installed `wtcli` help and always use a known, explicit target.

- **Native pane:** `wtcli --json get-pane-context -t <pane-guid> --max-lines 12 --max-chars 1600`
  can corroborate an authorized binding. Pane output alone does not establish
  the worker's conversation or prove progress.
- **ACP helper:** Resolve the actual running host's
  [runtime state directory](../../../../AGENTS.md#runtime-data-and-diagnostics).
  In a bounded read of its `agent-pane-sessions.jsonl`, match the verified
  provider, location, and ACP `session_id` to `pane_session_id`. The index is
  historical provenance, not live proof. Confirm the current association
  with owning tab or process evidence and `wtcli --json pane-status -t <pane-guid>`.
  A qualified helper can be observed with
  `wtcli --json capture-pane -t <pane-guid> --max-lines 20`; the native
  `get-pane-context` query does not resolve helper panes. Do not substitute
  the helper's source pane or pick the newest session.

## Send only through a session-bound prompt capability

Follow host approvals and the [terminal security model](../../../../doc/security-model.md).
An explicit coaching assignment permits advice, not general terminal input.
Submit only if the host offers a prompt operation that targets the verified
worker conversation, rejects stale or changed input state, and exposes a
verifiable receipt. `wtcli send-keys` does not provide that contract; checking
a composer before a separate keypress does not make it safe. Do not substitute
shell-command insertion, keystrokes, or event publication. Without a suitable
capability, report the limitation and best supported advice in the coach's
own response.

For a supported send, record one pending message with `[source:coach]` and a
unique `[monitor:<receipt>]` tag before submitting. Verify the exact receipt
in the bound conversation. A successful tool exit is not receipt. If receipt
is uncertain, keep the send pending and inspect fresh evidence; do not retry.
