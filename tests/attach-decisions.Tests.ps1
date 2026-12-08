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
  function Ask        { throw 'not mocked: Ask' }

  $wanted = 'Human', 'Inf', 'Ok', 'Note', 'Bad', 'Get-SampleVerdict', 'Get-TestExitCode', 'Test-VmfsFileSystem'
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
    [regex]::Matches($text, 'Return-OrExit \(Get-TestExitCode \$testOk \$DryRun\)').Count | Should -Be 2
  }
}
