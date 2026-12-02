#Requires -Modules @{ ModuleName='Pester'; ModuleVersion='5.0.0' }
param([switch]$Stress)

# No model prompts. Reuse the ACP history fixture and the canonical ItE2E
# pointer path; UIA patterns are observation only, never selection/scroll fallbacks.
# Default: live tabs already occupy about two viewports BEFORE Recent expands.
# -Stress adds (does not replace this with) the supplemental 80-live/80-history case.
BeforeDiscovery {
    $cases = @(@{ Mode = 'two viewports'; StressCase = $false })
    if ($Stress) { $cases += @{ Mode = 'supplemental 80 plus 80'; StressCase = $true } }
}

Describe 'Feature: Sidebar recycled input' -Tag @('Feature', 'SidebarRecycledInput') {
    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot '..\ItE2E\ItE2E.psd1') -Force
        . (Join-Path $PSScriptRoot 'helpers\SidebarExpansionEvents.ps1')
        . (Join-Path $PSScriptRoot 'helpers\TestTerminalCleanup.ps1')
        Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, WindowsBase, System.Windows.Forms
        & (Get-Module ItE2E) { Initialize-WtWin32Input }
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
        function Get-RecycledRow([string]$Title) {
            $matches = @(Get-RecycledRows | Where-Object {
                @(Get-RecycledParts $_ | Where-Object {
                    $_.Current.Name -ceq $Title -and
                    $_.Current.ControlType -eq [Windows.Automation.ControlType]::Text
                }).Count -eq 1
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
        function Invoke-RecycledClick($Peer) {
            if (-not (Test-RecycledVisible $Peer)) { throw 'Refusing clipped/offscreen pointer target.' }
            $box = $Peer.Current.BoundingRectangle
            $x = [int]($box.Left + $box.Width / 2); $y = [int]($box.Top + $box.Height / 2)
            if (-not (Set-WtWindowForeground -App $script:app)) { throw 'Cannot acquire owned foreground.' }
            & (Get-Module ItE2E) { param($App, $Peer, $X, $Y)
                Get-ItOwnedPointerPeer -App $App -X $X -Y $Y -ExpectedPeer $Peer | Out-Null
            } $script:app $Peer $x $y
            $result = Invoke-WinAppUi -App $script:app -UiArgs @('click', '--at', "$x,$y")
            if ($result.ExitCode -ne 0) { throw "Canonical physical click failed: $($result.StdErr)" }
        }
        function Invoke-RecycledWheel([int]$Delta) {
            $list = Get-RecycledElement ItemsList
            $box = $list.Current.BoundingRectangle
            $x = [int]($box.Left + $box.Width / 2); $y = [int]($box.Top + $box.Height / 2)
            if (-not (Set-WtWindowForeground -App $script:app)) { throw 'Cannot acquire owned foreground.' }
            & (Get-Module ItE2E) { param($App, $Peer, $X, $Y)
                Get-ItOwnedPointerPeer -App $App -X $X -Y $Y -ExpectedPeer $Peer | Out-Null
            } $script:app $list $x $y
            $before = (Get-RecycledScroll).Current.VerticalScrollPercent
            Invoke-WtWindowWheel -App $script:app -ScreenX $x -ScreenY $y -Delta $Delta -Count 3 | Out-Null
            Wait-Until -TimeoutSec 5 -Because 'physical wheel moves the shared viewport in the requested direction' -Condition {
                $after = (Get-RecycledScroll).Current.VerticalScrollPercent
                if ($Delta -lt 0) { $after -gt $before } else { $after -lt $before }
            } | Out-Null
        }
        function Move-RecycledTo([ValidateSet('Top', 'Bottom', 'Header')][string]$Place) {
            for ($step = 0; $step -lt 140; $step++) {
                $percent = (Get-RecycledScroll).Current.VerticalScrollPercent
                if (($Place -eq 'Top' -and $percent -le 0) -or
                    ($Place -eq 'Bottom' -and $percent -ge 100) -or
                    ($Place -eq 'Header' -and (Test-RecycledVisible (Get-RecycledElement HistoryHeaderButton)))) {
                    Add-RecycledEvidence "wheel-reached-$Place"
                    return
                }
                if ($Place -ne 'Top' -and $percent -ge 100) { throw 'Reached bottom without realizing the history heading.' }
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
            $actual = @(Get-WtTabs -App $script:app -WindowId $script:window)
            @($actual.tab_id | Sort-Object) | Should -Be @($script:live.tab_id | Sort-Object)
            foreach ($tab in $script:live) {
                $panes = @(Get-WtPanes -App $script:app -WindowId $script:window -TabId $tab.tab_id |
                    Where-Object { -not $_.is_agent_pane })
                $panes | Should -HaveCount 1
                $panes[0].session_id | Should -Be $tab.session_id
                (Get-WtPaneStatus -App $script:app -SessionId $tab.session_id).pid | Should -Be $tab.pid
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
            if (-not (Test-RecycledVisible $row)) { throw "Original tab is not fully visible: $($Tab.title)" }
            $box = $row.Current.BoundingRectangle
            # Use title-side padding, never the active row's already-visible close X.
            $x = [int]($box.Left + 70); $y = [int]($box.Top + $box.Height / 2)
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
            }.GetNewClosure()
            & (Get-Module ItE2E) { param($App, $Peer, $X, $Y, $Action)
                Invoke-ItOwnedPointer -App $App -FromX $X -FromY $Y -ToX $X -ToY $Y `
                    -ExpectedPeer $Peer -HoverMs 350 -DuringHover $Action
            } $script:app $row $x $y $during
        }
        function Select-RecycledOriginal($Tab) {
            $before = Get-ActivePane -App $script:app
            $before.session_id | Should -Not -Be $Tab.session_id -Because 'selection must actually switch an original live tab'
            Assert-RecycledHover $Tab
            (Get-ActivePane -App $script:app).session_id | Should -Be $before.session_id -Because 'hover never activates'
            $row = Get-RecycledRow $Tab.title
            $title = @(Get-RecycledParts $row | Where-Object {
                $_.Current.Name -ceq $Tab.title -and $_.Current.ControlType -eq [Windows.Automation.ControlType]::Text
            })
            $title | Should -HaveCount 1
            Invoke-RecycledClick $title[0]
            Wait-Until -TimeoutSec 8 -Because 'real pointer selection activates the exact original shell/tab/window' -Condition {
                $active = Get-ActivePane -App $script:app
                $active.session_id -eq $Tab.session_id -and $active.tab_id -eq $Tab.tab_id -and $active.window_id -eq $script:window
            } | Out-Null
            (Get-RecycledRow $Tab.title).GetCurrentPattern(
                [Windows.Automation.SelectionItemPattern]::Pattern).Current.IsSelected | Should -BeTrue
            Add-RecycledEvidence "selected-original-$($Tab.title)"
        }
    }

    It 'Original live tabs retain pointer hover close and wheel input after Recent expansion (<Mode>)' -ForEach $cases {
        $script:app = $null; $launch = $null; $primary = $null
        $script:events = [Collections.Generic.List[object]]::new()
        $marker = 'RecycledInput-' + [guid]::NewGuid().ToString('N')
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
        $command = '"' + (Get-Command pwsh -ErrorAction Stop).Source + '" -NoProfile -EncodedCommand ' +
            [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($code))
        $profile = '{' + [guid]::NewGuid().ToString() + '}'
        $provider = 'custom:sidebar-recycled-input'
        $dpi = [ItE2E.ItWtWin32Input]::SetThreadDpiAwarenessContext([IntPtr]::new(-4))
        if ($dpi -eq [IntPtr]::Zero) { throw 'Physical DPI context is unavailable.' }
        try {
            $launch = Get-Date
            $script:app = Start-Terminal -Package $script:package -PassFre $true -State @{
                featureRolloutId = '{00000000-0000-0000-0000-000000000001}'
                sidebarRolloutVersion = 1; sidebarRolloutAssignment = 'Sidebar'
                sidebarLayoutMigrationCompleted = $true; sidebarIntroductionShown = $true
            } -Settings @{
                language = 'en-US'; tabLayout = 'vertical'; tabLayoutVerticalWidth = 320
                startupActions = ''; firstWindowPreference = 'defaultProfile'; windowingBehavior = 'useNew'
                defaultProfile = $profile; acpAgent = $provider; acpCustomCommand = $command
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
                $title = "$marker-live-$('{0:D2}' -f $i)"
                $tab = New-WtTab -App $script:app -Title $title -Cwd $script:evidence -Command 'cmd.exe /d /k "prompt $G"'
                $script:live.Add(@{ tab_id = $tab.tab_id; session_id = $tab.session_id; title = $title
                    pid = Get-RecycledShellPid $tab.session_id })
            }
            (Get-RecycledScroll).Current.VerticallyScrollable | Should -BeTrue -Because 'live tabs overflow before history expands'
            @{ source = $env:ITE2E_SOURCE_COMMIT; build = $script:receipt; package = $script:package
                installLocation = $script:target.InstallLocation; pid = $script:app.Pid; hwnd = $script:app.Hwnd
                mode = $Mode; liveCount = $count; historyCount = $historyCount; rowHeight = $height; viewportHeight = $viewport
                originalTabs = @($script:live); loadedApp = $loaded[0].FileName; wtaPaths = @($wta.Path)
            } | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath (Join-Path $script:evidence 'build-and-fixture.json')
            Move-RecycledTo Top
            Select-RecycledOriginal $script:live[0]
            Select-RecycledOriginal $script:live[1]
            for ($cycle = 1; $cycle -le 4; $cycle++) {
                Set-RecycledExpanded $true
                Move-RecycledTo Bottom
                @(Get-RecycledRows | Where-Object {
                    (Test-RecycledVisible $_) -and @(Get-RecycledParts $_ | Where-Object {
                        $_.Current.Name -like "$marker-history-*"
                    }).Count -gt 0
                }).Count | Should -BeGreaterThan 0 -Because 'wheel must reach genuine history rows'
                (Get-ActivePane -App $script:app).session_id | Should -Be $script:live[1].session_id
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
                    Select-RecycledOriginal $script:live[0]
                    @{ mode = 'release' } | ConvertTo-Json | Set-Content -LiteralPath $controlPath
                    Select-RecycledOriginal $script:live[1]
                    Wait-Until -TimeoutSec 20 -Because 'real background history refresh reaches the owned registry' -Condition {
                        $snapshot = Invoke-Wta -App $script:app -Arguments @('sessions', 'list', '--master', $script:pipe, '--json')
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
            $victim = $script:live[0]
            $active = Get-ActivePane -App $script:app
            Assert-RecycledHover $victim -Close
            Wait-Until -TimeoutSec 8 -Condition {
                @(Get-WtTabs -App $script:app -WindowId $script:window | Where-Object tab_id -eq $victim.tab_id).Count -eq 0
            } | Out-Null
            [void]$script:live.Remove($victim)
            (Get-ActivePane -App $script:app).session_id | Should -Be $active.session_id -Because 'closing an unselected original row cannot activate or close its recycled neighbor'
            Assert-RecycledOwners
            (Get-Content $log -Raw) | Should -Not -Match '\|(prompt|load|resume|close)\|'
            Move-RecycledTo Bottom
            Move-RecycledTo Top
            Select-RecycledOriginal $script:live[1]
            Add-RecycledEvidence completed
            Save-UiScreenshot -App $script:app -Path (Join-Path $script:evidence 'final-owned-window.png') -CaptureScreen | Out-Null
        } catch { $primary = $_ }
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
