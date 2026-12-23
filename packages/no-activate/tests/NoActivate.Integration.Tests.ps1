#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }

# Windows only. These tests start real programs: a small console program built from NoActTestProgram.cs with the
# .NET Framework compiler that ships with Windows. Every run goes to a private desktop or starts with no console
# window, so nothing takes focus. The tone mode plays only into a session that already reads muted and stops the
# moment it reads unmuted, so a test run makes no sound even when -Mute is broken; the probe mode opens a stream
# without starting it.

BeforeDiscovery {
    $onWindows = $PSVersionTable.PSVersion.Major -lt 6 -or $IsWindows
    $compiler = if ($env:WINDIR) { Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe' } else { '' }
    $script:canRun = $onWindows -and $compiler -and (Test-Path -LiteralPath $compiler)
}

BeforeAll {
    $script:modulePath = Join-Path (Join-Path (Split-Path -Parent $PSScriptRoot) 'NoActivate') 'NoActivate.psd1'
    Import-Module $script:modulePath -Force
    $script:program = Join-Path $TestDrive 'noacttest.exe'
    $compiler = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    $built = & $compiler -nologo "-out:$script:program" (Join-Path $PSScriptRoot 'NoActTestProgram.cs') 2>&1
    if ($LASTEXITCODE -ne 0) { throw "The test program did not build: $built" }

    function New-ReportFolder([string]$Name) {
        $folder = Join-Path $TestDrive $Name
        New-Item -ItemType Directory -Path $folder -Force | Out-Null
        $folder
    }

    function Test-Alive([int]$Id) { [bool](Get-Process -Id $Id -ErrorAction SilentlyContinue) }

    function Wait-Until([scriptblock]$Condition, [int]$Seconds = 20) {
        $end = (Get-Date).AddSeconds($Seconds)
        while (-not (& $Condition) -and (Get-Date) -lt $end) { Start-Sleep -Milliseconds 50 }
        [bool](& $Condition)
    }

    # Runs the program in probe mode with no watcher and returns "muted" or "unmuted": what its session starts as.
    function Get-ProbeState([string]$Folder) {
        $info = New-Object System.Diagnostics.ProcessStartInfo($script:program, ('probe "{0}"' -f $Folder))
        $info.UseShellExecute = $false
        $info.CreateNoWindow = $true
        $probe = [System.Diagnostics.Process]::Start($info)
        if (-not $probe.WaitForExit(20000)) { $probe.Kill(); throw 'The probe did not finish.' }
        Get-Content -LiteralPath (Join-Path $Folder ('probe-{0}.txt' -f $probe.Id))
    }

    # The processes of a tone run that have started playing, by the files they write when they start.
    function Get-PlayingIds([string]$Folder) {
        @(Get-ChildItem -LiteralPath $Folder -Filter 'playing-*.txt' -ErrorAction SilentlyContinue |
            ForEach-Object { [int]($_.BaseName -replace '^playing-', '') })
    }

    function Get-ErrorModeOfHost {
        InModuleScope NoActivate { Initialize-NoActNative; $mode = [UppercutLabs.NoActivate.V1_1.NativeMethods]::SetMode(0); [void][UppercutLabs.NoActivate.V1_1.NativeMethods]::SetMode($mode); $mode }
    }

    $script:audioReady = $false
    try { $script:audioReady = (Get-ProbeState (New-ReportFolder 'audio-check')) -in 'muted', 'unmuted' } catch { $script:audioReady = $false }
}

AfterAll {
    Remove-Module NoActivate -ErrorAction SilentlyContinue
}

Describe 'Start-NoActivate -Mute on Windows' -Tag 'Integration' -Skip:(-not $canRun) {
    It 'mutes every audio session of the program and its child while they play' {
        if (-not $script:audioReady) { Set-ItResult -Skipped -Because 'there is no active playback device'; return }
        $folder = New-ReportFolder 'start-tone'
        $process = Start-NoActivate -Executable $script:program -ArgumentList @('tone', $folder, 'child') -NoConsole -Mute
        Wait-Until { (Get-PlayingIds $folder).Count -ge 2 -or $process.HasExited } | Should -BeTrue
        $ids = Get-PlayingIds $folder
        $ids.Count | Should -Be 2
        $ids | Should -Contain $process.Id

        $sessions = @(Get-NoActAudioSession -ProcessId $ids)
        foreach ($id in $ids) { @($sessions | Where-Object ProcessId -EQ $id).Count | Should -BeGreaterThan 0 }
        $sessions | ForEach-Object { $_.Muted | Should -BeTrue }

        $process.WaitForExit(30000) | Should -BeTrue
        $process.ExitCode | Should -Be 0
        foreach ($id in $ids) { Get-Content -LiteralPath (Join-Path $folder "tone-$id.txt") | Should -Match 'unmuted=0$' }

        # Windows saved the mute for this program's path when its streams ended, as the README says.
        Get-ProbeState $folder | Should -Be 'muted'
    }
}

Describe 'Invoke-OnPrivateDesktop on Windows' -Tag 'Integration' -Skip:(-not $canRun) {
    It 'mutes every audio session of the program and its child while they play' {
        if (-not $script:audioReady) { Set-ItResult -Skipped -Because 'there is no active playback device'; return }
        $folder = New-ReportFolder 'desktop-tone'
        $program = Join-Path $folder 'noacttest.exe'   # a path of its own, so the first test's saved mute is not in play
        Copy-Item -LiteralPath $script:program -Destination $program
        $runner = [powershell]::Create()
        [void]$runner.AddScript({
                param($Module, $Program, $Folder)
                Import-Module $Module
                Invoke-OnPrivateDesktop -Executable $Program -ArgumentList @('tone', $Folder, 'child') -Desktop 'noactivate-test-tone' -TimeoutSeconds 60 -Mute
            }).AddArgument($script:modulePath).AddArgument($program).AddArgument($folder)
        $handle = $runner.BeginInvoke()
        try {
            Wait-Until { (Get-PlayingIds $folder).Count -ge 2 -or $handle.IsCompleted } | Should -BeTrue
            $ids = Get-PlayingIds $folder
            $ids.Count | Should -Be 2
            $sessions = @(Get-NoActAudioSession -ProcessId $ids)
            foreach ($id in $ids) { @($sessions | Where-Object ProcessId -EQ $id).Count | Should -BeGreaterThan 0 }
            $sessions | ForEach-Object { $_.Muted | Should -BeTrue }
            $result = @($runner.EndInvoke($handle))
            @($runner.Streams.Warning) | Should -BeNullOrEmpty
        } finally { $runner.Dispose() }

        $result[-1] | Should -Match '^exit 0 pid \d+$'
        foreach ($id in $ids) { Get-Content -LiteralPath (Join-Path $folder "tone-$id.txt") | Should -Match 'unmuted=0$' }
    }

    It 'ends the program and its child at the timeout' {
        $folder = New-ReportFolder 'hang'
        $result = Invoke-OnPrivateDesktop -Executable $script:program -ArgumentList @('hang', $folder) -Desktop 'noactivate-test-hang' -TimeoutSeconds 2
        $result | Should -Match '^timeout, killed pid \d+$'
        $ids = (Get-Content -LiteralPath (Join-Path $folder 'hang.txt')) -split ' '
        $ids.Count | Should -Be 2
        foreach ($id in $ids) { Test-Alive $id | Should -BeFalse }
    }

    It 'ends a child that the program leaves behind when it exits' {
        $folder = New-ReportFolder 'orphan'
        $result = Invoke-OnPrivateDesktop -Executable $script:program -ArgumentList @('orphan', $folder) -Desktop 'noactivate-test-orphan' -TimeoutSeconds 30
        $result | Should -Match '^exit 0 pid \d+$'
        $child = ((Get-Content -LiteralPath (Join-Path $folder 'orphan.txt')) -split ' ')[1]
        Test-Alive $child | Should -BeFalse
    }

    It 'ends the whole tree when the PowerShell process running it dies' {
        $folder = New-ReportFolder 'host'
        $command = "Import-Module '$script:modulePath'; Invoke-OnPrivateDesktop -Executable '$script:program' -ArgumentList @('hang', '$folder') -Desktop 'noactivate-test-host' -TimeoutSeconds 300"
        $info = New-Object System.Diagnostics.ProcessStartInfo((Get-Process -Id $PID).Path, "-NoProfile -NonInteractive -Command $command")
        $info.UseShellExecute = $false
        $info.CreateNoWindow = $true
        $hostProcess = [System.Diagnostics.Process]::Start($info)
        try {
            Wait-Until { Test-Path -LiteralPath (Join-Path $folder 'hang.txt') } 60 | Should -BeTrue
            $ids = (Get-Content -LiteralPath (Join-Path $folder 'hang.txt')) -split ' '
            foreach ($id in $ids) { Test-Alive $id | Should -BeTrue }
        } finally {
            Stop-Process -Id $hostProcess.Id -Force -ErrorAction SilentlyContinue
        }
        Wait-Until { -not ((Test-Alive $ids[0]) -or (Test-Alive $ids[1])) } 10 | Should -BeTrue
    }

    It 'shows no error dialog for a crash and returns the exit code, leaving the caller''s error mode alone' {
        $folder = New-ReportFolder 'fault'
        $saved = InModuleScope NoActivate { Initialize-NoActNative; [UppercutLabs.NoActivate.V1_1.NativeMethods]::SetMode(0) }
        try {
            $clock = [System.Diagnostics.Stopwatch]::StartNew()
            $result = Invoke-OnPrivateDesktop -Executable $script:program -ArgumentList @('fault', $folder) -Desktop 'noactivate-test-fault' -TimeoutSeconds 120
            $clock.Stop()
            Get-ErrorModeOfHost | Should -Be 0
        } finally {
            InModuleScope NoActivate -Parameters @{ Mode = $saved } { param($Mode) [void][UppercutLabs.NoActivate.V1_1.NativeMethods]::SetMode($Mode) }
        }
        [uint32](Get-Content -LiteralPath (Join-Path $folder 'fault.txt')) -band 0x8003 | Should -Be 0x8003
        $result | Should -Match '^exit \d+ pid \d+$'
        $code = [uint32](($result -split ' ')[1])
        $code | Should -Not -BeIn @(0, 5)
        # A dialog would hold the crashed program until the timeout.
        $clock.Elapsed.TotalSeconds | Should -BeLessThan 30
    }

    It 'leaves the error mode to the caller under -AllowErrorDialogs' {
        $folder = New-ReportFolder 'fault-allowed'
        $saved = InModuleScope NoActivate { Initialize-NoActNative; [UppercutLabs.NoActivate.V1_1.NativeMethods]::SetMode(0) }
        try {
            # The program sees no SEM_NOGPFAULTERRORBOX, so it exits 5 instead of crashing.
            $result = Invoke-OnPrivateDesktop -Executable $script:program -ArgumentList @('fault', $folder) -Desktop 'noactivate-test-fault' -TimeoutSeconds 60 -AllowErrorDialogs
        } finally {
            InModuleScope NoActivate -Parameters @{ Mode = $saved } { param($Mode) [void][UppercutLabs.NoActivate.V1_1.NativeMethods]::SetMode($Mode) }
        }
        [uint32](Get-Content -LiteralPath (Join-Path $folder 'fault.txt')) -band 0x8003 | Should -Be 0
        $result | Should -Match '^exit 5 pid \d+$'
    }
}
