# ui-tests.ps1 - Interactive WinUI 3 GUI test suite for Getly using `winapp ui`
param(
    [Parameter(Mandatory)][ValidateSet('sandbox', 'local')][string]$Target,
    [int]$AppPid = 0,
    [ValidateSet('sandbox', 'local')][string]$AppScope,
    [ValidateNotNullOrEmpty()][string]$WorkflowId = [guid]::NewGuid().ToString('N'),
    [string]$ArtifactDirectory = ("C:\Users\carlo\.gemini\antigravity\brain\929c28ee-2ee6-4f4d-af3d-99de91d390a9\scratch\ui-test-artifacts\" + [guid]::NewGuid().ToString('N')),
    [string]$ResultsPath = "C:\Users\carlo\.gemini\antigravity\brain\929c28ee-2ee6-4f4d-af3d-99de91d390a9\scratch\test-results.json"
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$ScopeArgs = @(if ($Target -eq 'sandbox') { '--on'; 'sandbox' })
$previousWorkflowId = $env:WINAPP_UI_WORKFLOW_ID
$env:WINAPP_UI_WORKFLOW_ID = $WorkflowId
$results = [Collections.Generic.List[object]]::new()
$screenshots = [Collections.Generic.List[string]]::new()
$uiStarted = $false
$launchedByScript = $false
$hwnd = ''

function Invoke-WinAppChecked {
    param([string[]]$Arguments)
    $global:LASTEXITCODE = $null
    $output = @(& winapp @Arguments)
    $code = $global:LASTEXITCODE
    if ($null -eq $code -or $code -ne 0) {
        throw "winapp $($Arguments -join ' ') failed (exit $code). $($output -join "`n")"
    }
    $output
}

function Invoke-Ui {
    param([string[]]$Arguments, [string]$Window)
    $selector = if ($Window) { @('-w', $Window) } elseif ($AppPid -gt 0) { @('-a', "$AppPid") } else { @() }
    Invoke-WinAppChecked (@('ui') + $Arguments + $ScopeArgs + $selector)
}

function Test-UI {
    param([string]$Name, [scriptblock]$Script)
    try {
        & $Script | Out-Null
        $results.Add([ordered]@{ name = $Name; status = 'PASS' })
    } catch {
        $results.Add([ordered]@{ name = $Name; status = 'FAIL'; detail = "$_" })
    }
}

function Save-Screenshot {
    param([string]$Name, [switch]$CaptureScreen)
    $path = Join-Path $ArtifactDirectory $Name
    if (Test-Path -LiteralPath $path) { throw "Choose a new evidence path: $path" }
    $args = @('screenshot', '--output', $path)
    if ($CaptureScreen) { $args += '--capture-screen' }
    Invoke-Ui $args -Window $hwnd | Out-Null
    if (-not (Test-Path -LiteralPath $path -PathType Leaf) -or (Get-Item -LiteralPath $path).Length -eq 0) {
        throw "Screenshot was not delivered to the host: $path"
    }
    $screenshots.Add($path)
}

try {
    $ArtifactDirectory = [IO.Path]::GetFullPath($ArtifactDirectory)
    $ResultsPath = [IO.Path]::GetFullPath($ResultsPath)
    New-Item -ItemType Directory -Force -Path $ArtifactDirectory | Out-Null
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $ResultsPath) | Out-Null

    if ($AppPid -lt 0) { throw 'AppPid must be positive, or zero to launch.' }
    if ($AppPid -gt 0) {
        if ($AppScope -ne $Target) {
            throw 'Reusing a PID requires matching -AppScope and -Target from the same live target.'
        }
    } else {
        $launch = ((Invoke-WinAppChecked (@('run', 'src\Getly.UI', '--no-build', '--devtools', 'off') + $ScopeArgs + @('--detach', '--json', '--', '--allow-multi-instance'))) -join "`n") |
            ConvertFrom-Json
        if ($launch.Error) {
            throw "App launch failed: $($launch.Error)"
        }
        $launchedByScript = $true
        if ($launch.ProcessId -and [int]$launch.ProcessId -gt 0) {
            $AppPid = [int]$launch.ProcessId
            if ($Target -eq 'sandbox' -and
                ($launch.ProcessScope -ne 'sandbox' -or $launch.UiTargetArgs -ne "--on sandbox -a $AppPid")) {
                throw 'Launch response is missing the expected Sandbox ProcessScope / UiTargetArgs pair.'
            }
            if ($Target -eq 'local' -and $launch.ProcessScope -and $launch.ProcessScope -ne 'local') {
                throw 'Launch response belongs to a different target.'
            }
        } elseif ($Target -eq 'sandbox') {
            # Unpackaged guest launch omits ProcessId; discover Getly window via target-wide list-windows
            $AppPid = 0
        } else {
            throw 'No app ProcessId returned for local launch.'
        }
    }

    $uiStarted = $true

    # Wait briefly for main window and IPC startup
    $main = $null
    for ($i = 0; $i -lt 30; $i++) {
        try {
            $rawWinJson = (Invoke-Ui @('list-windows', '--json')) -join "`n"
            $parsedWins = $rawWinJson | ConvertFrom-Json
            $winList = if ($parsedWins -is [System.Array]) {
                $parsedWins
            } elseif ($parsedWins.PSObject.Properties.Name -contains 'windows') {
                @($parsedWins.windows)
            } else {
                @($parsedWins)
            }
            $main = $winList |
                Where-Object {
                    $_.hwnd -and ([string]$_.hwnd -match '^\d+$|^0x[0-9a-fA-F]+$') -and ([string]$_.hwnd -ne '0') -and
                    ($_.title -ne 'PopupHost') -and
                    (($AppPid -gt 0 -and ($_.title -like '*Getly*' -or $_.title -eq '')) -or ($_.title -like '*Getly*'))
                } |
                Sort-Object { if ($_.title -like '*Getly Download Manager*') { 0 } else { 1 } }, { -([int64]($_.width * $_.height)) } |
                Select-Object -First 1
            if ($main) {
                if ($AppPid -le 0) {
                    if ($main.processId) { $AppPid = [int]$main.processId }
                    elseif ($main.pid) { $AppPid = [int]$main.pid }
                }
                break
            }
        } catch {}
        Start-Sleep -Milliseconds 500
    }
    if (-not $main) { throw 'No main app window found after launch.' }
    $hwnd = [string]$main.hwnd

    Test-UI 'Downloads list ready and initial screenshot delivered' {
        Invoke-Ui @('wait-for', 'LstDownloads', '-t', '10000') -Window $hwnd
        Start-Sleep -Milliseconds 800
        Save-Screenshot '01-downloads-initial.png'
    }

    Test-UI 'Interactive controls expose AutomationIds' {
        $inspection = ((Invoke-Ui @('inspect', '--interactive', '--json') -Window $hwnd) -join "`n") | ConvertFrom-Json
        function Get-Elements($nodes) {
            foreach ($node in $nodes) {
                if ($null -ne $node) { $node; Get-Elements $node.children }
            }
        }
        $allElements = @(Get-Elements @($inspection.windows | ForEach-Object { $_.elements }))
        if (-not $allElements.Count) { throw 'Inspection returned no elements.' }
        $ids = @($allElements | Where-Object { $_.automationId } | ForEach-Object { $_.automationId })
        foreach ($required in @('BtnAddDownload', 'TxtSearchDownloads', 'BtnSortSize', 'BtnSortDate')) {
            if ($ids -notcontains $required) {
                throw "Missing expected AutomationId '$required' in interactive tree."
            }
        }
        Invoke-Ui @('wait-for', 'LstDownloads', '-t', '2000') -Window $hwnd
    }

    Test-UI 'Sort downloads by Dimensioni, Nome, and Data' {
        Invoke-Ui @('invoke', 'BtnSortSize') -Window $hwnd
        Start-Sleep -Milliseconds 400
        Save-Screenshot '02-sorted-size.png'
        Invoke-Ui @('invoke', 'BtnSortName') -Window $hwnd
        Start-Sleep -Milliseconds 300
        Invoke-Ui @('invoke', 'BtnSortDate') -Window $hwnd
        Start-Sleep -Milliseconds 300
    }

    Test-UI 'Search box filters download list and clears cleanly' {
        $searchEditJson = ((Invoke-Ui @('search', '--root', 'TxtSearchDownloads', '--type', 'Edit', '--json') -Window $hwnd) -join "`n") | ConvertFrom-Json
        $editSelector = if ($searchEditJson -is [System.Array]) { $searchEditJson[0].selector } elseif ($searchEditJson.results) { $searchEditJson.results[0].selector } else { 'TextBox' }
        if (-not $editSelector) { $editSelector = 'TextBox' }
        Invoke-Ui @('set-value', $editSelector, 'zip') -Window $hwnd
        Start-Sleep -Milliseconds 500
        Save-Screenshot '03-search-filter.png'
        Invoke-Ui @('set-value', $editSelector, ' ') -Window $hwnd
        Start-Sleep -Milliseconds 400
    }

    Test-UI 'Navigate to Network Interfaces view' {
        Invoke-Ui @('invoke', 'NavNetwork') -Window $hwnd
        Start-Sleep -Milliseconds 500
        Save-Screenshot '04-network-view.png'
    }

    Test-UI 'Navigate to Settings view, switch Accent Palette live, and return to Downloads' {
        try {
            Invoke-Ui @('invoke', 'SettingsItem') -Window $hwnd
            Invoke-Ui @('wait-for', 'BtnApplySettings', '-t', '4000') -Window $hwnd
            Invoke-Ui @('wait-for', 'CmbLanguage', '-t', '2000') -Window $hwnd
            Start-Sleep -Milliseconds 400
            Save-Screenshot '05-settings-view.png'
            Invoke-Ui @('scroll', 'SettingsView', '--direction', 'down') -Window $hwnd
            Invoke-Ui @('scroll', 'SettingsView', '--direction', 'down') -Window $hwnd
            Invoke-Ui @('scroll', 'SettingsView', '--direction', 'down') -Window $hwnd
            Invoke-Ui @('scroll', 'SettingsView', '--direction', 'down') -Window $hwnd
            Invoke-Ui @('invoke', 'BtnAccentIndigo') -Window $hwnd
            Start-Sleep -Milliseconds 400
            Save-Screenshot '05b-settings-accent-indigo.png'
            Invoke-Ui @('invoke', 'BtnAccentOcean') -Window $hwnd
            Start-Sleep -Milliseconds 400
            Save-Screenshot '05c-settings-accent-ocean.png'
        } finally {
            try { Invoke-Ui @('invoke', 'BtnAccentOcean') -Window $hwnd | Out-Null } catch {}
            Invoke-Ui @('invoke', 'NavAll') -Window $hwnd | Out-Null
            Invoke-Ui @('wait-for', 'LstDownloads', '-t', '4000') -Window $hwnd | Out-Null
        }
    }

    Test-UI 'Open and cancel Nuovo Download dialog' {
        Invoke-Ui @('invoke', 'BtnAddDownload') -Window $hwnd
        Invoke-Ui @('wait-for', 'Annulla', '-t', '4000') -Window $hwnd
        Start-Sleep -Milliseconds 300
        Save-Screenshot '06-add-dialog.png'
        Invoke-Ui @('invoke', 'Annulla') -Window $hwnd
        Invoke-Ui @('wait-for', 'Annulla', '--gone', '-t', '3000') -Window $hwnd
    }
} catch {
    $results.Add([ordered]@{ name = 'Target setup / test execution'; status = 'FAIL'; detail = "$_" })
} finally {
    try {
        if ($uiStarted) { Invoke-WinAppChecked (@('ui', 'yield') + $ScopeArgs) | Out-Null }
    } catch {
        $results.Add([ordered]@{ name = 'Release UI workflow'; status = 'FAIL'; detail = "$_" })
    } finally {
        $env:WINAPP_UI_WORKFLOW_ID = $previousWorkflowId
    }

    if ($launchedByScript -and $AppPid -gt 0 -and $Target -eq 'local') {
        try {
            Stop-Process -Id $AppPid -Force -ErrorAction SilentlyContinue
        } catch {}
    }
}

$failed = @($results | Where-Object { $_.status -eq 'FAIL' }).Count
$report = [ordered]@{
    target = $Target; appPid = $AppPid; workflowId = $WorkflowId
    passed = $results.Count - $failed; failed = $failed
    results = @($results.ToArray()); screenshots = @($screenshots.ToArray())
}
$report | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $ResultsPath -Encoding utf8
Write-Host "Passed: $($report.passed) | Failed: $failed | Results: $ResultsPath"
if ($failed) { exit 1 }
exit 0
