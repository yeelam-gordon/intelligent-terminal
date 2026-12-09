param(
    [ValidateSet('Prepare', 'Patch', 'Check', 'Snapshot', 'Summary', 'Finalize')][string]$Action,
    [string]$Config,
    [string]$Repository,
    [string]$Base,
    [string]$Head,
    [string]$HeadRef,
    [string]$PrivateDirectory
)

. (Join-Path $PSScriptRoot 'localization_check_batch.ps1')
. (Join-Path $PSScriptRoot 'localization_checks.ps1')

function Get-NativeDigest([byte[]]$Bytes) {
    if ($null -eq $Bytes) { $Bytes = [byte[]]::new(0) }
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant()
}

function Invoke-NativeGit([string]$Root, [string[]]$Arguments, [switch]$Bytes) {
    $start = [Diagnostics.ProcessStartInfo]::new('git')
    $start.WorkingDirectory = $Root
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    foreach ($name in @($start.Environment.Keys)) {
        if ($name.StartsWith('GIT_', [StringComparison]::OrdinalIgnoreCase)) { $null = $start.Environment.Remove($name) }
    }
    $start.Environment['GIT_NO_LAZY_FETCH'] = '1'
    $start.Environment['GIT_TERMINAL_PROMPT'] = '0'
    $start.Environment['GIT_AUTHOR_NAME'] = 'github-actions[bot]'
    $start.Environment['GIT_AUTHOR_EMAIL'] = '41898282+github-actions[bot]@users.noreply.github.com'
    $start.Environment['GIT_COMMITTER_NAME'] = $start.Environment['GIT_AUTHOR_NAME']
    $start.Environment['GIT_COMMITTER_EMAIL'] = $start.Environment['GIT_AUTHOR_EMAIL']
    foreach ($arg in @('--no-pager', '--no-replace-objects', '--literal-pathspecs', '-c', 'core.quotePath=false',
        '-c', 'core.hooksPath=', '-c', 'core.fsmonitor=false', '-c', 'commit.gpgsign=false') + $Arguments) { $start.ArgumentList.Add($arg) }
    $process = [Diagnostics.Process]::Start($start)
    $errors = $process.StandardError.ReadToEndAsync()
    $stream = [IO.MemoryStream]::new()
    $process.StandardOutput.BaseStream.CopyTo($stream)
    $process.WaitForExit()
    if ($process.ExitCode -ne 0) { throw "Fixed Git operation failed: $($errors.Result)" }
    $result = $stream.ToArray()
    $stream.Dispose()
    $process.Dispose()
    if ($Bytes) { return ,$result }
    [Text.Encoding]::UTF8.GetString($result)
}

function Resolve-NativePath([string]$Root, [string]$Path) {
    if ($Path -notmatch '^(src/cascadia/.+/Resources/(?:[^/]+/)?[^/]+\.resw|tools/wta/locales/[^/]+\.yml)$' -or
        $Path -match '(^|/)\.\.?(/|$)|[:\\\x00-\x1f]') { throw 'Unsupported resource path.' }
    $full = [IO.Path]::GetFullPath((Join-Path $Root $Path))
    $prefix = [IO.Path]::GetFullPath($Root).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    if (-not $full.StartsWith($prefix, [StringComparison]::Ordinal)) { throw 'Resource scope escape.' }
    $ancestor = $full
    while ($ancestor) {
        if (Test-Path -LiteralPath $ancestor) {
            if ((Get-Item -Force -LiteralPath $ancestor).Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw 'Linked resource paths are forbidden.'
            }
        }
        $ancestor = [IO.Path]::GetDirectoryName($ancestor)
    }
    $full
}

function Get-NativeAuthority([string]$Path, [string[]]$Files) {
    if ($Path -match '^tools/wta/locales/[^/]+\.yml$') { return 'tools/wta/locales/en-US.yml' }
    if ($Path -match '^(.*?/Resources/)([^/]+/)?([^/]+\.resw)$') {
        $directory = $Matches[1]; $name = $Matches[3]
        # A neutral direct resource is never a localized repair target.
        if ($Path -ceq "$directory$name") { return $Path }
        if ($Files -ccontains "${directory}en-US/$name") { return "${directory}en-US/$name" }
        if ($Files -ccontains "$directory$name") { return "$directory$name" }
    }
    throw "No unambiguous English authority: $Path"
}

function Read-NativeEntries([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return @{} }
    (Read-LocalizationFile -Path $Path).Entries
}

function Test-NativeEntriesEqual($Left, $Right) {
    if ($null -eq $Left -or $null -eq $Right) { return $null -eq $Left -and $null -eq $Right }
    if ($Left.Key -cne $Right.Key -or $Left.Value -cne $Right.Value) { return $false }
    foreach ($field in @('Comments', 'InheritedTokenComments')) {
        $leftItems = @($Left.$field); $rightItems = @($Right.$field)
        if ($leftItems.Count -ne $rightItems.Count) { return $false }
        for ($index = 0; $index -lt $leftItems.Count; $index++) {
            if ($leftItems[$index] -cne $rightItems[$index]) { return $false }
        }
    }
    $true
}

function New-LocalizationNativeScope {
    param([string]$Root, [string]$BaseSha, [string]$HeadSha, [string]$Directory, [string]$HeadRef)
    $ErrorActionPreference = 'Stop'
    if ($BaseSha -notmatch '^[a-f0-9]{40}$' -or $HeadSha -notmatch '^[a-f0-9]{40}$') { throw 'Full immutable commit IDs required.' }
    if (-not $HeadRef) {
        $symbolic = (Invoke-NativeGit $Root @('symbolic-ref', '--quiet', 'HEAD')).Trim()
        if (-not $symbolic.StartsWith('refs/heads/', [StringComparison]::Ordinal)) { throw 'A local symbolic branch is required when HeadRef is omitted.' }
        $HeadRef = $symbolic.Substring('refs/heads/'.Length)
    }
    if ([string]::IsNullOrWhiteSpace($HeadRef) -or $HeadRef -match '[\x00-\x20\\]') { throw 'A valid controller head ref is required.' }
    if ((Invoke-NativeGit $Root @('check-ref-format', '--branch', $HeadRef)).Trim() -cne $HeadRef) {
        throw 'Controller head ref must be a literal branch name.'
    }
    if (Test-Path -LiteralPath $Directory) { throw 'Private directory must be new.' }
    $null = [IO.Directory]::CreateDirectory($Directory)
    $baseFiles = @((Invoke-NativeGit $Root @('ls-tree', '-r', '--name-only', $BaseSha)).TrimEnd("`n") -split "`n")
    $headFiles = @((Invoke-NativeGit $Root @('ls-tree', '-r', '--name-only', $HeadSha)).TrimEnd("`n") -split "`n")
    $files = @(@($baseFiles + $headFiles) | Where-Object {
        $_ -cmatch '^(src/cascadia/.+/Resources/(?:[^/]+/)?[^/]+\.resw|tools/wta/locales/[^/]+\.yml)$'
    } | Sort-Object -Unique)
    $changed = @((Invoke-NativeGit $Root @('diff', '--no-ext-diff', '--no-textconv', '--name-only', '--no-renames', $BaseSha, $HeadSha, '--')).TrimEnd("`n") -split "`n")
    $resourceChanges = @($changed | Where-Object { $files -ccontains $_ })
    $patch = Invoke-NativeGit $Root (@('diff', '--no-ext-diff', '--no-textconv', '--unified=3', '--no-renames', $BaseSha, $HeadSha, '--') + $resourceChanges)
    [IO.File]::WriteAllText((Join-Path $Directory 'original.patch'), $patch)
    $records = [ordered]@{}
    # Materialize immutable Git blobs, never copy an agent's working files.
    foreach ($path in $files) {
        $null = Resolve-NativePath $Root $path
        $record = @{ path = $path; base = $null; head = $null }
        foreach ($revision in @('base', 'head')) {
            $listing = if ($revision -eq 'base') { $baseFiles } else { $headFiles }
            if ($listing -cnotcontains $path) { continue }
            $sha = if ($revision -eq 'base') { $BaseSha } else { $HeadSha }
            $bytes = Invoke-NativeGit $Root @('show', "${sha}:$path") -Bytes
            $destination = Join-Path $Directory "$revision/$path"
            $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($destination))
            [IO.File]::WriteAllBytes($destination, $bytes)
            $record[$revision] = Get-NativeDigest $bytes
        }
        $records[$path] = $record
    }
    $pairs = [Collections.Generic.List[object]]::new()
    $authorities = @($resourceChanges | ForEach-Object { Get-NativeAuthority $_ $files } | Sort-Object -Unique)
    foreach ($source in $authorities) {
        $sourceChanged = $resourceChanges -ccontains $source
        $before = Read-NativeEntries (Join-Path $Directory "base/$source")
        $after = Read-NativeEntries (Join-Path $Directory "head/$source")
        $sourceKeys = @(@($before.Keys) + @($after.Keys) | Sort-Object -Unique | Where-Object {
            -not (Test-NativeEntriesEqual $before[$_] $after[$_])
        })
        $targets = @($files | Where-Object {
            if ($_ -ceq $source) { return $false }
            # Unrelated historical orphan resources cannot expand this authority.
            try { (Get-NativeAuthority $_ $files) -ceq $source } catch { $false }
        })
        # A new resource file must expand to locale directories, not only existing names.
        if ($sourceChanged -and $source -match '^(.*?/Resources/)(?:en-US/)?([^/]+\.resw)$') {
            $dir = $Matches[1]; $name = $Matches[2]
            $locales = @($files | Where-Object { $_.StartsWith($dir, [StringComparison]::Ordinal) } | ForEach-Object {
                $relative = $_.Substring($dir.Length)
                if ($relative -match '^([^/]+)/[^/]+\.resw$' -and $Matches[1] -cne 'en-US') { $Matches[1] }
            } | Sort-Object -Unique)
            $targets = @(@($targets) + @($locales | ForEach-Object { "$dir$_/$name" }) | Sort-Object -Unique)
        }
        foreach ($target in $targets) {
            if (-not $sourceChanged -and $resourceChanges -cnotcontains $target) { continue }
            $keys = $sourceKeys
            if (-not $sourceChanged) {
                $oldTarget = Read-NativeEntries (Join-Path $Directory "base/$target")
                $newTarget = Read-NativeEntries (Join-Path $Directory "head/$target")
                $keys = @(@($oldTarget.Keys) + @($newTarget.Keys) | Sort-Object -Unique | Where-Object {
                    -not (Test-NativeEntriesEqual $oldTarget[$_] $newTarget[$_])
                })
            }
            $locale = if ($target -match '/([^/]+)/[^/]+\.resw$') { $Matches[1] } else { [IO.Path]::GetFileNameWithoutExtension($target) }
            $pairs.Add(@{ source = $source; target = $target; locale = $locale; keys = @($keys); repair = $sourceChanged })
        }
    }
    $state = @{
        version = 1; root = [IO.Path]::GetFullPath($Root); directory = [IO.Path]::GetFullPath($Directory)
        baseSha = $BaseSha; headSha = $HeadSha; headRef = $HeadRef; records = $records; pairs = @($pairs.ToArray())
        resources = $resourceChanges; patchDigest = Get-NativeDigest ([Text.Encoding]::UTF8.GetBytes($patch))
    }
    Assert-NativeIndex $state
    if ((Invoke-NativeGit $Root @('rev-parse', '--verify', 'HEAD')).Trim() -cne $HeadSha) { throw 'Prepare requires the immutable scope HEAD.' }
    # Prepare runs after trusted setup; only its exact non-resource working state may survive finalization.
    $state.nonResourceBaseline = Get-NativeNonResourceWork $state
    $state.nonResourceBaselineDigest = Get-NativeBaselineDigest $state.nonResourceBaseline
    $state.scopeId = Get-NativeDigest ([Text.Encoding]::UTF8.GetBytes(($state | ConvertTo-Json -Depth 50 -Compress)))
    $state | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath (Join-Path $Directory 'scope.json') -Encoding utf8NoBOM
    $state
}

function Assert-NativeOriginals($Scope) {
    if ((Get-NativeDigest ([IO.File]::ReadAllBytes((Join-Path $Scope.directory 'original.patch')))) -cne $Scope.patchDigest) {
        throw 'Immutable original patch changed.'
    }
    foreach ($record in $Scope.records.Values) {
        foreach ($revision in @('base', 'head')) {
            if ($record[$revision]) {
                $path = Join-Path $Scope.directory "$revision/$($record.path)"
                if ((Get-NativeDigest ([IO.File]::ReadAllBytes($path))) -cne $record[$revision]) { throw 'Immutable original changed.' }
            }
        }
    }
}

function Get-LocalizationNativeSnapshot($Scope, [string[]]$StagedPaths = @()) {
    Assert-NativeOriginals $Scope
    $hashes = [ordered]@{}
    foreach ($path in @(@($Scope.records.Keys) + @($Scope.pairs.target) | Sort-Object -Unique)) {
        $full = Resolve-NativePath $Scope.root $path
        $hashes[$path] = if (Test-Path -LiteralPath $full) { Get-NativeDigest ([IO.File]::ReadAllBytes($full)) } else { $null }
        $original = $Scope.records[$path]
        $authorized = @($Scope.pairs | Where-Object { $_.target -ceq $path -and $_.repair })
        if (-not $authorized.Count -and $hashes[$path] -cne $original.head) { throw "Read-only resource changed: $path" }
        if ($authorized.Count) {
            $oldEntries = Read-NativeEntries (Join-Path $Scope.directory "head/$path")
            $newEntries = Read-NativeEntries $full
            foreach ($key in @(@($oldEntries.Keys) + @($newEntries.Keys) | Sort-Object -Unique)) {
                if ($authorized[0].keys -cnotcontains $key -and
                    -not (Test-NativeEntriesEqual $oldEntries[$key] $newEntries[$key])) {
                    throw "Unrelated resource key changed: $path / $key"
                }
            }
        }
    }
    $snapshot = @{ scopeId = $Scope.scopeId; files = $hashes; digest = Get-NativeDigest ([Text.Encoding]::UTF8.GetBytes(($hashes | ConvertTo-Json -Compress))) }
    Assert-NativeGitWork $Scope @(Get-NativeChangedPaths $Scope $snapshot) -StagedPaths $StagedPaths
    if (Test-Path -LiteralPath (Join-Path $Scope.directory 'finalization.json')) {
        $snapshot.finalization = Test-LocalizationNativeFinalization $Scope $snapshot
    }
    $snapshot
}

function Set-LocalizationNativePatch {
    param($Scope, [string]$Path, [string]$ExpectedDigest, [object[]]$Edits)
    $ErrorActionPreference = 'Stop'
    if (Test-Path -LiteralPath (Join-Path $Scope.directory 'finalization.json')) { throw 'Candidate is already finalized.' }
    $null = Get-LocalizationNativeSnapshot $Scope
    $pair = @($Scope.pairs | Where-Object { $_.target -ceq $Path -and $_.repair })
    if ($pair.Count -ne 1) { throw 'File is not an authorized localized repair target.' }
    if ($Edits.Count -lt 1 -or $Edits.Count -gt 100) { throw 'Expected 1 to 100 key edits.' }
    $full = Resolve-NativePath $Scope.root $Path
    [byte[]]$bytes = if (Test-Path -LiteralPath $full) { [IO.File]::ReadAllBytes($full) } else { ,([byte[]]@()) }
    if ((Get-NativeDigest $bytes) -cne $ExpectedDigest) { throw 'Stale candidate digest.' }
    $source = Join-Path $Scope.directory "head/$($pair[0].source)"
    $sourceEntries = Read-NativeEntries $source
    $text = [Text.UTF8Encoding]::new($false, $true).GetString($bytes).TrimStart([char]0xfeff)
    $newline = if ($text.Contains("`r`n")) { "`r`n" } else { "`n" }
    foreach ($edit in $Edits) {
        if (@($edit.Keys | Where-Object { $_ -cnotin @('key', 'value') }).Count -or
            $edit.key -isnot [string] -or $pair[0].keys -cnotcontains $edit.key) { throw 'Unauthorized resource key.' }
        $key = $edit.key
        if ($null -eq $edit.value -and $sourceEntries.ContainsKey($key)) { throw 'Cannot delete a source-present key.' }
        if ($null -ne $edit.value -and (-not $sourceEntries.ContainsKey($key) -or $edit.value -isnot [string])) { throw 'Invalid source-absent key or value.' }
        if ($Path.EndsWith('.yml', [StringComparison]::Ordinal)) {
            $expression = '(?m)^' + [regex]::Escape($key) + '[ \t]*:[^\r\n]*(?:\r?\n|$)'
            $matches = [regex]::Matches($text, $expression)
            if ($matches.Count -gt 1) { throw 'Ambiguous YAML entry.' }
            $prefix = $key + ': '
            $suffix = ''
            if ($matches.Count) {
                $line = $matches[0].Value.TrimEnd("`r", "`n")
                $parts = [regex]::Match($line, '^([^:]+:[ \t]*)(.*)$')
                $prefix = $parts.Groups[1].Value
                $scalar = Split-WtaScalarAndComment -Value $parts.Groups[2].Value -Path $full -LineNumber 1
                $suffix = $parts.Groups[2].Value.Substring($scalar.Scalar.Length)
            }
            $replacement = if ($null -eq $edit.value) { '' } else { $prefix + (ConvertTo-Json -InputObject $edit.value -Compress) + $suffix + $newline }
            if ($matches.Count) { $text = $text.Remove($matches[0].Index, $matches[0].Length).Insert($matches[0].Index, $replacement) }
            else { $text = $text.TrimEnd("`r", "`n") + $newline + $replacement }
        } else {
            if (-not $text) { $text = '<?xml version="1.0" encoding="utf-8"?><root></root>' }
            $document = [Xml.XmlDocument]::new(); $document.PreserveWhitespace = $true; $document.XmlResolver = $null
            $document.LoadXml($text)
            $nodes = @($document.DocumentElement.SelectNodes('./data') | Where-Object { $_.GetAttribute('name') -ceq $key })
            if ($nodes.Count -gt 1) { throw 'Ambiguous RESW entry.' }
            if ($nodes.Count) {
                if ($null -eq $edit.value) { $null = $document.DocumentElement.RemoveChild($nodes[0]) }
                else { $nodes[0].SelectSingleNode('value').InnerText = $edit.value }
            } elseif ($null -ne $edit.value) {
                $sourceDocument = [Xml.XmlDocument]::new(); $sourceDocument.XmlResolver = $null; $sourceDocument.Load($source)
                $sourceNode = @($sourceDocument.DocumentElement.SelectNodes('./data') | Where-Object { $_.GetAttribute('name') -ceq $key })[0]
                $node = $document.ImportNode($sourceNode, $true)
                $node.SelectSingleNode('value').InnerText = $edit.value
                $null = $document.DocumentElement.AppendChild($node)
            }
            $text = $document.OuterXml
        }
    }
    $output = [Text.UTF8Encoding]::new($false).GetBytes($text)
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 239 -and $bytes[1] -eq 187 -and $bytes[2] -eq 191) { $output = [byte[]](@(239,187,191) + $output) }
    elseif ($bytes.Length -eq 0 -and $Path.EndsWith('.resw')) { $output = [byte[]](@(239,187,191) + $output) }
    # Validate in memory before changing any candidate bytes.
    if ($Path.EndsWith('.yml')) { $null = Read-WtaLocaleEntries -Bytes $output -Path $full }
    else { $null = Read-ReswResources -Bytes $output -Path $full }
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($full))
    if (-not (Test-Path -LiteralPath $source) -and $null -eq @((Read-NativeEntries $full).Keys | Where-Object { $pair[0].keys -cnotcontains $_ })[0]) {
        if (@($Edits | Where-Object { $null -ne $_.value }).Count) { throw 'Deleted source only permits cleanup.' }
        $remaining = if ($Path.EndsWith('.yml')) { (Read-WtaLocaleEntries -Bytes $output -Path $full).Entries.Count } else { (Read-ReswResources -Bytes $output -Path $full).Entries.Count }
        if ($remaining -eq 0) { if (Test-Path -LiteralPath $full) { [IO.File]::Delete($full) } }
        else { [IO.File]::WriteAllBytes($full, $output) }
    } else { [IO.File]::WriteAllBytes($full, $output) }
    Get-LocalizationNativeSnapshot $Scope
}

function Invoke-LocalizationNativeChecks($Scope) {
    $ErrorActionPreference = 'Stop'
    $before = Get-LocalizationNativeSnapshot $Scope
    if (-not $Scope.resources.Count) { return @{ status = 'NOT_APPLICABLE'; exitCode = 0; scopeId = $Scope.scopeId; snapshot = $before; executions = @() } }
    if (-not $Scope.pairs.Count) {
        return @{ status = 'BLOCKED'; exitCode = 30; scopeId = $Scope.scopeId; snapshot = $before; reason = 'Resource changes have no discoverable localized counterpart; source-only scope is not a successful repair.' }
    }
    $checks = [Collections.Generic.List[System.Collections.IDictionary]]::new()
    $inspected = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $cleanup = [Collections.Generic.List[object]]::new()
    foreach ($pair in $Scope.pairs) {
        $source = Resolve-NativePath $Scope.root $pair.source
        $target = Resolve-NativePath $Scope.root $pair.target
        foreach ($path in @($pair.source, $pair.target)) { $null = $inspected.Add($path) }
        $sourceEntries = Read-NativeEntries $source
        $targetEntries = Read-NativeEntries $target
        $present = @($pair.keys | Where-Object { $sourceEntries.ContainsKey($_) })
        $removed = @($pair.keys | Where-Object { -not $sourceEntries.ContainsKey($_) })
        foreach ($key in $removed) {
            $cleanup.Add(@{ source = $pair.source; target = $pair.target; key = $key; status = $(if ($targetEntries.ContainsKey($key)) { 'FIXABLE' } else { 'PASS' }); historical = $true })
        }
        if (-not (Test-Path -LiteralPath $source)) {
            $cleanup.Add(@{ target = $pair.target; status = $(if (Test-Path -LiteralPath $target) { 'FIXABLE' } else { 'PASS' }); removedSource = $true })
            continue
        }
        if ($present.Count) {
            if (-not (Test-Path -LiteralPath $target)) {
                $cleanup.Add(@{ target = $pair.target; status = 'FIXABLE'; missingTarget = $true })
                continue
            }
            $checks.Add(@{ Check = 'Test-RequiredKeys'; SourceFile = $pair.source; TargetFile = $pair.target; Keys = $present })
            $comparable = @($present | Where-Object { $targetEntries.ContainsKey($_) })
            if ($comparable.Count) {
                foreach ($name in @('Test-PlaceholderParity', 'Test-LockedContent')) {
                    $request = @{ Check = $name; SourceFile = $pair.source; TargetFile = $pair.target; Keys = $comparable }
                    if ($name -eq 'Test-LockedContent') { $request.Locale = $pair.locale }
                    $checks.Add($request)
                }
                if ($pair.locale -in @('qps-ploc', 'qps-ploca', 'qps-plocm')) {
                    $checks.Add(@{ Check = 'Test-PseudoLocale'; SourceFile = $pair.source; TargetFile = $pair.target; Keys = $comparable; Locale = $pair.locale })
                }
            }
        }
    }
    foreach ($path in $Scope.resources) { $null = $inspected.Add($path) }
    # The batch root contains live files plus genuine, separately named originals.
    $snapshot = Join-Path $Scope.directory ('check-' + [guid]::NewGuid().ToString('N'))
    $null = [IO.Directory]::CreateDirectory($snapshot)
    foreach ($path in $inspected) {
        $live = Resolve-NativePath $Scope.root $path
        $existing = Test-Path -LiteralPath $live
        $input = if ($existing) { $live } else { Join-Path $Scope.directory "base/$path" }
        if (-not (Test-Path -LiteralPath $input)) { continue }
        $destination = Join-Path $snapshot $path
        $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($destination))
        [IO.File]::Copy($input, $destination)
        $checks.Add(@{ Check = 'Test-ResourceSyntax'; File = $path })
        $encoding = @{ Check = 'Test-ResourceEncoding'; File = $path }
        $original = Join-Path $Scope.directory "head/$path"
        if (-not (Test-Path -LiteralPath $original)) { $original = Join-Path $Scope.directory "base/$path" }
        if (Test-Path -LiteralPath $original) {
            $originalRelative = "original/$path"
            $originalCopy = Join-Path $snapshot $originalRelative
            $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($originalCopy))
            [IO.File]::Copy($original, $originalCopy)
            $encoding.OriginalFile = $originalRelative
        }
        $checks.Add($encoding)
    }
    $native = Invoke-LocalizationCheckBatch -Root $snapshot -ScopeId $Scope.scopeId -Checks $checks.ToArray()
    $after = Get-LocalizationNativeSnapshot $Scope
    if ($before.digest -cne $after.digest) { throw 'Candidate changed during native execution.' }
    if (@($cleanup | Where-Object status -eq 'FIXABLE').Count -and $native.exitCode -lt 20) { $native.status = 'FIXABLE'; $native.exitCode = 20 }
    $repairApplicable = @($Scope.pairs | Where-Object { $_.repair -and $_.keys.Count }).Count -gt 0
    $status = if (-not $repairApplicable -and $native.status -eq 'PASS') { 'NOT_APPLICABLE' } else { $native.status }
    @{ status = $status; exitCode = $native.exitCode; repairApplicable = $repairApplicable; scopeId = $Scope.scopeId; snapshot = $after; native = $native; cleanup = @($cleanup.ToArray()); historicalFiles = @($inspected | Where-Object { -not (Test-Path -LiteralPath (Join-Path $Scope.root $_)) }) }
}

function Get-NativeChangedPaths($Scope, $Snapshot) {
    @($Snapshot.files.Keys | Where-Object { $Snapshot.files[$_] -cne $Scope.records[$_].head } | Sort-Object)
}

function Assert-NativePathSet([object[]]$Actual, [object[]]$Expected) {
    if (($Actual | Sort-Object | ConvertTo-Json -Compress) -cne ($Expected | Sort-Object | ConvertTo-Json -Compress)) {
        throw 'Git paths differ from the permitted resource delta.'
    }
}

function Get-NativeGitPaths($Scope, [string[]]$Arguments) {
    @((Invoke-NativeGit $Scope.root $Arguments).Split([char]0) | Where-Object { $_ -cne '' })
}

function Test-NativeResourcePath([string]$Path) {
    $Path -match '^(src/cascadia/.+/Resources/(?:[^/]+/)?[^/]+\.resw|tools/wta/locales/[^/]+\.yml)$'
}

function Get-NativeWorkEntry([string]$Root, [string]$Path) {
    if (-not $Path -or $Path -match '(^|/)\.\.?(/|$)|[:\\\x00-\x1f]' -or $Path.StartsWith('/')) {
        throw 'Invalid non-resource baseline path.'
    }
    $full = [IO.Path]::GetFullPath((Join-Path $Root $Path))
    $prefix = [IO.Path]::GetFullPath($Root).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    if (-not $full.StartsWith($prefix, [StringComparison]::Ordinal)) { throw 'Non-resource baseline path escape.' }
    $ancestor = [IO.Path]::GetDirectoryName($full)
    while ($ancestor -and $ancestor.StartsWith($prefix, [StringComparison]::Ordinal)) {
        if ((Get-Item -Force -LiteralPath $ancestor -ErrorAction Ignore).Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'Linked non-resource baseline ancestors are forbidden.'
        }
        $ancestor = [IO.Path]::GetDirectoryName($ancestor)
    }
    try { $item = Get-Item -Force -LiteralPath $full -ErrorAction Stop }
    catch [Management.Automation.ItemNotFoundException] { $item = $null }
    $entry = [ordered]@{ kind = 'missing'; digest = $null; executable = $null }
    if ($null -eq $item) {
        if ([IO.File]::Exists($full) -or [IO.Directory]::Exists($full)) { throw 'Unreadable non-resource baseline path.' }
        return $entry
    }
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        if (-not $item.LinkTarget) { throw 'Unsupported non-resource reparse point.' }
        $entry.kind = if ($item.PSIsContainer) { 'directory-link' } else { 'file-link' }
        $entry.digest = Get-NativeDigest ([Text.Encoding]::UTF8.GetBytes($item.LinkTarget))
    } elseif ($item.PSIsContainer) {
        $entry.kind = 'directory'
    } else {
        $entry.kind = 'file'
        $entry.digest = Get-NativeDigest ([IO.File]::ReadAllBytes($full))
        if (-not $IsWindows) { $entry.executable = ([int][IO.File]::GetUnixFileMode($full) -band 73) -ne 0 }
    }
    $entry
}

function Get-NativeBaselineDigest($Baseline) {
    if ($Baseline -isnot [Collections.IDictionary]) { throw 'Missing or malformed non-resource baseline.' }
    $canonical = [ordered]@{}
    foreach ($path in @($Baseline.Keys | Sort-Object -CaseSensitive)) {
        if ($path -isnot [string] -or (Test-NativeResourcePath $path)) { throw 'Resources cannot enter the non-resource baseline.' }
        $entry = $Baseline[$path]
        if ($entry -isnot [Collections.IDictionary] -or $entry.Count -ne 3 -or
            -not $entry.Contains('kind') -or -not $entry.Contains('digest') -or -not $entry.Contains('executable') -or
            $entry.kind -cnotin @('missing', 'file', 'directory', 'file-link', 'directory-link') -or
            ($null -ne $entry.executable -and $entry.executable -isnot [bool]) -or
            ($entry.kind -ceq 'file' -and -not $IsWindows -and $null -eq $entry.executable) -or
            ($entry.kind -cne 'file' -and $null -ne $entry.executable)) {
            throw 'Malformed non-resource baseline entry.'
        }
        if ($entry.kind -cin @('file', 'file-link', 'directory-link')) {
            if ($entry.digest -isnot [string] -or $entry.digest -cnotmatch '^[a-f0-9]{64}$') { throw 'Malformed non-resource baseline digest.' }
        } elseif ($null -ne $entry.digest) { throw 'Malformed non-resource baseline digest.' }
        $canonical[$path] = [ordered]@{ kind = $entry.kind; digest = $entry.digest; executable = $entry.executable }
    }
    Get-NativeDigest ([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $canonical -Depth 10 -Compress)))
}

function Get-NativeNonResourceWork($Scope) {
    $dirty = @(Get-NativeGitPaths $Scope @('diff', '--no-ext-diff', '--no-textconv', '--name-only', '--no-renames', '-z', 'HEAD', '--'))
    $untracked = @(Get-NativeGitPaths $Scope @('ls-files', '--others', '-z', '--'))
    $entries = [ordered]@{}
    foreach ($path in @(@($dirty + $untracked) | Sort-Object -Unique -CaseSensitive)) {
        if (-not (Test-NativeResourcePath $path)) { $entries[$path] = Get-NativeWorkEntry $Scope.root $path }
    }
    $entries
}

function Assert-NativeIndex($Scope, [string[]]$StagedPaths = @()) {
    $flags = @(Get-NativeGitPaths $Scope @('ls-files', '-v', '-z', '--'))
    if (@($flags | Where-Object { $_ -cmatch '^[a-zS] ' }).Count) {
        throw 'Hidden index work (assume-unchanged or skip-worktree) is forbidden.'
    }
    if ((Invoke-NativeGit $Scope.root @('diff', '--cached', '--ita-visible-in-index', '--no-ext-diff', '--no-textconv', '--raw', '-z', 'HEAD', '--')).Length) {
        if (-not $StagedPaths.Count) { throw 'Preexisting staged work is forbidden.' }
        $staged = @(Get-NativeGitPaths $Scope @('diff', '--cached', '--ita-visible-in-index', '--no-ext-diff', '--no-textconv', '--name-only', '--no-renames', '-z', 'HEAD', '--'))
        Assert-NativePathSet $staged $StagedPaths
    }
}

function Assert-NativeGitWork($Scope, [string[]]$AllowedPaths, [string[]]$StagedPaths = @()) {
    Assert-NativeIndex $Scope $StagedPaths
    if ($Scope.nonResourceBaselineDigest -isnot [string] -or $Scope.nonResourceBaselineDigest -cnotmatch '^[a-f0-9]{64}$' -or
        (Get-NativeBaselineDigest $Scope.nonResourceBaseline) -cne $Scope.nonResourceBaselineDigest) {
        throw 'Missing or malformed non-resource baseline binding.'
    }
    $actual = Get-NativeNonResourceWork $Scope
    if ((Get-NativeBaselineDigest $actual) -cne $Scope.nonResourceBaselineDigest) { throw 'Non-resource working state changed after Prepare.' }
    # Inspect baseline paths directly too: Git's stat cache and filters are not a byte/type attestation.
    foreach ($path in $Scope.nonResourceBaseline.Keys) {
        $actual[$path] = Get-NativeWorkEntry $Scope.root $path
    }
    if ((Get-NativeBaselineDigest $actual) -cne $Scope.nonResourceBaselineDigest) { throw 'Non-resource baseline bytes or type changed.' }
    $dirty = @(Get-NativeGitPaths $Scope @('diff', '--no-ext-diff', '--no-textconv', '--name-only', '--no-renames', '-z', 'HEAD', '--'))
    $untracked = @(Get-NativeGitPaths $Scope @('ls-files', '--others', '-z', '--'))
    if (@(@($dirty + $untracked) | Where-Object { (Test-NativeResourcePath $_) -and $AllowedPaths -cnotcontains $_ }).Count) {
        throw 'Unrelated tracked or untracked work is forbidden.'
    }
}

function Assert-NativeCheckedCandidate($Scope, $Snapshot, [string]$CandidateDigest) {
    if ($CandidateDigest -cnotmatch '^[a-f0-9]{64}$' -or $Snapshot.digest -cne $CandidateDigest) { throw 'Stale candidate digest.' }
    $receipt = Get-Content -Raw -LiteralPath (Join-Path $Scope.directory 'latest-check.json') | ConvertFrom-Json -AsHashtable
    if ($receipt.version -ne 1 -or $receipt.kind -cne 'localization.checks' -or
        $receipt.scopeId -cne $Scope.scopeId -or $receipt.snapshotDigest -cne $CandidateDigest -or
        $receipt.status -cne 'PASS' -or $receipt.exitCode -ne 0 -or $receipt.artifactSha256 -cnotmatch '^[a-f0-9]{64}$') {
        throw 'A matching successful native checker receipt is required.'
    }
    $artifact = [IO.Path]::GetFullPath($receipt.artifact)
    $prefix = [IO.Path]::GetFullPath($Scope.directory).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    if (-not $artifact.StartsWith($prefix, [StringComparison]::Ordinal) -or
        (Get-NativeDigest ([IO.File]::ReadAllBytes($artifact))) -cne $receipt.artifactSha256) {
        throw 'Native artifact identity mismatch.'
    }
    $checked = Get-Content -Raw -LiteralPath $artifact | ConvertFrom-Json -AsHashtable
    if ($checked.scopeId -cne $Scope.scopeId -or $checked.status -cne 'PASS' -or $checked.exitCode -ne 0 -or
        $checked.snapshot.scopeId -cne $Scope.scopeId -or $checked.snapshot.digest -cne $CandidateDigest -or
        $checked.native.version -ne 1 -or $checked.native.scopeId -cne $Scope.scopeId -or
        $checked.native.status -cne 'PASS' -or $checked.native.exitCode -ne 0 -or
        -not $checked.native.executions.Count -or
        @($checked.native.executions | Where-Object { $_.bundle.status -cne 'PASS' -or $_.bundle.exitCode -ne 0 }).Count -or
        @($checked.cleanup | Where-Object { $_.status -cne 'PASS' }).Count) {
        throw 'Native artifact lacks successful native executions.'
    }
    Assert-NativePathSet @($checked.snapshot.files.Keys) @($Snapshot.files.Keys)
    foreach ($path in $Snapshot.files.Keys) {
        if ($checked.snapshot.files[$path] -cne $Snapshot.files[$path]) { throw 'Candidate differs from the native checked snapshot.' }
    }
}

function Assert-NativeGitBlobs($Scope, $Snapshot, [string[]]$Paths, [switch]$Staged) {
    foreach ($path in $Paths) {
        $revision = if ($Staged) { ":$path" } else { "HEAD:$path" }
        $entry = if ($Staged) {
            Invoke-NativeGit $Scope.root @('ls-files', '--stage', '-z', '--', $path)
        } else {
            Invoke-NativeGit $Scope.root @('ls-tree', '-z', 'HEAD', '--', $path)
        }
        if ($null -eq $Snapshot.files[$path]) {
            if ($entry.Length) { throw 'Deleted candidate still has a Git blob.' }
        } else {
            if ($entry -cnotmatch '^100(644|755) ') { throw 'Candidate Git entry is not a regular resource file.' }
            $bytes = Invoke-NativeGit $Scope.root @('show', $revision) -Bytes
            if ((Get-NativeDigest $bytes) -cne $Snapshot.files[$path]) { throw 'Git blob differs from native checked bytes (filters or concurrent changes).' }
        }
    }
}

function Test-LocalizationNativeFinalization($Scope, $Snapshot, $Record) {
    $ErrorActionPreference = 'Stop'
    if ($null -eq $Record) {
        $Record = Get-Content -Raw -LiteralPath (Join-Path $Scope.directory 'finalization.json') | ConvertFrom-Json -AsHashtable
    }
    $paths = @(Get-NativeChangedPaths $Scope $Snapshot)
    if ($Record.version -ne 1 -or $Record.kind -cne 'localization.finalization' -or
        $Record.scopeId -cne $Scope.scopeId -or $Record.candidateDigest -cne $Snapshot.digest -or
        $Record.headSha -cne $Scope.headSha -or $Record.branch -cne $Scope.headRef -or
        $Record.commitSha -cnotmatch '^[a-f0-9]{40}$' -or $Record.outcome -cnotin @('noop', 'push')) {
        throw 'Invalid or stale native finalization.'
    }
    Assert-NativePathSet @($Record.changedPaths) $paths
    if ((Invoke-NativeGit $Scope.root @('rev-parse', '--verify', 'HEAD')).Trim() -cne $Record.commitSha -or
        (Invoke-NativeGit $Scope.root @('symbolic-ref', '--quiet', 'HEAD')).Trim() -cne "refs/heads/$($Scope.headRef)") {
        throw 'Finalized HEAD or branch changed.'
    }
    Assert-NativeGitWork $Scope @()
    if ($Record.outcome -ceq 'noop') {
        if ($paths.Count -or $Record.commitSha -cne $Scope.headSha -or $null -ne $Record.parentSha) { throw 'Invalid noop finalization.' }
    } else {
        $parents = (Invoke-NativeGit $Scope.root @('rev-list', '--parents', '-n', '1', 'HEAD')).Trim() -split ' '
        if (-not $paths.Count -or $Record.parentSha -cne $Scope.headSha -or $parents.Count -ne 2 -or $parents[1] -cne $Scope.headSha) {
            throw 'Finalized commit must have exactly the original HEAD as parent.'
        }
        $committedPaths = @(Get-NativeGitPaths $Scope @('diff', '--no-ext-diff', '--no-textconv', '--name-only', '--no-renames', '-z', $Scope.headSha, 'HEAD', '--'))
        Assert-NativePathSet $committedPaths $paths
    }
    Assert-NativeGitBlobs $Scope $Snapshot @($Snapshot.files.Keys)
    $Record
}

function Complete-LocalizationNativeCandidate {
    param($Scope, [string]$CandidateDigest)
    $ErrorActionPreference = 'Stop'
    $snapshot = Get-LocalizationNativeSnapshot $Scope
    Assert-NativeCheckedCandidate $Scope $snapshot $CandidateDigest
    if ($snapshot.finalization) { return $snapshot.finalization }
    if ((Invoke-NativeGit $Scope.root @('rev-parse', '--verify', 'HEAD')).Trim() -cne $Scope.headSha) {
        throw 'Initial HEAD must be the immutable scope HEAD.'
    }
    if ((Invoke-NativeGit $Scope.root @('check-ref-format', '--branch', $Scope.headRef)).Trim() -cne $Scope.headRef) {
        throw 'Controller head ref must be a literal branch name.'
    }
    $paths = @(Get-NativeChangedPaths $Scope $snapshot)
    Assert-NativeGitWork $Scope $paths
    $branch = (Invoke-NativeGit $Scope.root @('for-each-ref', '--format=%(objectname)', "refs/heads/$($Scope.headRef)")).Trim()
    if ($branch) {
        if ($branch -cne $Scope.headSha) { throw 'Existing controller branch has foreign history.' }
        $null = Invoke-NativeGit $Scope.root @('checkout', '--no-guess', $Scope.headRef, '--')
    } else {
        $null = Invoke-NativeGit $Scope.root @('checkout', '--no-guess', '-b', $Scope.headRef, $Scope.headSha, '--')
    }
    if ((Invoke-NativeGit $Scope.root @('symbolic-ref', '--quiet', 'HEAD')).Trim() -cne "refs/heads/$($Scope.headRef)" -or
        (Invoke-NativeGit $Scope.root @('rev-parse', '--verify', 'HEAD')).Trim() -cne $Scope.headSha) {
        throw 'Controller branch checkout did not preserve the immutable HEAD.'
    }
    if ($paths.Count) {
        $null = Invoke-NativeGit $Scope.root (@('add', '-A', '--') + $paths)
        $staged = @(Get-NativeGitPaths $Scope @('diff', '--cached', '--no-ext-diff', '--no-textconv', '--name-only', '--no-renames', '-z', '--'))
        Assert-NativePathSet $staged $paths
        Assert-NativeGitBlobs $Scope $snapshot $paths -Staged
        if ((Get-LocalizationNativeSnapshot $Scope -StagedPaths $paths).digest -cne $CandidateDigest) { throw 'Candidate changed before commit.' }
        $null = Invoke-NativeGit $Scope.root @('commit', '--no-verify', '--no-gpg-sign', '-m', 'Repair scoped localization resources [localization-expert]')
    }
    $record = [ordered]@{
        version = 1; kind = 'localization.finalization'; scopeId = $Scope.scopeId; candidateDigest = $CandidateDigest
        outcome = $(if ($paths.Count) { 'push' } else { 'noop' }); headSha = $Scope.headSha; branch = $Scope.headRef
        commitSha = (Invoke-NativeGit $Scope.root @('rev-parse', '--verify', 'HEAD')).Trim()
        parentSha = $(if ($paths.Count) { $Scope.headSha } else { $null }); changedPaths = @($paths)
    }
    $null = Test-LocalizationNativeFinalization $Scope $snapshot $record
    $stream = [IO.File]::Open((Join-Path $Scope.directory 'finalization.json'), [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try { $stream.Write([Text.Encoding]::UTF8.GetBytes(($record | ConvertTo-Json -Depth 20))) }
    finally { $stream.Dispose() }
    $record
}

if ($MyInvocation.InvocationName -ne '.') {
    try {
        $ErrorActionPreference = 'Stop'
        if ($Action -eq 'Prepare') {
            $scope = New-LocalizationNativeScope -Root $Repository -BaseSha $Base -HeadSha $Head -Directory $PrivateDirectory -HeadRef $HeadRef
            @{ scopeId = $scope.scopeId; config = (Join-Path $scope.directory 'scope.json'); pairs = $scope.pairs } | ConvertTo-Json -Depth 60 -Compress
        } else {
            $scope = Get-Content -Raw -LiteralPath $Config | ConvertFrom-Json -AsHashtable
            $request = [Console]::In.ReadToEnd()
            $data = if ($request) { ConvertFrom-Json -AsHashtable $request } else { @{} }
            $result = switch ($Action) {
                'Patch' { Set-LocalizationNativePatch -Scope $scope -Path $data.path -ExpectedDigest $data.expectedDigest -Edits $data.edits }
                'Check' { Invoke-LocalizationNativeChecks $scope }
                'Snapshot' { Get-LocalizationNativeSnapshot $scope }
                'Finalize' {
                    if ($data -isnot [Collections.IDictionary] -or $data.Count -ne 1 -or
                        -not $data.ContainsKey('candidateDigest') -or $data.candidateDigest -isnot [string]) {
                        throw 'Finalize requires exactly candidateDigest.'
                    }
                    Complete-LocalizationNativeCandidate -Scope $scope -CandidateDigest $data.candidateDigest
                }
                'Summary' {
                    if ($data.markdown -isnot [string] -or [Text.Encoding]::UTF8.GetByteCount($data.markdown) -gt 65536) { throw 'Summary must be at most 64 KiB.' }
                    $destination = Join-Path $scope.directory 'summary.md'
                    [IO.File]::WriteAllText($destination, $data.markdown)
                    @{ path = $destination; modelAuthored = $true; executionEvidence = $false }
                }
                default { throw 'An action is required.' }
            }
            $result | ConvertTo-Json -Depth 80 -Compress
        }
    } catch { [Console]::Error.WriteLine($_.Exception.Message); exit 1 }
}
