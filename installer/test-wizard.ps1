# Clicks through the visible wizard and saves a screenshot of each page.
# CI only. It never sends a code to the website.
param(
    [Parameter(Mandatory = $true)][string]$Setup,
    [Parameter(Mandatory = $true)][string]$Screenshots
)
$ErrorActionPreference = 'Stop'
if ($env:CI -ne 'true') { throw 'CI only.' }
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Windows.Forms, System.Drawing
New-Item -ItemType Directory -Force $Screenshots | Out-Null
$A = [System.Windows.Automation.AutomationElement]
$Descendants = [System.Windows.Automation.TreeScope]::Descendants
$All = [System.Windows.Automation.Condition]::TrueCondition
$shot = 0

function Get-Elements {
    $setups = Get-Process | Where-Object { $_.ProcessName -like 'RemoteBridge-Setup*' }
    foreach ($p in $setups) {
        $mine = New-Object System.Windows.Automation.PropertyCondition($A::ProcessIdProperty, $p.Id)
        foreach ($w in $A::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, $mine)) {
            $w
            $w.FindAll($Descendants, $All)
        }
    }
}
function Save-Shot([string]$Name) {
    $script:shot++
    $b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    $bmp = New-Object System.Drawing.Bitmap $b.Width, $b.Height
    [System.Drawing.Graphics]::FromImage($bmp).CopyFromScreen($b.Location, [System.Drawing.Point]::Empty, $b.Size)
    $s = New-Object System.Drawing.Bitmap $bmp, ([int]($b.Width*0.8)), ([int]($b.Height*0.8)); $ms = New-Object IO.MemoryStream; $s.Save($ms, [System.Drawing.Imaging.ImageFormat]::Jpeg); Write-Host "SHOT $Name $([Convert]::ToBase64String($ms.ToArray()))"
    $bmp.Save((Join-Path $Screenshots ('{0:d2}-{1}.png' -f $script:shot, $Name)))
}
# Delphi controls report no useful control type, so match on window class.
function Wait-Element([string]$Like, [string]$Class = '*') {
    for ($i = 0; $i -lt 60; $i++) {
        foreach ($e in Get-Elements) {
            try {
                if ($e.Current.Name -like $Like -and -not $e.Current.IsOffscreen -and
                    $e.Current.ClassName -like $Class) { return $e }
            } catch { }
        }
        Start-Sleep -Milliseconds 500
    }
    Save-Shot 'stuck'
    Get-Elements | ForEach-Object { try { Write-Output "$($_.Current.ClassName) '$($_.Current.Name)'" | Out-Host } catch { } }
    throw "not found: $Like"
}
function Click([string]$Like) {
    $b = Wait-Element $Like '*Button'
    # Posted, not invoked: Invoke would block while a message box is open.
    [Win]::PostMessage([IntPtr]$b.Current.NativeWindowHandle, 0xF5, [IntPtr]::Zero, [IntPtr]::Zero) | Out-Null
    Start-Sleep -Milliseconds 500
}
Add-Type -Namespace '' -Name Win -MemberDefinition '[DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint m, IntPtr w, IntPtr l); [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr SendMessage(IntPtr h, uint m, IntPtr w, string l);'

function Set-Code([string]$Text) {
    $edits = @(Get-Elements | Where-Object { $_.Current.ClassName -like '*Edit' -and -not $_.Current.IsOffscreen })
    $code = $edits | Sort-Object { $_.Current.BoundingRectangle.Top } | Select-Object -First 1
    if (-not $code) { throw 'no code field' }
    [Win]::SendMessage([IntPtr]$code.Current.NativeWindowHandle, 0x0C, [IntPtr]::Zero, $Text) | Out-Null
}

$dir = Join-Path $env:LOCALAPPDATA 'RemoteBridge'
Start-Process $Setup
try {
    Wait-Element 'Select Additional Tasks' | Out-Null
    Save-Shot 'tasks'
    Click '*Next*'
    Wait-Element '*Install' '*Button' | Out-Null
    Save-Shot 'ready'
    Click '*Install'
    Wait-Element 'Register this PC' | Out-Null
    Save-Shot 'register'

    Set-Code '123'
    Click '*Next*'
    Wait-Element '*code is 8 digits*' 'Static' | Out-Null
    Save-Shot 'bad-code'
    Click 'OK'

    Set-Code ''
    Click '*Next*'
    Wait-Element '*Finish' '*Button' | Out-Null
    Save-Shot 'finished'
    Click '*Finish'
    Write-Output 'ok: the wizard runs to the end and refuses a malformed code'
} finally {
    Get-Process | Where-Object { $_.ProcessName -like 'RemoteBridge-Setup*' } | ForEach-Object { $_.WaitForExit(10000) | Out-Null }
    if (Test-Path "$dir\unins000.exe") {
        Start-Process "$dir\unins000.exe" '/VERYSILENT', '/SUPPRESSMSGBOXES' -Wait
    }
}
