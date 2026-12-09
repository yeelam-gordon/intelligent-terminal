# Hosted localization evidence boundary

The reusable localization skill still supports local/manual callers. The hosted
`ensure-localization` workflow uses a protected native adapter so the repair
agent cannot authorize its own checker or independent-review completion.

## Native facts and model judgments

The workflow prepares trusted code, fixed profiles, exact original Git inputs
and `scope.json` before inference. The agent sees that directory read-only.
The host-native tool server alone can write checker receipts and apply permitted
localized key edits. Sources, unrelated keys, control files and stale inputs are
rejected. Serialized native operations prevent patch/check races.

`localization_native.ps1` derives the checker plan from original English changes,
all implicated counterparts and final comparable keys. It invokes the existing
six checker APIs directly. Deleted inputs use separately identified historical
snapshots; target-only review does not grant repair authority. Empty repair scope
is explicit `NOT_APPLICABLE`, not invented checker success.

| Record | Producer and binding |
|---|---|
| `scope.json`, version1 | Protected preparation; exact base/head, original patch, file hashes, keys and counterparts; `scopeId` binds the descriptor. |
| `localization.checks`, version1 | Native tool server after real checks; scope, exact candidate snapshot digest, status/exit code and full artifact SHA-256. |
| `localization.finalization`, version1 | Native finalizer after successful checks; exact candidate digest, original parent, controller branch, resource-only commit and changed paths. No remote write. |
| Reviewer judgment, version1 | Separately invoked read-only reviewer; exact `scopeId` and `candidateDigest`, status and bounded findings. This is AI-authored application JSON, not a native language-correctness certificate. |
| `localization.completion`, version1 | Protected driver after actual primary/reviewer processes and native candidate verification; checker artifact identity and reviewer session digest. |

The primary requests native finalization only after final checks. It creates a
local resource-only commit before the existing push tool generates transport
from committed history. Preparation runs after trusted agent-configuration
restoration, which can deliberately leave non-resource working files different
from the PR's index. The protected scope binds that exact post-setup baseline.
Trusted code extraction stays in the early setup steps. Scope preparation is a
separate late pre-agent step; the compiled agent job places it after base-agent,
inline-agent and inline-skill restoration and before CLI inference.
Every snapshot and finalization requires its non-resource paths, types, bytes
and executable state to remain unchanged; new non-resource work and staged or
hidden-index work reject. Restored configuration is never staged or committed.
Resource paths cannot receive a baseline exemption.

Finalization rejects unrelated/staged work, byte-transforming
filters and foreign history, disables hooks, and freezes further repairs.
The commit must have the original immutable head as its sole parent.

The driver validates the actual checker artifact, finalization and Git identity,
and rehashes candidate bytes before and after independent review. The host checks the same snapshot again,
requires a fresh PR head and one native publication outcome, and rejects `noop`
when repairs would otherwise remain unpublished. Human Markdown is copied
unchanged, including submitted blocked diagnostics, but never parsed to
authorize execution or approval.

Validated reviewer judgments, including FIXABLE/BLOCKED, are retained separately
in `localization-review.json` with scope/candidate identity, reviewer session
digest and explicit truncation metadata. The serialized artifact is at most
64 KiB and is collected with `always()`, independently of isolated CLI session
homes. It is application judgment, not a completion or publication receipt.
Rejected or malformed judgments never acquire success-shaped completion.

## Transport and runtime

The primary has read/search, scoped native localization tools and queued safe
outputs, but no generic execution, writing or delegation. The separate reviewer
has only read/search; it cannot repair, execute, delegate or publish. They use
fresh profiles/homes and remain inside the same existing AWF proxy, credit cap
and deadline. Raw source-bearing transcripts are not forwarded into job output.

Native tool summaries are capped at8192 serialized UTF-8 bytes and identify the
complete native artifact for normal ranged reads. Omitted details, CLI spill
notices and first pages do not establish complete model input. The common
`shared/review-evidence.md` contract applies to all six review workflows without
replacing advisory sampling with exhaustive security coverage.

Only this workflow's new machine-event consumer needs its tested CLI1.0.90 pin.
Version1 above is the repository's record schema, not a CLI event-schema version.
The CLI's shipped session-event schema defines tool and assistant events; the
pinned headless CLI execution also supplies the validated terminal result.
Neither establishes reasoning quality.

## Producer-compatible proof

For the opt-in released-producer tests, set `LOCALIZATION_TEST_RUNTIME` to the
verified CLI1.0.90 runtime `index.js`, `LOCALIZATION_TEST_GHAW_WRAPPER` to
gh-aw-actions v0.87.10's `setup/js/mcp_handler_process.cjs`, and
`LOCALIZATION_TEST_GHAW_ACTIONS` to that pinned archive's `setup/js` directory,
then run:

```powershell
node --test .github/skills/ensure-localization/scripts/localization_driver.test.mjs .github/skills/ensure-localization/scripts/localization_producer.test.mjs
```

The integration test verifies package/schema/wrapper identity, runs actual Git,
native PowerShell checks/repairs, the released CLI and independent reviewer
against a credential-free scripted localhost provider. It checks real tool
delivery and rejects malformed/unbound judgments. It also executes the actual
pinned push handler: uncommitted native repairs reject, finalized repairs produce
a real patch/bundle whose commit and tree can be fetched into a local receiver.
The fixture supplies logging/queue sinks but does not replace Git/transport
implementation; a local origin's branch remains unchanged. It does not perform
model inference, GitHub branch publication or hosted-gateway E2E validation.
Without supplied runtime artifacts the corresponding producer tests skip.

The local producer fixture also hash-verifies and runs the unmodified pinned
save/restore setup scripts. A mixed resource/configuration PR creates genuine
restoration dirtiness: changed tracked instructions, a removed PR MCP file and
an untracked restored base-only file. Replaying the previous native finalizer
rejects it; the corrected path commits only the resource repair and keeps all
setup changes unstaged. Later setup mutation or an added path rejects.
This fixture requires Git Bash with a private `/tmp` mapping (Windows default
`C:/Program Files/Git/bin/bash.exe`, or `LOCALIZATION_TEST_BASH`); it refuses
shared `/tmp` mutation. Run it without concurrent Git Bash/MSYS processes that
can retain a different temporary-directory mapping. This is local producer
proof, not a Linux hosted-run claim.

The fixture parses the actual compiled agent steps with Python/PyYAML, validates
their setup order and executes their unchanged extraction, three restoration and
scope-preparation bodies in that order. Controller expressions receive explicit
fixture values; the conditional base restore assumes successful PR checkout.
It verifies protected code extracted from the immutable trusted Git revision.
The order regression also rejects moving the actual compiled Prepare step ahead
of restoration. It does not emulate unrelated runner steps or the hosted job.
