# Pester 5 tests for vmfs-attach.ps1. The script itself is never run: single
# functions are taken from its syntax tree, and everything that could reach WSL,
# a disk or the keyboard is replaced first.
#   Invoke-Pester tests/attach-decisions.Tests.ps1
# Set VMFS_ATTACH_SCRIPT to test another copy of the script.
BeforeAll {
  $path = $env:VMFS_ATTACH_SCRIPT
  if (-not $path) { $path = Join-Path $PSScriptRoot '../vmfs-attach.ps1' }
  $path = (Resolve-Path $path).Path
  $text = [IO.File]::ReadAllText($path)
  $errs = $null
  $ast  = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$errs)

  function Wsl        { throw 'not mocked: Wsl' }
  function WslScript  { throw 'not mocked: WslScript' }
  function Get-DriveMountState { throw 'not mocked: Get-DriveMountState' }
  function Get-Disk   { param($Number) throw 'not mocked: Get-Disk' }
  function Set-Disk   { param($Number, $IsOffline, $IsReadOnly, $ErrorAction) throw 'not mocked: Set-Disk' }
  function Ask        { throw 'not mocked: Ask' }

  $wanted = 'Human', 'Inf', 'Ok', 'Note', 'Bad', 'Get-SampleVerdict', 'Get-TestExitCode', 'Test-VmfsFileSystem',
    'Get-MountState', 'Get-RunningCopy', 'Show-RunningCopy', 'Dismount-Datastore', 'Test-ReadyToDetach', 'Clear-OldMount',
    'Test-Destination', 'Invoke-Step', 'OkDid', 'Protect-WindowsDisk', 'Protect-WslDisk', 'Invoke-DiskOnline',
    'Invoke-DatastoreInspector'
  foreach ($f in $ast.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
    if ($f.Name -in $wanted) { . ([scriptblock]::Create($f.Extent.Text)) }
  }

  # Runs a block and returns what it printed, in $said, and its value, in $value.
  function Read-Run ([scriptblock] $Block) {
    $all = @(& $Block 6>&1)
    $script:said  = (@($all | Where-Object { $_ -is [System.Management.Automation.InformationRecord] }) -join "`n")
    $script:value = @($all | Where-Object { $_ -isnot [System.Management.Automation.InformationRecord] })
  }
}

Describe 'the script' {
  It 'parses' { $errs.Count | Should -Be 0 }
  It 'has no colour variable that runs into the next word' {
    $text -cmatch '\$(RS|BD|DIM|RD|GR|YL|CY|MG|WH)[A-Za-z0-9_]' | Should -BeFalse
  }
  It 'does not enter the mount namespace of other processes' { $text.Contains('nsenter') | Should -BeFalse }
}

Describe 'the sample read test' {
  BeforeEach {
    $script:info = @{
      mounted = $true; healthy = $true; errors = @(); directories_count = 2; files_count = 9
      system_files = @{ '.vh.sf' = @{ exists = $true; readable = $true; size = 4096 } }
      descriptors_ok = 4; descriptors_err = 0; io_test_ok = 2; io_test_err = 0
      bytes_read = 2MB; bytes_total = 440GB
    }
    Mock Wsl { '' }
    Mock WslScript { $script:info | ConvertTo-Json -Depth 5 }
  }
  It 'says what was read and what was not' {
    Read-Run { Test-VmfsFileSystem -Path /mnt/vmfs }
    $value | Should -Be @($true)
    $said  | Should -Match 'sample reads passed'
    $said  | Should -Match '2\.0M of 440G read'
    $said  | Should -Match 'finished ddrescue map'
    $said  | Should -Not -Match '100%|FULLY RECOVERABLE|Integrity'
  }
  It 'fails when <why>' -ForEach @(
    @{ why = 'a read failed';             set = @{ healthy = $false; errors = @('x') } }
    @{ why = 'the path is not a mount';   set = @{ mounted = $false } }
    @{ why = 'no file content was read';  set = @{ descriptors_ok = 0; io_test_ok = 0 } }
  ) {
    foreach ($k in $set.Keys) { $script:info[$k] = $set[$k] }
    Read-Run { Test-VmfsFileSystem -Path /mnt/vmfs }
    $value | Should -Be @($false)
    $said  | Should -Not -Match 'passed'
  }
  It 'does not pass when nothing is mounted' {
    Read-Run { Test-VmfsFileSystem -Path /mnt/vmfs -Simulated }
    $value | Should -Be @($false)
    Should -Invoke WslScript -Times 0
  }
  It 'exits 1 unless it passed or only a plan was asked for' {
    Get-TestExitCode $true  $false | Should -Be 0
    Get-TestExitCode $false $false | Should -Be 1
    Get-TestExitCode $false ([switch]$true) | Should -Be 0
  }
  It 'has its result used at both places that run it' {
    $text.Contains('$null = Test-VmfsFileSystem') | Should -BeFalse
    [regex]::Matches($text, 'Return-OrExit \(Get-TestExitCode \(\$testOk -and \$inspectOk\) \$DryRun\)').Count | Should -Be 2
  }
}

Describe 'the inspector' {
  BeforeEach { Mock WslScript { throw 'nothing should be read' }; Mock Get-MountState { 'FREE' } }
  It 'invents nothing in a dry run' {
    Read-Run { Invoke-DatastoreInspector -Path /mnt/vmfs -Simulated }
    $value | Should -Be @($true)
    $said  | Should -Match 'would list'
    $said  | Should -Not -Match 'Example|copy command'
  }
  It 'fails when the datastore cannot be read' {
    Read-Run { Invoke-DatastoreInspector -Path /mnt/vmfs }
    $value | Should -Be @($false)
    $said  | Should -Match 'No folders could be read'
  }
}

Describe 'the mount state' {
  It 'reads "<out>" as <state>' -ForEach @(
    @{ out = 'NOTAB';  state = 'FREE' }
    @{ out = 'LS=0';   state = 'LIVE' }
    @{ out = 'LS=2';   state = 'STALE' }
    @{ out = 'LS=124'; state = 'BUSY' }   # timed out
    @{ out = '';       state = 'BUSY' }   # no answer from WSL
  ) {
    Mock WslScript { $out }
    Mock Wsl { $out }
    Get-MountState /mnt/vmfs | Should -Be $state
  }
}

Describe 'the check for running copies' {
  It 'lists them' {
    Mock WslScript { 'COPY ddrescue (pid 7)', 'SCANNED' }
    Get-RunningCopy | Should -Be 'ddrescue (pid 7)'
  }
  It 'finds none' {
    Mock WslScript { 'SCANNED' }
    @(Get-RunningCopy).Count | Should -Be 0
  }
  It 'does not report "none" when it could not look' {
    Mock WslScript { 'bash: error' }
    @(Get-RunningCopy).Count | Should -Be 1
  }
}

Describe 'detach' {
  BeforeEach {
    Mock Get-RunningCopy { }
    Mock WslScript { 'GONE' }
  }
  It 'goes ahead after a clean unmount' {
    Read-Run { Test-ReadyToDetach /mnt/vmfs $false $false }
    $value | Should -Be @($true)
  }
  It 'stops during a copy, without trying to unmount' {
    Mock Get-RunningCopy { 'ddrescue (pid 7)' }
    Read-Run { Test-ReadyToDetach /mnt/vmfs $false $false }
    $value | Should -Be @($false)
    $said  | Should -Match 'not detached'
    Should -Invoke WslScript -Times 0
  }
  It 'stops when the unmount gives "<out>"' -ForEach @(@{ out = 'HELD' }, @{ out = 'SERVED' }, @{ out = '' }) {
    Mock WslScript { $out }
    Read-Run { Test-ReadyToDetach /mnt/vmfs $false $false }
    $value | Should -Be @($false)
  }
  It 'goes ahead with -Force and says what that does' {
    Mock WslScript { 'HELD' }
    Read-Run { Test-ReadyToDetach /mnt/vmfs $true $false }
    $value | Should -Be @($true)
    $said  | Should -Match 'detaching anyway'
  }
  It 'unmounts nothing in a dry run' {
    Read-Run { Test-ReadyToDetach /mnt/vmfs $false $true }
    $value | Should -Be @($true)
    Should -Invoke WslScript -Times 0
  }
}

Describe 'clearing an old mount' {
  BeforeEach {
    Mock WslScript { }
    Mock Get-MountState { 'FREE' }
    Mock Get-RunningCopy { }
    Mock Ask { 'y' }
  }
  It 'never ends vmfs6-fuse during a copy, even with -Force and -Yes' {
    $Force = $true; $Yes = $true
    Mock Get-RunningCopy { 'rsync (pid 7)' }
    Read-Run { Clear-OldMount /mnt/vmfs }
    $value | Should -Be @($false)
    Should -Invoke WslScript -Times 0
  }
  It 'leaves the mount when the answer is no' {
    Mock Ask { 'n' }
    Read-Run { Clear-OldMount /mnt/vmfs }
    $value | Should -Be @($false)
    Should -Invoke WslScript -Times 0
  }
  It 'looks again after the question, in case a copy started' {
    $script:looks = 0
    Mock Get-RunningCopy { $script:looks++; if ($script:looks -gt 1) { 'rsync (pid 7)' } }
    Read-Run { Clear-OldMount /mnt/vmfs }
    $value | Should -Be @($false)
    Should -Invoke WslScript -Times 0
  }
  It 'takes -Yes as no' {
    $Yes = $true
    Mock Ask { $args[1] }
    Read-Run { Clear-OldMount /mnt/vmfs }
    $value | Should -Be @($false)
    $said  | Should -Match 'umount /mnt/vmfs'
    Should -Invoke WslScript -Times 0
  }
  It 'does not force a mount that still works' {
    Mock Dismount-Datastore { $false }
    Read-Run { Clear-OldMount /mnt/vmfs -Live }
    $value | Should -Be @($false)
    Should -Invoke Dismount-Datastore -Times 1 -Exactly
    Should -Invoke WslScript -Times 0
  }
  It 'clears it after a yes' {
    Read-Run { Clear-OldMount /mnt/vmfs }
    $value | Should -Be @($true)
    Should -Invoke WslScript -Times 1 -Exactly
  }
}

Describe 'the destination check' {
  BeforeEach {
    Mock Get-RunningCopy { }
    Mock WslScript { }
  }
  It 'accepts a mounted drive and changes nothing' {
    Mock Get-DriveMountState { 'READY' }
    Read-Run { Test-Destination /mnt/d/restore }
    $value | Should -Be @($true)
    Should -Invoke Get-DriveMountState -ParameterFilter { $args -contains '/mnt/d' }
    Should -Invoke WslScript -Times 0
  }
  It 'mounts a missing drive at /mnt/d, not over the folder' {
    $script:looks = 0
    Mock Get-DriveMountState { $script:looks++; if ($script:looks -gt 1) { 'READY' } else { 'NONE' } }
    Read-Run { Test-Destination /mnt/d/restore }
    $value | Should -Be @($true)
    Should -Invoke WslScript -Times 1 -Exactly -ParameterFilter { "$args" -match "drvfs 'D:' '/mnt/d'$" -and "$args" -notmatch 'umount' }
  }
  It 'does not accept a plain folder when the drive is gone' {
    Mock Get-DriveMountState { 'NONE' }
    Read-Run { Test-Destination /mnt/d }
    $value | Should -Be @($false)
    $said  | Should -Match 'Do not copy there yet'
  }
  It 'leaves <state> alone' -ForEach @(@{ state = 'SLOW' }, @{ state = 'OTHER' }, @{ state = 'UNKNOWN' }) {
    Mock Get-DriveMountState { $state }
    Read-Run { Test-Destination /mnt/d }
    $value | Should -Be @($false)
    Should -Invoke WslScript -Times 0
  }
  It 'never unmounts a drive that returns errors' {
    Mock Get-DriveMountState { 'DEAD' }
    Read-Run { Test-Destination /mnt/d }
    $value | Should -Be @($false)
    $said  | Should -Match 'left alone'
    Should -Invoke WslScript -Times 0
  }
  It 'does not mount during a copy' {
    Mock Get-DriveMountState { 'NONE' }
    Mock Get-RunningCopy { 'rsync (pid 7)' }
    Read-Run { Test-Destination /mnt/d }
    $value | Should -Be @($false)
    Should -Invoke WslScript -Times 0
  }
  It 'does not take /mnt/data for drive D' {
    Read-Run { Test-Destination /mnt/data }
    $value | Should -Be @($false)
    Should -Invoke WslScript -Times 0
  }
}

Describe 'the read-only flag in Windows' {
  It 'reports read-only when Windows does' {
    Mock Set-Disk { }
    Mock Get-Disk { [pscustomobject]@{ IsReadOnly = $true } }
    Read-Run { Protect-WindowsDisk 3 }
    $value | Should -Be @($true)
    $said  | Should -Match 'Set-Disk -Number 3 -IsReadOnly \$false'
    Should -Invoke Set-Disk -Times 1 -Exactly -ParameterFilter { $Number -eq 3 -and $IsReadOnly -eq $true }
  }
  It 'carries on without claiming it when Windows refuses' {
    Mock Set-Disk { throw 'removable media' }
    Mock Get-Disk { [pscustomobject]@{ IsReadOnly = $false } }
    Read-Run { Protect-WindowsDisk 3 }
    $value | Should -Be @($false)
    $said  | Should -Match 'does not report disk 3 as read-only'
  }
  It 'does not claim it when the call works but the flag stays off' {
    Mock Set-Disk { }
    Mock Get-Disk { [pscustomobject]@{ IsReadOnly = $false } }
    Read-Run { Protect-WindowsDisk 3 }
    $value | Should -Be @($false)
  }
}

Describe 'the read-only flag in WSL' {
  It 'gives <want> for "<out>"' -ForEach @(
    @{ want = $true;  out = @('RO sde=1', 'RO sde8=1') }
    @{ want = $false; out = @('RO sde=1', 'RO sde8=0') }
    @{ want = $false; out = @('RO sde=') }
    @{ want = $false; out = @() }
    @{ want = $false; out = @('NOTUSB') }
  ) {
    Mock WslScript { $out }
    Read-Run { Protect-WslDisk sde }
    $value | Should -Be @($want)
  }
}

Describe 'bringing a disk online' {
  BeforeEach {
    $script:one = [pscustomobject]@{ Number = 3; FriendlyName = 'Test Drive'; Size = 500GB }
    $script:two = [pscustomobject]@{ Number = 4; FriendlyName = 'Other Drive'; Size = 1TB }
    Mock Set-Disk { }
    Mock Protect-WindowsDisk { $true }
  }
  It 'names the disk in the question, and no is the default' {
    Mock Ask { 'n' }
    Read-Run { Invoke-DiskOnline @($one) -1 }
    $value | Should -Be @($false)
    Should -Invoke Ask -Times 1 -Exactly -ParameterFilter { "$args" -match 'disk 3 \(Test Drive, 500G\).* n$' }
    Should -Invoke Set-Disk -Times 0
  }
  It 'sets it read-only and brings it online after a yes' {
    Mock Ask { 'y' }
    Read-Run { Invoke-DiskOnline @($one) -1 }
    $value | Should -Be @($true)
    Should -Invoke Protect-WindowsDisk -Times 1 -Exactly
    Should -Invoke Set-Disk -Times 1 -Exactly -ParameterFilter { $Number -eq 3 -and $IsOffline -eq $false }
  }
  It 'leaves it offline when it cannot be set read-only' {
    Mock Ask { 'y' }
    Mock Protect-WindowsDisk { $false }
    Read-Run { Invoke-DiskOnline @($one) 3 }
    $value | Should -Be @($false)
    Should -Invoke Set-Disk -Times 0
  }
  It 'with -Yes, needs the disk number' {
    $Yes = $true
    Mock Ask { $args[1] }
    Read-Run { Invoke-DiskOnline @($one) -1 }
    $value | Should -Be @($false)
    Should -Invoke Set-Disk -Times 0
    Read-Run { Invoke-DiskOnline @($one) 3 }
    $value | Should -Be @($true)
  }
  It 'touches neither of two disks unless one is chosen' {
    Mock Ask { $args[1] }
    Read-Run { Invoke-DiskOnline @($one, $two) -1 }
    $value | Should -Be @($false)
    Should -Invoke Set-Disk -Times 0
  }
}

Describe 'detach and the Windows disk' {
  It 'brings a disk online only in the function that asks' {
    [regex]::Matches($text, 'Set-Disk [^\r\n]*-IsOffline \$false -ErrorAction').Count | Should -Be 1
    [regex]::Matches($text, '\{ Set-Disk [^\r\n]*-IsOffline \$false').Count | Should -Be 1
    $text.Contains('if ($off.Count -and $Online) {') | Should -BeTrue
  }
}
