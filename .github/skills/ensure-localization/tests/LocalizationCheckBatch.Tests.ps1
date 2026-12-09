#Requires -Modules @{ ModuleName='Pester'; ModuleVersion='5.0.0' }

Describe 'Trusted localization batch execution' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\scripts\localization_check_batch.ps1')
        $script:scopeId = 'a' * 64
        $script:root = Join-Path $TestDrive 'snapshot'
        [IO.Directory]::CreateDirectory($script:root) | Out-Null
        [IO.File]::WriteAllText((Join-Path $script:root 'source.yml'), 'greeting: "Hello {0}"')
        [IO.File]::WriteAllText((Join-Path $script:root 'target.yml'), 'greeting: "Bonjour {0}"')
        [IO.File]::WriteAllText((Join-Path $script:root 'pseudo.yml'), 'greeting: "[Ĥēļļö {0}]"')
    }

    It 'executes real checks and binds the returned bundles to input bytes and caller scope' {
        $result = Invoke-LocalizationCheckBatch -Root $script:root -ScopeId $script:scopeId -Checks @(
            @{ Check = 'Test-ResourceSyntax'; File = 'source.yml' }
            @{ Check = 'Test-ResourceEncoding'; File = 'source.yml' }
            @{ Check = 'Test-RequiredKeys'; SourceFile = 'source.yml'; TargetFile = 'target.yml'; Keys = @('greeting') }
            @{ Check = 'Test-PlaceholderParity'; SourceFile = 'source.yml'; TargetFile = 'target.yml'; Keys = @('greeting') }
            @{ Check = 'Test-LockedContent'; SourceFile = 'source.yml'; TargetFile = 'target.yml'; Keys = @('greeting'); Locale = 'fr-FR' }
            @{ Check = 'Test-PseudoLocale'; SourceFile = 'source.yml'; TargetFile = 'pseudo.yml'; Keys = @('greeting'); Locale = 'qps-ploc' }
        )
        $result.status | Should -BeExactly 'PASS'
        $result.scopeId | Should -BeExactly $script:scopeId
        $result.executions.Count | Should -Be 6
        $result.inputs[(Join-Path $script:root 'target.yml')] | Should -BeExactly (
            (Get-FileHash -LiteralPath (Join-Path $script:root 'target.yml')).Hash.ToLowerInvariant()
        )
    }

    It 'preserves a native BLOCKED result for an absent scoped comparable key' {
        $result = Invoke-LocalizationCheckBatch -Root $script:root -ScopeId $script:scopeId -Checks @(
            @{ Check = 'Test-PlaceholderParity'; SourceFile = 'source.yml'; TargetFile = 'target.yml'; Keys = @('absent') }
        )
        $result.status | Should -BeExactly 'BLOCKED'
        $result.exitCode | Should -Be 30
    }

    It 'does not accept an authored PASS when the actual placeholder checker finds a defect' {
        [IO.File]::WriteAllText((Join-Path $script:root 'broken.yml'), 'greeting: "Bonjour"')
        $result = Invoke-LocalizationCheckBatch -Root $script:root -ScopeId $script:scopeId -Checks @(
            @{ Check = 'Test-PlaceholderParity'; SourceFile = 'source.yml'; TargetFile = 'broken.yml' }
        )
        $result.status | Should -BeExactly 'FIXABLE'
        $result.exitCode | Should -Be 20
        $result.executions[0].bundle.results[0].status | Should -BeExactly 'FIXABLE'
        {
            Invoke-LocalizationCheckBatch -Root $script:root -ScopeId $script:scopeId -Checks @(
                @{ Check = 'Test-ResourceSyntax'; File = 'source.yml'; status = 'PASS' }
            )
        } | Should -Throw '*Unexpected argument*'
    }

    It 'rejects empty scope, missing input, escapes, empty key subsets and unknown commands' {
        { Invoke-LocalizationCheckBatch -Root $script:root -ScopeId $script:scopeId -Checks @() } | Should -Throw '*must not be empty*'
        foreach ($request in @(
            @{ Check = 'Test-ResourceSyntax'; File = '..\outside.yml' }
            @{ Check = 'Test-ResourceSyntax'; File = 'missing.yml' }
            @{ Check = 'Test-ResourceSyntax' }
            @{ Check = 'Write-Output'; File = 'source.yml' }
            @{ Check = 'Test-RequiredKeys'; SourceFile = 'source.yml'; TargetFile = 'target.yml'; Keys = @() }
        )) {
            { Invoke-LocalizationCheckBatch -Root $script:root -ScopeId $script:scopeId -Checks @($request) } | Should -Throw
        }
    }

    It 'rejects a directory junction even when its lexical path is inside the snapshot' -Skip:(-not $IsWindows) {
        $outside = Join-Path $TestDrive 'outside'
        [IO.Directory]::CreateDirectory($outside) | Out-Null
        [IO.File]::WriteAllText((Join-Path $outside 'source.yml'), 'greeting: "Hello"')
        $junction = Join-Path $script:root 'linked'
        New-Item -ItemType Junction -Path $junction -Target $outside | Out-Null
        try {
            {
                Invoke-LocalizationCheckBatch -Root $script:root -ScopeId $script:scopeId -Checks @(
                    @{ Check = 'Test-ResourceSyntax'; File = 'linked\source.yml' }
                )
            } | Should -Throw '*Linked localization inputs*'
        } finally {
            Remove-Item -LiteralPath $junction -Force
        }
    }

    It 'fails closed if the actual input bytes change after checker execution' {
        $script:hashReads = 0
        [IO.File]::WriteAllText((Join-Path $script:root 'changing.yml'), 'greeting: "Hello"')
        Mock Get-FileHash {
            param($LiteralPath, $Algorithm)
            $script:hashReads++
            if ($script:hashReads -eq 2) {
                [IO.File]::WriteAllText($LiteralPath, 'greeting: "Changed after execution"')
            }
            [pscustomobject]@{
                Hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(
                    [IO.File]::ReadAllBytes($LiteralPath)))
            }
        }
        {
            Invoke-LocalizationCheckBatch -Root $script:root -ScopeId $script:scopeId -Checks @(
                @{ Check = 'Test-ResourceSyntax'; File = 'changing.yml' }
            )
        } | Should -Throw '*input changed during execution*'
    }
}
