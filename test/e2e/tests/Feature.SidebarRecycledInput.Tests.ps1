#Requires -Modules @{ ModuleName='Pester'; ModuleVersion='5.0.0' }
param([switch]$Stress, [switch]$Mixed, [ValidateRange(2, 4)][int]$Cycles = 4)

# No model prompts. Reuse the ACP history fixture and the canonical ItE2E
# pointer path; UIA patterns are observation only, never selection/scroll fallbacks.
# Default: live tabs already occupy about two viewports BEFORE Recent expands.
# -Stress adds (does not replace this with) the supplemental 80-live/80-history case.
BeforeDiscovery {
    $cases = @(@{ Mode = 'two viewports'; StressCase = $false; MixedCase = $false; CycleCount = $Cycles })
    if ($Stress) { $cases += @{ Mode = 'supplemental 80 plus 80'; StressCase = $true; MixedCase = $false; CycleCount = $Cycles } }
    if ($Mixed) { $cases += @{ Mode = 'mixed ordinary native agent and pane groups'; StressCase = $false; MixedCase = $true; CycleCount = $Cycles } }
}

Describe 'Feature: Sidebar recycled input' -Skip:([string]::IsNullOrWhiteSpace($env:ITE2E_SIDEBAR_INPUT_BUILD_RECEIPT)) -Tag @('Feature', 'SidebarRecycledInput') {
    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot '..\ItE2E\ItE2E.psd1') -Force
        . (Join-Path $PSScriptRoot 'helpers\SidebarExpansionEvents.ps1')
        . (Join-Path $PSScriptRoot 'helpers\TestTerminalCleanup.ps1')
        . (Join-Path $PSScriptRoot 'helpers\TabHeaderContext.ps1')
        Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, WindowsBase, System.Windows.Forms
        & (Get-Module ItE2E) { Initialize-WtWin32Input }
        $script:fixtureHash = (Get-FileHash -LiteralPath (Join-Path $PSScriptRoot 'Feature.SidebarRecycledInput.Tests.ps1')).Hash
        $script:root = (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path
        $script:package = Get-ItTestPackage
        if ($script:package -cnotmatch '^IntelligentTerminal\.Worktree\.[A-Za-z][A-Za-z0-9]{0,20}_rd9vj3e6a2mbr$') {
            throw 'Pin the explicitly selected isolated private Dev PFN; ordinary Dev, Store and Auto are refused.'
        }
        $script:target = Resolve-ItApp -Package $script:package
        Assert-WtPackageInactive -App $script:target
        $head = (& git -C $script:root rev-parse HEAD).Trim()
        if ($LASTEXITCODE -ne 0 -or $env:ITE2E_SOURCE_COMMIT -cne $head -or
            -not $env:ITE2E_SIDEBAR_INPUT_BUILD_RECEIPT) {
            throw 'Supply current HEAD and the private-package build receipt.'
        }
        $script:receipt = Get-Content -LiteralPath $env:ITE2E_SIDEBAR_INPUT_BUILD_RECEIPT -Raw | ConvertFrom-Json
        $script:receipt.Commit | Should -Match '^[a-fA-F0-9]{40}$'
        $script:receipt.PackageFamilyName | Should -BeExactly $script:package
        $script:receipt.LocalOverrides | Should -Contain 'private-package-only hook mutation refusal'
        & git -C $script:root diff --quiet $script:receipt.Commit HEAD -- src tools\wta build
        if ($LASTEXITCODE -ne 0) { throw 'Product sources differ from the build receipt.' }
        & git -C $script:root diff --quiet HEAD -- src tools\wta build
        if ($LASTEXITCODE -ne 0) { throw 'Restore temporary product/build overrides before verification.' }
        foreach ($entry in @(
            @('TerminalApp.dll', $env:ITE2E_EXPECTED_APP_SHA256),
            @('wta.exe', $env:ITE2E_EXPECTED_WTA_SHA256)
        )) {
            $entry[1] | Should -Match '^[a-fA-F0-9]{64}$'
            (Get-FileHash -LiteralPath (Join-Path $script:target.InstallLocation $entry[0])).Hash |
                Should -Be $entry[1]
        }
        (Get-FileHash -LiteralPath $script:receipt.SourceMsix).Hash | Should -Be $script:receipt.SourceMsixSha256
        $zip = [IO.Compression.ZipFile]::OpenRead($script:receipt.SourceMsix)
        try {
            foreach ($binary in @('AppxManifest.xml', 'WindowsTerminal.exe', 'TerminalApp.dll',
                    'Microsoft.Terminal.Control.dll', 'wta.exe', 'wtcli.exe')) {
                $entry = $zip.GetEntry($binary)
                if (-not $entry) { throw "Missing MSIX payload: $binary" }
                $stream = $entry.Open()
                try { $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($stream)) }
                finally { $stream.Dispose() }
                (Get-FileHash -LiteralPath (Join-Path $script:target.InstallLocation $binary)).Hash |
                    Should -Be $hash
            }
        } finally { $zip.Dispose() }
        $script:artifactRoot = Join-Path $script:root 'Generated Files\sidebar-input-20261202\e2e'
        New-Item -ItemType Directory -Path $script:artifactRoot -Force | Out-Null

        function Get-RecycledElement([string]$Id) {
            $root = [Windows.Automation.AutomationElement]::FromHandle([IntPtr][long]$script:app.Hwnd)
            if ($root.Current.ProcessId -ne $script:app.Pid) { throw 'Owned HWND changed.' }
            $root.FindFirst([Windows.Automation.TreeScope]::Descendants,
                [Windows.Automation.PropertyCondition]::new(
                    [Windows.Automation.AutomationElement]::AutomationIdProperty, $Id))
        }
        function Get-RecycledParts($Element) {
            $walker = [Windows.Automation.TreeWalker]::RawViewWalker
            for ($child = $walker.GetFirstChild($Element); $child; $child = $walker.GetNextSibling($child)) {
                $child
                Get-RecycledParts $child
            }
        }
        function Get-RecycledRows {
            $list = Get-RecycledElement ItemsList
            @($list.FindAll([Windows.Automation.TreeScope]::Children,
                [Windows.Automation.PropertyCondition]::new(
                    [Windows.Automation.AutomationElement]::ControlTypeProperty,
                    [Windows.Automation.ControlType]::TreeItem)))
        }
        function Get-RecycledTitle($Row, [string]$Title) {
            # A split pane can repeat its owning tab title. Only the canonical
            # header, never a PaneActivateButton descendant, is a tab target.
            @(Get-RecycledParts $Row | Where-Object {
                if ($_.Current.Name -cne $Title -or $_.Current.ControlType -ne [Windows.Automation.ControlType]::Text) { return $false }
                $current = $_
                $walker = [Windows.Automation.TreeWalker]::RawViewWalker
                while ($current -and -not [Windows.Automation.Automation]::Compare($current, $Row)) {
                    if ($current.Current.AutomationId -eq 'PaneActivateButton') { return $false }
                    $current = $walker.GetParent($current)
                }
                [bool]$current
            })
        }
        function Get-RecycledRow([string]$Title) {
            $matches = @(Get-RecycledRows | Where-Object {
                @(Get-RecycledTitle $_ $Title).Count -eq 1
            })
            if ($matches.Count -gt 1) { throw "Ambiguous realized row: $Title" }
            if ($matches.Count -eq 1) { $matches[0] }
        }
        function Test-RecycledVisible($Peer) {
            $Peer -and -not $Peer.Current.IsOffscreen -and $Peer.Current.BoundingRectangle.Height -gt 0 -and
                (Get-RecycledElement ItemsList).Current.BoundingRectangle.Contains($Peer.Current.BoundingRectangle)
        }
        function Get-RecycledScroll {
            (Get-RecycledElement ItemsList).GetCurrentPattern([Windows.Automation.ScrollPattern]::Pattern)
        }
        function Test-RecycledScrollBoundary($Info, [bool]$Bottom) {
            if ($Info.VerticalScrollPercent -lt 0) { return $true }
            # ItemsStackPanel can stop one physical pixel from its reported endpoint
            # after recycling variable-height rows. Bound the tolerance in pixels,
            # not a percentage that grows with the history extent.
            $range = (Get-RecycledElement ItemsList).Current.BoundingRectangle.Height *
                (100 / $Info.VerticalViewSize - 1)
            $percent = if ($Bottom) { 100 - $Info.VerticalScrollPercent } else { $Info.VerticalScrollPercent }
            $percent * $range / 100 -le 2
        }
        function Add-RecycledEvidence([string]$Action) {
            $script:events.Add(@{
                utc = [DateTimeOffset]::UtcNow.ToString('o'); action = $Action
                active = Get-ActivePane -App $script:app
                scroll = (Get-RecycledScroll).Current.VerticalScrollPercent
                visible = @(Get-RecycledRows | Where-Object { Test-RecycledVisible $_ } |
                    ForEach-Object { @{ name = $_.Current.Name; runtimeId = $_.GetRuntimeId() -join ','
                        bounds = $_.Current.BoundingRectangle.ToString() } })
            })
            $script:events | ConvertTo-Json -Depth 10 |
                Set-Content -LiteralPath (Join-Path $script:evidence 'input-events.json') -Encoding utf8
        }
        function Assert-RecycledPointerTarget($Peer, [int]$X, [int]$Y) {
            # Some XAML islands expose only their exact hosting Window to FromPoint,
            # including outside the sidebar (see README's canonical-header route).
            # Require the pristine private fixture's run/process lease, fresh realized
            # peer, viewport containment, native point ownership and overlay exclusions
            # independently; never accept an arbitrary owned-root hit.
            $app = $script:app
            $hwnd = [IntPtr][long]$app.Hwnd
            $process = Get-Process -Id $app.Pid -ErrorAction Stop
            $records = @(Get-Content -LiteralPath $app.InputReceiptPath | ForEach-Object { $_ | ConvertFrom-Json })
            if (-not $app.Launched -or -not $app.OwnedProcess -or $app.OwnedProcess.HasExited -or
                $app.OwnedProcess.Id -ne $process.Id -or $app.OwnedProcess.StartTime -ne $process.StartTime -or
                $process.Path -ne (Join-Path $script:target.InstallLocation 'WindowsTerminal.exe') -or
                @($records | Where-Object { $_.pid -eq $app.Pid -and $_.path -eq $process.Path -and
                    $_.run_token -ceq $app.InputRunToken -and ([datetimeoffset]$_.start_utc).UtcDateTime.Ticks -eq
                        $process.StartTime.ToUniversalTime().Ticks }).Count -ne 1) {
                throw 'Private sidebar pointer target lost its captured run/process lease.'
            }
            $root = [Windows.Automation.AutomationElement]::FromHandle($hwnd)
            $list = Get-RecycledElement ItemsList
            $point = [Windows.Point]::new($X, $Y)
            if (-not (Test-RecycledVisible $Peer) -or $Peer.Current.ProcessId -ne $app.Pid -or
                -not $Peer.Current.BoundingRectangle.Contains($point) -or
                -not $list.Current.BoundingRectangle.Contains($point)) { throw 'Pointer target is not fully within the owned mixed viewport.' }
            $walker = [Windows.Automation.TreeWalker]::RawViewWalker
            $ancestor = $Peer
            while ($ancestor -and -not [Windows.Automation.Automation]::Compare($ancestor, $list)) {
                if ($ancestor.Current.AutomationId -eq 'PaneActivateButton') { throw 'A pane is not an original tab/header target.' }
                $ancestor = $walker.GetParent($ancestor)
            }
            if (-not $ancestor) { throw 'Pointer peer is not in the owned mixed viewport.' }
            $runtime = $Peer.GetRuntimeId() -join ','
            $fresh = @($root.FindAll([Windows.Automation.TreeScope]::Descendants,
                [Windows.Automation.Condition]::TrueCondition) | Where-Object { ($_.GetRuntimeId() -join ',') -ceq $runtime })
            if ($fresh.Count -ne 1 -or $fresh[0].Current.BoundingRectangle -ne $Peer.Current.BoundingRectangle) {
                throw 'Realized pointer target changed identity or geometry.'
            }
            $hit = [Windows.Automation.AutomationElement]::FromPoint($point)
            $opaque = [Windows.Automation.Automation]::Compare($hit, $root) -and
                $hit.Current.ClassName -eq 'CASCADIA_HOSTING_WINDOW_CLASS'
            $ancestor = $hit
            while ($ancestor -and -not [Windows.Automation.Automation]::Compare($ancestor, $Peer)) {
                $ancestor = $walker.GetParent($ancestor)
            }
            if (-not $opaque -and -not $ancestor) { throw 'Pointer point is covered by a different UIA peer.' }
            $peers = @($root.FindAll([Windows.Automation.TreeScope]::Descendants, [Windows.Automation.Condition]::TrueCondition))
            $overlays = @($peers | Where-Object {
                Test-KnownTabHeaderOverlayPeer $_ '(?i)Command palette' $point $app $peers
            })
            if ($overlays.Count) { throw 'Known overlay covers the private sidebar pointer target.' }
            $nativePoint = [ItE2E.ItWtWin32Input+POINT]::new(); $nativePoint.X = $X; $nativePoint.Y = $Y
            $native = [ItE2E.ItWtWin32Input]::WindowFromPoint($nativePoint)
            if ([ItE2E.ItWtWin32Input]::GetForegroundWindow() -ne $hwnd -or
                [ItE2E.ItWtWin32Input]::GetAncestor($hwnd, 2) -ne $hwnd -or
                [ItE2E.ItWtWin32Input]::GetWindowProcessId($hwnd) -ne $app.Pid -or
                [ItE2E.ItWtWin32Input]::GetAncestor($native, 2) -ne $hwnd -or
                [ItE2E.ItWtWin32Input]::GetWindowProcessId($native) -ne $app.Pid) {
                throw 'Private sidebar pointer target is not the unobstructed owned foreground HWND.'
            }
            foreach ($key in @(1, 2, 4, 5, 6, 16, 17, 18, 91, 92)) {
                if ([ItE2E.ItWtWin32Input]::IsKeyDown($key)) { throw 'Sidebar pointer refuses held input.' }
            }
        }
        function Invoke-RecycledClick($Peer) {
            if (-not (Test-RecycledVisible $Peer)) { throw 'Refusing clipped/offscreen pointer target.' }
            $box = $Peer.Current.BoundingRectangle
            $x = [int]($box.Left + $box.Width / 2); $y = [int]($box.Top + $box.Height / 2)
            if (-not (Set-WtWindowForeground -App $script:app)) { throw 'Cannot acquire owned foreground.' }
            Assert-RecycledPointerTarget $Peer $x $y
            $result = Invoke-WinAppUi -App $script:app -UiArgs @('click', '--at', "$x,$y")
            if ($result.ExitCode -ne 0) { throw "Canonical physical click failed: $($result.StdErr)" }
        }
        function Invoke-RecycledWheel([int]$Delta) {
            $list = Get-RecycledElement ItemsList
            $box = $list.Current.BoundingRectangle
            $x = [int]($box.Left + $box.Width / 2); $y = [int]($box.Top + $box.Height / 2)
            if (-not (Set-WtWindowForeground -App $script:app)) { throw 'Cannot acquire owned foreground.' }
            Assert-RecycledPointerTarget $list $x $y
            $beforeInfo = (Get-RecycledScroll).Current
            $before = $beforeInfo.VerticalScrollPercent
            # A preceding physical wheel animation can finish while the ownership
            # checks run. Do not demand movement beyond an already reached boundary.
            if (Test-RecycledScrollBoundary $beforeInfo ($Delta -lt 0)) { return }
            try {
                Invoke-WtWindowWheel -App $script:app -ScreenX $x -ScreenY $y -Delta $Delta -Count 3 | Out-Null
                Wait-Until -TimeoutSec 5 -Because 'physical wheel moves the shared viewport in the requested direction' -Condition {
                    $after = (Get-RecycledScroll).Current.VerticalScrollPercent
                    if ($Delta -lt 0) { $after -gt $before } else { $after -lt $before }
                } | Out-Null
            } finally {
                $afterInfo = (Get-RecycledScroll).Current
                $script:events.Add(@{ utc = [DateTimeOffset]::UtcNow.ToString('o'); action = 'physical-wheel'
                    delta = $Delta; before = $before; after = $afterInfo.VerticalScrollPercent
                    beforeViewSize = $beforeInfo.VerticalViewSize; afterViewSize = $afterInfo.VerticalViewSize })
                $script:events | ConvertTo-Json -Depth 10 |
                    Set-Content -LiteralPath (Join-Path $script:evidence 'input-events.json') -Encoding utf8
            }
        }
        function Move-RecycledTo([ValidateSet('Top', 'Bottom', 'Header')][string]$Place) {
            for ($step = 0; $step -lt 140; $step++) {
                $info = (Get-RecycledScroll).Current
                if (($Place -eq 'Top' -and (Test-RecycledScrollBoundary $info $false)) -or
                    ($Place -eq 'Bottom' -and (Test-RecycledScrollBoundary $info $true)) -or
                    ($Place -eq 'Header' -and (Test-RecycledVisible (Get-RecycledElement HistoryHeaderButton)))) {
                    Add-RecycledEvidence "wheel-reached-$Place"
                    return
                }
                if ($Place -ne 'Top' -and (Test-RecycledScrollBoundary $info $true)) { throw 'Reached bottom without realizing the history heading.' }
                Invoke-RecycledWheel $(if ($Place -eq 'Top') { 120 } else { -120 })
            }
            throw "Wheel failed to reach $Place within the bounded traversal."
        }
        function Set-RecycledExpanded([bool]$Expanded) {
            Move-RecycledTo Top
            Move-RecycledTo Header
            $expected = if ($Expanded) { 'Expanded' } else { 'Collapsed' }
            $header = Get-RecycledElement HistoryHeaderButton
            if ($header.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern).Current.ExpandCollapseState.ToString() -ne $expected) {
                Invoke-RecycledClick $header
                Wait-Until -TimeoutSec 5 -Because "physical heading click becomes $expected" -Condition {
                    (Get-RecycledElement HistoryHeaderButton).GetCurrentPattern(
                        [Windows.Automation.ExpandCollapsePattern]::Pattern).Current.ExpandCollapseState.ToString() -eq $expected
                } | Out-Null
            }
            Add-RecycledEvidence "heading-$expected"
        }
        function Assert-RecycledOwners {
            $actual = @(Get-WtTabs -App $script:app -WindowId $script:window | Sort-Object tab_id)
            @($actual.title) | Should -Be @($script:live.title)
            for ($index = 0; $index -lt $script:live.Count; $index++) {
                $tab = $script:live[$index]
                # Protocol tab_id is the current index, not a persistent identity.
                # Closing an earlier tab renumbers its surviving neighbors.
                $tab.tab_id = $actual[$index].tab_id
                $panes = @(Get-WtPanes -App $script:app -WindowId $script:window -TabId $tab.tab_id |
                    Where-Object { -not $_.is_agent_pane })
                $expected = if ($tab.ContainsKey('panes')) { @($tab.panes) } else { @($tab) }
                @($panes.session_id | Sort-Object) | Should -Be @($expected.session_id | Sort-Object)
                foreach ($pane in $expected) {
                    (Get-WtPaneStatus -App $script:app -SessionId $pane.session_id).pid | Should -Be $pane.pid
                }
            }
        }
        function Get-RecycledShellPid([string]$SessionId) {
            $status = Wait-Until -TimeoutSec 10 -Because 'the fixture shell has a real process before identity is recorded' -Condition {
                $candidate = Get-WtPaneStatus -App $script:app -SessionId $SessionId
                if ($candidate.pid -gt 0) { $candidate }
            }
            $status.pid
        }
        function Assert-RecycledHover($Tab, [switch]$Close) {
            $row = Get-RecycledRow $Tab.title
            if (-not $row) { throw "Original tab is not realized: $($Tab.title)" }
            $title = @(Get-RecycledTitle $row $Tab.title)
            $title | Should -HaveCount 1
            Test-RecycledVisible $title[0] | Should -BeTrue -Because 'the canonical header must be fully visible even when its group extends beyond the viewport'
            # Hover the actual title, not padding without a XAML Islands UIA hit peer.
            $box = $title[0].Current.BoundingRectangle
            $x = [int]($box.Left + $box.Width / 2); $y = [int]($box.Top + $box.Height / 2)
            $hoverApp = $script:app
            $hoverScreenshot = Join-Path $script:evidence 'original-hover-close.png'
            $during = {
                $current = Get-RecycledRow $Tab.title
                $buttons = @(Get-RecycledParts $current | Where-Object {
                    $_.Current.AutomationId -eq 'TabCloseButton' -and (Test-RecycledVisible $_)
                })
                $buttons | Should -HaveCount 1 -Because 'the ORIGINAL unselected live row regains its hover close X'
                $buttons[0].Current.IsEnabled | Should -BeTrue
                Add-RecycledEvidence "hover-original-$($Tab.title)"
                if (-not (Test-Path -LiteralPath $hoverScreenshot)) {
                    Save-UiScreenshot -App $hoverApp -Path $hoverScreenshot -CaptureScreen | Out-Null
                }
                if ($Close) { Invoke-RecycledClick $buttons[0] }
            }
            if (-not (Set-WtWindowForeground -App $script:app)) { throw 'Cannot acquire owned foreground.' }
            Assert-RecycledPointerTarget $title[0] $x $y
            $result = & (Get-Module ItE2E) { param($Hwnd, $X, $Y)
                Invoke-Native -FilePath (Get-WinAppPath) -Arguments @(
                    'ui', 'hover', '--at', "$X,$Y", '-w', "$Hwnd", '--dwell-time', '350') `
                    -Environment @{ WINAPP_CLI_TELEMETRY_OPTOUT = '1' }
            } $script:app.Hwnd $x $y
            if ($result.ExitCode -ne 0) { throw "Canonical physical hover failed: $($result.StdErr)" }
            Assert-RecycledPointerTarget $title[0] $x $y
            & $during
        }
        function Select-RecycledOriginal($Tab) {
            $before = Get-ActivePane -App $script:app
            $before.tab_id | Should -Not -Be $Tab.tab_id -Because 'selection must actually switch an original live tab'
            Assert-RecycledHover $Tab
            (Get-ActivePane -App $script:app).session_id | Should -Be $before.session_id -Because 'hover never activates'
            $row = Get-RecycledRow $Tab.title
            $title = @(Get-RecycledTitle $row $Tab.title)
            $title | Should -HaveCount 1
            Invoke-RecycledClick $title[0]
            Wait-Until -TimeoutSec 8 -Because 'real pointer selection activates the exact original shell/tab/window' -Condition {
                $active = Get-ActivePane -App $script:app
                # Groups may restore either owned regular pane; an ACP-pane tab
                # can legitimately restore its helper focus. Tab ownership is
                # canonical, and every regular pane/PID is checked separately.
                $ownedFocus = $Tab.ContainsKey('agentVisible') -or $active.session_id -in @(
                    if ($Tab.ContainsKey('panes')) { $Tab.panes.session_id } else { $Tab.session_id })
                $ownedFocus -and $active.tab_id -eq $Tab.tab_id -and $active.window_id -eq $script:window
            } | Out-Null
            (Get-RecycledRow $Tab.title).GetCurrentPattern(
                [Windows.Automation.SelectionItemPattern]::Pattern).Current.IsSelected | Should -BeTrue
            Add-RecycledEvidence "selected-original-$($Tab.title)"
        }
        function New-RecycledNativeFixture {
            # Reuse the existing non-networked native Copilot test process and
            # canonical hook fixture; never launch a real provider or install hooks.
            $folder = Join-Path $script:evidence 'native-cli'
            New-Item -ItemType Directory -Path $folder | Out-Null
            $config = @{
                ITE2E_SHIM_PWSH = (Get-Command pwsh.exe).Source
                ITE2E_SHIM_FIXTURE = (Resolve-Path (Join-Path $PSScriptRoot '..\fixtures\Mock-InteractiveDelegate.ps1')).Path
                ITE2E_SHIM_LOG = Join-Path $folder 'launch.jsonl'
                ITE2E_SHIM_RUN = Split-Path $script:evidence -Leaf
                ITE2E_SHIM_WTCLI = $script:app.WtcliPath
            }
            $header = Join-Path $folder 'config.h'
            @($config.Keys | ForEach-Object { "#define $_ LR`"ite2e($($config[$_]))ite2e`"" }) |
                Set-Content -LiteralPath $header -Encoding ascii
            $source = (Resolve-Path (Join-Path $PSScriptRoot '..\fixtures\Mock-CopilotDelegate.cpp')).Path
            $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
            $vs = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
            if ($LASTEXITCODE -ne 0 -or -not $vs) { throw 'Native fixture requires the installed C++ compiler.' }
            $vcvars = Join-Path $vs 'VC\Auxiliary\Build\vcvars64.bat'
            $shim = Join-Path $folder 'copilot.exe'
            $build = "call `"$vcvars`" && cl /nologo /EHsc /std:c++17 /FI`"$header`" `"$source`" /Fe:`"$shim`" /Fo:`"$folder\copilot.obj`" /link /INCREMENTAL:NO"
            $code = "& `$env:ComSpec /d /c '$($build.Replace("'", "''"))'; exit `$LASTEXITCODE"
            $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($code))
            $result = & (Get-Module ItE2E) { param($Encoded, $Folder)
                Invoke-Native -FilePath (Get-Command pwsh.exe).Source -Arguments @('-NoProfile', '-EncodedCommand', $Encoded) -WorkingDirectory $Folder -TimeoutSec 60
            } $encoded $folder
            $result.ExitCode | Should -Be 0 -Because $result.StdErr
            @{ Shim = $shim; Log = $config.ITE2E_SHIM_LOG }
        }
    }

    It 'Original live tabs retain pointer hover close and wheel input after Recent expansion (<Mode>)' -ForEach $cases {
        $script:app = $null; $launch = $null; $primary = $null
        $script:events = [Collections.Generic.List[object]]::new()
        $marker = 'RI-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
        $script:evidence = Join-Path $script:artifactRoot $marker
        New-Item -ItemType Directory -Path $script:evidence -Force | Out-Null
        # A fresh private package is deliberate: this suite never imports, deletes,
        # or restores a human's settings/session registry.
        Assert-WtPackageInactive -App $script:target
        $runtime = Join-Path $script:target.LocalStateDir 'IntelligentTerminal'
        foreach ($path in @($script:target.SettingsPath, $script:target.StatePath, $runtime)) {
            if (Test-Path -LiteralPath $path) { throw "Requires a pristine automation-only private package; existing data is protected: $path" }
        }
        $historyPath = Join-Path $script:evidence 'history.json'
        $controlPath = Join-Path $script:evidence 'history-control.json'
        $log = Join-Path $script:evidence 'acp.log'
        $historyCount = if ($StressCase) { 80 } else { 36 }
        $history = @(for ($i = 0; $i -lt $historyCount; $i++) {
            @{ sessionId = "$marker-history-$i"; title = "$marker-history-$('{0:D2}' -f $i)"
                cwd = $script:evidence; updatedAt = [DateTimeOffset]::UtcNow.AddMinutes(-$i - 1).ToString('o') }
        })
        @{ sessions = $history } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $historyPath -Encoding utf8
        $fixture = (Resolve-Path (Join-Path $PSScriptRoot '..\fixtures\Mock-AcpChatAgent.ps1')).Path
        $code = "& '$($fixture.Replace("'", "''"))' -LogPath '$($log.Replace("'", "''"))' " +
            "-HistoryPath '$($historyPath.Replace("'", "''"))' -HistoryControlPath '$($controlPath.Replace("'", "''"))'"
        $command = 'pwsh -NoProfile -EncodedCommand ' +
            [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($code))
        $profile = '{' + [guid]::NewGuid().ToString() + '}'
        $provider = 'custom:pwsh'
        $dpi = [ItE2E.ItWtWin32Input]::SetThreadDpiAwarenessContext([IntPtr]::new(-4))
        if ($dpi -eq [IntPtr]::Zero) { throw 'Physical DPI context is unavailable.' }
        try {
            $launch = Get-Date
            $script:app = Start-Terminal -Package $script:package -PassFre $true -State @{
                featureRolloutId = '{00000000-0000-0000-0000-000000000001}'
                sidebarRolloutVersion = 1; sidebarRolloutAssignment = 'Sidebar'
                sidebarLayoutMigrationCompleted = $true; sidebarIntroductionShown = $true
            } -Settings @{
                language = 'en-US'; tabLayout = 'vertical'; tabLayoutVerticalWidth = 220
                startupActions = ''; firstWindowPreference = 'defaultProfile'; windowingBehavior = 'useNew'
                defaultProfile = $profile; acpAgent = $provider; acpCustomCommand = $command
                acpCustomCommands = @($command)
                autoErrorDetectionEnabled = $false; autoFixEnabled = $false; 'warning.confirmOnClose' = 'never'
                profiles = @{ defaults = @{ shellIntegrationEnabled = $false; suppressApplicationTitle = $true
                    environment = @{ PATH = "$($script:target.InstallLocation);$env:PATH"
                        WTCLI_PATH = $script:target.WtcliPath; WT_WTCLI_PATH = $script:target.WtcliPath } }
                    list = @(@{ guid = $profile; name = "$marker-live-00"; tabTitle = "$marker-live-00"
                        commandline = 'cmd.exe /d /k "prompt $G"'; startingDirectory = $script:evidence }) }
            }
            $script:app | Add-Member RequireOwnedForeground $true -Force
            $area = [Windows.Forms.Screen]::PrimaryScreen.WorkingArea
            if (-not [ItE2E.ItWtWin32Input]::SetWindowPos([IntPtr][long]$script:app.Hwnd, [IntPtr]::Zero,
                    $area.Left + 10, $area.Top + 10, [Math]::Min(1100, $area.Width - 20), [Math]::Min(800, $area.Height - 20), 4)) {
                throw 'Cannot position the owned fixture window.'
            }
            $loaded = @($script:app.OwnedProcess.Modules | Where-Object ModuleName -eq 'TerminalApp.dll')
            $loaded | Should -HaveCount 1
            $loaded[0].FileName | Should -Be (Join-Path $script:target.InstallLocation 'TerminalApp.dll')
            (Get-FileHash -LiteralPath $loaded[0].FileName).Hash | Should -Be $env:ITE2E_EXPECTED_APP_SHA256
            $first = Get-ActivePane -App $script:app
            $script:window = $first.window_id
            $script:live = [Collections.Generic.List[object]]::new()
            $script:live.Add(@{ tab_id = $first.tab_id; session_id = $first.session_id
                title = "$marker-live-00"; pid = Get-RecycledShellPid $first.session_id })
            Open-AgentPane -App $script:app | Out-Null
            Wait-Until -TimeoutSec 30 -Condition { (Test-Path $log) -and (Get-Content $log -Raw).Contains('|list-complete|') } | Out-Null
            Stop-AgentPane -App $script:app | Out-Null
            $script:pipe = Get-WtaMasterPipe -App $script:app
            $native = if ($MixedCase) { New-RecycledNativeFixture } else { $null }
            $wta = @(Get-WtProcessesForApp -App $script:app -IncludePackageExecutables |
                Where-Object { $_.Path -and [IO.Path]::GetFileName($_.Path) -ieq 'wta.exe' })
            $wta.Count | Should -BeGreaterThan 0
            foreach ($process in $wta) { $process.Path | Should -Be $script:target.WtaPath }
            Set-TestSidebarScope -App $script:app -AgentsOnly $false -Recent $true
            Set-RecycledExpanded $false
            Move-RecycledTo Top
            $row = Wait-Until -TimeoutSec 8 -Condition { Get-RecycledRow $script:live[0].title }
            $height = $row.Current.BoundingRectangle.Height
            $viewport = (Get-RecycledElement ItemsList).Current.BoundingRectangle.Height
            $height | Should -BeGreaterThan 0
            $count = if ($StressCase) { 80 } else { [int][Math]::Ceiling(2 * $viewport / $height) }
            if ($count -lt 4 -or $count -gt 80) { throw "Unsuitable viewport for two-page fixture: $count rows." }
            for ($i = 1; $i -lt $count; $i++) {
                if ($i -eq 2) {
                    # Pin the sole new helper across this controlled tab creation.
                    # The owner-VT probe is unavailable in this ordinary-cmd
                    # fixture, which deliberately disables shell integration.
                    $beforeVictim = @(Wait-Until -TimeoutSec 30 -Because 'both existing tabs have their own prewarmed conversations' -Condition {
                        $panes = @(Get-AgentPaneSessions -App $script:app)
                        if ($panes.Count -eq 2) { $panes }
                    })
                }
                $title = "$marker-live-$('{0:D2}' -f $i)"
                $nativeTab = $MixedCase -and $i % 6 -in @(3, 5)
                $nativeSid = [guid]::NewGuid().ToString()
                $tabCommand = if ($nativeTab) { "`"$($native.Shim)`" --session-id $nativeSid" } else { 'cmd.exe /d /k "prompt $G"' }
                $tab = New-WtTab -App $script:app -Title $title -Cwd $script:evidence -Command $tabCommand
                $script:live.Add(@{ tab_id = $tab.tab_id; session_id = $tab.session_id; title = $title
                    pid = Get-RecycledShellPid $tab.session_id })
                $owner = $script:live[$script:live.Count - 1]
                if ($nativeTab) {
                    $record = Wait-Until -TimeoutSec 20 -Because 'the owned native CLI emits its canonical session-start hook' -Condition {
                        if (-not (Test-Path $native.Log)) { return $false }
                        $text = Get-Content $native.Log -Raw
                        $end = $text.LastIndexOf("`n")
                        if ($end -ge 0) {
                            $text.Substring(0, $end) -split "`n" | ForEach-Object { $_ | ConvertFrom-Json } |
                                Where-Object session_id -eq $nativeSid
                        }
                    }
                    @($record) | Should -HaveCount 1
                    $record.pane_session_id | Should -Be $tab.session_id
                    (Get-Process -Id $record.native_pid).Path | Should -Be $native.Shim
                    $owner.nativeSession = $nativeSid
                }
                if ($i -eq 2) {
                    $closeAgent = Wait-NewAgentPaneSession -App $script:app -ExcludePaneSessionId @($beforeVictim.PaneSessionId)
                    $afterVictim = @(Get-AgentPaneSessions -App $script:app)
                    $afterVictim | Should -HaveCount 3
                    foreach ($prior in $beforeVictim) {
                        $afterVictim.PaneSessionId | Should -Contain $prior.PaneSessionId
                    }
                    $closeAgent.AcpSessionId | Should -Match '^chat-fixture-'
                }
                if ($MixedCase -and $i % 6 -eq 1) {
                    Open-AgentPane -App $script:app | Out-Null
                    $owner.agentVisible = $true
                    Set-WtPaneFocus -App $script:app -SessionId $tab.session_id
                }
                if ($MixedCase -and $i % 6 -in @(4, 5)) {
                    $split = Split-WtPane -App $script:app -SessionId $tab.session_id -Direction right -Command 'cmd.exe /d /k "prompt $G"'
                    $owner.panes = @(@{ session_id = $owner.session_id; pid = $owner.pid },
                        @{ session_id = $split.session_id; pid = Get-RecycledShellPid $split.session_id })
                    Set-WtPaneFocus -App $script:app -SessionId $tab.session_id
                }
                if ($MixedCase -and $i -ge 7 -and (Get-RecycledScroll).Current.VerticalViewSize -le 50) {
                    $count = $i + 1
                    break
                }
            }
            (Get-RecycledScroll).Current.VerticallyScrollable | Should -BeTrue -Because 'live tabs overflow before history expands'
            @{ source = $env:ITE2E_SOURCE_COMMIT; fixtureSha256 = $script:fixtureHash; build = $script:receipt; package = $script:package
                installLocation = $script:target.InstallLocation; pid = $script:app.Pid; hwnd = $script:app.Hwnd
                mode = $Mode; cycles = $CycleCount; mixed = $MixedCase; sidebarWidth = 220; liveCount = $count; historyCount = $historyCount; rowHeight = $height; viewportHeight = $viewport
                closeTargetAcpSessionId = $closeAgent.AcpSessionId
                originalTabs = @($script:live); loadedApp = $loaded[0].FileName; wtaPaths = @($wta.Path)
            } | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath (Join-Path $script:evidence 'build-and-fixture.json')
            Move-RecycledTo Top
            Select-RecycledOriginal $script:live[0]
            Select-RecycledOriginal $script:live[1]
            if ($MixedCase) { Test-AgentPaneOpen -App $script:app | Should -BeTrue }
            for ($cycle = 1; $cycle -le $CycleCount; $cycle++) {
                Set-RecycledExpanded $true
                # Exercise the live/history boundary immediately. A full history
                # round trip must not be allowed to heal the expansion failure
                # before its hover/selection/upward-wheel oracle runs.
                $boundaryTab = $script:live[$script:live.Count - 1]
                Test-RecycledVisible (Get-RecycledRow $boundaryTab.title) |
                    Should -BeTrue -Because 'the original tail row remains beside the just-expanded heading'
                Select-RecycledOriginal $boundaryTab
                Add-RecycledEvidence expanded-boundary-selected
                Move-RecycledTo Top
                Select-RecycledOriginal $script:live[0]
                if ($MixedCase) {
                    Select-RecycledOriginal $script:live[3]
                    Select-RecycledOriginal $script:live[4]
                    Move-RecycledTo Top
                }
                Select-RecycledOriginal $script:live[1]
                $traversalOwner = Get-ActivePane -App $script:app
                Move-RecycledTo Bottom
                @(Get-RecycledRows | Where-Object {
                    (Test-RecycledVisible $_) -and @(Get-RecycledParts $_ | Where-Object {
                        $_.Current.AutomationId -eq 'HistoryProviderIcon'
                    }).Count -gt 0
                }).Count | Should -BeGreaterThan 0 -Because 'wheel must reach genuine history rows, including older installed-provider rows'
                (Get-ActivePane -App $script:app).session_id | Should -Be $traversalOwner.session_id
                Move-RecycledTo Top
                if ($cycle -eq 2) {
                    $fixturePids = @((Get-Content $log | Where-Object { $_ -match '^\d+\|list\|' } |
                        ForEach-Object { [int]($_ -split '\|')[0] }) | Sort-Object -Unique)
                    $fixturePids | Should -HaveCount 1
                    @{ mode = 'hold'; pid = $fixturePids[0] } | ConvertTo-Json | Set-Content -LiteralPath $controlPath
                    $history[0].title = "$marker-history-00-REFRESHED"
                    @{ sessions = $history } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $historyPath
                    Invoke-Wta -App $script:app -Arguments @('sessions', 'refresh', '--master', $script:pipe, '--json') | Out-Null
                    Wait-Until -TimeoutSec 10 -Condition { (Get-Content $log -Raw).Contains('|history-held|') } | Out-Null
                    $heldId = ((Get-Content $log | Where-Object { $_ -match '\|history-held\|' } | Select-Object -Last 1) -split '\|', 4)[3]
                    $heldId | Should -Not -BeNullOrEmpty
                    Select-RecycledOriginal $script:live[0]
                    $heldOwner = Get-ActivePane -App $script:app
                    $wheelStart = $script:events.Count
                    Invoke-RecycledWheel -120
                    Wait-Until -TimeoutSec 5 -Because 'the held-refresh down wheel moves more than endpoint tolerance before reversal' -Condition {
                        $info = (Get-RecycledScroll).Current
                        $range = (Get-RecycledElement ItemsList).Current.BoundingRectangle.Height * (100 / $info.VerticalViewSize - 1)
                        $info.VerticalScrollPercent * $range / 100 -gt 20
                    } | Out-Null
                    Invoke-RecycledWheel 120
                    Move-RecycledTo Top
                    $heldWheels = @($script:events | Select-Object -Skip $wheelStart | Where-Object action -eq physical-wheel)
                    $heldWheels.delta | Should -Contain -120
                    $heldWheels.delta | Should -Contain 120
                    @(Get-Content $log | Where-Object {
                        $_ -match '\|list-complete\|' -and ($_ -split '\|', 4)[3] -eq $heldId
                    }) | Should -HaveCount 0 -Because 'both physical wheel directions complete while this exact refresh response is still withheld'
                    (Get-ActivePane -App $script:app).session_id | Should -Be $heldOwner.session_id
                    $script:events.Add(@{ utc = [DateTimeOffset]::UtcNow.ToString('o')
                        action = 'held-refresh-wheel-oracle'; requestId = $heldId; deltas = @($heldWheels.delta) })
                    Add-RecycledEvidence history-held-bidirectional-input
                    @{ mode = 'release' } | ConvertTo-Json | Set-Content -LiteralPath $controlPath
                    Select-RecycledOriginal $script:live[1]
                    Wait-Until -TimeoutSec 20 -Because 'real background history refresh reaches the owned registry' -Condition {
                        $snapshot = Invoke-Wta -App $script:app -Arguments @('sessions', 'list', '--master', $script:pipe, '--json', '--include-status')
                        @($snapshot.sessions | Where-Object { $_.title -like "$marker-history-*" }) |
                            ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $script:evidence 'synthetic-refresh-snapshot.json')
                        @($snapshot.sessions | Where-Object { $_.session_id -eq $history[0].sessionId -and
                            $_.title -eq $history[0].title -and $_.provider_id -eq $provider }).Count -eq 1
                    } | Out-Null
                    Move-RecycledTo Header
                    for ($step = 0; $step -lt 12 -and -not (Test-RecycledVisible (Get-RecycledRow $history[0].title)); $step++) {
                        Invoke-RecycledWheel -120
                    }
                    Test-RecycledVisible (Get-RecycledRow $history[0].title) | Should -BeTrue -Because 'the refreshed exact history title must reach the rendered mixed viewport'
                    Add-RecycledEvidence background-refresh-rendered
                    Move-RecycledTo Top
                }
                Select-RecycledOriginal $script:live[0]
                Select-RecycledOriginal $script:live[1]
                Assert-RecycledOwners
                Set-RecycledExpanded $false
                Move-RecycledTo Bottom
                @(Get-RecycledRows | ForEach-Object { Get-RecycledParts $_ } |
                    Where-Object { -not $_.Current.IsOffscreen -and $_.Current.AutomationId -eq 'HistoryProviderIcon' }) |
                    Should -HaveCount 0 -Because 'collapsed history is a negative control, not a second live viewport'
                Move-RecycledTo Top
                Select-RecycledOriginal $script:live[0]
                Select-RecycledOriginal $script:live[1]
            }
            Set-RecycledExpanded $true
            Move-RecycledTo Top
            # Keep the first tab's deliberately bootstrapped ACP session alive;
            # dismiss an untouched, unselected original ordinary-shell tab.
            $victim = $script:live[2]
            $active = Get-ActivePane -App $script:app
            Assert-RecycledHover $victim -Close
            Wait-Until -TimeoutSec 8 -Because 'the physically closed original shell is absent, independent of renumbered tab indices' -Condition {
                $remaining = @(Get-WtTabs -App $script:app -WindowId $script:window)
                $remaining.Count -eq $script:live.Count - 1 -and
                    @($remaining | Where-Object title -ceq $victim.title).Count -eq 0
            } | Out-Null
            [void]$script:live.Remove($victim)
            (Get-ActivePane -App $script:app).session_id | Should -Be $active.session_id -Because 'closing an unselected original row cannot activate or close its recycled neighbor'
            Assert-RecycledOwners
            (Get-Content $log -Raw) | Should -Not -Match '\|(prompt|load|resume)\|'
            Move-RecycledTo Bottom
            Move-RecycledTo Top
            Select-RecycledOriginal $script:live[0]
            $closed = @(Get-Content $log | Where-Object { $_ -match '\|close\|' } |
                ForEach-Object { ($_ -split '\|', 4)[3] })
            $closed | Should -HaveCount 1 -Because 'only the deliberately dismissed original tab may close its own prewarmed ACP conversation'
            $closed[0] | Should -BeExactly $closeAgent.AcpSessionId
            $script:events.Add(@{ utc = [DateTimeOffset]::UtcNow.ToString('o')
                action = 'pre-cleanup-close-oracle'; closed = $closed; expected = $closeAgent.AcpSessionId })
            Add-RecycledEvidence completed
            Save-UiScreenshot -App $script:app -Path (Join-Path $script:evidence 'final-owned-window.png') -CaptureScreen | Out-Null
        } catch {
            $primary = $_
            if ($script:app -and $script:app.Hwnd) {
                try {
                    $rows = @(Get-RecycledRows | Where-Object { Test-RecycledVisible $_ })
                    @($rows | ForEach-Object {
                        $box = $_.Current.BoundingRectangle
                        $x = [int]($box.Left + 70); $y = [int]($box.Top + $box.Height / 2)
                        $peer = [Windows.Automation.AutomationElement]::FromPoint([Windows.Point]::new($x, $y))
                        @{ row = $_.Current.Name; bounds = $box.ToString(); point = "$x,$y"
                            hitName = $peer.Current.Name; hitClass = $peer.Current.ClassName
                            hitType = $peer.Current.ControlType.ProgrammaticName; hitPid = $peer.Current.ProcessId }
                    }) | ConvertTo-Json -Depth 6 | Set-Content (Join-Path $script:evidence 'failure-hit-testing.json')
                    $root = [Windows.Automation.AutomationElement]::FromHandle([IntPtr][long]$script:app.Hwnd)
                    @($root.FindAll([Windows.Automation.TreeScope]::Descendants,
                        [Windows.Automation.Condition]::TrueCondition) | Where-Object {
                            -not $_.Current.IsOffscreen -and $_.Current.BoundingRectangle.Width -gt 10 -and
                            $_.Current.BoundingRectangle.Height -gt 10 -and
                            $_.Current.ControlType -in @([Windows.Automation.ControlType]::Text,
                                [Windows.Automation.ControlType]::Button, [Windows.Automation.ControlType]::Document)
                        } | Select-Object -First 30 | ForEach-Object {
                            $element = $_
                            $box = $element.Current.BoundingRectangle
                            $x = [int]($box.Left + $box.Width / 2); $y = [int]($box.Top + $box.Height / 2)
                            foreach ($context in @(-1, -2, -4)) {
                                $old = [ItE2E.ItWtWin32Input]::SetThreadDpiAwarenessContext([IntPtr]::new($context))
                                try {
                                    $peer = [Windows.Automation.AutomationElement]::FromPoint([Windows.Point]::new($x, $y))
                                    @{ target = $element.Current.Name; id = $element.Current.AutomationId
                                        bounds = $box.ToString(); point = "$x,$y"; dpiContext = $context
                                        hitName = $peer.Current.Name; hitClass = $peer.Current.ClassName
                                        hitType = $peer.Current.ControlType.ProgrammaticName; hitPid = $peer.Current.ProcessId }
                                } finally { [void][ItE2E.ItWtWin32Input]::SetThreadDpiAwarenessContext($old) }
                            }
                        }) | ConvertTo-Json -Depth 6 | Set-Content (Join-Path $script:evidence 'failure-point-controls.json')
                    Save-UiScreenshot -App $script:app -Path (Join-Path $script:evidence 'failure-window.png') | Out-Null
                } catch { Write-Warning "Failure diagnostics unavailable: $_" }
            }
        }
        finally {
            $cleanup = [Collections.Generic.List[Exception]]::new()
            if ($primary) {
                try {
                    $primary.ToString() + "`n" + $primary.ScriptStackTrace |
                        Set-Content -LiteralPath (Join-Path $script:evidence 'failure.txt')
                } catch { $cleanup.Add($_.Exception) }
            }
            try { Stop-TestTerminal -App $script:app -Target $script:target -LaunchStarted $launch }
            catch { $cleanup.Add($_.Exception) }
            # Only run-created data in a proven initially-empty private package.
            if ($launch -and -not $cleanup.Count) {
                try {
                    Assert-WtPackageInactive -App $script:target
                    if (Test-Path -LiteralPath $runtime) {
                        Copy-Item -LiteralPath $runtime -Destination (Join-Path $script:evidence 'fixture-runtime') -Recurse
                        Remove-Item -LiteralPath $runtime -Recurse -Force
                    }
                } catch { $cleanup.Add($_.Exception) }
            }
            if ([ItE2E.ItWtWin32Input]::SetThreadDpiAwarenessContext($dpi) -eq [IntPtr]::Zero) {
                $cleanup.Add([Exception]::new('DPI context restoration failed.'))
            }
            if ($cleanup.Count) {
                if ($primary) { $cleanup.Insert(0, $primary.Exception) }
                throw [AggregateException]::new('Sidebar input or owned cleanup failed; retain evidence.', $cleanup.ToArray())
            }
        }
        if ($primary) { throw $primary }
    }
}
