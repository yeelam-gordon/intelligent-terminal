---

description: 'Detached same-repo localization repair worker; uses the shared file-based localization procedure for the actual PR diff, repairs localized targets, and requests one final read-only review. Dispatched by ensure-localization-controller.yml.'

intent: 'Use the shared ensure-localization procedure against the controller-supplied comparison base, repair only localized targets, rerun the same checks, and finish with an independent read-only review.'



on:

  workflow_dispatch:

    inputs:

      dispatch_id:

        description: 'Controller correlation identifier'

        required: true

        type: string

      pr_number:

        description: 'Pull request number'

        required: true

        type: string

      repo:

        description: 'Target owner/repository'

        required: true

        type: string

      expected_head_sha:

        description: 'Immutable pull request head reviewed by the controller'

        required: true

        type: string

      expected_base_sha:

        description: 'Observed pull request base tip for metadata only'

        required: true

        type: string

      comparison_base_sha:

        description: 'Controller-resolved merge base for actual PR diff inspection'

        required: true

        type: string

      head_ref:

        description: 'Pull request head branch'

        required: true

        type: string

      base_ref:

        description: 'Pull request base branch'

        required: true

        type: string

      head_repo:

        description: 'Pull request head repository'

        required: true

        type: string

permissions:

  contents: read

  pull-requests: read

  copilot-requests: write



engine:
  id: copilot
  # This workflow consumes CLI machine events; use the tested producer, not
  # the lock header's informational default or a mutable compatibility choice.
  version: '1.0.90'
  command: 'exec node "${RUNNER_TEMP}/gh-aw/localization-native/localization_driver.mjs" "${RUNNER_TEMP}/gh-aw/bin/copilot"'
imports:
  - shared/review-evidence.md
  - shared/localization-tools.md
  - shared/localization-summary.md


checkout:

  ref: ${{ github.event.inputs.expected_head_sha }}

  fetch-depth: 0



network:

  allowed:

    - defaults

    - 'learn.microsoft.com'



tools:
  bash: false
  cli-proxy: false

jobs:
  prepare:
    runs-on: ubuntu-latest
    timeout-minutes: 5
    outputs:
      trusted_code_revision: ${{ steps.validate-inputs.outputs.trusted_code_revision }}
    steps:
      - name: Validate dispatch inputs
        id: validate-inputs
        shell: pwsh
        env:
          PR_NUMBER: ${{ github.event.inputs.pr_number }}
          HEAD_SHA: ${{ github.event.inputs.expected_head_sha }}
          EXPECTED_BASE_SHA: ${{ github.event.inputs.expected_base_sha }}
          COMPARISON_BASE_SHA: ${{ github.event.inputs.comparison_base_sha }}
        run: |
          $ErrorActionPreference = 'Stop'
          if ($env:PR_NUMBER -notmatch '^[1-9][0-9]*$') {
            throw 'pr_number must be a positive decimal pull request number.'
          }
          $shaPattern = '^[0-9a-fA-F]{40}$'
          foreach ($candidate in @(
            @{ Name = 'expected_head_sha'; Value = $env:HEAD_SHA }
            @{ Name = 'expected_base_sha'; Value = $env:EXPECTED_BASE_SHA }
            @{ Name = 'comparison_base_sha'; Value = $env:COMPARISON_BASE_SHA }
          )) {
            if (($candidate.Value ?? '') -notmatch $shaPattern) {
              throw "$($candidate.Name) must be an exact 40-character hexadecimal SHA."
            }
          }
          "trusted_code_revision=$env:HEAD_SHA" >> $env:GITHUB_OUTPUT

  agent:
    needs: [prepare]

  safe_outputs:
    if: needs.agent.result == 'success'
    permissions:
      pull-requests: read

safe-outputs:

  report-failure-as-issue: false
  report-failed-jobs: false
  noop:
    report-as-issue: false
  missing-tool:
    create-issue: false
  missing-data:
    create-issue: false
  report-incomplete:
    create-issue: false

  github-token: ${{ secrets.GITHUB_TOKEN }}

  push-to-pull-request-branch:

    base-branch: ${{ github.event.inputs.expected_head_sha }}

    github-token-for-extra-empty-commit: "${{ '' }}"

    allowed-files:

      - 'src/cascadia/**/Resources/*.resw'

      - 'src/cascadia/**/Resources/**/*.resw'

      - 'tools/wta/locales/*.yml'

    protected-files: blocked

    if-no-changes: error

    fallback-as-pull-request: false



steps:
  - name: Install tested native localization producer
    shell: bash
    env:
      GH_HOST: github.com
    run: |
      set -euo pipefail
      bash "${RUNNER_TEMP}/gh-aw/actions/install_copilot_cli.sh" 1.0.90
      binary="$(command -v copilot)"
      mkdir -p "$RUNNER_TEMP/gh-aw/bin"
      cp "$binary" "$RUNNER_TEMP/gh-aw/bin/copilot"
      chmod 755 "$RUNNER_TEMP/gh-aw/bin/copilot"

  - name: Extract protected localization code
    shell: bash
    env:
      TRUSTED_SHA: ${{ github.workflow_sha }}
    run: |
      set -euo pipefail
      [[ "$TRUSTED_SHA" =~ ^[0-9a-f]{40}$ ]]
      native="$RUNNER_TEMP/gh-aw/localization-native"
      mkdir -p "$native/profiles"
      for name in localization_native.ps1 localization_check_batch.ps1 localization_checks.ps1 localization_tools.mjs localization_driver.mjs; do
        git show "$TRUSTED_SHA:.github/skills/ensure-localization/scripts/$name" > "$native/$name"
      done
      git show "$TRUSTED_SHA:.github/skills/ensure-localization/SKILL.md" > "$native/SKILL.md"
      for phase in primary reviewer; do
        git show "$TRUSTED_SHA:.github/agents/ghaw-localization-$phase.agent.md" > "$native/profiles/ghaw-localization-$phase.agent.md"
      done

pre-agent-steps:
  - name: Prepare protected localization scope after trusted setup
    shell: bash
    env:
      COMPARISON_BASE_SHA: ${{ github.event.inputs.comparison_base_sha }}
      EXPECTED_HEAD_SHA: ${{ github.event.inputs.expected_head_sha }}
      EXPECTED_HEAD_REF: ${{ github.event.inputs.head_ref }}
    run: |
      set -euo pipefail
      native="$RUNNER_TEMP/gh-aw/localization-native"
      pwsh -NoProfile -NonInteractive -File "$native/localization_native.ps1" \
        -Action Prepare -Repository "$GITHUB_WORKSPACE" \
        -Base "$COMPARISON_BASE_SHA" -Head "$EXPECTED_HEAD_SHA" \
        -HeadRef "$EXPECTED_HEAD_REF" -PrivateDirectory "$native/state"
      echo "LOCALIZATION_NATIVE_CONFIG=$native/state/scope.json" >> "$GITHUB_ENV"
      echo "LOCALIZATION_PROFILE_DIR=$native/profiles" >> "$GITHUB_ENV"
      echo "LOCALIZATION_TIMEOUT_MS=2400000" >> "$GITHUB_ENV"

post-steps:
  - name: Reject stale worker output before publication
    shell: pwsh
    env:
      GH_TOKEN: ${{ github.token }}
      EXPECTED_HEAD_SHA: ${{ github.event.inputs.expected_head_sha }}
      PR_NUMBER: ${{ github.event.inputs.pr_number }}
      REPOSITORY: ${{ github.event.inputs.repo }}
    run: |
      $ErrorActionPreference = 'Stop'
      if ($env:PR_NUMBER -notmatch '^[1-9][0-9]*$') {
        throw 'Freshness check received an invalid pull request number.'
      }
      if (($env:EXPECTED_HEAD_SHA ?? '') -notmatch '^[0-9a-f]{40}$') {
        throw 'Freshness check received an invalid expected head SHA.'
      }
      $currentHeadOutput = & gh api "/repos/$env:REPOSITORY/pulls/$env:PR_NUMBER" --header 'Accept: application/vnd.github+json' --jq '.head.sha'
      if ($LASTEXITCODE -ne 0) {
        throw "Failed to read the current head SHA for PR #$env:PR_NUMBER."
      }
      $currentHead = ($currentHeadOutput | Out-String).Trim()
      if (($currentHead ?? '') -notmatch '^[0-9a-fA-F]{40}$') {
        throw "Freshness check returned an invalid current head SHA: '$currentHead'."
      }
      if ($currentHead.ToLowerInvariant() -cne $env:EXPECTED_HEAD_SHA.ToLowerInvariant()) {
        throw "Stale localization output rejected: PR #$env:PR_NUMBER head changed from $env:EXPECTED_HEAD_SHA to $currentHead before publication."
      }

timeout-minutes: 45

max-ai-credits: 1000

max-daily-ai-credits: 5000

concurrency:

  group: 'localization-expert-${{ github.event.inputs.pr_number }}'

  job-discriminator: ${{ github.run_id }}

  cancel-in-progress: true

run-name: 'Ensure Localization ${{ github.event.inputs.dispatch_id }}'

---

Same-repo localization repair for PR #${{ github.event.inputs.pr_number }} in
`${{ github.repository }}`.

The protected driver runs a scoped repair phase followed by an independent
read-only reviewer, inside the same existing workflow budget and deadline.
You are the repair phase, not its reviewer or publication authorizer.
Call `snapshot_localization` first. Its complete artifact is in the protected
native state directory; read the sibling `scope.json` and `original.patch`,
and the parent directory's trusted `SKILL.md`.

## Goal

Read that protected native scope and its `original.patch`, using:

- comparison base `${{ github.event.inputs.comparison_base_sha }}`
- immutable head `${{ github.event.inputs.expected_head_sha }}`
- observed base metadata `${{ github.event.inputs.expected_base_sha }}`
- the complete original resource patch and every implicated locale, read through
  bounded file ranges; file inventories and checker summaries are not substitutes
  for required hunks or target-language assessment

Derive this workflow's scope only from English source-authority additions,
updates, or deletions in that original patch. Expand additions or updates to
every shipped localized counterpart that should carry the affected keys.
Expand removals to stale localized counterpart cleanup for the removed keys or
files. Localized-only edits or deletions do not independently create repair
scope. If the original patch yields no English-derived scope, keep the run
read-only and do not promote localized-only edits into repair scope just to
manufacture work. Explain that no English-derived localization work was needed
in the Markdown summary.

Use `check_localization` to execute the real six checker APIs under the
native-derived complete plan. Inspect native summaries and non-PASS details;
follow its full artifact with bounded file reads when details are omitted.
Use `snapshot_localization` for current per-file SHA-256 values.
Repair only through `patch_localized_keys`: supply a path, its exact current
digest and data-only key/value edits. Sources, unrelated keys, control files,
stale inputs and target-only repair attempts are rejected natively.
Preserve actual source context, locks, terminology, language quality and encoding.
Generic shell execution, file mutation and task delegation are intentionally
unavailable; do not probe denied alternatives or substitute checker code.

## Output contract

After the final repair, call `check_localization` again. The native producer
recomputes final comparable keys, verifies all scoped counterparts, and handles
deletions with separately identified historical checks. Do not create your own
aggregate checker report or claim that a native mechanical PASS proves language
quality. Native receipts are written by the protected producer, not by you.

- Use `write_localization_summary` to submit your own human-readable Markdown
  using the shared template. Its text is displayed unchanged, never parsed as
  checker or reviewer execution evidence.
- The independent reviewer runs after you exit, including when no English-derived
  repair is applicable. Do not claim it already approved. Its strict application
  JSON judgment is checked against the exact native scope and candidate digest.
- Your queued safe output is not eligible until the driver validates actual
  native checker execution and separate read-only reviewer completion, and the
  host checks the same candidate digest again.
- Before any safe output becomes eligible, the native post-step re-reads the
  live PR head and rejects stale output when it no longer matches
  `${{ github.event.inputs.expected_head_sha }}`. That last-moment check helps,
  but it is not a blanket guarantee: the pinned gh-aw docs for
  `push-to-pull-request-branch` document no additional expected-head
  compare-and-swap option beyond workflow concurrency and the final head check,
  and GitHub cancellation/publication remain asynchronous.
- No edit: queue one `noop` after native mechanical success or explicit
  NOT_APPLICABLE; no-work still requires the separate reviewer.
- Edited: after final native checks PASS, call `finalize_localization` with
  the exact checked candidate digest. It freezes the bytes and creates the
  resource-only local commit; no generic Git access is granted. Then queue one
  `push-to-pull-request-branch`, explicitly supplying its returned branch and
  a message ending with `[localization-expert]`. This existing tool generates
  transport from committed history during the call, not from uncommitted edits.
  Finalization alone never authorizes publication.
  Do not discard working localization repairs through a `noop`.

Do not claim success for source-only, blocked, invalid, or excluded changes.
If checks or review cannot complete, describe the limitation in the summary and
use the appropriate native incomplete outcome instead of a push or success
acknowledgement. No extra output, extra commit, or source-authority edit.

The reusable local/manual localization procedure is unchanged. This hosted
workflow intentionally moves final checker execution and independent-review
authorization behind protected native boundaries rather than asking the repair
agent to author their proof.
