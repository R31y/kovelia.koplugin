param(
    [string]$Distribution = 'Ubuntu-24.04',
    [string]$User = 'esjdev'
)
$ErrorActionPreference = 'Stop'
$windowsScriptRoot = $PSScriptRoot.Replace('\', '/')
$scriptRootWsl = & wsl.exe -d $Distribution -u $User -- wslpath -a $windowsScriptRoot
if ($LASTEXITCODE -ne 0) { throw 'Unable to locate the project in WSL.' }
& wsl.exe -d $Distribution -u $User -- bash "$scriptRootWsl/run-emulator.sh"
exit $LASTEXITCODE
