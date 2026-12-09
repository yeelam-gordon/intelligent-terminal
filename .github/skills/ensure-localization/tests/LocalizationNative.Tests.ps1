#Requires -Modules @{ ModuleName='Pester'; ModuleVersion='5.0.0' }

Describe 'Bounded native Git finalization with real repositories' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\scripts\localization_native.ps1')
        function New-RealNativeCandidate {
            param([switch]$Noop, [switch]$Detached, [switch]$Normalize, [string]$Controller = 'controller',
                [switch]$SetupBaseline, [scriptblock]$BeforePrepare)
            $fixture = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $script:root = Join-Path $fixture 'repo'
            $script:private = Join-Path $fixture 'protected'
            $script:source = 'tools/wta/locales/en-US.yml'
            $script:target = 'tools/wta/locales/fr-FR.yml'
            $null = [IO.Directory]::CreateDirectory((Join-Path $script:root 'tools\wta\locales'))
            $null = Invoke-NativeGit $script:root @('init', '--initial-branch=candidate')
            $null = Invoke-NativeGit $script:root @('config', 'core.autocrlf', 'false')
            [IO.File]::WriteAllText((Join-Path $script:root $script:source), "greeting: `"Hello`"`nother: `"Other`"`n")
            [IO.File]::WriteAllText((Join-Path $script:root $script:target), "greeting: `"Bonjour`"`nother: `"Autre`"`n")
            [IO.File]::WriteAllText((Join-Path $script:root 'unrelated.txt'), "original`n")
            if ($SetupBaseline) {
                $null = [IO.Directory]::CreateDirectory((Join-Path $script:root '.github'))
                [IO.File]::WriteAllText((Join-Path $script:root '.github\AGENTS.md'), "PR instructions`n")
            }
            if ($Normalize) { [IO.File]::WriteAllText((Join-Path $script:root '.gitattributes'), '*.yml text eol=lf') }
            $null = Invoke-NativeGit $script:root @('add', '--all')
            $null = Invoke-NativeGit $script:root @('commit', '-m', 'fixture base')
            $baseSha = (Invoke-NativeGit $script:root @('rev-parse', 'HEAD')).Trim()
            [IO.File]::WriteAllText((Join-Path $script:root $script:source), "greeting: `"Hello {0}`"`nother: `"Other`"`n")
            if ($Noop) { [IO.File]::WriteAllText((Join-Path $script:root $script:target), "greeting: `"Bonjour {0}`"`nother: `"Autre`"`n") }
            $null = Invoke-NativeGit $script:root @('add', '--all')
            $null = Invoke-NativeGit $script:root @('commit', '-m', 'fixture source change')
            $headSha = (Invoke-NativeGit $script:root @('rev-parse', 'HEAD')).Trim()
            if ($Detached) { $null = Invoke-NativeGit $script:root @('checkout', '--detach', $headSha) }
            if ($SetupBaseline) {
                [IO.File]::WriteAllText((Join-Path $script:root '.github\AGENTS.md'), "trusted restored instructions`n")
                Remove-Item -LiteralPath (Join-Path $script:root 'unrelated.txt')
                [IO.File]::WriteAllText((Join-Path $script:root '.github\setup.yml'), "trusted: setup`n")
            }
            if ($BeforePrepare) { & $BeforePrepare }
            $script:scope = New-LocalizationNativeScope $script:root $baseSha $headSha $script:private $Controller
            if (-not $Noop) {
                $snapshot = Get-LocalizationNativeSnapshot $script:scope
                $null = Set-LocalizationNativePatch $script:scope $script:target $snapshot.files[$script:target] @(@{ key = 'greeting'; value = 'Bonjour {0}' })
            }
            Write-RealNativeReceipt
        }
        function Write-RealNativeReceipt {
            $result = Invoke-LocalizationNativeChecks $script:scope
            $script:digest = $result.snapshot.digest
            $script:artifact = Join-Path $script:private 'native-check.json'
            $result | ConvertTo-Json -Depth 80 | Set-Content -LiteralPath $script:artifact -Encoding utf8NoBOM
            $script:receipt = @{
                version = 1; kind = 'localization.checks'; scopeId = $script:scope.scopeId
                snapshotDigest = $script:digest; status = $result.status; exitCode = $result.exitCode
                artifact = $script:artifact; artifactSha256 = Get-NativeDigest ([IO.File]::ReadAllBytes($script:artifact))
            }
            Save-RealNativeReceipt
        }
        function Save-RealNativeReceipt {
            $script:receipt | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath (Join-Path $script:private 'latest-check.json') -Encoding utf8NoBOM
        }
        function Invoke-RealNativeAction([string]$Action, [string]$InputJson) {
            $start = [Diagnostics.ProcessStartInfo]::new('pwsh')
            $start.UseShellExecute = $false
            $start.RedirectStandardInput = $true
            $start.RedirectStandardOutput = $true
            $start.RedirectStandardError = $true
            foreach ($argument in @('-NoLogo', '-NoProfile', '-File', (Join-Path $PSScriptRoot '..\scripts\localization_native.ps1'),
                '-Action', $Action, '-Config', (Join-Path $script:private 'scope.json'))) { $start.ArgumentList.Add($argument) }
            $process = [Diagnostics.Process]::Start($start)
            $output = $process.StandardOutput.ReadToEndAsync()
            $errors = $process.StandardError.ReadToEndAsync()
            $process.StandardInput.Write($InputJson)
            $process.StandardInput.Close()
            $process.WaitForExit()
            $result = @{ exitCode = $process.ExitCode; output = $output.Result; errors = $errors.Result }
            $process.Dispose()
            $result
        }
    }

    It 'creates exactly one resource-only commit from detached HEAD and binds Snapshot and receipt to its bytes' {
        New-RealNativeCandidate -Detached
        $result = Complete-LocalizationNativeCandidate $script:scope $script:digest
        $result.outcome | Should -BeExactly 'push'
        $result.branch | Should -BeExactly 'controller'
        $result.parentSha | Should -BeExactly $script:scope.headSha
        $result.changedPaths | Should -Be @($script:target)
        (Invoke-NativeGit $script:root @('rev-list', '--parents', '-n', '1', 'HEAD')).Trim() | Should -BeExactly "$($result.commitSha) $($script:scope.headSha)"
        (Invoke-NativeGit $script:root @('show', 'HEAD', '--format=%an <%ae>', '--no-patch')).Trim() | Should -BeExactly 'github-actions[bot] <41898282+github-actions[bot]@users.noreply.github.com>'
        $snapshot = Get-LocalizationNativeSnapshot $script:scope
        $snapshot.digest | Should -BeExactly $script:digest
        $snapshot.finalization.commitSha | Should -BeExactly $result.commitSha
        (Get-NativeDigest (Invoke-NativeGit $script:root @('show', "HEAD:$script:target") -Bytes)) | Should -BeExactly $snapshot.files[$script:target]
        (Get-Content -Raw (Join-Path $script:private 'finalization.json') | ConvertFrom-Json).kind | Should -BeExactly 'localization.finalization'
        (Complete-LocalizationNativeCandidate $script:scope $script:digest).commitSha | Should -BeExactly $result.commitSha
        { Set-LocalizationNativePatch $script:scope $script:target $snapshot.files[$script:target] @(@{ key = 'greeting'; value = 'Salut {0}' }) } | Should -Throw '*already finalized*'
    }

    It 'records an explicit noop without making a commit' {
        New-RealNativeCandidate -Noop -Detached
        $result = Complete-LocalizationNativeCandidate $script:scope $script:digest
        $result.outcome | Should -BeExactly 'noop'
        $result.commitSha | Should -BeExactly $script:scope.headSha
        $result.parentSha | Should -BeNullOrEmpty
        $result.changedPaths.Count | Should -Be 0
        (Get-LocalizationNativeSnapshot $script:scope).finalization.outcome | Should -BeExactly 'noop'
    }

    It 'preserves exact post-setup tracked modifications, deletion and untracked config without staging them (<Noop>)' -ForEach @(
        @{ Noop = $false }, @{ Noop = $true }
    ) {
        New-RealNativeCandidate -SetupBaseline -Detached -Noop:$Noop
        $script:scope.nonResourceBaseline.Count | Should -Be 3
        $script:scope.nonResourceBaseline['unrelated.txt'].kind | Should -BeExactly 'missing'
        $script:scope.nonResourceBaseline.Contains($script:target) | Should -BeFalse
        $baseline = Get-NativeBaselineDigest $script:scope.nonResourceBaseline
        $result = Complete-LocalizationNativeCandidate $script:scope $script:digest
        $result.outcome | Should -BeExactly $(if ($Noop) { 'noop' } else { 'push' })
        (Get-NativeBaselineDigest (Get-NativeNonResourceWork $script:scope)) | Should -BeExactly $baseline
        (Invoke-NativeGit $script:root @('diff', '--cached', '--raw', 'HEAD', '--')) | Should -BeNullOrEmpty
        (Invoke-NativeGit $script:root @('show', 'HEAD:.github/AGENTS.md')).Trim() | Should -BeExactly 'PR instructions'
        (Invoke-NativeGit $script:root @('show', 'HEAD:unrelated.txt')).Trim() | Should -BeExactly 'original'
        (Invoke-NativeGit $script:root @('ls-tree', 'HEAD', '--', '.github/setup.yml')) | Should -BeNullOrEmpty
        (Get-LocalizationNativeSnapshot $script:scope).finalization.commitSha | Should -BeExactly $result.commitSha
        (Complete-LocalizationNativeCandidate $script:scope $script:digest).commitSha | Should -BeExactly $result.commitSha
    }

    It 'rejects changed setup state <Mutation> both before and after finalization (<Finalized>)' -ForEach @(
        foreach ($finalized in @($false, $true)) {
            foreach ($mutation in @('modified', 'removed', 'untracked-modified', 'untracked-removed', 'reintroduced', 'new-path',
                'staged-config', 'staged-resource', 'intent-to-add', 'assume-unchanged', 'skip-worktree', 'resource', 'resource-new', 'type')) {
                @{ Finalized = $finalized; Mutation = $mutation }
            }
        }
    ) {
        New-RealNativeCandidate -SetupBaseline
        if ($Finalized) { $null = Complete-LocalizationNativeCandidate $script:scope $script:digest }
        switch ($Mutation) {
            'modified' { [IO.File]::AppendAllText((Join-Path $script:root '.github\AGENTS.md'), 'changed') }
            'removed' { Remove-Item -LiteralPath (Join-Path $script:root '.github\AGENTS.md') }
            'untracked-modified' { [IO.File]::AppendAllText((Join-Path $script:root '.github\setup.yml'), 'changed') }
            'untracked-removed' { Remove-Item -LiteralPath (Join-Path $script:root '.github\setup.yml') }
            'reintroduced' { [IO.File]::WriteAllText((Join-Path $script:root 'unrelated.txt'), "original`n") }
            'new-path' { [IO.File]::WriteAllText((Join-Path $script:root '.github\new.yml'), 'new') }
            'staged-config' { $null = Invoke-NativeGit $script:root @('add', '--', '.github/AGENTS.md') }
            'intent-to-add' { $null = Invoke-NativeGit $script:root @('add', '-N', '--', '.github/setup.yml') }
            'staged-resource' {
                [IO.File]::AppendAllText((Join-Path $script:root $script:target), "# changed`n")
                $null = Invoke-NativeGit $script:root @('add', '--', $script:target)
            }
            'assume-unchanged' { $null = Invoke-NativeGit $script:root @('update-index', '--assume-unchanged', '--', '.github/AGENTS.md') }
            'skip-worktree' { $null = Invoke-NativeGit $script:root @('update-index', '--skip-worktree', '--', '.github/AGENTS.md') }
            'resource' { [IO.File]::WriteAllText((Join-Path $script:root $script:source), "greeting: `"Changed`"`n") }
            'resource-new' { [IO.File]::WriteAllText((Join-Path $script:root 'tools\wta\locales\de-DE.yml'), "greeting: `"Neu`"`n") }
            'type' {
                Remove-Item -LiteralPath (Join-Path $script:root '.github\setup.yml')
                $null = [IO.Directory]::CreateDirectory((Join-Path $script:root '.github\setup.yml'))
            }
        }
        { Get-LocalizationNativeSnapshot $script:scope } | Should -Throw
        { Complete-LocalizationNativeCandidate $script:scope $script:digest } | Should -Throw
    }

    It 'fails closed for missing or malformed protected baselines (<Fault>)' -ForEach @(
        @{ Fault = 'missing' }, @{ Fault = 'digest' }, @{ Fault = 'entry' }, @{ Fault = 'resource' }
    ) {
        New-RealNativeCandidate -SetupBaseline
        switch ($Fault) {
            'missing' { $script:scope.Remove('nonResourceBaseline') }
            'digest' { $script:scope.nonResourceBaselineDigest = '0' * 64 }
            'entry' { $script:scope.nonResourceBaseline['unrelated.txt'].kind = 'invented' }
            'resource' { $script:scope.nonResourceBaseline[$script:target] = @{ kind = 'missing'; digest = $null; executable = $null } }
        }
        { Complete-LocalizationNativeCandidate $script:scope $script:digest } | Should -Throw
    }

    It 'never exempts a resource changed before Prepare' {
        { New-RealNativeCandidate -SetupBaseline -BeforePrepare {
            [IO.File]::WriteAllText((Join-Path $script:root $script:source), "greeting: `"Unauthorized`"`n")
        } } | Should -Throw '*Read-only resource changed*'
        $prepared = Get-Content -Raw (Join-Path $script:private 'scope.json') | ConvertFrom-Json -AsHashtable
        $prepared.nonResourceBaseline.ContainsKey($script:source) | Should -BeFalse
    }

    It 'rejects pre-Prepare staged or hidden-index setup work (<Fault>)' -ForEach @(
        @{ Fault = 'staged' }, @{ Fault = 'intent-to-add' }, @{ Fault = 'assume-unchanged' }, @{ Fault = 'skip-worktree' }
    ) {
        { New-RealNativeCandidate -SetupBaseline -BeforePrepare {
            if ($Fault -eq 'staged') { $null = Invoke-NativeGit $script:root @('add', '--', '.github/AGENTS.md') }
            elseif ($Fault -eq 'intent-to-add') { $null = Invoke-NativeGit $script:root @('add', '-N', '--', '.github/setup.yml') }
            else { $null = Invoke-NativeGit $script:root @('update-index', "--$Fault", '--', '.github/AGENTS.md') }
        } } | Should -Throw
    }

    It 'dispatches Finalize with only candidateDigest over stdin and exposes finalization through Snapshot' {
        New-RealNativeCandidate -Detached
        foreach ($inputJson in @('{}', '{"candidateDigest":"bad","branch":"foreign"}', '{"candidateDigest":12}')) {
            (Invoke-RealNativeAction 'Finalize' $inputJson).exitCode | Should -Be 1
        }
        $result = Invoke-RealNativeAction 'Finalize' (@{ candidateDigest = $script:digest } | ConvertTo-Json -Compress)
        $result.exitCode | Should -Be 0 -Because $result.errors
        ($result.output | ConvertFrom-Json).outcome | Should -BeExactly 'push'
        $snapshot = Invoke-RealNativeAction 'Snapshot' '{}'
        $snapshot.exitCode | Should -Be 0 -Because $snapshot.errors
        ($snapshot.output | ConvertFrom-Json).finalization.commitSha | Should -BeExactly ($result.output | ConvertFrom-Json).commitSha
    }

    It 'uses the actual symbolic branch only when no controller ref was supplied' {
        New-RealNativeCandidate -Controller ''
        $script:scope.headRef | Should -BeExactly 'candidate'
        (Complete-LocalizationNativeCandidate $script:scope $script:digest).branch | Should -BeExactly 'candidate'
    }

    It 'rejects invalid controller refs and detached preparation without an explicit ref' {
        New-RealNativeCandidate -Detached
        { New-LocalizationNativeScope $script:root $script:scope.baseSha $script:scope.headSha (Join-Path $TestDrive 'bad-ref') 'bad..ref' } | Should -Throw
        { New-LocalizationNativeScope $script:root $script:scope.baseSha $script:scope.headSha (Join-Path $TestDrive 'no-ref') } | Should -Throw
    }

    It 'rejects unrelated <Kind> work before branch creation' -ForEach @(
        @{ Kind = 'tracked' }, @{ Kind = 'untracked' }, @{ Kind = 'staged' }
    ) {
        New-RealNativeCandidate
        $path = if ($Kind -eq 'untracked') { 'foreign.txt' } else { 'unrelated.txt' }
        [IO.File]::WriteAllText((Join-Path $script:root $path), 'foreign')
        if ($Kind -eq 'staged') { $null = Invoke-NativeGit $script:root @('add', '--', $path) }
        { Complete-LocalizationNativeCandidate $script:scope $script:digest } | Should -Throw
        (Invoke-NativeGit $script:root @('rev-parse', 'HEAD')).Trim() | Should -BeExactly $script:scope.headSha
        Test-Path (Join-Path $script:private 'finalization.json') | Should -BeFalse
    }

    It 'rejects pre-staged authorized resources as well' {
        New-RealNativeCandidate
        $null = Invoke-NativeGit $script:root @('add', '--', $script:target)
        { Complete-LocalizationNativeCandidate $script:scope $script:digest } | Should -Throw '*staged*'
    }

    It 'rejects ignored untracked work and index flags hiding tracked changes' -ForEach @(
        @{ Hidden = 'ignored' }, @{ Hidden = 'assume-unchanged' }, @{ Hidden = 'skip-worktree' }
    ) {
        New-RealNativeCandidate
        if ($Hidden -eq 'ignored') {
            [IO.File]::WriteAllText((Join-Path $script:root '.git\info\exclude'), 'ignored.txt')
            [IO.File]::WriteAllText((Join-Path $script:root 'ignored.txt'), 'foreign')
        } else {
            $null = Invoke-NativeGit $script:root @('update-index', "--$Hidden", '--', 'unrelated.txt')
            [IO.File]::WriteAllText((Join-Path $script:root 'unrelated.txt'), 'foreign')
        }
        { Complete-LocalizationNativeCandidate $script:scope $script:digest } | Should -Throw
    }

    It 'rejects stale candidate bytes and stale supplied digests' {
        New-RealNativeCandidate
        { Complete-LocalizationNativeCandidate $script:scope ('0' * 64) } | Should -Throw '*Stale*'
        [IO.File]::WriteAllText((Join-Path $script:root $script:target), "greeting: `"Salut {0}`"`nother: `"Autre`"`n")
        { Complete-LocalizationNativeCandidate $script:scope $script:digest } | Should -Throw '*Stale*'
    }

    It 'rejects failed, stale, foreign or missing checker receipts' -ForEach @(
        @{ Fault = 'failed' }, @{ Fault = 'stale' }, @{ Fault = 'foreign' }, @{ Fault = 'missing' }
    ) {
        New-RealNativeCandidate
        switch ($Fault) {
            'failed' { $script:receipt.status = 'FIXABLE'; $script:receipt.exitCode = 20 }
            'stale' { $script:receipt.snapshotDigest = '0' * 64 }
            'foreign' { $script:receipt.scopeId = '0' * 64 }
        }
        Save-RealNativeReceipt
        if ($Fault -eq 'missing') { Remove-Item -LiteralPath (Join-Path $script:private 'latest-check.json') }
        { Complete-LocalizationNativeCandidate $script:scope $script:digest } | Should -Throw
    }

    It 'rejects artifact tampering even when the receipt says PASS' {
        New-RealNativeCandidate
        [IO.File]::AppendAllText($script:artifact, ' ')
        { Complete-LocalizationNativeCandidate $script:scope $script:digest } | Should -Throw '*artifact identity*'
    }

    It 'rejects failed native executions even with a matching artifact hash and outer PASS' {
        New-RealNativeCandidate
        $checked = Get-Content -Raw $script:artifact | ConvertFrom-Json -AsHashtable
        $checked.native.executions[0].bundle.status = 'FIXABLE'
        $checked.native.executions[0].bundle.exitCode = 20
        $checked | ConvertTo-Json -Depth 80 | Set-Content -LiteralPath $script:artifact -Encoding utf8NoBOM
        $script:receipt.artifactSha256 = Get-NativeDigest ([IO.File]::ReadAllBytes($script:artifact))
        Save-RealNativeReceipt
        { Complete-LocalizationNativeCandidate $script:scope $script:digest } | Should -Throw '*successful native executions*'
    }

    It 'rejects foreign initial HEAD and an existing foreign controller branch without overwriting either' -ForEach @(
        @{ Foreign = 'HEAD' }, @{ Foreign = 'branch' }
    ) {
        New-RealNativeCandidate
        if ($Foreign -eq 'HEAD') {
            $null = Invoke-NativeGit $script:root @('commit', '--allow-empty', '-m', 'foreign history')
        } else {
            $null = Invoke-NativeGit $script:root @('branch', 'controller', $script:scope.baseSha)
        }
        $before = (Invoke-NativeGit $script:root @('rev-parse', 'HEAD')).Trim()
        { Complete-LocalizationNativeCandidate $script:scope $script:digest } | Should -Throw
        (Invoke-NativeGit $script:root @('rev-parse', 'HEAD')).Trim() | Should -BeExactly $before
    }

    It 'disables hooks and ignores ambient Git identity and index redirection' {
        New-RealNativeCandidate
        $hook = Join-Path $script:root '.git\hooks\pre-commit'
        [IO.File]::WriteAllText($hook, "#!/bin/sh`nexit 1`n")
        $env:GIT_INDEX_FILE = Join-Path $script:private 'foreign-index'
        $env:GIT_AUTHOR_NAME = 'foreign'
        try {
            (Complete-LocalizationNativeCandidate $script:scope $script:digest).outcome | Should -BeExactly 'push'
        } finally {
            Remove-Item Env:\GIT_INDEX_FILE
            Remove-Item Env:\GIT_AUTHOR_NAME
        }
    }

    It 'refuses a staged clean-filter transformation before creating a commit' {
        New-RealNativeCandidate -Normalize
        # A committed attribute makes Git normalize checked CRLF bytes during add.
        $text = [IO.File]::ReadAllText((Join-Path $script:root $script:target)).Replace("`n", "`r`n")
        [IO.File]::WriteAllText((Join-Path $script:root $script:target), $text)
        Write-RealNativeReceipt
        { Complete-LocalizationNativeCandidate $script:scope $script:digest } | Should -Throw '*Git blob differs*'
        (Invoke-NativeGit $script:root @('rev-parse', 'HEAD')).Trim() | Should -BeExactly $script:scope.headSha
        Test-Path (Join-Path $script:private 'finalization.json') | Should -BeFalse
    }

    It 'rejects finalized state after <Mutation> changes' -ForEach @(
        @{ Mutation = 'HEAD' }, @{ Mutation = 'branch' }, @{ Mutation = 'tracked' },
        @{ Mutation = 'untracked' }, @{ Mutation = 'resource' }, @{ Mutation = 'receipt-parent' }, @{ Mutation = 'staged' }
    ) {
        New-RealNativeCandidate
        $null = Complete-LocalizationNativeCandidate $script:scope $script:digest
        switch ($Mutation) {
            'HEAD' { $null = Invoke-NativeGit $script:root @('commit', '--allow-empty', '-m', 'foreign') }
            'branch' { $null = Invoke-NativeGit $script:root @('checkout', '-b', 'foreign') }
            'tracked' { [IO.File]::WriteAllText((Join-Path $script:root 'unrelated.txt'), 'foreign') }
            'untracked' { [IO.File]::WriteAllText((Join-Path $script:root 'foreign.txt'), 'foreign') }
            'resource' { [IO.File]::WriteAllText((Join-Path $script:root $script:target), "greeting: `"Salut {0}`"`nother: `"Autre`"`n") }
            'staged' {
                [IO.File]::WriteAllText((Join-Path $script:root 'unrelated.txt'), 'foreign')
                $null = Invoke-NativeGit $script:root @('add', '--', 'unrelated.txt')
            }
            'receipt-parent' {
                $path = Join-Path $script:private 'finalization.json'
                $record = Get-Content -Raw $path | ConvertFrom-Json -AsHashtable
                $record.parentSha = $script:scope.baseSha
                $record | ConvertTo-Json | Set-Content -LiteralPath $path -Encoding utf8NoBOM
            }
        }
        { Get-LocalizationNativeSnapshot $script:scope } | Should -Throw
        { Complete-LocalizationNativeCandidate $script:scope $script:digest } | Should -Throw
    }
}
Describe 'Native immutable localization scope and repair' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\scripts\localization_native.ps1')
    }
    BeforeEach {
        $script:fixture = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:root = Join-Path $script:fixture 'repo'
        $script:private = Join-Path $script:fixture 'protected'
        $null = [IO.Directory]::CreateDirectory((Join-Path $script:root 'tools/wta/locales'))
        $script:source = 'tools/wta/locales/en-US.yml'
        $script:target = 'tools/wta/locales/fr-FR.yml'
        $script:old = @{
            $script:source = "greeting: `"Hello`"`nother: `"Other`"`n"
            $script:target = "greeting: `"Bonjour`"`nother: `"Autre`"`n"
        }
        $script:new = @{
            $script:source = "greeting: `"Hello {0}`"`nother: `"Other`"`n"
            $script:target = $script:old[$script:target]
        }
        $script:changed = @($script:source)
        Mock Invoke-NativeGit {
            param($Root, $Arguments, [switch]$Bytes)
            switch ($Arguments[0]) {
                'symbolic-ref' { return "refs/heads/fixture`n" }
                'check-ref-format' { return $Arguments[2] }
                'rev-parse' { return ('b' * 40) + "`n" }
                'ls-files' { return '' }
                'ls-tree' {
                    $dictionary = if ($Arguments[3] -eq ('a' * 40)) { $script:old } else { $script:new }
                    return (($dictionary.Keys | Sort-Object) -join "`n") + "`n"
                }
                'diff' {
                    if ($Arguments -contains '--cached' -or $Arguments -contains 'HEAD') { return '' }
                    if ($Arguments -contains '--name-only') { return ($script:changed -join "`n") + "`n" }
                    return "@@ immutable fixture @@`n-greeting: `"Hello`"`n+greeting: `"Hello {0}`"`n"
                }
                'show' {
                    $parts = $Arguments[1].Split(':', 2)
                    $dictionary = if ($parts[0] -eq ('a' * 40)) { $script:old } else { $script:new }
                    return ,[Text.Encoding]::UTF8.GetBytes($dictionary[$parts[1]])
                }
                default { throw 'Unexpected fixed Git operation' }
            }
        }
        function New-FixtureScope {
            foreach ($path in $script:new.Keys) {
                $full = Join-Path $script:root $path
                $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($full))
                [IO.File]::WriteAllText($full, $script:new[$path])
            }
            New-LocalizationNativeScope $script:root ('a' * 40) ('b' * 40) $script:private
        }
    }

    It 'executes real FIXABLE then PASS and returns digest-bound native completion' {
        $scope = New-FixtureScope
        $scope.pairs.Count | Should -Be 1
        $scope.pairs[0].keys | Should -Be @('greeting')
        $initial = Invoke-LocalizationNativeChecks $scope
        $initial.status | Should -BeExactly 'FIXABLE'
        $initial.native.executions.Count | Should -BeGreaterThan 5
        $snapshot = Get-LocalizationNativeSnapshot $scope
        $null = Set-LocalizationNativePatch $scope $script:target $snapshot.files[$script:target] @(@{ key = 'greeting'; value = 'Bonjour {0}' })
        $final = Invoke-LocalizationNativeChecks $scope
        $final.status | Should -BeExactly 'PASS'
        $final.snapshot.digest | Should -Not -BeExactly $initial.snapshot.digest
        $final.native.executions.bundle.check | Should -Contain 'Test-PlaceholderParity'
    }

    It 'rejects source files, scope escape, control files and unrelated keys' {
        $scope = New-FixtureScope
        $digest = (Get-LocalizationNativeSnapshot $scope).files[$script:target]
        foreach ($path in @($script:source, '../outside.yml', '.github/workflows/control.yml')) {
            { Set-LocalizationNativePatch $scope $path $digest @(@{ key = 'greeting'; value = 'Forged' }) } | Should -Throw
        }
        { Set-LocalizationNativePatch $scope $script:target $digest @(@{ key = 'other'; value = 'Changed' }) } | Should -Throw '*Unauthorized resource key*'
    }

    It 'rejects stale input and changed immutable originals' {
        $scope = New-FixtureScope
        { Set-LocalizationNativePatch $scope $script:target ('0' * 64) @(@{ key = 'greeting'; value = 'Bonjour {0}' }) } | Should -Throw '*Stale*'
        [IO.File]::AppendAllText((Join-Path $scope.directory "head/$script:source"), '# tamper')
        { Invoke-LocalizationNativeChecks $scope } | Should -Throw '*Immutable original changed*'
    }

    It 'returns NOT_APPLICABLE rather than PASS for no resource changes' {
        $script:changed = @('README.md')
        $scope = New-FixtureScope
        (Invoke-LocalizationNativeChecks $scope).status | Should -BeExactly 'NOT_APPLICABLE'
        { Set-LocalizationNativePatch $scope $script:target ('0' * 64) @(@{ key = 'greeting'; value = 'Bypass' }) } | Should -Throw
    }

    It 'keeps target-only edits in read-only review scope' {
        $script:new[$script:source] = $script:old[$script:source]
        $script:new[$script:target] = "greeting: `"Salut`"`nother: `"Autre`"`n"
        $script:changed = @($script:target)
        $scope = New-FixtureScope
        $scope.pairs[0].repair | Should -BeFalse
        $result = Invoke-LocalizationNativeChecks $scope
        $result.status | Should -BeExactly 'NOT_APPLICABLE'
        $result.native.executions.bundle.check | Should -Contain 'Test-LockedContent'
        { Set-LocalizationNativePatch $scope $script:target ('0' * 64) @(@{ key = 'greeting'; value = 'Bypass' }) } | Should -Throw
    }

    It 'recomputes comparable keys after a missing source-added key is translated' {
        $script:new[$script:source] += "added: `"New {1}`"`n"
        $scope = New-FixtureScope
        (Invoke-LocalizationNativeChecks $scope).status | Should -BeExactly 'FIXABLE'
        $snapshot = Get-LocalizationNativeSnapshot $scope
        $null = Set-LocalizationNativePatch $scope $script:target $snapshot.files[$script:target] @(
            @{ key = 'greeting'; value = 'Bonjour {0}' }, @{ key = 'added'; value = 'Nouveau' }
        )
        $result = Invoke-LocalizationNativeChecks $scope
        $result.status | Should -BeExactly 'FIXABLE'
        $parity = @($result.native.executions | Where-Object { $_.bundle.check -eq 'Test-PlaceholderParity' })[0]
        $parity.arguments.Keys | Should -Contain 'added'
    }

    It 'checks source-removed keys explicitly and permits only their cleanup' {
        $script:new[$script:source] = "other: `"Other`"`n"
        $scope = New-FixtureScope
        $initial = Invoke-LocalizationNativeChecks $scope
        $initial.status | Should -BeExactly 'FIXABLE'
        $initial.cleanup[0].key | Should -BeExactly 'greeting'
        $digest = $initial.snapshot.files[$script:target]
        $null = Set-LocalizationNativePatch $scope $script:target $digest @(@{ key = 'greeting'; value = $null })
        (Invoke-LocalizationNativeChecks $scope).status | Should -BeExactly 'PASS'
    }

    It 'checks immutable historical snapshots for removed whole-file pairs' {
        $script:new.Remove($script:source)
        $script:new.Remove($script:target)
        $script:changed = @($script:source, $script:target)
        $scope = New-FixtureScope
        $result = Invoke-LocalizationNativeChecks $scope
        $result.status | Should -BeExactly 'PASS'
        $result.historicalFiles | Should -Contain $script:source
        $result.native.executions.bundle.check | Should -Contain 'Test-ResourceEncoding'
    }

    It 'runs pseudo checks on every comparable key for untouched pseudo counterparts' {
        $pseudo = 'tools/wta/locales/qps-ploc.yml'
        $script:old[$pseudo] = "greeting: `"Hello {0}`"`nother: `"Other`"`n"
        $script:new[$pseudo] = $script:old[$pseudo]
        $scope = New-FixtureScope
        $result = Invoke-LocalizationNativeChecks $scope
        @($result.native.executions | Where-Object { $_.bundle.check -eq 'Test-PseudoLocale' }).Count | Should -Be 1
        $result.status | Should -BeExactly 'FIXABLE'
    }

    It 'expands new RESW source files to all shipped locale directories and repairs a missing counterpart' {
        $script:source = 'src/cascadia/Example/Resources/en-US/New.resw'
        $script:target = 'src/cascadia/Example/Resources/fr-FR/New.resw'
        $oldSource = 'src/cascadia/Example/Resources/en-US/Existing.resw'
        $oldTarget = 'src/cascadia/Example/Resources/fr-FR/Existing.resw'
        $script:old = @{ $oldSource = '<root><data name="old"><value>Old</value></data></root>'; $oldTarget = '<root><data name="old"><value>Ancien</value></data></root>' }
        $script:new = @{} + $script:old
        $script:new[$script:source] = '<root><data name="added"><value>Added {0}</value><comment>Context</comment></data></root>'
        $script:changed = @($script:source)
        $scope = New-FixtureScope
        $scope.pairs.target | Should -Contain $script:target
        (Invoke-LocalizationNativeChecks $scope).status | Should -BeExactly 'FIXABLE'
        $emptyDigest = Get-NativeDigest ([byte[]]@())
        $null = Set-LocalizationNativePatch $scope $script:target $emptyDigest @(@{ key = 'added'; value = 'Ajouté {0}' })
        (Invoke-LocalizationNativeChecks $scope).status | Should -BeExactly 'PASS'
    }

    It 'preserves existing YAML guidance comments and rejects out-of-band unrelated-key writes' {
        $script:old[$script:target] = "greeting : `"Bonjour`" # {Locked=`"Bonjour`"}`nother: `"Autre`"`n"
        $script:new[$script:target] = $script:old[$script:target]
        $scope = New-FixtureScope
        $digest = (Get-LocalizationNativeSnapshot $scope).files[$script:target]
        $null = Set-LocalizationNativePatch $scope $script:target $digest @(@{ key = 'greeting'; value = 'Bonjour {0}' })
        [IO.File]::ReadAllText((Join-Path $script:root $script:target)) | Should -Match '# \{Locked="Bonjour"\}'
        [IO.File]::AppendAllText((Join-Path $script:root $script:target), "unrelated: `"forged`"`n")
        { Invoke-LocalizationNativeChecks $scope } | Should -Throw '*Unrelated resource key*'
    }
}
