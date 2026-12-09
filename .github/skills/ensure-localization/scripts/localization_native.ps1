param(
    [ValidateSet('Prepare', 'Patch', 'Check', 'Snapshot', 'Summary')][string]$Action,
    [string]$Config,
    [string]$Repository,
    [string]$Base,
    [string]$Head,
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
    foreach ($arg in @('--no-pager', '-c', 'core.quotePath=false') + $Arguments) { $start.ArgumentList.Add($arg) }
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
    param([string]$Root, [string]$BaseSha, [string]$HeadSha, [string]$Directory)
    $ErrorActionPreference = 'Stop'
    if ($BaseSha -notmatch '^[a-f0-9]{40}$' -or $HeadSha -notmatch '^[a-f0-9]{40}$') { throw 'Full immutable commit IDs required.' }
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
        baseSha = $BaseSha; headSha = $HeadSha; records = $records; pairs = @($pairs.ToArray())
        resources = $resourceChanges; patchDigest = Get-NativeDigest ([Text.Encoding]::UTF8.GetBytes($patch))
    }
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

function Get-LocalizationNativeSnapshot($Scope) {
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
    @{ scopeId = $Scope.scopeId; files = $hashes; digest = Get-NativeDigest ([Text.Encoding]::UTF8.GetBytes(($hashes | ConvertTo-Json -Compress))) }
}

function Set-LocalizationNativePatch {
    param($Scope, [string]$Path, [string]$ExpectedDigest, [object[]]$Edits)
    $ErrorActionPreference = 'Stop'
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

if ($MyInvocation.InvocationName -ne '.') {
    try {
        $ErrorActionPreference = 'Stop'
        if ($Action -eq 'Prepare') {
            $scope = New-LocalizationNativeScope -Root $Repository -BaseSha $Base -HeadSha $Head -Directory $PrivateDirectory
            @{ scopeId = $scope.scopeId; config = (Join-Path $scope.directory 'scope.json'); pairs = $scope.pairs } | ConvertTo-Json -Depth 60 -Compress
        } else {
            $scope = Get-Content -Raw -LiteralPath $Config | ConvertFrom-Json -AsHashtable
            $request = [Console]::In.ReadToEnd()
            $data = if ($request) { ConvertFrom-Json -AsHashtable $request } else { @{} }
            $result = switch ($Action) {
                'Patch' { Set-LocalizationNativePatch -Scope $scope -Path $data.path -ExpectedDigest $data.expectedDigest -Edits $data.edits }
                'Check' { Invoke-LocalizationNativeChecks $scope }
                'Snapshot' { Get-LocalizationNativeSnapshot $scope }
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
