#Requires -Modules @{ ModuleName='Pester'; ModuleVersion='5.0.0' }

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
                'ls-tree' {
                    $dictionary = if ($Arguments[3] -eq ('a' * 40)) { $script:old } else { $script:new }
                    return (($dictionary.Keys | Sort-Object) -join "`n") + "`n"
                }
                'diff' {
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
