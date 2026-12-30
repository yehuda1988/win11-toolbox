# Fails when the script calls a command that does not exist.
#
# A typo like `Log` where the function is `Write-Log` only shows up at runtime, on the one
# code path that reaches it, and often only on a machine that hits that branch. This walks
# the script's syntax tree, collects every command it invokes, and resolves each one against
# the functions defined in the script plus the commands available on this Windows runner.

$ErrorActionPreference = 'Stop'
$script = Join-Path (Split-Path -Parent $PSScriptRoot) 'Win11Toolbox.ps1'
$tokens = $null
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $script), [ref]$tokens, [ref]$errors)
if ($errors.Count -gt 0) { Write-Host "parse errors: $($errors.Count)"; exit 1 }

$defined = @{}
$ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) |
    ForEach-Object { $defined[$_.Name.ToLowerInvariant()] = $true }

$called = @{}
$ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object {
    $name = $null
    try { $name = $_.GetCommandName() } catch { }
    if (-not $name) { return }
    $name = $name.Trim()
    if ($name.Length -eq 0) { return }
    if ($name -match '[\\/:]') { return }          # a path to an executable, not a command name
    $called[$name.ToLowerInvariant()] = $name
}

$isWindowsRunner = ($PSVersionTable.PSVersion.Major -lt 6) -or $IsWindows
if (-not $isWindowsRunner) {
    Write-Host ("not a Windows runner: collected " + $called.Count + " command names, resolution skipped")
    exit 0
}

$unknown = @()
foreach ($key in $called.Keys) {
    if ($defined.ContainsKey($key)) { continue }
    $cmd = Get-Command -Name $called[$key] -ErrorAction SilentlyContinue
    if ($null -eq $cmd) { $unknown += $called[$key] }
}

Write-Host ("commands called: " + $called.Count + ", defined in script: " + $defined.Count)
if ($unknown.Count -gt 0) {
    Write-Host ("UNDEFINED COMMANDS: " + (($unknown | Sort-Object) -join ', '))
    exit 1
}
Write-Host 'All called commands resolve.'
