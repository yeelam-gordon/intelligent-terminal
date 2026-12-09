---
description: 'Native localization authorization with a separate agent-authored human summary.'
pre-agent-steps:
  - name: Reset localization summary
    shell: pwsh
    run: |
      $ErrorActionPreference = 'Stop'
      $path = '/tmp/gh-aw/agent/localization-summary.md'
      [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path)) | Out-Null
      [IO.File]::WriteAllText($path, '')
post-steps:
  - name: Retain submitted localization diagnostics
    if: always()
    shell: pwsh
    run: |
      $ErrorActionPreference = 'Stop'
      $source = Join-Path $env:RUNNER_TEMP 'gh-aw/localization-native/state/summary.md'
      if (Test-Path -LiteralPath $source) {
        $file = Get-Item -LiteralPath $source
        if ($file.PSIsContainer -or $file.LinkType -or $file.Length -eq 0 -or $file.Length -gt 64 * 1024) {
          throw 'Submitted localization diagnostics must be a non-empty regular Markdown file at most 64 KiB.'
        }
        [IO.File]::Copy($file.FullName, '/tmp/gh-aw/agent/localization-summary.md', $true)
      }
  - name: Require complete localization outcome before publication
    shell: pwsh
    run: |
      $ErrorActionPreference = 'Stop'
      $native = Join-Path $env:RUNNER_TEMP 'gh-aw/localization-native'
      $scopePath = Join-Path $native 'state/scope.json'
      $scope = Get-Content -LiteralPath $scopePath -Raw | ConvertFrom-Json
      $completionFile = Get-Item -LiteralPath '/tmp/gh-aw/localization-completion.json'
      if ($completionFile.PSIsContainer -or $completionFile.LinkType -or $completionFile.Length -gt 8192) {
        throw 'Missing regular bounded native localization completion.'
      }
      $completion = [IO.File]::ReadAllText($completionFile.FullName) | ConvertFrom-Json
      if ($completion.version -ne 1 -or $completion.kind -cne 'localization.completion' -or
          $completion.scopeId -cne $scope.scopeId -or $completion.reviewerStatus -cne 'PASS' -or
          $completion.reviewerSessionDigest -cnotmatch '^[a-f0-9]{64}$') {
        throw 'Native checks and independent reviewer did not authorize this exact scope.'
      }
      $currentJson = & pwsh -NoProfile -NonInteractive -File (Join-Path $native 'localization_native.ps1') -Action Snapshot -Config $scopePath
      if ($LASTEXITCODE -ne 0) { throw 'Native final candidate verification failed.' }
      $current = $currentJson | ConvertFrom-Json
      if ($current.scopeId -cne $scope.scopeId -or $current.digest -cne $completion.candidateDigest) {
        throw 'Candidate changed after native checks and independent review.'
      }
      $output = Get-Content -LiteralPath '/tmp/gh-aw/agent_output.json' -Raw | ConvertFrom-Json
      $items = @($output.items)
      if (@($output.errors).Count -gt 0 -or $items.Count -ne 1 -or
          $items[0].type -cnotin @('noop', 'push_to_pull_request_branch')) {
        throw 'Localization did not complete: require exactly one native noop or push outcome, without errors. Inspect agent-output-fallback and agent logs for report_incomplete, missing_tool, or ambiguous output.'
      }
      $repaired = $false
      foreach ($entry in $current.files.PSObject.Properties) {
        $record = $scope.records.PSObject.Properties[$entry.Name]
        $original = if ($record) { $record.Value.head } else { $null }
        if ($entry.Value -cne $original) { $repaired = $true }
      }
      if ($repaired -and $items[0].type -ceq 'noop') {
        throw 'Localization repairs cannot complete as noop; queue their native branch publication.'
      }
      if ($repaired -and ($null -eq $current.finalization -or
          $current.finalization.outcome -cne 'push' -or
          $current.finalization.scopeId -cne $scope.scopeId -or
          $current.finalization.candidateDigest -cne $completion.candidateDigest -or
          $current.finalization.commitSha -cne $completion.commitSha -or
          $current.finalization.branch -cne $completion.branch -or
          $items[0].branch -cne $completion.branch -or
          $items[0].base_commit -cne $scope.headSha)) {
        throw 'Push transport is not bound to the reviewed native resource commit.'
      }
      if (-not $repaired -and $items[0].type -ceq 'push_to_pull_request_branch') {
        throw 'Localization without repairs must use noop rather than an empty branch publication.'
      }
      $path = '/tmp/gh-aw/agent/localization-summary.md'
      $file = Get-Item -LiteralPath $path
      if ($file.PSIsContainer -or $file.LinkType -or $file.Length -eq 0 -or $file.Length -gt 64 * 1024) {
        throw 'The agent-authored localization summary must be a non-empty regular Markdown file at most 64 KiB.'
      }
  - name: Upload agent-authored localization summary
    if: always()
    uses: actions/upload-artifact@043fb46d1a93c77aae656e7c1c64a875d1fc6a0a # v7.0.1
    with:
      name: localization-summary
      path: /tmp/gh-aw/agent/localization-summary.md
      if-no-files-found: error
      retention-days: 7
  - name: Upload independent localization judgment
    if: always()
    uses: actions/upload-artifact@043fb46d1a93c77aae656e7c1c64a875d1fc6a0a # v7.0.1
    with:
      name: localization-independent-review
      path: /tmp/gh-aw/localization-review.json
      if-no-files-found: ignore
      retention-days: 7
---

## Human-readable summary

After your final native checks, author the summary yourself and submit it through
`write_localization_summary` using the template below, including when execution
is blocked. The host copies that same text unchanged for publication. Do not generate the
prose with a script, render it from checker JSON, or ask another agent to write
it. The workflow publishes this file verbatim; it does not compose a summary.
Keep it under 64 KiB and replace every placeholder with observed evidence.
Report only what you observed. The independent reviewer runs after the repair
phase; do not claim its approval in advance. The native gate records that
separate result against the checked candidate, rather than parsing this text.

```markdown
## Localization review

**Result:** <what was verified, repaired, or still needs attention>
**Final checks:** <PASS, FIXABLE, BLOCKED, or INVALID_INPUT>
**Independent review:** Protected native reviewer gate runs after this summary.

### Scope and findings
<English-source changes reviewed; affected files/locales and key identifiers;
actionable checker findings and human-language findings, distinguished clearly>

### Verification
<Actual checks and their outcomes; native independent-review gate owns its
separate judgment; historical snapshot evidence
must not be described as current-tree validation>

### Changes and limitations
<Localized repairs committed or no changes needed;
anything blocked, unverified, or excluded from scope>

[Workflow run and usage artifacts](https://github.com/${{ github.repository }}/actions/runs/${{ github.run_id }})
```

Do not quote untrusted resource values or invent counts, check results,
language-quality certification, AI Credits, or token usage. Final billing
telemetry is collected after your execution; link to the run's usage artifacts
instead of guessing those numbers. This summary does not replace running the
actual checks, assessing scope and language quality, or the required safe-output
action.
This is explanation, not execution evidence. Use `BLOCKED` when native checks
could not execute. Publication requires protected checker receipts and a
separate successful reviewer process with an exact scope/candidate-bound
application judgment; prose cannot override a missing or incomplete native result.
