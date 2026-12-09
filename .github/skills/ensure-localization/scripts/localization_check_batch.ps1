<#
.SYNOPSIS
    Execute a caller-scoped batch using the real file-only localization checker.
.DESCRIPTION
    Dot-source this file, then call Invoke-LocalizationCheckBatch in a fresh,
    trusted PowerShell -NoProfile process after the agent has stopped. Load this script and
    localization_checks.ps1 from a protected trusted checkout, not the candidate.
    Root must be an isolated, quiescent input snapshot, not an agent-writable tree.

    Checks is a nonempty array of checker argument dictionaries. The caller owns
    immutable endpoint binding, scope completeness, comparable-key selection,
    original snapshots, repair authority, semantic judgment, and independent
    reviewer completion. ScopeId identifies that caller-validated scope; it is
    not evidence that the supplied scope is correct.

    Returned objects come directly from actual checker execution. Consume them
    in the trusted process; an agent-authored JSON file with this shape is not
    an execution receipt. This does not create an aggregate report file or
    certify reviewer provenance, translation quality, or model input delivery.
#>

function Invoke-LocalizationCheckBatch {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][ValidatePattern('^[a-f0-9]{64}$')][string]$ScopeId,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.IDictionary[]]$Checks
    )

    $ErrorActionPreference = 'Stop'
    if ($Checks.Count -eq 0) { throw 'A localization execution batch must not be empty.' }
    $rootPath = [IO.Path]::GetFullPath($Root)
    $comparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    $prefix = $rootPath.TrimEnd([IO.Path]::DirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar
    $inputs = [ordered]@{}
    $requests = [Collections.Generic.List[object]]::new()
    $allowed = @{
        'Test-ResourceSyntax' = @('File')
        'Test-ResourceEncoding' = @('File', 'OriginalFile')
        'Test-RequiredKeys' = @('SourceFile', 'TargetFile', 'Keys')
        'Test-PlaceholderParity' = @('SourceFile', 'TargetFile', 'Keys')
        'Test-LockedContent' = @('SourceFile', 'TargetFile', 'Locale', 'Keys')
        'Test-PseudoLocale' = @('SourceFile', 'TargetFile', 'Locale', 'Keys')
    }

    foreach ($request in $Checks) {
        $checkName = [string]$request['Check']
        if (-not $allowed.ContainsKey($checkName)) { throw "Unsupported localization check: $checkName" }
        $arguments = @{ Check = $checkName }
        foreach ($name in $request.get_Keys()) {
            if ($name -ceq 'Check') { continue }
            if ($name -cnotin $allowed[$checkName]) { throw "Unexpected argument $name for $checkName" }
            $value = $request[$name]
            if ($name -in @('File', 'SourceFile', 'TargetFile', 'OriginalFile')) {
                if ($value -isnot [string] -or [string]::IsNullOrWhiteSpace($value) -or [IO.Path]::IsPathRooted($value)) {
                    throw "Input $name must be a nonempty root-relative path."
                }
                $path = [IO.Path]::GetFullPath((Join-Path $rootPath $value))
                if (-not $path.StartsWith($prefix, $comparison)) { throw "Input escapes the localization snapshot: $value" }
                $item = Get-Item -LiteralPath $path -Force
                if ($item.PSIsContainer -or $item.Extension -notin @('.resw', '.yml')) {
                    throw "Input must be a supported localization file: $value"
                }
                $ancestor = $item
                while ($null -ne $ancestor) {
                    if ($ancestor.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                        throw "Linked localization inputs are not permitted: $value"
                    }
                    $ancestor = if ($ancestor -is [IO.FileInfo]) { $ancestor.Directory } else { $ancestor.Parent }
                }
                $inputs[$path] = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
                $arguments[$name] = $path
            } elseif ($name -ceq 'Keys') {
                if ($value -is [string] -or $value -isnot [System.Collections.IEnumerable]) {
                    throw 'Keys must be a nonempty array of strings, or omitted for the whole file.'
                }
                $keys = @($value)
                if ($keys.Count -eq 0 -or @($keys | Where-Object { $_ -isnot [string] -or [string]::IsNullOrWhiteSpace($_) }).Count -gt 0) {
                    throw 'Keys must be a nonempty array of nonempty strings.'
                }
                $arguments[$name] = [string[]]$keys
            } else {
                if ($value -isnot [string] -or [string]::IsNullOrWhiteSpace($value)) { throw 'Locale must be a nonempty string.' }
                $arguments[$name] = $value
            }
        }

        $required = if ($checkName -in @('Test-ResourceSyntax', 'Test-ResourceEncoding')) { @('File') } else { @('SourceFile', 'TargetFile') }
        if ($checkName -ceq 'Test-PseudoLocale') { $required += 'Locale' }
        foreach ($name in $required) {
            if (-not $arguments.ContainsKey($name)) { throw "Missing $name for $checkName" }
        }
        $requests.Add($arguments)
    }

    . (Join-Path $PSScriptRoot 'localization_checks.ps1')
    # Inputs are a quiescent, hash-bound snapshot. Reuse the genuine parser's
    # returned resources rather than decoding every file for each pair check.
    $nativeResourceReader = ${function:Read-LocalizationFile}
    $nativeResourceCache = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    function Read-LocalizationFile {
        param([Parameter(Mandatory)][string]$Path)
        if (-not $nativeResourceCache.ContainsKey($Path)) {
            $nativeResourceCache[$Path] = & $nativeResourceReader -Path $Path
        }
        $nativeResourceCache[$Path]
    }
    $executions = [Collections.Generic.List[object]]::new()
    foreach ($arguments in $requests) {
        $bundle = Invoke-LocalizationCheck @arguments
        if ($bundle.status -cnotin @('PASS', 'FIXABLE', 'BLOCKED', 'INVALID_INPUT') -or
            $bundle.exitCode -ne (@{ PASS = 0; FIXABLE = 20; BLOCKED = 30; INVALID_INPUT = 64 }[$bundle.status]) -or
            $bundle.check -cne $arguments.Check) {
            throw 'The native localization checker returned an invalid result.'
        }
        $executions.Add([pscustomobject]@{ arguments = $arguments; bundle = $bundle })
    }
    foreach ($path in $inputs.Keys) {
        if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant() -cne $inputs[$path]) {
            throw "Localization input changed during execution: $path"
        }
    }
    $exitCode = ($executions | ForEach-Object { $_.bundle.exitCode } | Measure-Object -Maximum).Maximum
    [pscustomobject][ordered]@{
        version = 1
        scopeId = $ScopeId
        status = (@{ 0 = 'PASS'; 20 = 'FIXABLE'; 30 = 'BLOCKED'; 64 = 'INVALID_INPUT' }[[int]$exitCode])
        exitCode = [int]$exitCode
        inputs = $inputs
        executions = @($executions.ToArray())
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    throw 'Dot-source this adapter and invoke Invoke-LocalizationCheckBatch with a caller-validated scope.'
}
