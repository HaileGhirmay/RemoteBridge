# Signs files with the certificate in CODESIGN_PFX_BASE64 / CODESIGN_PFX_PASSWORD.
param([Parameter(Mandatory = $true)][string[]]$Files)
$ErrorActionPreference = 'Stop'
$pfx = Join-Path $env:RUNNER_TEMP 'codesign.pfx'
[IO.File]::WriteAllBytes($pfx, [Convert]::FromBase64String($env:CODESIGN_PFX_BASE64))
try {
    $signtool = Get-ChildItem 'C:\Program Files (x86)\Windows Kits\10\bin\*\x64\signtool.exe' |
        Sort-Object FullName | Select-Object -Last 1 -ExpandProperty FullName
    & $signtool sign /f $pfx /p $env:CODESIGN_PFX_PASSWORD /fd sha256 `
        /tr http://timestamp.digicert.com /td sha256 @Files
    if ($LASTEXITCODE -ne 0) { throw 'signing failed' }
} finally {
    Remove-Item $pfx
}
