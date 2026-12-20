# I4 GUI message test (written RED first). Owner decision 2026-11-18: keep the behaviour after a failure dialog (OK -> back to the start page, window stays open) and make the TEXT Japanese.
# The engine messages (English) are pinned by the I2-D lock tests and are NOT changed; the GUIs map the engine ErrorCode to a Japanese text and show the engine message unchanged for any other code.
#   AnotherOperationRunning                  -> Japanese "another setup/uninstall is running" text (keeps the lock reason in parentheses)
#   RecoveryCompletedOperationNotCompleted   -> Japanese "an interrupted operation was recovered, this operation was not started" text (keeps the outcome in parentheses)
#   any other code / empty                   -> the engine message unchanged (unknown messages are never hidden)
# Each GUI script must define Get-DenGoGuiErrorText (checked through the PowerShell AST, executed in isolation) and its failure dialog must use it with the plan/result ErrorCode.
# ASCII only: Japanese is matched by Unicode ranges.
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$script:pass = 0; $script:fail = 0
function Assert-I4([string]$Id, [bool]$Ok, [string]$Detail) { if ($Ok) { $script:pass++; Write-Output ("PASS {0}" -f $Id) } else { $script:fail++; Write-Output ("FAIL {0} :: {1}" -f $Id, $Detail) } }
$jp = [regex]::new('[' + [char]0x3040 + '-' + [char]0x30FF + [char]0x4E00 + '-' + [char]0x9FFF + ']')   # hiragana, katakana, CJK ideographs (built from code points: this file is ASCII only)
$guis = @(
    @{ Name = 'installer';   Path = (Join-Path $repo 'installer\gui\DenGoInstallerGui.ps1');   Var = '\$script:plan\.ErrorCode'; Verb = 'install';   RecoveryEn = 'An interrupted install was recovered (RolledBack); this operation was not started.' },
    @{ Name = 'uninstaller'; Path = (Join-Path $repo 'installer\gui\DenGoUninstallerGui.ps1'); Var = '\$result\.ErrorCode';      Verb = 'uninstall'; RecoveryEn = 'An interrupted uninstall was recovered (RolledBack); this operation was not started.' }
)
$lockEn = 'Another DenGo setup or uninstall operation is running (HeldByOther).'
foreach ($g in $guis) {
    $n = $g.Name
    $text = [System.IO.File]::ReadAllText($g.Path)
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$errors)
    Assert-I4 "$n-parses" (@($errors).Count -eq 0) "parse errors: $(@($errors).Count)"
    $fn = @($ast.FindAll({ param($a) $a -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -eq 'Get-DenGoGuiErrorText' }, $true))
    Assert-I4 "$n-defines-Get-DenGoGuiErrorText" ($fn.Count -eq 1) "function count = $($fn.Count)"
    if ($fn.Count -eq 1) {
        . ([scriptblock]::Create($fn[0].Extent.Text))
        $lock = [string](Get-DenGoGuiErrorText -ErrorCode 'AnotherOperationRunning' -ErrorMessage $lockEn)
        Assert-I4 "$n-lock-is-japanese" ($jp.IsMatch($lock)) "text=[$lock]"
        Assert-I4 "$n-lock-has-no-english-sentence" (-not ($lock -match 'Another DenGo|operation is running')) "text=[$lock]"
        Assert-I4 "$n-lock-keeps-reason" ($lock -match 'HeldByOther') "text=[$lock]"
        $rec = [string](Get-DenGoGuiErrorText -ErrorCode 'RecoveryCompletedOperationNotCompleted' -ErrorMessage $g.RecoveryEn)
        Assert-I4 "$n-recovery-is-japanese" ($jp.IsMatch($rec)) "text=[$rec]"
        Assert-I4 "$n-recovery-has-no-english-sentence" (-not ($rec -match 'interrupted|was recovered|this operation was not started')) "text=[$rec]"
        Assert-I4 "$n-recovery-keeps-outcome" ($rec -match 'RolledBack') "text=[$rec]"
        $other = [string](Get-DenGoGuiErrorText -ErrorCode 'SomethingElse' -ErrorMessage 'Raw engine message 123')
        Assert-I4 "$n-unknown-code-keeps-engine-message" ($other -eq 'Raw engine message 123') "text=[$other]"
        $empty = [string](Get-DenGoGuiErrorText -ErrorCode '' -ErrorMessage '')
        Assert-I4 "$n-empty-returns-empty-for-caller-default" ([string]::IsNullOrEmpty($empty)) "text=[$empty]"
        $lockUnknownReason = [string](Get-DenGoGuiErrorText -ErrorCode 'AnotherOperationRunning' -ErrorMessage 'unexpected wording')
        Assert-I4 "$n-lock-code-wins-over-message" ($jp.IsMatch($lockUnknownReason)) "text=[$lockUnknownReason]"
        # a target application started while the engine was running (the middle gate reports it in the result file)
        $blocked = [string](Get-DenGoGuiErrorText -ErrorCode 'BlockedByRunningProcesses' -ErrorMessage 'BlockedByRunningProcesses|RunningProducts=BVE Trainsim,PCSX2')
        Assert-I4 "$n-blocked-is-japanese" ($jp.IsMatch($blocked)) "text=[$blocked]"
        Assert-I4 "$n-blocked-has-no-engine-code" (-not ($blocked -match 'BlockedByRunningProcesses|RunningProducts|\|')) "text=[$blocked]"
        Assert-I4 "$n-blocked-names-the-products" (($blocked -match 'BVE Trainsim') -and ($blocked -match 'PCSX2')) "text=[$blocked]"
        $blockedNoList = [string](Get-DenGoGuiErrorText -ErrorCode 'BlockedByRunningProcesses' -ErrorMessage 'unexpected wording')
        Assert-I4 "$n-blocked-without-list-is-still-japanese" ($jp.IsMatch($blockedNoList) -and -not ($blockedNoList -match 'unexpected wording')) "text=[$blockedNoList]"
    }
    if ($n -eq 'uninstaller' -and $fn.Count -eq 1) {
        # the uninstall engine reports the running applications by executable name (gate A plain, gate B behind the error code); the list must still be shown, with product names
        $names = 'BveTs.exe, DenGoControllerConverter.exe, pcsx2-qt.exe, pcsx2.exe, rpcs3.exe'
        foreach ($shape in @(@('gateA', "Close target processes before uninstall: $names"), @('gateB', "BlockedByRunningProcesses: Close target processes before uninstall: $names (rolled back)"))) {
            $t = [string](Get-DenGoGuiErrorText -ErrorCode 'BlockedByRunningProcesses' -ErrorMessage $shape[1])
            $id = "$n-$($shape[0])"
            Assert-I4 "$id-lists-each-product-once" (([regex]::Matches($t, 'BVE Trainsim').Count -eq 1) -and ([regex]::Matches($t, 'PCSX2').Count -eq 1) -and ([regex]::Matches($t, 'RPCS3').Count -eq 1) -and ([regex]::Matches($t, 'DenGo Controller Converter').Count -eq 1)) "text=[$t]"
            Assert-I4 "$id-has-no-engine-text" (-not ($t -match '\.exe|Close target|before uninstall|BlockedByRunningProcesses|rolled back')) "text=[$t]"
        }
    }
    if ($n -eq 'installer') {
        # the first gate throws before any result file exists: the GUI only has the engine's stderr (same shape as powershell.exe writes it)
        $noResult = @($ast.FindAll({ param($a) $a -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -eq 'Get-DenGoGuiNoResultText' }, $true))
        Assert-I4 "$n-defines-Get-DenGoGuiNoResultText" ($noResult.Count -eq 1) "function count = $($noResult.Count)"
        if ($noResult.Count -eq 1 -and $fn.Count -eq 1) {
            . ([scriptblock]::Create($noResult[0].Extent.Text))
            $stderr = "BlockedByRunningProcesses|RunningProducts=BVE Trainsim`r`nAt C:\x\Invoke-DenGoInstaller.ps1:310 char:42`r`n+ throw (...)`r`n    + FullyQualifiedErrorId : BlockedByRunningProcesses|RunningProducts=BVE Trainsim`r`n"
            $text1 = [string](Get-DenGoGuiNoResultText -Detail $stderr -ExitCode '1')
            Assert-I4 "$n-noresult-blocked-is-japanese" ($jp.IsMatch($text1) -and $text1 -match 'BVE Trainsim') "text=[$text1]"
            Assert-I4 "$n-noresult-blocked-hides-the-stack" (-not ($text1 -match 'Invoke-DenGoInstaller|BlockedByRunningProcesses|FullyQualifiedErrorId')) "text=[$text1]"
            $text2 = [string](Get-DenGoGuiNoResultText -Detail 'Some other crash at line 1' -ExitCode '1')
            Assert-I4 "$n-noresult-other-keeps-detail-and-code" ($jp.IsMatch($text2) -and $text2 -match 'Some other crash at line 1' -and $text2 -match ' 1') "text=[$text2]"
        }
        Assert-I4 "$n-noresult-path-uses-the-function" ($text -match "Get-DenGoGuiNoResultText -Detail \`$detail") "the no-result dialog does not call the function"
    }
    # the failure dialog must use the mapping with the ErrorCode, and must not hand the raw ErrorMessage to the message box any more
    Assert-I4 "$n-dialog-uses-the-mapping" ($text -match ('Get-DenGoGuiErrorText[^\r\n]{0,200}' + $g.Var) -or $text -match ($g.Var + '[^\r\n]{0,200}Get-DenGoGuiErrorText')) "no call site that passes $($g.Var)"
    # behaviour kept: after the dialog the GUI goes back to its start page and stays open (owner decision (a))
    if ($n -eq 'installer') { Assert-I4 "$n-keeps-back-to-welcome-after-failure" ($text -match "MessageBox\]::Show\(\`$detail[^\r\n]{0,120}Set-RunFailure[^\r\n]{0,60}Set-Page 'welcome'") "failure path no longer ends in Set-Page 'welcome'" }
    else { Assert-I4 "$n-keeps-back-to-start-after-failure" ($text -match "Set-RunFailed 'EngineFailed'\s*\r?\n\s*Set-Page 'start'") "failure path no longer ends in Set-Page 'start'" }
}
# Result page with several copies of one product (found on the desk PC 2026-12-20: 8 BVE6 folders were all installed, the page said BVE6 had failed).
# The real Show-Results and its helper functions are executed with a stubbed table.
$igText = [System.IO.File]::ReadAllText($guis[0].Path)
$tk = $null; $er = $null
$igAst = [System.Management.Automation.Language.Parser]::ParseInput($igText, [ref]$tk, [ref]$er)
foreach ($name in 'Get-ApplyResult', 'Test-ApplyDeferred', 'Has-Detected', 'Test-Pcsx2Status', 'Has-UnsupportedCurrentPCSX2', 'Show-Results') {
    $f = @($igAst.FindAll({ param($a) $a -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $a.Name -eq $name }, $true))
    Assert-I4 "results-defines-$name" ($f.Count -eq 1) "function count = $($f.Count)"
    if ($f.Count -eq 1) { . ([scriptblock]::Create($f[0].Extent.Text)) }
}
$script:rows = @{}
function Add-Row([int]$Row, [string]$Kind, [string]$Software, [string]$State) { $script:rows[$Row] = "$Kind|$State" }
function Set-Page([string]$Name) { }
$table = [pscustomobject]@{ Controls = (New-Object System.Collections.ArrayList) }
$script:bveIntegrationSkipped = $false
function New-Found([string]$Platform, [string]$Mode) { return [pscustomobject]@{ Platform = $Platform; Mode = $Mode; State = 'Detected'; SupportStatus = '' } }
function New-Done([string]$Platform, [string]$Component, [string]$Action = 'Add') { return [pscustomobject]@{ Platform = $Platform; Component = $Component; Action = $Action; Succeeded = $true } }
function Get-Rows([object[]]$Detected, [object[]]$Results) {
    $script:plan = [pscustomobject]@{ Detected = $Detected; ApplyResults = $Results }
    $script:rows = @{}
    Show-Results
    return $script:rows
}
# rows: 3 = BVE5, 4 = BVE6, 6 = RPCS3
$many = Get-Rows @((New-Found 'BVE' 'BVE5'), (New-Found 'BVE' 'BVE5'), (New-Found 'BVE' 'BVE6'), (New-Found 'BVE' 'BVE6'), (New-Found 'BVE' 'BVE6'), (New-Found 'RPCS3' 'ExecutableRelativeConfig'), (New-Found 'RPCS3' 'ExecutableRelativeConfig')) @((New-Done 'Core' 'Application'), (New-Done 'BVE5' 'Caller'), (New-Done 'BVE5' 'Caller' 'Unchanged'), (New-Done 'BVE6' 'Caller'), (New-Done 'BVE6' 'Caller'), (New-Done 'BVE6' 'Caller' 'Unchanged'), (New-Done 'RPCS3' 'InputProfile'), (New-Done 'RPCS3' 'InputProfile'))
Assert-I4 'results-several-bve5-is-ok' ([string]$many[3] -like 'ok|*') "row=[$($many[3])]"
Assert-I4 'results-several-bve6-is-ok' ([string]$many[4] -like 'ok|*') "row=[$($many[4])]"
Assert-I4 'results-several-rpcs3-is-ok' ([string]$many[6] -like 'ok|*') "row=[$($many[6])]"
$kept = Get-Rows @((New-Found 'RPCS3' 'ExecutableRelativeConfig'), (New-Found 'RPCS3' 'ExecutableRelativeConfig')) @((New-Done 'Core' 'Application'), (New-Done 'RPCS3' 'InputProfile' 'PreserveUserModified'), (New-Done 'RPCS3' 'InputProfile' 'PreserveUserModified'))
Assert-I4 'results-several-preserved-rpcs3-is-warn' ([string]$kept[6] -like 'warn|*') "row=[$($kept[6])]"
$mixed = Get-Rows @((New-Found 'RPCS3' 'ExecutableRelativeConfig'), (New-Found 'RPCS3' 'ExecutableRelativeConfig')) @((New-Done 'Core' 'Application'), (New-Done 'RPCS3' 'InputProfile'), (New-Done 'RPCS3' 'InputProfile' 'PreserveUserModified'))
Assert-I4 'results-mixed-rpcs3-is-warn' ([string]$mixed[6] -like 'warn|*') "row=[$($mixed[6])]"
$none = Get-Rows @((New-Found 'BVE' 'BVE6'), (New-Found 'RPCS3' 'ExecutableRelativeConfig')) @((New-Done 'Core' 'Application'))
Assert-I4 'results-detected-but-nothing-applied-is-fail' (([string]$none[4] -like 'fail|*') -and ([string]$none[6] -like 'fail|*')) "bve6=[$($none[4])] rpcs3=[$($none[6])]"
Assert-I4 'results-not-detected-is-none' ([string]$none[3] -like 'none|*') "row=[$($none[3])]"

# Install plan: every initialized RPCS3 gets the input profile (owner decision 2026-12-21; before, two or more meant nothing was added). The real plan statement of the engine is executed.
$engineText = [System.IO.File]::ReadAllText((Join-Path $repo 'installer\scripts\Invoke-DenGoInstaller.ps1'))
$engineAst = [System.Management.Automation.Language.Parser]::ParseInput($engineText, [ref]$tk, [ref]$er)
$stmt = @($engineAst.EndBlock.Statements | Where-Object { $_.Extent.Text -match "New-PlanItem 'RPCS3'" })
Assert-I4 'plan-rpcs3-statement-found' ($stmt.Count -eq 1) "statements = $($stmt.Count)"
function New-PlanItem([string]$Platform, [string]$Component, [string]$Source, [string]$Destination, [bool]$CreateParent, [bool]$PreserveModified) { return [pscustomobject]@{ Platform = $Platform; Destination = $Destination } }
if ($stmt.Count -eq 1) {
    foreach ($case in @(@(0), @(1), @(2))) {
        $count = $case[0]
        $rpcs3 = @(); for ($i = 0; $i -lt $count; $i++) { $rpcs3 += [pscustomobject]@{ ProfileDirectory = "C:\x\rpcs3-$i\config\input_configs\global" } }
        $sources = @{ RPCS3Profile = 'C:\x\src.yml' }
        $plan = New-Object System.Collections.ArrayList
        . ([scriptblock]::Create($stmt[0].Extent.Text))
        $dests = @($plan | ForEach-Object { $_.Destination } | Select-Object -Unique)
        Assert-I4 "plan-rpcs3-$count-found-gives-$count-items" (($plan.Count -eq $count) -and ($dests.Count -eq $count)) "items=$($plan.Count) distinct=$($dests.Count)"
    }
}
Write-Output ("I4-GuiMessages: PASS={0} FAIL={1}" -f $script:pass, $script:fail)
if ($script:fail -gt 0) { exit 1 } else { exit 0 }
