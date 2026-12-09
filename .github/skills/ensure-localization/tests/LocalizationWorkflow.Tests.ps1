#Requires -Modules @{ ModuleName='Pester'; ModuleVersion='5.0.0' }

Describe 'Localization workflow contracts' -Tag 'Unit' {
    BeforeAll {
        $script:workflowRoot = Join-Path $PSScriptRoot '..\..\..\workflows'
        $script:repairPath = Join-Path $script:workflowRoot 'ensure-localization.md'

        function Invoke-WorkerFreshnessCheck {
            param(
                [Parameter(Mandatory)][string]$CurrentHead,
                [int]$ApiExitCode = 0
            )

            $workflow = Get-Content -LiteralPath $script:repairPath -Raw
            $match = [regex]::Match(
                $workflow,
                '(?s)- name: Reject stale worker output before publication.*?run: \|\r?\n(?<script>.*?)\r?\ntimeout-minutes:'
            )
            if (-not $match.Success) { throw 'Cannot locate the native freshness check.' }
            $step = [scriptblock]::Create(($match.Groups['script'].Value -replace '(?m)^      ', ''))
            function gh {
                $global:LASTEXITCODE = $ApiExitCode
                return $CurrentHead
            }
            $names = @('PR_NUMBER', 'EXPECTED_HEAD_SHA', 'REPOSITORY')
            $original = @{}
            foreach ($name in $names) { $original[$name] = [Environment]::GetEnvironmentVariable($name) }
            $previousExitCode = $global:LASTEXITCODE
            try {
                $env:PR_NUMBER = '1'
                $env:EXPECTED_HEAD_SHA = 'a' * 40
                $env:REPOSITORY = 'test/repo'
                & $step
            } finally {
                foreach ($name in $names) { [Environment]::SetEnvironmentVariable($name, $original[$name]) }
                $global:LASTEXITCODE = $previousExitCode
            }
        }

            function Invoke-CompletionGate {
                param(
                    [object[]]$Items = @(@{ type = 'noop' }),
                    [AllowEmptyString()][string]$Summary = "**Final checks:** PASS`n**Independent review:** PASS",
                    [object[]]$Errors = @(),
                    [switch]$MissingSummary,
                    [switch]$Repaired,
                    [switch]$MissingFinalization,
                    [switch]$RetainOnly,
                    [switch]$MissingCompletion,
                    [hashtable]$CompletionOverrides = @{},
                    [hashtable]$SnapshotOverrides = @{},
                    [int]$SnapshotExitCode = 0
                )
                # Unit fixture only: completion is synthetic and Snapshot is the sole
                # native-producer seam. This does not prove producer or CLI execution.
                $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
                [IO.Directory]::CreateDirectory((Join-Path $root 'agent')) | Out-Null
                $state = Join-Path $root 'gh-aw\localization-native\state'
                [IO.Directory]::CreateDirectory($state) | Out-Null
                @{ scopeId = 'a' * 64; headSha = 'd' * 40; records = @{ 'fr.yml' = @{ head = 'original' } } } | ConvertTo-Json -Depth 5 |
                    Set-Content -LiteralPath (Join-Path $state 'scope.json')
                $completion = @{
                    version = 1; kind = 'localization.completion'; scopeId = 'a' * 64
                    candidateDigest = 'b' * 64; reviewerStatus = 'PASS'; reviewerSessionDigest = 'c' * 64
                    commitSha = 'e' * 40; branch = 'fixture-localization'
                }
                foreach ($key in $CompletionOverrides.Keys) { $completion[$key] = $CompletionOverrides[$key] }
                if (-not $MissingCompletion) {
                    $completion | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $root 'localization-completion.json')
                }
                $snapshot = @{ scopeId = 'a' * 64; digest = 'b' * 64
                    files = @{ 'fr.yml' = $(if ($Repaired) { 'repaired' } else { 'original' }) } }
                if ($Repaired -and -not $MissingFinalization) {
                    $snapshot.finalization = @{ outcome = 'push'; scopeId = 'a' * 64; candidateDigest = 'b' * 64
                        commitSha = 'e' * 40; branch = 'fixture-localization' }
                }
                foreach ($key in $SnapshotOverrides.Keys) { $snapshot[$key] = $SnapshotOverrides[$key] }
                @{ items = $Items; errors = $Errors } | ConvertTo-Json -Depth 10 |
                    Set-Content -LiteralPath (Join-Path $root 'agent_output.json')
                if (-not $MissingSummary) {
                    [IO.File]::WriteAllText((Join-Path $state 'summary.md'), $Summary)
                }
                function pwsh {
                    param([switch]$NoProfile, [switch]$NonInteractive, [string]$File, [string]$Action, [string]$Config)
                    if ($Action -cne 'Snapshot' -or
                        $File -cne (Join-Path $root 'gh-aw/localization-native/localization_native.ps1') -or
                        $Config -cne (Join-Path $state 'scope.json')) { throw 'Unexpected native producer call in unit fixture.' }
                    $global:LASTEXITCODE = $SnapshotExitCode
                    $snapshot | ConvertTo-Json -Depth 10 -Compress
                }
                $template = Get-Content -LiteralPath (Join-Path $script:workflowRoot 'shared\localization-summary.md') -Raw
                $match = [regex]::Match($template, '(?s)- name: Require complete localization outcome before publication.*?run: \|\r?\n(?<script>.*?)  - name: Upload agent-authored')
                if (-not $match.Success) { throw 'Cannot locate the native completion gate.' }
                $body = ($match.Groups['script'].Value -replace '(?m)^      ', '').Replace('/tmp/gh-aw', $root.Replace('\', '/'))
                $originalTemp = $env:RUNNER_TEMP
                $previousExitCode = $global:LASTEXITCODE
                try {
                    $env:RUNNER_TEMP = $root
                    $retention = [regex]::Match($template, '(?s)- name: Retain submitted localization diagnostics.*?run: \|\r?\n(?<script>.*?)  - name: Require complete localization')
                    if (-not $retention.Success) { throw 'Cannot locate always-run diagnostic retention.' }
                    $copy = ($retention.Groups['script'].Value -replace '(?m)^      ', '').Replace('/tmp/gh-aw', $root.Replace('\', '/'))
                    & ([scriptblock]::Create($copy))
                    if ($RetainOnly) { return [IO.File]::ReadAllText((Join-Path $root 'agent\localization-summary.md')) }
                    & ([scriptblock]::Create($body))
                    [IO.File]::ReadAllText((Join-Path $root 'agent\localization-summary.md'))
                } finally {
                    $env:RUNNER_TEMP = $originalTemp
                    $global:LASTEXITCODE = $previousExitCode
                }
            }

            function Invoke-WorkerCancellation {
                param(
                    [switch]$KnownRun,
                    [switch]$LateDispatch,
                    [switch]$Completed,
                    [int]$CancelError = 0,
                    [switch]$CompletesDuringCancel
                )
                $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
                [IO.Directory]::CreateDirectory($root) | Out-Null
                $controller = Get-Content -LiteralPath (Join-Path $script:workflowRoot 'ensure-localization-controller.yml') -Raw
                $match = [regex]::Match($controller, '(?ms)^      - name: Cancel unfinished detached worker\r?\n.*?^          script: \|\r?\n(?<script>.*?)(?=^      - name:)')
                if (-not $match.Success) { throw 'Cannot locate detached worker cancellation.' }
                $bodyLiteral = ConvertTo-Json -InputObject ($match.Groups['script'].Value -replace '(?m)^            ', '') -Compress
                $nodeScript = @"
const assert = require('node:assert/strict');
const run = new (Object.getPrototypeOf(async function() {}).constructor)('github', 'context', 'core', $bodyLiteral);
const expected = 'Ensure Localization ensure-localization-1-' + 'a'.repeat(40) + '-10-2';
const context = { repo: { owner: 'test', repo: 'repo' }, runId: 10, runAttempt: 2,
  payload: { pull_request: { number: 1, head: { sha: 'a'.repeat(40) } } } };
let listed = 0, cancelled = [], reads = 0;
process.env.WORKER_RUN_ID = $(if ($KnownRun) { "'20'" } else { "''" });
global.setTimeout = cb => cb();
const github = { rest: { actions: {
  listWorkflowRuns: () => {},
  getWorkflowRun: async args => {
    if (args.run_id === 10) return { data: { created_at: '2026-11-10T00:00:00Z' } };
    reads++;
    return { data: { status: $(
            if ($Completed) { "'completed'" }
            elseif ($CompletesDuringCancel) { "reads > 1 ? 'completed' : 'in_progress'" }
            else { "'in_progress'" }) } };
  },
  cancelWorkflowRun: async args => {
    cancelled.push(args.run_id);
    if ($CancelError) throw Object.assign(new Error('cancel failed'), { status: $CancelError });
  }
} }, paginate: async (_, args) => {
  assert.equal(args.workflow_id, 'ensure-localization.lock.yml');
  assert.equal(args.created, '>=2026-11-10T00:00:00Z');
  if ($(if ($LateDispatch) { 'true' } else { 'false' }) && listed++ === 0) return [];
  return [
    { id: 21, display_title: expected + '-newer' },
    { id: 22, display_title: expected.replace('-10-2', '-10-1') },
    { id: 20, display_title: expected }
  ];
} };
run(github, context, { warning: () => {} }).then(() => {
  assert.deepEqual(cancelled, $(if ($Completed) { '[]' } else { '[20]' }));
}).catch(error => { console.error(error.message); process.exitCode = 1; });
"@
                $path = Join-Path $root 'cancel.js'
                [IO.File]::WriteAllText($path, $nodeScript)
                $output = & node $path 2>&1
                [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = ($output | Out-String) }
            }
    }

    It 'validates actual compiled setup order before native scope capture and inference' {
        $output = & node --test (Join-Path $PSScriptRoot '..\scripts\localization_workflow_order.test.mjs') 2>&1
        $LASTEXITCODE | Should -Be 0 -Because ($output | Out-String)
    }

    It 'does not require an aggregate checker report in the source or compiled worker' {
        foreach ($path in @(
            $script:repairPath
            (Join-Path $script:workflowRoot 'ensure-localization.lock.yml')
            (Join-Path $script:workflowRoot 'shared\localization-summary.md')
            (Join-Path $PSScriptRoot '..\SKILL.md')
        )) {
            Get-Content -LiteralPath $path -Raw |
                Should -Not -Match 'localization-final-checks|Validate final localization checker report|Upload final localization checker report'
        }
    }

    It 'keeps actual checks, independent review, and native publication restrictions' {
        $repair = Get-Content -LiteralPath $script:repairPath -Raw
        $lock = Get-Content -LiteralPath (Join-Path $script:workflowRoot 'ensure-localization.lock.yml') -Raw
        $repair | Should -Match '\.github/skills/ensure-localization/SKILL\.md'
        $repair | Should -Match 'Do not create your own\s+aggregate checker report'
        $repair | Should -Match 'appropriate native incomplete outcome'
        $repair | Should -Match 'shared/localization-summary\.md'
        $repair | Should -Match 'independent review'
        $repair | Should -Match 'native checker execution and separate read-only reviewer completion'
        $repair | Should -Match 'localization_driver\.mjs'
        $repair | Should -Match 'patch_localized_keys'
        $repair | Should -Match 'Generic shell execution, file mutation and task delegation are intentionally\s+unavailable'
        $repair | Should -Not -Match 'localization-review-gate'
        $repair | Should -Match '(?s)allowed-files:.*src/cascadia/\*\*/Resources/\*\.resw.*tools/wta/locales/\*\.yml'
        $repair | Should -Match 'protected-files: blocked'
        $repair | Should -Match 'fallback-as-pull-request: false'
        $repair | Should -Match 'needs\.agent\.result == ''success'''
        $permissions = [regex]::Match($lock, '(?ms)^  safe_outputs:.*?^    permissions:\r?\n(?<permissions>(?:^      [^\r\n]+\r?\n)+)').Groups['permissions'].Value
        $permissions | Should -Match '(?m)^      contents: write$'
        $permissions | Should -Match '(?m)^      pull-requests: read$'
        $permissions | Should -Not -Match '(?m)^      issues: write$'
        @($permissions.Trim() -split '\r?\n').Count | Should -Be 2
    }

    It 'retains same-repository dispatch and does not restore fork workers' {
        $controller = Get-Content -LiteralPath (Join-Path $script:workflowRoot 'ensure-localization-controller.yml') -Raw
        $controller | Should -Match '(?m)^  pull_request:'
        $controller | Should -Not -Match 'pull_request_target:|ensure-localizationguide-forkedrepo|SAME_REPO|sameRepo'
        $controller | Should -Match 'if: github\.event\.pull_request\.head\.repo\.id == github\.repository_id'
        $controller | Should -Match 'const worker = "ensure-localization\.lock\.yml";'
        $repair = Get-Content -LiteralPath $script:repairPath -Raw
        $lock = Get-Content -LiteralPath (Join-Path $script:workflowRoot 'ensure-localization.lock.yml') -Raw
        $repair | Should -Not -Match 'same_repo'
        $lock | Should -Not -Match 'same_repo'
        Test-Path -LiteralPath (Join-Path $script:workflowRoot 'ensure-localizationguide-forkedrepo.md') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $script:workflowRoot 'ensure-localizationguide-forkedrepo.lock.yml') | Should -BeFalse
    }

    It 'still rejects stale or unreadable PR heads before publication' {
        { Invoke-WorkerFreshnessCheck -CurrentHead ('a' * 40) } | Should -Not -Throw
        { Invoke-WorkerFreshnessCheck -CurrentHead ('b' * 40) } | Should -Throw '*Stale localization output rejected*'
        { Invoke-WorkerFreshnessCheck -CurrentHead 'not-a-sha' } | Should -Throw '*invalid current head SHA*'
        { Invoke-WorkerFreshnessCheck -CurrentHead ('a' * 40) -ApiExitCode 1 } | Should -Throw '*Failed to read the current head SHA*'
    }

    It 'retains deletion-only historical evidence without expanding localized-only scope' {
        $repair = Get-Content -LiteralPath $script:repairPath -Raw
        $repair | Should -Match 'no English-derived scope'
        $repair | Should -Match 'deletions with separately identified historical checks'
        $repair | Should -Match 'no English-derived scope, keep the run\s+read-only'
        $repair | Should -Match 'Localized-only edits or deletions do not independently create'
    }

    It 'accepts only unambiguous successful native outcomes with bound native completion (unit fixture)' {
        { Invoke-CompletionGate } | Should -Not -Throw
        { Invoke-CompletionGate -Repaired -Items @(@{ type = 'push_to_pull_request_branch'; branch = 'fixture-localization'; base_commit = 'd' * 40 }) } | Should -Not -Throw
        foreach ($type in @('report_incomplete', 'missing_tool', 'missing_data', 'unknown')) {
            { Invoke-CompletionGate -Items @(@{ type = $type }) } | Should -Throw '*Localization did not complete*'
        }
        { Invoke-CompletionGate -Items @() } | Should -Throw '*Localization did not complete*'
        { Invoke-CompletionGate -Items @(@{ type = 'noop' }, @{ type = 'report_incomplete' }) } | Should -Throw '*Localization did not complete*'
        { Invoke-CompletionGate -Items @(@{ type = 'noop' }, @{ type = 'noop' }) } | Should -Throw '*Localization did not complete*'
        { Invoke-CompletionGate -Errors @('tool failed') } | Should -Throw '*Localization did not complete*'
    }

    It 'rejects missing native completion even when the old prose-only gate would accept PASS' {
        $prose = "**Final checks:** PASS`n**Independent review:** PASS"
        # Historical authorization predicate copied from the pre-change gate.
        # This fixture deliberately has no native checks or reviewer execution.
        {
            foreach ($field in @('Final checks', 'Independent review')) {
                $verdicts = [regex]::Matches($prose, "(?m)^\*\*$field`:\*\* (.+?)\r?$")
                if ($verdicts.Count -ne 1 -or $verdicts[0].Groups[1].Value -cne 'PASS') {
                    throw "Localization is incomplete: $field must explicitly be PASS, based on actual execution."
                }

            }
        } | Should -Not -Throw
        { Invoke-CompletionGate -Summary $prose -MissingCompletion } | Should -Throw
    }

    It 'rejects repaired noop and unchanged push without discarding native publication requirements' {
        { Invoke-CompletionGate -Repaired } | Should -Throw '*repairs cannot complete as noop*'
        { Invoke-CompletionGate -Items @(@{ type = 'push_to_pull_request_branch' }) } | Should -Throw '*without repairs must use noop*'
    }

    It 'retains submitted blocked diagnostics before missing completion can reject publication' {
        $diagnostic = "**Final checks:** BLOCKED`nReviewer could not complete."
        Invoke-CompletionGate -Summary $diagnostic -MissingCompletion -RetainOnly | Should -BeExactly $diagnostic
        $template = Get-Content -LiteralPath (Join-Path $script:workflowRoot 'shared\localization-summary.md') -Raw
        $template | Should -Match '(?s)name: Retain submitted localization diagnostics\s+if: always\(\).*name: Require complete localization'
    }

    It 'rejects missing or mismatched native commit and push transport identities' {
        $push = @{ type = 'push_to_pull_request_branch'; branch = 'fixture-localization'; base_commit = 'd' * 40 }
        { Invoke-CompletionGate -Repaired -MissingFinalization -Items @($push) } | Should -Throw '*not bound*'
        { Invoke-CompletionGate -Repaired -Items @($push) -CompletionOverrides @{ commitSha = 'f' * 40 } } | Should -Throw '*not bound*'
        { Invoke-CompletionGate -Repaired -Items @(@{ type = 'push_to_pull_request_branch'; branch = 'wrong'; base_commit = 'd' * 40 }) } | Should -Throw '*not bound*'
        { Invoke-CompletionGate -Repaired -Items @(@{ type = 'push_to_pull_request_branch'; branch = 'fixture-localization'; base_commit = 'f' * 40 }) } | Should -Throw '*not bound*'
    }

    It 'collects the separate bounded reviewer diagnostic on failed jobs without authorizing it' {
        $template = Get-Content -LiteralPath (Join-Path $script:workflowRoot 'shared\localization-summary.md') -Raw
        $template | Should -Match '(?s)name: Upload independent localization judgment\s+if: always\(\).*name: localization-independent-review.*path: /tmp/gh-aw/localization-review\.json'
        $template | Should -Not -Match 'Get-Content.*localization-review\.json'
    }

    It 'rejects wrong scope, candidate, reviewer state, and failed native snapshot (unit fixture)' {
        foreach ($overrides in @(
            @{ scopeId = 'd' * 64 }, @{ version = 2 }, @{ kind = 'invented' },
            @{ reviewerSessionDigest = '' }, @{ reviewerSessionDigest = 'not-a-digest' }
        )) {
            { Invoke-CompletionGate -CompletionOverrides $overrides } | Should -Throw '*did not authorize this exact scope*'
        }
        foreach ($status in @('BLOCKED', 'FIXABLE', 'INVALID_INPUT', '', 'PASS but not executed', 'pass')) {
            { Invoke-CompletionGate -CompletionOverrides @{ reviewerStatus = $status } } | Should -Throw '*did not authorize this exact scope*'
        }
        { Invoke-CompletionGate -CompletionOverrides @{ candidateDigest = 'd' * 64 } } | Should -Throw '*Candidate changed*'
        { Invoke-CompletionGate -SnapshotOverrides @{ scopeId = 'd' * 64 } } | Should -Throw '*Candidate changed*'
        { Invoke-CompletionGate -SnapshotOverrides @{ digest = 'd' * 64 } } | Should -Throw '*Candidate changed*'
        { Invoke-CompletionGate -SnapshotExitCode 1 } | Should -Throw '*Native final candidate verification failed*'
    }

    It 'never uses arbitrary prose or blocked text as authority and preserves it verbatim (unit fixture)' {
        foreach ($content in @('Arbitrary human explanation', "**Final checks:** BLOCKED`n**Independent review:** PASS", "**Final checks:** PASS`n**Independent review:** PASS")) {
            { Invoke-CompletionGate -Summary $content -MissingCompletion } | Should -Throw
            { Invoke-CompletionGate -Summary $content -CompletionOverrides @{ reviewerStatus = 'BLOCKED' } } | Should -Throw
            Invoke-CompletionGate -Summary $content | Should -BeExactly $content
        }
        { Invoke-CompletionGate -MissingSummary } | Should -Throw
        { Invoke-CompletionGate -Summary '' } | Should -Throw '*non-empty regular Markdown*'
        { Invoke-CompletionGate -Summary ('x' * (64 * 1024 + 1)) } | Should -Throw '*non-empty regular Markdown*'
    }

    It 'installs trusted native checker inputs and uses fixed read-only and scoped repair profiles' {
        $repair = Get-Content -LiteralPath $script:repairPath -Raw
        $repair | Should -Match 'git show "\$TRUSTED_SHA:'
        $repair | Should -Match 'localization_native\.ps1.*localization_check_batch\.ps1.*localization_checks\.ps1'
        $repair | Should -Match '(?s)pwsh -NoProfile -NonInteractive -File.*?-Action Prepare'
        $agentRoot = Join-Path $script:workflowRoot '..\agents'
        $reviewer = Get-Content -LiteralPath (Join-Path $agentRoot 'ghaw-localization-reviewer.agent.md') -Raw
        $toolBlock = [regex]::Match($reviewer, '(?s)tools:\r?\n(?<tools>.*?)---').Groups['tools'].Value
        @($toolBlock.Trim() -split '\r?\n' | ForEach-Object { $_.Trim() }) | Should -Be @('- view', '- grep', '- glob')
        $reviewer | Should -Match 'scopeId, candidateDigest'
        $primary = Get-Content -LiteralPath (Join-Path $agentRoot 'ghaw-localization-primary.agent.md') -Raw
        $primary | Should -Match 'mcpscripts/patch_localized_keys'
        $primary | Should -Not -Match '(?m)^  - (shell|write|task)$'
        $tools = Get-Content -LiteralPath (Join-Path $script:workflowRoot 'shared\localization-tools.md') -Raw
        $tools | Should -Match 'native\.invokeLocalizationTool\("Check"\)'
        $tools | Should -Match 'no model-supplied plan accepted'
    }

    It 'cancels only the correlated detached run, including delayed dispatch and completion races' {
        (Invoke-WorkerCancellation -KnownRun).ExitCode | Should -Be 0
        (Invoke-WorkerCancellation -LateDispatch).ExitCode | Should -Be 0
        (Invoke-WorkerCancellation -Completed).ExitCode | Should -Be 0
        (Invoke-WorkerCancellation -CancelError 409 -CompletesDuringCancel).ExitCode | Should -Be 0
        (Invoke-WorkerCancellation -CancelError 409).ExitCode | Should -Be 1
        (Invoke-WorkerCancellation -CancelError 403).ExitCode | Should -Be 1
    }

    It 'does not promote successful jobs or skipped inference without the native completion gate to controller success' {
        $controller = Get-Content -LiteralPath (Join-Path $script:workflowRoot 'ensure-localization-controller.yml') -Raw
        $match = [regex]::Match($controller, '(?ms)^      - name: Dispatch and wait for internal GHAW\r?\n.*?^          script: \|\r?\n(?<script>.*?)(?=^      - name:)')
        $match.Success | Should -BeTrue
        $bodyLiteral = ConvertTo-Json -InputObject ($match.Groups['script'].Value -replace '(?m)^            ', '') -Compress
        foreach ($case in @(
            @{ Agent = 'success'; Gate = 'success'; Run = 'success'; Expected = 'success' }
            @{ Agent = 'success'; Gate = ''; Run = 'success'; Expected = 'failure' }
            @{ Agent = 'success'; Gate = 'failure'; Run = 'success'; Expected = 'failure' }
            @{ Agent = 'skipped'; Gate = ''; Run = 'success'; Expected = 'failure' }
            @{ Agent = 'failure'; Gate = 'success'; Run = 'failure'; Expected = 'failure' }
        )) {
            $caseLiteral = ConvertTo-Json -InputObject $case -Compress
            $nodeScript = @"
const assert = require('node:assert/strict');
const fixture = $caseLiteral;
const run = new (Object.getPrototypeOf(async function() {}).constructor)('github', 'context', 'core', $bodyLiteral);
const context = { repo: { owner: 'test', repo: 'repo' }, runId: 10, runAttempt: 1,
  payload: { pull_request: { number: 1 } } };
const github = {
  request: async () => ({ data: { workflow_run_id: 20 } }),
  rest: { actions: {
    getWorkflowRun: async () => ({ data: { status: 'completed', conclusion: fixture.Run, html_url: 'https://example.test/20' } }),
    listJobsForWorkflowRun: () => {}
  } },
  paginate: async () => [
    { name: 'agent', status: 'completed', conclusion: fixture.Agent,
      steps: fixture.Gate ? [{ name: 'Require complete localization outcome before publication', status: 'completed', conclusion: fixture.Gate }] : [] },
    { name: 'detection', status: 'completed', conclusion: fixture.Agent === 'skipped' ? 'skipped' : 'success' }
  ]
};
const outputs = {};
run(github, context, { setOutput: (key, value) => outputs[key] = value, warning: () => {} })
  .then(() => assert.equal(outputs.conclusion, fixture.Expected))
  .catch(error => { console.error(error.message); process.exitCode = 1; });
"@
            $path = Join-Path $TestDrive 'worker-outcome.js'
            [IO.File]::WriteAllText($path, $nodeScript)
            $output = & node $path 2>&1
            $LASTEXITCODE | Should -Be 0 -Because ($output | Out-String)
        }
    }
}
