@echo off
setlocal DisableDelayedExpansion
rem Only literal built-in commands below. No script file, input, or profile.
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -NonInteractive -Command ^
  "$ErrorActionPreference = 'Stop'; $WarningPreference = 'SilentlyContinue'; $env:PSModulePath = $PSHOME + '\Modules';" ^
  "$report = [ordered]@{x64 = [Environment]::Is64BitOperatingSystem; nvidia = 'unavailable'; gpus = @(); dpapi = 'unavailable'; linkGbps = @()};" ^
  "try {" ^
  "  $dirs = @([Environment]::SystemDirectory, ([Environment]::GetFolderPath('ProgramFiles') + '\NVIDIA Corporation\NVSMI'));" ^
  "  foreach ($dir in $dirs) {" ^
  "    $exe = $dir + '\nvidia-smi.exe';" ^
  "    if (-not [IO.File]::Exists($exe)) { continue };" ^
  "    $rows = & $exe '--query-gpu=name,driver_version,memory.total' '--format=csv,noheader,nounits' 2>$null;" ^
  "    if ($LASTEXITCODE -ne 0) { continue };" ^
  "    foreach ($row in $rows) {" ^
  "      if ($row -match '^([^,]+),\s*([0-9]{1,4}\.[0-9]{1,4}),\s*([0-9]{1,7})\s*$') {" ^
  "        $report.gpus += [ordered]@{rtx4080super = ($Matches[1].Trim() -eq 'NVIDIA GeForce RTX 4080 SUPER'); driver = $Matches[2]; vramMiB = [int]$Matches[3]}" ^
  "      }" ^
  "    };" ^
  "    if ($report.gpus.Count) { $report.nvidia = 'ok'; break }" ^
  "  }" ^
  "} catch {};" ^
  "try {" ^
  "  Add-Type -AssemblyName System.Security; $rng = [Security.Cryptography.RandomNumberGenerator]::Create(); $bytes = [byte[]]::new(32);" ^
  "  try {" ^
  "    $rng.GetBytes($bytes);" ^
  "    $sealed = [Security.Cryptography.ProtectedData]::Protect($bytes, $null, 'CurrentUser');" ^
  "    $plain = [Security.Cryptography.ProtectedData]::Unprotect($sealed, $null, 'CurrentUser');" ^
  "    $same = $plain.Length -eq $bytes.Length;" ^
  "    for ($i = 0; $same -and $i -lt $bytes.Length; $i++) { $same = $bytes[$i] -eq $plain[$i] };" ^
  "    if ($same) { $report.dpapi = 'ok' }" ^
  "  } finally { $rng.Dispose(); [Array]::Clear($bytes, 0, $bytes.Length); if ($plain) { [Array]::Clear($plain, 0, $plain.Length) } }" ^
  "} catch {};" ^
  "try {" ^
  "  foreach ($nic in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {" ^
  "    if ($nic.OperationalStatus -eq 'Up' -and $nic.NetworkInterfaceType -in 'Ethernet','Wireless80211','GigabitEthernet','FastEthernetFx','FastEthernetT' -and $nic.Speed -gt 0) {" ^
  "      $report.linkGbps += $nic.Speed / 1000000000.0" ^
  "    }" ^
  "  }" ^
  "} catch {};" ^
  "$report | ConvertTo-Json -Depth 4 -Compress" 2>nul
if errorlevel 1 (
    echo LUMA_PRECHECK_UNAVAILABLE
    echo Press any key to close.
    pause >nul
    exit /b 1
)
echo Press any key to close.
pause >nul
exit /b 0
