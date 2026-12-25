# Installs, checks and uninstalls a built setup exe. For CI only: it deletes
# this user's RemoteBridge registration.
param(
    [Parameter(Mandatory = $true)][string]$Setup,
    [string]$ExtensionId = ''
)
$ErrorActionPreference = 'Stop'
if ($env:CI -ne 'true') { throw 'This wipes the RemoteBridge registration of the current user; CI only.' }

$dir = Join-Path $env:LOCALAPPDATA 'RemoteBridge'
$runKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$nativeKeys = 'HKCU:\Software\Google\Chrome\NativeMessagingHosts\com.remotebridge.host',
              'HKCU:\Software\Microsoft\Edge\NativeMessagingHosts\com.remotebridge.host'

function Check([string]$What, [bool]$Ok) {
    if (-not $Ok) { throw "FAILED: $What" }
    Write-Output "ok: $What"
}
function Invoke-Exe([string]$Exe, [string[]]$Arguments) {
    $p = Start-Process -FilePath $Exe -ArgumentList $Arguments -PassThru
    if (-not $p.WaitForExit(120000)) { $p.Kill(); throw "timed out: $Exe $Arguments" }
    $p.ExitCode
}
function Get-RunValue { (Get-ItemProperty $runKey -ErrorAction SilentlyContinue).RemoteBridge }

$silent = '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART'

# A registration whose key is gone: the owner removed the device on the website.
New-Item -ItemType Directory -Force $dir | Out-Null
Set-Content "$dir\device-id.txt" 'b272579b-39b9-49e6-8cfe-f002a0944821'
Set-Content "$dir\unattended.txt" 'on'

Check 'installs without the autostart task' ((Invoke-Exe $Setup ($silent + '/TASKS=""')) -eq 0)
Check 'does not start at sign-in' ($null -eq (Get-RunValue))
Check 'installs over itself with autostart' ((Invoke-Exe $Setup ($silent + '/TASKS="autostart"')) -eq 0)
Check 'starts at sign-in' ((Get-RunValue) -eq "`"$dir\rb-host.exe`" run")
foreach ($f in 'rb-host.exe', 'rb-native-host.exe', 'rb-host.version', 'remotebridge.ico') {
    Check "has $f" (Test-Path "$dir\$f")
}
Check 'keeps the existing device id' (Test-Path "$dir\device-id.txt")
$shortcut = Join-Path ([Environment]::GetFolderPath('Programs')) 'RemoteBridge.lnk'
Check 'has a Start menu entry' (Test-Path $shortcut)
Check 'an id without its key is not registered' ((Invoke-Exe "$dir\rb-host.exe" 'is-enrolled') -ne 0)

if ($ExtensionId) {
    foreach ($key in $nativeKeys) {
        $m = Get-Content (Get-ItemProperty $key).'(default)' -Raw | ConvertFrom-Json
        Check "extension link in $key" ($m.path -eq "$dir\rb-native-host.exe" -and
            $m.allowed_origins -contains "chrome-extension://$ExtensionId/")
    }
}

# While the host's mutex is held, setup must refuse and not touch the host.
$mutex = New-Object System.Threading.Mutex($false, 'Local\RemoteBridgeHost')
Check 'refuses to install over a running host' ((Invoke-Exe $Setup $silent) -ne 0)
$mutex.Dispose()

Check 'uninstalls' ((Invoke-Exe "$dir\unins000.exe" $silent) -eq 0)
for ($i = 0; $i -lt 60 -and (Test-Path $dir); $i++) { Start-Sleep -Milliseconds 500 }
if (Test-Path $dir) { Get-ChildItem -Recurse $dir | Out-String | Write-Output }
Check 'leaves no files' (-not (Test-Path $dir))
Check 'leaves no autostart' ($null -eq (Get-RunValue))
Check 'leaves no Start menu entry' (-not (Test-Path $shortcut))
foreach ($key in $nativeKeys) { Check "leaves no $key" (-not (Test-Path $key)) }
