param(
    [switch]$DryRun,
    [switch]$Apply,
    [string]$TestRoot = '',
    [switch]$RealSystem,
    [string]$ConfirmRealApply = '',
    [switch]$AdditionalSearch,
    [switch]$SkipBveIntegration,
    [switch]$ReplaceModifiedPCSX2Profile,
    [switch]$ReplaceModifiedRPCS3Profile,
    [string]$OutputRoot = '',
    [string]$BackupRootOverride = '',
    [switch]$CreateDesktopShortcut,
    [string]$ShortcutPathOverride = ''
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
. (Join-Path $PSScriptRoot 'DenGoInstallerTransaction.ps1')
. (Join-Path $PSScriptRoot 'DenGoInstallerProductApply.ps1')
. (Join-Path $PSScriptRoot 'DenGoUninstallerProductApply.ps1')   # functions only: Resolve-DenGoOriginBackup judges the Origin of an earlier PCSX2 record when the plan is made

if ($DryRun -and $Apply) {
    throw 'Specify either -DryRun or -Apply, not both.'
}
if (-not $DryRun -and -not $Apply) {
    throw 'Specify -DryRun or -Apply.'
}
if ($RealSystem -and -not $Apply) {
    throw '-RealSystem requires -Apply.'
}
if ($Apply -and $RealSystem) {
    if (-not [string]::Equals($ConfirmRealApply,'INSTALL',[System.StringComparison]::Ordinal)) { throw 'Real-system Apply requires -ConfirmRealApply INSTALL.' }
    if (-not [string]::IsNullOrWhiteSpace($TestRoot)) { throw 'Do not specify -TestRoot with -RealSystem.' }
} elseif ($Apply) {
    if ([string]::IsNullOrWhiteSpace($TestRoot)) { throw 'Sandbox Apply requires -TestRoot.' }
    $TestRoot = [System.IO.Path]::GetFullPath($TestRoot)
    $tempRoot = [System.IO.Path]::GetFullPath($env:TEMP).TrimEnd([char[]]@('\','/')) + [System.IO.Path]::DirectorySeparatorChar
    if (-not $TestRoot.StartsWith($tempRoot,[System.StringComparison]::OrdinalIgnoreCase)) { throw 'Sandbox TestRoot must be under the current TEMP directory.' }
}


$scriptRoot = [System.IO.Path]::GetDirectoryName($MyInvocation.MyCommand.Path)
$installerRoot = [System.IO.Path]::GetFullPath((Join-Path $scriptRoot '..'))
$repo = [System.IO.Path]::GetFullPath((Join-Path $installerRoot '..'))
$payload = Join-Path $installerRoot 'build\payload'
$assets = Join-Path $installerRoot 'assets\input-profiles'
$installerStateRoot = Join-Path $env:LOCALAPPDATA 'DenGo Controller Converter\InstallerState'
$installMarker = Join-Path $installerStateRoot 'installing.json'
$installedStatePath = Join-Path $installerStateRoot 'installed-state.json'
$interruptedInstallDetected = [System.IO.File]::Exists($installMarker)
if ([string]::IsNullOrWhiteSpace($OutputRoot)) {
    $outputRoot = Join-Path $env:TEMP 'DenGoInstallerPreview'
} else {
    $outputRoot = [System.IO.Path]::GetFullPath($OutputRoot)
    $tempPrefix = [System.IO.Path]::GetFullPath($env:TEMP).TrimEnd([char[]]@('\','/')) + [System.IO.Path]::DirectorySeparatorChar
    if (-not $outputRoot.StartsWith($tempPrefix,[System.StringComparison]::OrdinalIgnoreCase)) { throw 'OutputRoot must be under the current TEMP directory.' }
}
$textOutput = Join-Path $outputRoot 'install-plan.txt'
$jsonOutput = Join-Path $outputRoot 'install-plan.json'

function Get-Sha256 {
    param([string]$Path)
    return ([string](Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash).ToUpperInvariant()
}

function Get-PeMachine {
    param([string]$Path)
    $stream = [System.IO.File]::Open($Path,[System.IO.FileMode]::Open,[System.IO.FileAccess]::Read,[System.IO.FileShare]::ReadWrite)
    try {
        $reader = New-Object System.IO.BinaryReader($stream)
        if ($reader.ReadUInt16() -ne 0x5A4D) { return 'NotPE' }
        $stream.Position = 0x3C
        $offset = $reader.ReadInt32()
        if ($offset -lt 0 -or $offset -gt ($stream.Length - 6)) { return 'InvalidPE' }
        $stream.Position = $offset
        if ($reader.ReadUInt32() -ne 0x00004550) { return 'InvalidPE' }
        $machine = $reader.ReadUInt16()
        if ($machine -eq 0x014C) { return 'x86' }
        if ($machine -eq 0x8664) { return 'x64' }
        if ($machine -eq 0xAA64) { return 'arm64' }
        return ('0x{0:X4}' -f $machine)
    } finally {
        $stream.Dispose()
    }
}

function Add-Executable {
    param([System.Collections.ArrayList]$List,[string]$Platform,[string]$Path,[string]$Source,[string]$Arguments)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not [System.IO.File]::Exists($Path)) { return }
    $full = [System.IO.Path]::GetFullPath($Path.Trim().Trim([char]34))
    $key = $Platform + '|' + $full.ToUpperInvariant()
    if (@($List | Where-Object { [string]::Equals([string]$_.Key,$key,[System.StringComparison]::Ordinal) }).Count -eq 0) {
        [void]$List.Add([pscustomobject]@{Key=$key;Platform=$Platform;Executable=$full;Source=$Source;Arguments=$Arguments})
    }
}

function Get-Platform {
    param([string]$Name)
    if ([string]::Equals($Name,'BveTs.exe',[System.StringComparison]::OrdinalIgnoreCase)) { return 'BVE' }
    if ([string]::Equals($Name,'rpcs3.exe',[System.StringComparison]::OrdinalIgnoreCase)) { return 'RPCS3' }
    if ([string]::Equals($Name,'pcsx2-qt.exe',[System.StringComparison]::OrdinalIgnoreCase) -or [string]::Equals($Name,'pcsx2.exe',[System.StringComparison]::OrdinalIgnoreCase)) { return 'PCSX2' }
    if ($Name -match '(?i)pcsx2' -and $Name -notmatch '(?i)(uninst|installer|setup|update)' -and [string]::Equals([System.IO.Path]::GetExtension($Name),'.exe',[System.StringComparison]::OrdinalIgnoreCase)) { return 'PCSX2' }
    return ''
}

function Get-SteamUrlProducts {
    $result = New-Object System.Collections.ArrayList
    $roots = @(
        (Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Steam'),
        (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs\Steam')
    )
    foreach ($root in $roots) {
        if (-not [System.IO.Directory]::Exists($root)) { continue }
        foreach ($file in @(Get-ChildItem -LiteralPath $root -File -Recurse -Filter '*.url' -ErrorAction SilentlyContinue)) {
            try {
                $text = [System.IO.File]::ReadAllText($file.FullName,[System.Text.Encoding]::Default)
                if ($text -match '(?im)^URL=steam://rungameid/2111630\s*$') {
                    [void]$result.Add([pscustomobject]@{Platform='Steam';Mode='JRETS';Executable=$file.FullName;State='Detected';DetectionSource='SteamUrlShortcut'})
                } elseif ($text -match '(?im)^URL=steam://rungameid/4630570\s*$') {
                    [void]$result.Add([pscustomobject]@{Platform='Steam';Mode='RUNNINGTRAIN';Executable=$file.FullName;State='Detected';DetectionSource='SteamUrlShortcut'})
                }
            } catch {
            }
        }
    }
    return [object[]]@($result)
}
function Get-DefaultExecutableCandidates {
    $result = New-Object System.Collections.ArrayList
    $paths = @(
        [pscustomobject]@{Platform='BVE';Path='C:\Program Files\mackoy\BveTs6\BveTs.exe'},
        [pscustomobject]@{Platform='BVE';Path='C:\Program Files (x86)\mackoy\BveTs5\BveTs.exe'},
        [pscustomobject]@{Platform='PCSX2';Path=(Join-Path $env:ProgramFiles 'PCSX2\pcsx2-qt.exe')},
        [pscustomobject]@{Platform='PCSX2';Path=(Join-Path $env:ProgramFiles 'PCSX2\pcsx2.exe')},
        [pscustomobject]@{Platform='PCSX2';Path=(Join-Path ${env:ProgramFiles(x86)} 'PCSX2\pcsx2.exe')},
        [pscustomobject]@{Platform='RPCS3';Path=(Join-Path $env:LOCALAPPDATA 'Programs\RPCS3\rpcs3.exe')},
        [pscustomobject]@{Platform='RPCS3';Path=(Join-Path $env:ProgramFiles 'RPCS3\rpcs3.exe')}
    )
    foreach ($item in $paths) {
        if ([System.IO.File]::Exists([string]$item.Path)) { [void]$result.Add($item) }
    }
    return [object[]]@($result)
}

function Add-ShortcutExecutable {
    param([System.Collections.ArrayList]$List,[string]$Scope,[string]$ShortcutPath,[object]$Shell)
    try {
        $shortcut = $Shell.CreateShortcut($ShortcutPath)
        $targetPath = [string]$shortcut.TargetPath
        $targetName = [System.IO.Path]::GetFileName($targetPath)
        $platform = Get-Platform $targetName
        if (-not [string]::IsNullOrWhiteSpace($platform)) {
            Add-Executable $List $platform $targetPath ($Scope + ':' + $ShortcutPath) ([string]$shortcut.Arguments)
            return
        }
        $shortcutName = [System.IO.Path]::GetFileNameWithoutExtension($ShortcutPath)
        $workingDirectory = [string]$shortcut.WorkingDirectory
        if ($shortcutName -match '(?i)bve\s*(?:trainsim)?\s*[56]?' -and -not [string]::IsNullOrWhiteSpace($workingDirectory)) {
            $bveCandidate = Join-Path $workingDirectory 'BveTs.exe'
            if ([System.IO.File]::Exists($bveCandidate)) { Add-Executable $List 'BVE' $bveCandidate ($Scope + '-Advertised:' + $ShortcutPath) '' }
        }
    } catch {
    }
}

function Add-ShortcutRootExecutables {
    param([System.Collections.ArrayList]$List,[string]$Scope,[string]$Root,[bool]$Recurse,[object]$Shell)
    if (-not [System.IO.Directory]::Exists($Root)) { return }
    $files = if ($Recurse) {
        @(Get-ChildItem -LiteralPath $Root -Recurse -File -ErrorAction SilentlyContinue)
    } else {
        @(Get-ChildItem -LiteralPath $Root -File -ErrorAction SilentlyContinue)
    }
    foreach ($file in @($files | Where-Object { [string]::Equals($_.Extension,'.lnk',[System.StringComparison]::OrdinalIgnoreCase) })) {
        Add-ShortcutExecutable $List $Scope $file.FullName $Shell
    }
}

function Add-FixedDriveExecutables {
    # Look for BVE / RPCS3 / PCSX2 below start points: the user folders (always) and, with -AdditionalSearch, every fixed drive (a custom install location).
    # Breadth first, so shallow (likely) locations are found before deep ones and the time cap (per start point) cuts the deepest directories first.
    # Depth limit MaxDepth (the root is depth 0); never enters a junction / symlink (no cycles, no walk into another volume). Other reparse points are
    # real folders and are searched: every OneDrive folder (a redirected Documents / Desktop) is one.
    # Skips system trees (the recycle bin, System Volume Information, WindowsApps, node_modules, .git anywhere; SkipBelowRoot directly below a root).
    # Roots: the search start points (default: the root of every ready fixed drive). LabelPrefix + root is the detection source when given.
    param([System.Collections.ArrayList]$List,[int]$MaxSecondsPerDrive,[string[]]$Roots = @(),[int]$MaxDepth = 5,[string]$LabelPrefix = '',[string[]]$SkipBelowRoot = @('Windows','Recovery','PerfLogs','$WinREAgent','$Windows.~BT','$Windows.~WS','Config.Msi'))
    $startPoints = @($Roots | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($startPoints.Count -eq 0) {
        $startPoints = @([System.IO.DriveInfo]::GetDrives() | Where-Object { $_.DriveType -eq [System.IO.DriveType]::Fixed -and $_.IsReady } | ForEach-Object { $_.RootDirectory.FullName })
    }
    $skipAnywhere = @('$Recycle.Bin','System Volume Information','WindowsApps','node_modules','.git')
    foreach ($root in $startPoints) {
        if (-not [System.IO.Directory]::Exists($root)) { continue }
        $label = if ($LabelPrefix) { $LabelPrefix + $root } else { 'AdditionalFixedDriveSearch:' + [System.IO.Path]::GetPathRoot([System.IO.Path]::GetFullPath($root)) }
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        $level = @([System.IO.Path]::GetFullPath($root))
        $depth = 0
        while (@($level).Count -gt 0 -and $depth -le $MaxDepth -and $clock.Elapsed.TotalSeconds -lt $MaxSecondsPerDrive) {
            $next = New-Object System.Collections.ArrayList
            foreach ($directory in @($level)) {
                if ($clock.Elapsed.TotalSeconds -ge $MaxSecondsPerDrive) { break }
                try {
                    foreach ($fileName in @('BveTs.exe','rpcs3.exe')) {
                        $path = Join-Path $directory $fileName
                        if ([System.IO.File]::Exists($path)) { Add-Executable $List (Get-Platform $fileName) $path $label '' }
                    }
                    foreach ($path in @([System.IO.Directory]::GetFiles($directory,'*pcsx2*.exe',[System.IO.SearchOption]::TopDirectoryOnly))) {
                        if ([string]::Equals((Get-Platform ([System.IO.Path]::GetFileName($path))),'PCSX2',[System.StringComparison]::Ordinal)) { Add-Executable $List 'PCSX2' $path $label '' }
                    }
                    if ($depth -lt $MaxDepth) {
                        foreach ($child in @([System.IO.Directory]::GetDirectories($directory))) {
                            $name = [System.IO.Path]::GetFileName($child)
                            if ($name -in $skipAnywhere) { continue }
                            if ($depth -eq 0 -and $name -in $SkipBelowRoot) { continue }
                            if ((([System.IO.File]::GetAttributes($child) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) -and -not [string]::IsNullOrEmpty([string](Get-Item -LiteralPath $child -Force -ErrorAction SilentlyContinue).LinkType)) { continue }
                            [void]$next.Add($child)
                        }
                    }
                } catch {
                }
            }
            $level = @($next)
            $depth++
        }
    }
}
function Convert-ToSandboxDestination {
    param([string]$Destination,[string]$Root)
    $full = [System.IO.Path]::GetFullPath($Destination)
    $rootPart = [System.IO.Path]::GetPathRoot($full)
    $relative = $full.Substring($rootPart.Length).TrimStart([char[]]@('\','/'))
    $safeRoot = $rootPart.Replace(':','').Replace('\','_').Replace('/','_')
    return Join-Path (Join-Path $Root $safeRoot) $relative
}

function Copy-VerifiedFile {
    param([string]$Source,[string]$Destination,[string]$BackupRoot)
    $sourceSha = Get-Sha256 $Source
    if ([System.IO.File]::Exists($Destination)) {
        $destinationSha = Get-Sha256 $Destination
        if ([string]::Equals($sourceSha,$destinationSha,[System.StringComparison]::Ordinal)) { return '' }
    }
    $parent = [System.IO.Path]::GetDirectoryName($Destination)
    [System.IO.Directory]::CreateDirectory($parent) | Out-Null
    $backup = ''
    if ([System.IO.File]::Exists($Destination)) {
        [System.IO.Directory]::CreateDirectory($BackupRoot) | Out-Null
        $backup = Join-Path $BackupRoot ([System.Guid]::NewGuid().ToString('N') + '.bak')
        [System.IO.File]::Copy($Destination,$backup,$false)
    }
    $temporary = $Destination + '.dengo.tmp'
    try {
        if ([System.IO.File]::Exists($temporary)) { [System.IO.File]::Delete($temporary) }
        [System.IO.File]::Copy($Source,$temporary,$false)
        if ((Get-Sha256 $temporary) -ne $sourceSha) { throw 'Temporary copy SHA256 mismatch.' }
        [System.IO.File]::Copy($temporary,$Destination,$true)
        if ((Get-Sha256 $Destination) -ne $sourceSha) { throw 'Destination SHA256 mismatch.' }
    } finally {
        if ([System.IO.File]::Exists($temporary)) { [System.IO.File]::Delete($temporary) }
    }
    return $backup
}
function Invoke-SandboxApply {
    param([object[]]$Plan,[string]$Root)
    if ([System.IO.Directory]::Exists($Root)) { Remove-Item -LiteralPath $Root -Recurse -Force }
    [System.IO.Directory]::CreateDirectory($Root) | Out-Null
    $backupRoot = Join-Path $Root '_backups'
    $results = New-Object System.Collections.ArrayList
    foreach ($item in @($Plan)) {
        $sandboxDestination = Convert-ToSandboxDestination ([string]$item.Destination) $Root
        $action = [string]$item.Action
        if ([string]::Equals($action,'PreserveUserModified',[System.StringComparison]::Ordinal) -or [string]::Equals($action,'Unchanged',[System.StringComparison]::Ordinal)) {
            [void]$results.Add([pscustomobject]@{Platform=$item.Platform;Component=$item.Component;Action=$action;Destination=$sandboxDestination;Applied=$false})
            continue
        }
        if ([string]::Equals($action,'Add',[System.StringComparison]::Ordinal) -or [string]::Equals($action,'UpdateOrRepair',[System.StringComparison]::Ordinal)) {
            [void](Copy-VerifiedFile ([string]$item.Source) $sandboxDestination $backupRoot)
            [void]$results.Add([pscustomobject]@{Platform=$item.Platform;Component=$item.Component;Action=$action;Destination=$sandboxDestination;Applied=$true})
            continue
        }
        [void]$results.Add([pscustomobject]@{Platform=$item.Platform;Component=$item.Component;Action=$action;Destination=$sandboxDestination;Applied=$false})
    }
    return [object[]]@($results)
}
function Resolve-DesktopShortcutPath {
    param([string]$ShortcutPathOverride)
    $desktop = [System.Environment]::GetFolderPath([System.Environment+SpecialFolder]::Desktop)
    if ([string]::IsNullOrWhiteSpace($ShortcutPathOverride)) { return (Join-Path $desktop 'DenGo Controller Converter.lnk') }
    $shortcutPath = [System.IO.Path]::GetFullPath($ShortcutPathOverride)
    $tempPrefix = [System.IO.Path]::GetFullPath($env:TEMP).TrimEnd([char[]]@([char]92,[char]47)) + [System.IO.Path]::DirectorySeparatorChar
    $desktopPrefix = [System.IO.Path]::GetFullPath($desktop).TrimEnd([char[]]@([char]92,[char]47)) + [System.IO.Path]::DirectorySeparatorChar
    if (-not $shortcutPath.StartsWith($tempPrefix,[System.StringComparison]::OrdinalIgnoreCase) -and -not $shortcutPath.StartsWith($desktopPrefix,[System.StringComparison]::OrdinalIgnoreCase)) { throw 'ShortcutPathOverride must be under TEMP or the current user Desktop.' }
    return $shortcutPath
}
function Get-RunningTargetProducts {
    $running = @(Get-CimInstance Win32_Process | Where-Object {
        [string]::Equals([string]$_.Name,'BveTs.exe',[System.StringComparison]::OrdinalIgnoreCase) -or [string]::Equals([string]$_.Name,'rpcs3.exe',[System.StringComparison]::OrdinalIgnoreCase) -or [string]::Equals([string]$_.Name,'DenGoControllerConverter.exe',[System.StringComparison]::OrdinalIgnoreCase) -or ([string]$_.Name -match '(?i)\Apcsx2[^\\/]*[.]exe\z')
    })
    $products = New-Object System.Collections.ArrayList
    foreach ($process in $running) {
        $name=[string]$process.Name
        $product=if([string]::Equals($name,'BveTs.exe',[System.StringComparison]::OrdinalIgnoreCase)){'BVE Trainsim'}elseif([string]::Equals($name,'rpcs3.exe',[System.StringComparison]::OrdinalIgnoreCase)){'RPCS3'}elseif([string]::Equals($name,'DenGoControllerConverter.exe',[System.StringComparison]::OrdinalIgnoreCase)){'DenGo Controller Converter'}else{'PCSX2'}
        if(-not @($products).Contains($product)){[void]$products.Add($product)}
    }
    return [string[]]@($products | Sort-Object)
}
function Assert-TargetProcessesStopped {
    $products=@(Get-RunningTargetProducts)
    if(@($products).Count-ne0){throw ("BlockedByRunningProcesses|RunningProducts={0}" -f ([string]::Join(',',[string[]]@($products))))}
}
function Get-LilyPadDeviceSection {
    param([string[]]$Lines,[string]$DisplayName)
    $result = New-Object System.Collections.ArrayList
    $section = New-Object System.Collections.ArrayList
    $inDevice = $false
    $matched = $false
    foreach ($line in $Lines) {
        if ($line -match '^\[Device\s+\d+\]$') {
            if ($inDevice -and $matched) { return [string[]]@($section) }
            $section.Clear()
            [void]$section.Add($line)
            $inDevice = $true
            $matched = $false
            continue
        }
        if (-not $inDevice) { continue }
        [void]$section.Add($line)
        if ([string]::Equals($line,('Display Name=' + $DisplayName),[System.StringComparison]::Ordinal)) { $matched = $true }
    }
    if ($inDevice -and $matched) { return [string[]]@($section) }
    return [string[]]@()
}
function Get-LilyPadBindingPayloads {
    param([string[]]$SectionLines)
    $result = New-Object System.Collections.ArrayList
    foreach ($line in $SectionLines) {
        if ($line -match '^Binding\s+\d+=(.+)$') { [void]$result.Add([string]$Matches[1]) }
    }
    return [string[]]@($result)
}
function Write-LilyPadDeviceSection {
    param([System.Collections.ArrayList]$Output,[string[]]$SectionLines,[string[]]$BindingPayloads)
    $inserted = $false
    foreach ($line in $SectionLines) {
        if ($line -match '^Binding\s+\d+=') { continue }
        [void]$Output.Add($line)
        if (-not $inserted -and $line -match '^Type=') {
            $index = 0
            foreach ($binding in $BindingPayloads) {
                [void]$Output.Add(('Binding {0}={1}' -f $index,$binding))
                $index++
            }
            $inserted = $true
        }
    }
    if (-not $inserted) {
        $index = 0
        foreach ($binding in $BindingPayloads) {
            [void]$Output.Add(('Binding {0}={1}' -f $index,$binding))
            $index++
        }
    }
}
function New-NormalizedLegacyLilyPadFile {
    param([string]$SourcePath,[string]$TemplatePath,[string]$OutputPath,[bool]$ReplaceKeyboardBindings)
    $lines = @([System.IO.File]::ReadAllLines($SourcePath,[System.Text.Encoding]::Default))
    $templateLines = @([System.IO.File]::ReadAllLines($TemplatePath,[System.Text.Encoding]::Default))
    $templateKeyboardSection = @(Get-LilyPadDeviceSection ([string[]]@($templateLines)) 'WM Keyboard')
    $templateKeyboardBindings = @(Get-LilyPadBindingPayloads ([string[]]@($templateKeyboardSection)))
    if (@($templateKeyboardBindings).Count -eq 0) { throw 'WM Keyboard bindings were not found in the DenGo template.' }
    $requiredXInput = @(
        '0x00200000, 0, 20, 65536, 0, 0, 1, 1, 1',
        '0x00200001, 0, 22, 65536, 0, 0, 1, 1, 1',
        '0x00200002, 0, 23, 65536, 0, 0, 1, 1, 1',
        '0x00200003, 0, 21, 65536, 0, 0, 1, 1, 1',
        '0x00200004, 0, 19, 65536, 0, 0, 1, 1, 1',
        '0x00200008, 0, 26, 65536, 0, 0, 1, 1, 1',
        '0x00200009, 0, 27, 65536, 0, 0, 1, 1, 1',
        '0x0020000C, 0, 30, 65536, 0, 0, 1, 1, 1',
        '0x0020000D, 0, 29, 65536, 0, 0, 1, 1, 1',
        '0x0020000E, 0, 31, 65536, 0, 0, 1, 1, 1',
        '0x0020000F, 0, 28, 26214, 0, 0, 1, 1, 1'
    )
    $output = New-Object System.Collections.ArrayList
    $section = New-Object System.Collections.ArrayList
    $inDevice = $false
    $found = [pscustomobject]@{Keyboard=$false;XInput=$false}
    $flush = {
        if (@($section).Count -eq 0) { return }
        $displayLine = @($section | Where-Object { $_ -match '^Display Name=' })
        $displayName = if (@($displayLine).Count -eq 1) { ([string]$displayLine[0]).Substring('Display Name='.Length) } else { '' }
        if ([string]::Equals($displayName,'WM Keyboard',[System.StringComparison]::Ordinal) -and $ReplaceKeyboardBindings) {
            $found.Keyboard = $true
            Write-LilyPadDeviceSection $output ([string[]]@($section)) ([string[]]@($templateKeyboardBindings))
        } elseif ([string]::Equals($displayName,'XInput Pad 0',[System.StringComparison]::Ordinal)) {
            $found.XInput = $true
            $preserved = New-Object System.Collections.ArrayList
            foreach ($line in $section) {
                if ($line -match '^Binding\s+\d+=(.+)$') {
                    $fields = @($Matches[1].Split(',') | ForEach-Object { $_.Trim() })
                    if (@($fields).Count -eq 9 -and $fields[8] -eq '1') { continue }
                    if (@($fields).Count -eq 9 -and $fields[2] -eq '28') { $fields[3]='26214' }
                    [void]$preserved.Add(([System.String]::Join(', ',$fields)))
                }
            }
            $combined = @($requiredXInput) + @($preserved)
            Write-LilyPadDeviceSection $output ([string[]]@($section)) ([string[]]@($combined))
        } else {
            foreach ($line in $section) { [void]$output.Add($line) }
        }
        $section.Clear()
    }
    foreach ($line in $lines) {
        if ($line -match '^\[Device\s+\d+\]$') {
            if ($inDevice) { & $flush }
            $inDevice = $true
            [void]$section.Add($line)
            continue
        }
        if ($inDevice) { [void]$section.Add($line) } else { [void]$output.Add($line) }
    }
    if ($inDevice) { & $flush }
    if (-not [bool]$found.XInput) { throw 'XInput Pad 0 was not found in LilyPad.ini.' }
    if ($ReplaceKeyboardBindings -and -not [bool]$found.Keyboard) { throw 'WM Keyboard was not found in LilyPad.ini.' }
    [System.IO.File]::WriteAllLines($OutputPath,[string[]]@($output),[System.Text.Encoding]::Default)
}
function New-PlanItem {
    param([string]$Platform,[string]$Component,[string]$Source,[string]$Destination,[bool]$CreateParent,[bool]$PreserveModified)
    $sourceSha = Get-Sha256 $Source
    $destinationSha = ''
    if ([System.IO.File]::Exists($Destination)) {
        $destinationSha = Get-Sha256 $Destination
        if ([string]::Equals($sourceSha,$destinationSha,[System.StringComparison]::Ordinal)) { $action='Unchanged' }
        elseif ($PreserveModified) { $action='PreserveUserModified' }
        else { $action='UpdateOrRepair' }
    } else {
        $parent = [System.IO.Path]::GetDirectoryName($Destination)
        if ([System.IO.Directory]::Exists($parent) -or $CreateParent) { $action='Add' } else { $action='NotInitialized' }
    }
    return [pscustomobject]@{Platform=$Platform;Component=$Component;Action=$action;Source=$Source;SourceSHA256=$sourceSha;Destination=$Destination;DestinationSHA256=$destinationSha}
}

[System.IO.Directory]::CreateDirectory($outputRoot) | Out-Null
$sources = @{
    Application=Join-Path $payload 'DenGoControllerConverter.exe'
    Icon=Join-Path ([System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))) 'assets\images\DenGo-Controller-Converter.ico'
    Caller=Join-Path $payload 'DenGoControllerConverter.dll'
    CurrentBridge=Join-Path $payload 'DenGoVehicleSpec.BveEx.Bridge.dll'
    CurrentVehicleSpec=Join-Path $payload 'DenGoBveVehicleSpec.dll'
    LegacyBridge=Join-Path $payload 'DenGoVehicleSpec.AtsExLegacy.Bridge.dll'
    LegacyVehicleSpec=Join-Path $payload 'DenGoAtsExLegacyVehicleSpec.dll'
    PCSX2Profile=Join-Path $assets 'pcsx2\DenGo-Controller-Converter.lily'
    RPCS3Profile=Join-Path $assets 'rpcs3\Den-Go-Controller.yml'
}
foreach ($entry in $sources.GetEnumerator()) { if (-not [System.IO.File]::Exists([string]$entry.Value)) { throw ("Source missing: {0}" -f $entry.Value) } }

$candidates = New-Object System.Collections.ArrayList
foreach ($item in @(Get-DefaultExecutableCandidates)) { Add-Executable $candidates ([string]$item.Platform) ([string]$item.Path) 'DefaultLocation' '' }

$shell = New-Object -ComObject WScript.Shell
Add-ShortcutRootExecutables $candidates 'TaskbarPinned' (Join-Path $env:APPDATA 'Microsoft\Internet Explorer\Quick Launch\User Pinned\TaskBar') $false $shell
Add-ShortcutRootExecutables $candidates 'UserDesktop' ([System.Environment]::GetFolderPath([System.Environment+SpecialFolder]::Desktop)) $true $shell
Add-ShortcutRootExecutables $candidates 'CommonDesktop' ([System.Environment]::GetFolderPath([System.Environment+SpecialFolder]::CommonDesktopDirectory)) $true $shell
Add-ShortcutRootExecutables $candidates 'UserStartMenu' ([System.Environment]::GetFolderPath([System.Environment+SpecialFolder]::StartMenu)) $true $shell
Add-ShortcutRootExecutables $candidates 'CommonStartMenu' ([System.Environment]::GetFolderPath([System.Environment+SpecialFolder]::CommonStartMenu)) $true $shell

$processes = @(Get-CimInstance Win32_Process | Where-Object {
    [string]::Equals([string]$_.Name,'BveTs.exe',[System.StringComparison]::OrdinalIgnoreCase) -or
    [string]::Equals([string]$_.Name,'rpcs3.exe',[System.StringComparison]::OrdinalIgnoreCase) -or
    (([string]$_.Name -match '(?i)pcsx2') -and ([string]$_.Name -notmatch '(?i)(uninst|installer|setup|update)') -and [string]::Equals([System.IO.Path]::GetExtension([string]$_.Name),'.exe',[System.StringComparison]::OrdinalIgnoreCase))
})
foreach ($process in $processes) { Add-Executable $candidates (Get-Platform ([string]$process.Name)) ([string]$process.ExecutablePath) 'RunningProcess' ([string]$process.CommandLine) }

$commonRoots = @(
    [System.Environment]::GetFolderPath([System.Environment+SpecialFolder]::MyDocuments),
    (Join-Path $env:USERPROFILE 'Downloads'),
    [System.Environment]::GetFolderPath([System.Environment+SpecialFolder]::Desktop),
    (Join-Path $env:LOCALAPPDATA 'Programs')
)
# The user folders where the products are usually unpacked. The same bounded walk as -AdditionalSearch (shallow first, depth 5, 60 s per folder):
# listing everything took 10 minutes per pass with millions of files under Documents. Nothing is skipped by name directly below them.
Add-FixedDriveExecutables $candidates 60 -Roots $commonRoots -LabelPrefix 'CommonRoot:' -SkipBelowRoot @()

if ($AdditionalSearch) { Add-FixedDriveExecutables $candidates 60 }

$exactPCSX2Names = @('pcsx2-qt.exe','pcsx2.exe')
$exactPCSX2Candidates = @($candidates | Where-Object {
    [string]::Equals([string]$_.Platform,'PCSX2',[System.StringComparison]::Ordinal) -and
    $exactPCSX2Names -contains [System.IO.Path]::GetFileName([string]$_.Executable)
})
if (@($exactPCSX2Candidates).Count -gt 0) {
    $candidates = @($candidates | Where-Object {
        -not [string]::Equals([string]$_.Platform,'PCSX2',[System.StringComparison]::Ordinal) -or
        $exactPCSX2Names -contains [System.IO.Path]::GetFileName([string]$_.Executable)
    })
}
$pcsx2Group = Group-DenGoPcsx2Candidates -Candidates ([object[]]@($candidates | Where-Object { [string]::Equals([string]$_.Platform,'PCSX2',[System.StringComparison]::Ordinal) }))
$detected = New-Object System.Collections.ArrayList
foreach ($candidate in $candidates) {
    $exeDirectory = [System.IO.Path]::GetDirectoryName([string]$candidate.Executable)
    $state = 'Detected'
    $mode = ''
    $inputDevices = ''
    $profileDirectory = ''
    $effectiveInputProfile = ''
    $pcsx2Status = ''
    $pcsx2Identity = $null
    if ([string]::Equals([string]$candidate.Platform,'BVE',[System.StringComparison]::Ordinal)) {
        $architecture = Get-PeMachine ([string]$candidate.Executable)
        $mode = if ([string]::Equals($architecture,'x86',[System.StringComparison]::Ordinal)) { 'BVE5' } elseif ([string]::Equals($architecture,'x64',[System.StringComparison]::Ordinal)) { 'BVE6' } else { 'Ambiguous' }
        if ([string]::Equals($mode,'Ambiguous',[System.StringComparison]::Ordinal)) { $state='Ambiguous' }
        $inputDevices = Join-Path $exeDirectory 'Input Devices'
    } elseif ([string]::Equals([string]$candidate.Platform,'PCSX2',[System.StringComparison]::Ordinal)) {
        $pcsx2Entry = $null
        foreach ($groupEntry in @($pcsx2Group.Detected)) {
            if ([string]::Equals([string]$groupEntry.Executable,[System.IO.Path]::GetFullPath([string]$candidate.Executable),[System.StringComparison]::OrdinalIgnoreCase)) { $pcsx2Entry = $groupEntry }
        }
        if ($null -ne $pcsx2Entry) {
            $state = [string]$pcsx2Entry.State
            $mode = [string]$pcsx2Entry.Mode
            $profileDirectory = [string]$pcsx2Entry.ProfileDirectory
            $effectiveInputProfile = [string]$pcsx2Entry.EffectiveInputProfile
            $pcsx2Status = [string]$pcsx2Entry.SupportStatus
            $pcsx2Identity = $pcsx2Entry.Identity
        } else { $state = 'DetectedButNotInitialized' }
    } elseif ([string]::Equals([string]$candidate.Platform,'RPCS3',[System.StringComparison]::Ordinal)) {
        $mode='ExecutableRelativeConfig'
        $profileDirectory=Join-Path $exeDirectory 'config\input_configs\global'
        if (-not [System.IO.Directory]::Exists($profileDirectory)) { $state='DetectedButNotInitialized' }
    }
    $supportStatus = if ([string]::Equals([string]$candidate.Platform,'PCSX2',[System.StringComparison]::Ordinal)) { $pcsx2Status } else { '' }
    $detectedRow = [pscustomobject]@{Platform=$candidate.Platform;Executable=$candidate.Executable;State=$state;Mode=$mode;SupportStatus=$supportStatus;InputDevices=$inputDevices;ProfileDirectory=$profileDirectory;EffectiveInputProfile=$effectiveInputProfile;DetectionSource=$candidate.Source}
    if ([string]::Equals([string]$candidate.Platform,'PCSX2',[System.StringComparison]::Ordinal)) { Add-Member -InputObject $detectedRow -NotePropertyName Identity -NotePropertyValue $pcsx2Identity }
    [void]$detected.Add($detectedRow)
}

foreach ($steamProduct in @(Get-SteamUrlProducts)) { [void]$detected.Add([pscustomobject]@{Platform=$steamProduct.Platform;Executable=$steamProduct.Executable;State=$steamProduct.State;Mode=$steamProduct.Mode;InputDevices='';ProfileDirectory='';DetectionSource=$steamProduct.DetectionSource}) }
$bve = @($detected | Where-Object { [string]::Equals([string]$_.Platform,'BVE',[System.StringComparison]::Ordinal) -and [string]::Equals([string]$_.State,'Detected',[System.StringComparison]::Ordinal) })
$pcsx2 = @($detected | Where-Object { [string]::Equals([string]$_.Platform,'PCSX2',[System.StringComparison]::Ordinal) -and [string]::Equals([string]$_.State,'Detected',[System.StringComparison]::Ordinal) })
$rpcs3 = @($detected | Where-Object { [string]::Equals([string]$_.Platform,'RPCS3',[System.StringComparison]::Ordinal) -and [string]::Equals([string]$_.State,'Detected',[System.StringComparison]::Ordinal) })

$plan = New-Object System.Collections.ArrayList
[void]$plan.Add((New-PlanItem 'Core' 'Application' $sources.Application (Join-Path $env:LOCALAPPDATA 'Programs\DenGo Controller Converter\DenGoControllerConverter.exe') $true $false))
[void]$plan.Add((New-PlanItem 'Core' 'Icon' $sources.Icon (Join-Path $env:LOCALAPPDATA 'Programs\DenGo Controller Converter\DenGo-Controller-Converter.ico') $true $false))
$currentDir='C:\Users\Public\Documents\BveEx\2.0\Extensions'
$legacyDir='C:\Users\Public\Documents\BveEx\Legacy\Extensions'
$bveExCurrentInstalled = [System.IO.Directory]::Exists($currentDir)
$bveExLegacyInstalled = [System.IO.Directory]::Exists($legacyDir)
if (-not [bool]$SkipBveIntegration) {
    foreach ($item in $bve) { [void]$plan.Add((New-PlanItem ([string]$item.Mode) 'Caller' $sources.Caller (Join-Path ([string]$item.InputDevices) 'DenGoControllerConverter.dll') $true $false)) }
    if (@($bve).Count -gt 0 -and $bveExCurrentInstalled) {
        [void]$plan.Add((New-PlanItem 'BveEX Current' 'Bridge' $sources.CurrentBridge (Join-Path $currentDir 'DenGoVehicleSpec.BveEx.Bridge.dll') $false $false))
        [void]$plan.Add((New-PlanItem 'BveEX Current' 'VehicleSpec' $sources.CurrentVehicleSpec (Join-Path $currentDir 'DenGoBveVehicleSpec.dll') $false $false))
    }
    if (@($bve).Count -gt 0 -and $bveExLegacyInstalled) {
        [void]$plan.Add((New-PlanItem 'AtsEX Legacy' 'Bridge' $sources.LegacyBridge (Join-Path $legacyDir 'DenGoVehicleSpec.AtsExLegacy.Bridge.dll') $false $false))
        [void]$plan.Add((New-PlanItem 'AtsEX Legacy' 'VehicleSpec' $sources.LegacyVehicleSpec (Join-Path $legacyDir 'DenGoAtsExLegacyVehicleSpec.dll') $false $false))
    }
}
$pcsx2PlanLayout = $null
$pcsx2Previous = $null
$pcsx2LastClosedTransactionId = ''
if ([string]::Equals([string]$pcsx2Group.Status,'Resolved',[System.StringComparison]::Ordinal)) {
    # read only. An unreadable state only means "no earlier record" for the preview: the Apply step reads it again and stops before it writes anything.
    try {
        $planBackupRoot = ''
        if (-not [string]::IsNullOrWhiteSpace($BackupRootOverride)) { $planBackupRoot = [System.IO.Path]::GetFullPath($BackupRootOverride) }
        $pcsx2PlanLayout = Get-DenGoProductLayout -LocalAppData $env:LOCALAPPDATA -PublicRoot 'C:\Users\Public' -ShortcutPath '' -BackupRoot $planBackupRoot
        $pcsx2Previous = Read-DenGoPreviousState $pcsx2PlanLayout
        $pcsx2LastClosedTransactionId = [string](Read-DenGoUninstalledState $pcsx2PlanLayout).LastClosedTransactionId
    } catch { $pcsx2Previous = $null }
}
$pcsx2PlanItems = New-DenGoPcsx2PlanItems -Resolution $pcsx2Group -LilySource $sources.PCSX2Profile -ActiveSource (Join-Path ([System.IO.Path]::GetDirectoryName($sources.PCSX2Profile)) 'DenGo-LilyPad-Active.ini') -ReplaceConsent ([bool]$ReplaceModifiedPCSX2Profile) -Previous $pcsx2Previous -Layout $pcsx2PlanLayout -LastClosedTransactionId $pcsx2LastClosedTransactionId
foreach ($pcsx2Item in @($pcsx2PlanItems)) { [void]$plan.Add($pcsx2Item) }
if (@($rpcs3).Count -eq 1) { [void]$plan.Add((New-PlanItem 'RPCS3' 'InputProfile' $sources.RPCS3Profile (Join-Path ([string]$rpcs3[0].ProfileDirectory) 'Den-Go-Controller.yml') $false $true)) }

foreach ($item in @($plan)) {
    if ([string]::Equals([string]$item.Action,'PreserveUserModified',[System.StringComparison]::Ordinal)) {
        if ([string]::Equals([string]$item.Platform,'RPCS3',[System.StringComparison]::Ordinal) -and $ReplaceModifiedRPCS3Profile) { $item.Action = 'UpdateOrRepair' }
    }
}
$applyResults = [object[]]@()
$backupRoot = ''
$shortcutRequested = [bool]$CreateDesktopShortcut
$shortcutCreated = $false
$shortcutPath = ''
$shortcutError = ''
$succeeded=$true;$errorCode='';$errorMessage='';$failedSet='';$rollbackAttempted=$false;$rollbackSucceeded=$true;$rollbackError=''
$transactionInfo = $null;$recoveryInfo = $null;$deferredItems = [object[]]@();$closedGenerationPcsx2Origins = [object[]]@()
if ($Apply -and $RealSystem) {
    # I2-B: one all-or-nothing transaction for every Set (see DenGoInstallerProductApply.ps1). I3: PCSX2 1.6.0 / LilyPad is a Set of it (two fixed leaves).
    $resolvedShortcutPath = '';$shortcutResolveError = ''
    if ($CreateDesktopShortcut) { try { $resolvedShortcutPath = Resolve-DesktopShortcutPath $ShortcutPathOverride } catch { $shortcutResolveError = [string]$_.Exception.Message } }
    $backupBaseOverride = ''
    if (-not [string]::IsNullOrWhiteSpace($BackupRootOverride)) {
        $backupBaseOverride = [System.IO.Path]::GetFullPath($BackupRootOverride)
        $tempPrefix = [System.IO.Path]::GetFullPath($env:TEMP).TrimEnd([char[]]@([char]92,[char]47)) + [System.IO.Path]::DirectorySeparatorChar
        $localPrefix = [System.IO.Path]::GetFullPath($env:LOCALAPPDATA).TrimEnd([char[]]@([char]92,[char]47)) + [System.IO.Path]::DirectorySeparatorChar
        if (-not $backupBaseOverride.StartsWith($tempPrefix,[System.StringComparison]::OrdinalIgnoreCase) -and -not $backupBaseOverride.StartsWith($localPrefix,[System.StringComparison]::OrdinalIgnoreCase)) { throw 'BackupRootOverride must be under TEMP or LOCALAPPDATA.' }
    }
    $productLayout = Get-DenGoProductLayout -LocalAppData $env:LOCALAPPDATA -PublicRoot 'C:\Users\Public' -ShortcutPath $resolvedShortcutPath -BackupRoot $backupBaseOverride
    $productOptions = @{ ShortcutRequested = [bool]$CreateDesktopShortcut; ProcessGate = { Assert-TargetProcessesStopped }; StageParent = $env:TEMP }
    $productResult = Invoke-DenGoProductInstall -Layout $productLayout -Plan ([object[]]@($plan)) -Options $productOptions
    $applyResults = [object[]]@($productResult.Results)
    $backupRoot = [string]$productResult.BackupRoot
    $succeeded=[bool]$productResult.Succeeded;$errorCode=[string]$productResult.ErrorCode;$errorMessage=[string]$productResult.ErrorMessage;$failedSet=[string]$productResult.FailedSet;$rollbackAttempted=[bool]$productResult.RollbackAttempted;$rollbackSucceeded=[bool]$productResult.RollbackSucceeded;$rollbackError=[string]$productResult.RollbackError
    $shortcutCreated=[bool]$productResult.ShortcutCreated;$shortcutPath=[string]$productResult.ShortcutPath;$shortcutError=[string]$productResult.ShortcutError
    if ($shortcutError.Length -eq 0 -and $shortcutResolveError.Length -gt 0) { $shortcutError = $shortcutResolveError }
    $transactionInfo = [pscustomobject]@{TransactionId=[string]$productResult.TransactionId;Code=[string]$productResult.TransactionCode;RollbackState=[string]$productResult.RollbackState;ManualCheckRequired=[bool]$productResult.ManualCheckRequired;Reasons=[object[]]@($productResult.Reasons);ReportPath=[string]$productResult.ReportPath;LockAcquired=[bool]$productResult.LockAcquired;StateCommitted=[bool]$productResult.StateCommitted;RecoveryOutcome=[string]$productResult.RecoveryOutcome;FailedItem=[int]$productResult.FailedItem}
    $recoveryInfo = $productResult.Recovery
    $deferredItems = [object[]]@($productResult.DeferredItems)
    $closedGenerationPcsx2Origins = [object[]]@($productResult.ClosedGenerationPcsx2Origins)
} elseif ($Apply) {
    $applyResults = Invoke-SandboxApply ([object[]]@($plan)) $TestRoot
} elseif ($DryRun) {
    # read-only report of an interrupted install (nothing is recovered, locked or written in a dry run)
    try {
        $dryLayout = Get-DenGoProductLayout -LocalAppData $env:LOCALAPPDATA
        $recoveryInfo = Get-DenGoRecoveryGate -Layout $dryLayout -Mode 'DryRun'
    } catch {
        $recoveryInfo = [pscustomobject]@{Proceed=$true;Outcome='Unknown';ErrorCode='';Detail=[string]$_.Exception.Message;Reasons=[object[]]@();Region='';TransactionId='';ReportPath='';ManualCheckRequired=$false}
    }
}
$result=[pscustomobject]@{SchemaVersion=9;Generated=[System.DateTimeOffset]::Now.ToString('o');InterruptedInstallDetected=$interruptedInstallDetected;Succeeded=$succeeded;ErrorCode=$errorCode;ErrorMessage=$errorMessage;FailedSet=$failedSet;RollbackAttempted=$rollbackAttempted;RollbackSucceeded=$rollbackSucceeded;RollbackError=$rollbackError;ShortcutRequested=$shortcutRequested;ShortcutCreated=$shortcutCreated;ShortcutPath=$shortcutPath;ShortcutError=$shortcutError;DryRun=[bool]$DryRun;Apply=[bool]$Apply;RealSystem=[bool]$RealSystem;AdditionalSearch=[bool]$AdditionalSearch;BveExCurrentInstalled=[bool]$bveExCurrentInstalled;BveExLegacyInstalled=[bool]$bveExLegacyInstalled;BveIntegrationSkipped=[bool]$SkipBveIntegration;TestRoot=$TestRoot;OutputRoot=$outputRoot;BackupRoot=$backupRoot;ReplacementDecisions=[pscustomobject]@{PCSX2=[bool]$ReplaceModifiedPCSX2Profile;RPCS3=[bool]$ReplaceModifiedRPCS3Profile};Detected=[object[]]@($detected);Plan=[object[]]@($plan);ApplyResults=[object[]]@($applyResults);Transaction=$transactionInfo;Recovery=$recoveryInfo;DeferredItems=[object[]]@($deferredItems);Pcsx2Resolution=[pscustomobject]@{Status=[string]$pcsx2Group.Status;SelectedRoot=[string]$pcsx2Group.SelectedRoot;Roots=[string[]]@($pcsx2Group.Roots)};ClosedGenerationPcsx2Origins=[object[]]@($closedGenerationPcsx2Origins)}
[System.IO.File]::WriteAllText($jsonOutput,($result | ConvertTo-Json -Depth 9),(New-Object System.Text.UTF8Encoding($true)))
$lines=New-Object System.Collections.ArrayList
[void]$lines.Add('DenGo installer formal preview plan')
[void]$lines.Add(("Generated: {0}" -f $result.Generated))
foreach ($item in $plan) { [void]$lines.Add(("{0,-18} | {1,-12} | {2,-20} | {3}" -f $item.Platform,$item.Component,$item.Action,$item.Destination)) }
if ($RealSystem) { [void]$lines.Add('Real-system Apply completed. See ApplyResults, BackupRoot, and shortcut fields.') } elseif ($Apply) { [void]$lines.Add('Sandbox Apply completed. Real installed files were not changed.') } else { [void]$lines.Add('No installed file or profile was changed.') }
[System.IO.File]::WriteAllLines($textOutput,[string[]]@($lines),(New-Object System.Text.UTF8Encoding($true)))

$scriptText=[System.IO.File]::ReadAllText($MyInvocation.MyCommand.Path,[System.Text.Encoding]::UTF8)
if ($scriptText.IndexOf('-Filter ' + [char]42,[System.StringComparison]::Ordinal) -ge 0 -or $scriptText.IndexOf('-Path ' + [char]42,[System.StringComparison]::Ordinal) -ge 0) { throw 'Wildcard path or filter token was found.' }
Write-Host 'RESULT: SUCCESS'
Write-Host ("Plan items: {0}" -f @($plan).Count)
Write-Host ("Text: {0}" -f $textOutput)
Write-Host ("JSON: {0}" -f $jsonOutput)
Write-Host ("Apply mode enabled: {0}" -f ([bool]$Apply))
Write-Host ("Real-system Apply enabled: {0}" -f ([bool]$RealSystem))
if ($Apply -and -not $RealSystem) { Write-Host ("Sandbox TestRoot: {0}" -f $TestRoot) }
if ($RealSystem) { Write-Host ("BackupRoot: {0}" -f $backupRoot) } else { Write-Host 'Real system changes: NONE' }
