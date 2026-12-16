# WT prompt transport

Use only for an authorized advisory reminder to a verified worker whose
prompt and input receipts can be inspected. WT access does not confer consent;
follow host approvals and the [terminal security model](../../../../doc/security-model.md).
Wait for an idle agent composer. Do not use a returned shell, a running
interactive command, a permission dialog, an existing draft, or an ambiguous
target. If a host cannot reliably show composer state or worker input receipts,
do not send.

1. **Discover without sending.** Resolve `wtcli` through the agent-owned
   shell and read `wtcli --help` and relevant subcommand help. Check support
   for explicit targets and bounded reads. For an authorized native source
   pane, `wtcli --json get-pane-context -t <pane-guid> --max-lines 12 --max-chars 1600`
   can supplement the binding; `wtcli --json capture-pane -t <pane-guid> --max-lines 20`
   can supplement composer observation. Do not search other panes to find a
   plausible target. A conversation ID or a source pane associated with a
   helper is not proof of the helper's input endpoint.
2. **Prepare and recheck.** Record one pending message with a unique
   `[monitor:<receipt>]` tag and `[source:coach]` so the worker can distinguish
   advice from human instruction. Use concise, single-line advisory prose
   without private transcript excerpts, executable commands, or control
   characters. Reconfirm current identity, authority, and an empty agent
   composer immediately before typing.
3. **Type, inspect, then submit.** In the agent-owned shell, use
   `wtcli send-keys -t <pane-guid> --raw <message>` with the message passed
   as one literal argument, never as interpolated shell code. Inspect for an
   exact composer match and unchanged target and input state. Only then use
   `wtcli send-keys -t <pane-guid> Enter` separately. On any mismatch, stop
   without clearing, correcting, or submitting the draft. Do not substitute
   MCP insertion, event publication, focus changes, or other key sequences.
4. **Verify receipt.** Look for the exact tag in a subsequent input event in
   the bound worker conversation. A successful CLI exit or a visible draft
   does not establish receipt. If either action or receipt is uncertain,
   keep the send pending and inspect fresh evidence without retrying. Record
   “unconfirmed” if no receipt can be established.

For profile or skill maintenance, use help and source inspection only. Do not
exercise the send procedure against real sessions.
