<#
.SYNOPSIS
    Deploy a Windows 11 VM on Hyper-V, fully unattended (disk, edition, EULA,
    LOCAL account + password, autologon, optional RDP) via an autounattend.xml
    answer-file ISO. Interactive, sensible defaults.

.DESCRIPTION
    A guided, menu-driven tool that will:
      1. Check prerequisites (Admin, Hyper-V).
      2. Ask you: VM name, generation, vCPUs, RAM, disk size, storage path,
         switch, Windows edition (Home/Pro), local username + password,
         computer name, and whether to enable Remote Desktop.
      3. Get the Windows 11 ISO: use one you already have, or auto-fetch the
         OFFICIAL Microsoft consumer ISO download link via Fido and stream it.
      4. Build a tiny "UNATTEND" ISO carrying an autounattend.xml that installs
         Windows with ZERO clicks: wipes the disk, skips the TPM/SecureBoot/RAM
         checks, accepts the EULA, creates a LOCAL admin (no Microsoft account),
         sets autologon, names the machine, (optional) turns on RDP.
      5. Create the Hyper-V VM: Gen2 UEFI + vTPM + Secure Boot ON (native Win11),
         or Gen1 BIOS. Attach the install ISO + the unattend ISO, boot from DVD.
      6. Power it on. Setup runs itself and lands you on the desktop.

.NOTES
    One-liner:         irm https://github.com/PhilippRieth/windows11-hyperv-deploy/releases/latest/download/Deploy-Windows11VM.ps1 | iex
                       (from a normal shell - offers a review, then elevates via UAC)
    Run it:            .\Deploy-Windows11VM.ps1
    Or dot-source it:  . .\Deploy-Windows11VM.ps1   then call:  Deploy-Windows11HyperVVM
    Requires: Windows 10/11 or Server with Hyper-V, PowerShell 5.1+ (pwsh 7 ok),
              Administrator rights, and internet access (for Fido auto-download).

    SECURITY: the local account password is written in plain text inside the
    autounattend.xml on the UNATTEND ISO (this is how Windows Setup consumes it).
    The script ejects + deletes that ISO for you if you let it wait for first
    boot; otherwise eject it yourself once you're on the desktop (see the end).
#>

# ----------------------------------------------------------------------------
#  Pretty output helpers
# ----------------------------------------------------------------------------
$script:LogFile = $null
function Add-Log {
    param([string]$Text,[string]$Level='INFO')
    if (-not $script:LogFile) { return }
    try {
        ("{0} [{1,-5}] {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Text) |
            Add-Content -Path $script:LogFile -Encoding UTF8 -ErrorAction Stop
    } catch { }
}
function Initialize-Log {
    param([string]$Directory)
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $path  = Join-Path $Directory ("Deploy-Windows11VM_{0}.log" -f $stamp)
    try {
        "==== Deploy-Windows11VM log - started $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') ====" |
            Out-File -FilePath $path -Encoding UTF8 -ErrorAction Stop
        $script:LogFile = $path
        Add-Log "Log file: $path"
        Add-Log "Host: $env:COMPUTERNAME  User: $env:USERNAME  PSVersion: $($PSVersionTable.PSVersion)"
        return $path
    } catch {
        Write-Warn "Could not create a log file in '$Directory' ($($_.Exception.Message)); continuing without one."
        $script:LogFile = $null
        return $null
    }
}
# Glyphs are built from char codes so this file stays pure ASCII (Windows
# PowerShell 5.1 misreads UTF-8 scripts without a BOM). Terminals that can't be
# trusted with box drawing (old conhost fonts) get a plain ASCII set instead.
$script:Fancy = [bool]($env:WT_SESSION -or $env:TERM_PROGRAM -or $env:ConEmuANSI -eq 'ON')
$script:G = if ($script:Fancy) {
    @{ TL=[char]0x256D; TR=[char]0x256E; BL=[char]0x2570; BR=[char]0x256F; H=[char]0x2500; V=[char]0x2502
       Ok=[char]0x2713; Bad=[char]0x2717; Dot=[char]0x00B7; Ptr=[char]0x276F; Q='?' }
} else {
    @{ TL='+'; TR='+'; BL='+'; BR='+'; H='-'; V='|'; Ok='+'; Bad='x'; Dot='-'; Ptr='>'; Q='?' }
}
$script:TotalSteps = 7
$script:Version    = '1.2.1'

function Get-ShortPath { param([string]$Path) if ($Path) { $Path.Replace($env:USERPROFILE, '~') } }
function Get-LineWidth { try { [Math]::Max(40, [Console]::WindowWidth - 1) } catch { 100 } }

function Write-Banner {
    param([string]$Title,[string]$Subtitle)
    $G = $script:G
    $w = [Math]::Max($Title.Length, $Subtitle.Length) + 6
    Write-Host ""
    Write-Host ("  " + $G.TL + ([string]$G.H * $w) + $G.TR) -ForegroundColor DarkCyan
    Write-Host ("  " + $G.V + "   ") -ForegroundColor DarkCyan -NoNewline
    Write-Host $Title.PadRight($w - 3) -ForegroundColor White -NoNewline
    Write-Host $G.V -ForegroundColor DarkCyan
    if ($Subtitle) {
        Write-Host ("  " + $G.V + "   ") -ForegroundColor DarkCyan -NoNewline
        Write-Host $Subtitle.PadRight($w - 3) -ForegroundColor Gray -NoNewline
        Write-Host $G.V -ForegroundColor DarkCyan
    }
    Write-Host ("  " + $G.BL + ([string]$G.H * $w) + $G.BR) -ForegroundColor DarkCyan
    Add-Log "=== $Title ==="
}
function Write-Step {
    param([int]$N,[string]$Text)
    $label = " {0}/{1} " -f $N, $script:TotalSteps
    $tail  = [Math]::Max(3, [Math]::Min(64, (Get-LineWidth)) - $label.Length - $Text.Length - 6)
    Write-Host ""
    Write-Host "  " -NoNewline
    Write-Host $label -ForegroundColor Black -BackgroundColor DarkCyan -NoNewline
    Write-Host "  $Text " -ForegroundColor White -NoNewline
    Write-Host ([string]$script:G.H * $tail) -ForegroundColor DarkGray
    Add-Log "STEP $N - $Text"
}
function Write-Mark { param([string]$Mark,[ConsoleColor]$Color,[string]$T,[ConsoleColor]$TextColor='Gray')
    Write-Host ("    " + $Mark + " ") -ForegroundColor $Color -NoNewline; Write-Host $T -ForegroundColor $TextColor }
function Write-Info { param([string]$T) Write-Mark $script:G.Dot DarkGray $T Gray;  Add-Log $T }
function Write-Ok   { param([string]$T) Write-Mark $script:G.Ok  Green    $T Gray;  Add-Log "OK: $T" }
function Write-Warn { param([string]$T) Write-Mark '!'           Yellow   $T Yellow; Add-Log $T 'WARN' }
function Write-Err  { param([string]$T) Write-Mark $script:G.Bad Red      $T Red;    Add-Log $T 'ERROR' }

function Write-HashCheck {
    # Shows expected vs actual SHA256 under a pass/fail line. Returns $true on match.
    param([string]$Label,[string]$Expected,[string]$Actual)
    $e = ([string]$Expected).Trim().ToUpper(); $a = ([string]$Actual).Trim().ToUpper()
    $ok = [bool]$e -and $e -eq $a
    if ($ok) { Write-Ok $Label } else { Write-Err $Label }
    Write-Host ("        expected  " + $(if ($e) { $e } else { '(none)' })) -ForegroundColor DarkGray
    Write-Host ("        actual    " + $a) -ForegroundColor $(if ($ok) { 'DarkGray' } else { 'Red' })
    Add-Log "$Label expected=$e actual=$a match=$ok"
    return $ok
}
function Write-Panel {
    # Rounded box with a title and aligned key/value rows.
    param([string]$Title,[System.Collections.Specialized.OrderedDictionary]$Rows,[ConsoleColor]$Color='DarkCyan')
    $G  = $script:G
    $kw = ($Rows.Keys | ForEach-Object { $_.Length } | Measure-Object -Maximum).Maximum
    $vmax = [Math]::Max(10, (Get-LineWidth) - $kw - 12)
    $vals = @{}
    foreach ($k in $Rows.Keys) {
        $v = [string]$Rows[$k]
        if ($v.Length -gt $vmax) { $v = '...' + $v.Substring($v.Length - $vmax + 3) }
        $vals[$k] = $v
    }
    $w = [Math]::Max(($vals.Values | ForEach-Object { $_.Length } | Measure-Object -Maximum).Maximum + $kw + 6, $Title.Length + 6)
    Write-Host ""
    Write-Host ("  " + $G.TL + $G.H + " ") -ForegroundColor $Color -NoNewline
    Write-Host $Title -ForegroundColor White -NoNewline
    Write-Host (" " + ([string]$G.H * ($w - $Title.Length - 3)) + $G.TR) -ForegroundColor $Color
    foreach ($k in $Rows.Keys) {
        Write-Host ("  " + $G.V + "  ") -ForegroundColor $Color -NoNewline
        Write-Host ($k.PadRight($kw) + "  ") -ForegroundColor DarkGray -NoNewline
        Write-Host $vals[$k].PadRight($w - $kw - 4) -ForegroundColor White -NoNewline
        Write-Host $G.V -ForegroundColor $Color
    }
    Write-Host ("  " + $G.BL + ([string]$G.H * $w) + $G.BR) -ForegroundColor $Color
}

function Wait-Spinner {
    # Spinner with elapsed time until a job finishes or -Until returns something.
    # Returns whatever -Until returned (or $null on job end / timeout).
    param([string]$Text,$Job,[scriptblock]$Until,[int]$TimeoutSec=0,[int]$PollSec=5)
    $frames = if ($script:Fancy) { 0x280B,0x2819,0x2839,0x2838,0x283C,0x2834,0x2826,0x2827,0x2807,0x280F | ForEach-Object { [string][char]$_ } }
              else { '|','/','-','\' }
    $sw = [Diagnostics.Stopwatch]::StartNew(); $i = 0; $nextPoll = 0; $result = $null
    $width = Get-LineWidth
    while ($true) {
        if ($Job -and $Job.State -ne 'Running') { break }
        if ($Until -and $sw.Elapsed.TotalSeconds -ge $nextPoll) {
            $nextPoll = $sw.Elapsed.TotalSeconds + $PollSec
            $result = & $Until
            if ($result) { break }
        }
        if ($TimeoutSec -gt 0 -and $sw.Elapsed.TotalSeconds -ge $TimeoutSec) { break }
        $line = "    {0} {1}  {2:mm\:ss}" -f $frames[$i++ % $frames.Count], $Text, $sw.Elapsed
        Write-Host ("`r" + $line.PadRight($width).Substring(0, $width)) -ForegroundColor Cyan -NoNewline
        Start-Sleep -Milliseconds 100
    }
    Write-Host ("`r" + (' ' * $width) + "`r") -NoNewline
    Add-Log ("{0} - took {1:mm\:ss}" -f $Text, $sw.Elapsed)
    return $result
}

# ----------------------------------------------------------------------------
#  Interactive prompt helpers
# ----------------------------------------------------------------------------
function Write-Question {
    param([string]$Prompt,[string]$Hint)
    Write-Host ("  " + $script:G.Q + " ") -ForegroundColor Cyan -NoNewline
    Write-Host $Prompt -ForegroundColor White -NoNewline
    if ($Hint) { Write-Host " $Hint" -ForegroundColor DarkGray -NoNewline }
    Write-Host (" " + $script:G.Ptr + " ") -ForegroundColor DarkCyan -NoNewline
}
function Read-DefaultString {
    param([string]$Prompt,[string]$Default)
    Write-Question $Prompt $(if ($Default) { "($Default)" })
    $ans = Read-Host
    if ([string]::IsNullOrWhiteSpace($ans)) { return $Default }
    return $ans.Trim()
}
function Read-DefaultInt {
    param([string]$Prompt,[int]$Default,[int]$Min=1,[int]$Max=[int]::MaxValue)
    while ($true) {
        Write-Question $Prompt "($Default)"
        $ans = Read-Host
        if ([string]::IsNullOrWhiteSpace($ans)) { return $Default }
        $n = 0
        if ([int]::TryParse($ans.Trim(),[ref]$n) -and $n -ge $Min -and $n -le $Max) { return $n }
        Write-Warn "Enter a whole number between $Min and $Max (or press Enter for $Default)."
    }
}
function Read-Menu {
    # Arrow keys + Enter (or a number key) in a real console; numbered fallback elsewhere.
    param([string]$Prompt,[string[]]$Options,[int]$Default=1)
    $n = $Options.Count
    $sel = $Default - 1
    $interactive = $Host.Name -eq 'ConsoleHost' -and -not [Console]::IsInputRedirected
    if (-not $interactive) {
        Write-Host ("  " + $script:G.Q + " ") -ForegroundColor Cyan -NoNewline; Write-Host $Prompt -ForegroundColor White
        for ($i = 0; $i -lt $n; $i++) { Write-Host ("      {0}. {1}" -f ($i + 1), $Options[$i]) -ForegroundColor Gray }
        while ($true) {
            Write-Question "Select 1-$n" "($Default)"
            $ans = Read-Host
            if ([string]::IsNullOrWhiteSpace($ans)) { return $sel }
            $k = 0
            if ([int]::TryParse($ans.Trim(),[ref]$k) -and $k -ge 1 -and $k -le $n) { return ($k - 1) }
            Write-Warn "Pick a number from 1 to $n."
        }
    }
    $width = Get-LineWidth
    Write-Host ("  " + $script:G.Q + " ") -ForegroundColor Cyan -NoNewline
    Write-Host $Prompt -ForegroundColor White -NoNewline
    Write-Host "  (arrows, Enter)" -ForegroundColor DarkGray
    $cursor = $true; try { $cursor = [Console]::CursorVisible; [Console]::CursorVisible = $false } catch { $cursor = $true }
    try {
        $drawn = $false
        while ($true) {
            if ($drawn) { [Console]::SetCursorPosition(0, [Console]::CursorTop - $n) }
            for ($i = 0; $i -lt $n; $i++) {
                if ($i -eq $sel) {
                    Write-Host ("    " + $script:G.Ptr + " ") -ForegroundColor Cyan -NoNewline
                    Write-Host $Options[$i].PadRight($width - 6) -ForegroundColor Cyan
                } else {
                    Write-Host ("      " + $Options[$i]).PadRight($width) -ForegroundColor DarkGray
                }
            }
            $drawn = $true
            $key = [Console]::ReadKey($true)
            if ($key.Key -eq 'UpArrow')   { $sel = ($sel - 1 + $n) % $n; continue }
            if ($key.Key -eq 'DownArrow') { $sel = ($sel + 1) % $n; continue }
            if ($key.Key -eq 'Enter')     { break }
            $d = 0
            if ([int]::TryParse([string]$key.KeyChar, [ref]$d) -and $d -ge 1 -and $d -le $n) { $sel = $d - 1; break }
        }
        # Collapse the list into a single answered line.
        $top = [Console]::CursorTop - $n - 1
        [Console]::SetCursorPosition(0, $top)
        Write-Host ("  " + $script:G.Ok + " ") -ForegroundColor Green -NoNewline
        Write-Host $Prompt -ForegroundColor White -NoNewline
        Write-Host ("  " + $Options[$sel]).PadRight([Math]::Max(1, $width - $Prompt.Length - 4)) -ForegroundColor Cyan
        for ($i = 0; $i -lt $n; $i++) { Write-Host (' ' * $width) }
        [Console]::SetCursorPosition(0, $top + 1)
    } finally {
        try { [Console]::CursorVisible = $cursor } catch { Add-Log "Could not restore the cursor." 'WARN' }
    }
    return $sel
}
function Read-YesNo {
    param([string]$Prompt,[bool]$DefaultYes=$true)
    $d = if ($DefaultYes) { "(Y/n)" } else { "(y/N)" }
    while ($true) {
        Write-Question $Prompt $d
        $ans = ([string](Read-Host)).Trim().ToLower()
        if ($ans -eq '') { return $DefaultYes }
        if ($ans -in 'y','yes') { return $true }
        if ($ans -in 'n','no')  { return $false }
        Write-Warn "Please answer y or n."
    }
}
function ConvertFrom-SecureText {
    # SecureString -> string, zeroing the unmanaged copy straight away.
    param([Security.SecureString]$Secure)
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Secure)
    try     { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}
function Read-Password {
    param([string]$Prompt="Windows account password")
    while ($true) {
        Write-Question $Prompt "(hidden)"
        $s1 = Read-Host -AsSecureString
        Write-Question "Confirm password" "(hidden)"
        $s2 = Read-Host -AsSecureString
        $p1 = ConvertFrom-SecureText $s1
        $p2 = ConvertFrom-SecureText $s2
        $s1.Dispose(); $s2.Dispose()
        if ([string]::IsNullOrEmpty($p1)) { Write-Warn "Password cannot be empty."; continue }
        if ($p1 -cne $p2)                 { Write-Warn "Passwords do not match, try again."; continue }
        return $p1
    }
}

function Test-LockedDirectory {
    # True only for a real folder (not a junction/symlink someone could retarget)
    # that is owned by Administrators, does not inherit its ACL, and gives write
    # access to nobody but Administrators and SYSTEM. Anything unreadable = false.
    param([Parameter(Mandatory)][string]$Path)
    try {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $false }
        $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
        $sid = { param($Id) $Id.Translate([Security.Principal.SecurityIdentifier]).Value }
        if ((& $sid (New-Object Security.Principal.NTAccount $acl.Owner)) -ne 'S-1-5-32-544') { return $false }
        if (-not $acl.AreAccessRulesProtected) { return $false }
        # Rights that let someone add, change, delete or re-permission content,
        # plus GENERIC_WRITE and GENERIC_ALL.
        $write = [int][Security.AccessControl.FileSystemRights]'WriteData, AppendData, WriteAttributes, WriteExtendedAttributes, Delete, DeleteSubdirectoriesAndFiles, ChangePermissions, TakeOwnership'
        $write = $write -bor 0x40000000 -bor 0x10000000
        foreach ($rule in $acl.Access) {
            if ($rule.AccessControlType -ne 'Allow') { continue }
            if ((& $sid $rule.IdentityReference) -in 'S-1-5-32-544', 'S-1-5-18') { continue }
            if ([int]$rule.FileSystemRights -band $write) { return $false }
        }
        return $true
    } catch {
        Add-Log "Test-LockedDirectory '$Path': $($_.Exception.Message)" 'WARN'
        return $false
    }
}
function New-LockedDirectory {
    # Creates the folder with its final security descriptor in one call: owner
    # Administrators, no inheritance, Administrators + SYSTEM full control
    # (-UsersCanRead adds read-only for Users). There is no window where it
    # exists with the parent's (possibly user-writable) ACL.
    param([Parameter(Mandatory)][string]$Path,[switch]$UsersCanRead)
    $sec = New-Object Security.AccessControl.DirectorySecurity
    $sec.SetOwner((New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-544'))
    $sec.SetAccessRuleProtection($true, $false)
    $grants = @(@('S-1-5-32-544', 'FullControl'), @('S-1-5-18', 'FullControl'))
    if ($UsersCanRead) { $grants += , @('S-1-5-32-545', 'ReadAndExecute') }
    foreach ($g in $grants) {
        $sec.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule(
            (New-Object Security.Principal.SecurityIdentifier $g[0]), $g[1],
            'ContainerInherit,ObjectInherit', 'None', 'Allow')))
    }
    if (Test-Path -LiteralPath $Path) { throw "'$Path' already exists. Not reusing a folder this script didn't just create." }
    if ($PSVersionTable.PSEdition -eq 'Core') {
        [IO.FileSystemAclExtensions]::Create([IO.DirectoryInfo]::new($Path), $sec) | Out-Null
    } else {
        [IO.Directory]::CreateDirectory($Path, $sec) | Out-Null
    }
    # CreateDirectory quietly returns a folder someone else created in the meantime,
    # so check we got ours.
    if (-not (Test-LockedDirectory -Path $Path)) {
        throw "'$Path' is not the locked-down folder this script created. Not using it."
    }
}

# ----------------------------------------------------------------------------
#  ISO cache: C:\ProgramData\windows11-hyperv-deploy, writable by admins only.
#  Every ISO this script downloads is hashed once and recorded in iso-sha256.txt
#  ("<sha256> <bytes> <file>"). Later runs re-hash before reusing, so a swapped
#  or corrupted ISO is never attached. Microsoft rotates its ISO builds, so there
#  is no fixed hash to pin; this is trust-on-first-download over HTTPS.
# ----------------------------------------------------------------------------
$script:IsoCache    = Join-Path $env:ProgramData 'windows11-hyperv-deploy'
$script:IsoManifest = Join-Path $script:IsoCache 'iso-sha256.txt'

function Initialize-IsoCache {
    if (-not (Test-Path -LiteralPath $script:IsoCache)) { New-LockedDirectory -Path $script:IsoCache -UsersCanRead }
    elseif (-not (Test-LockedDirectory -Path $script:IsoCache)) {
        throw "'$script:IsoCache' exists but is not locked down (owner/ACL changed). Delete it and run again."
    }
}
function Get-IsoHash {
    # SHA256 of a large file in a background job, with a spinner while it runs.
    param([Parameter(Mandatory)][string]$Path)
    $job = Start-Job -ArgumentList $Path -ScriptBlock { param($P) (Get-FileHash -LiteralPath $P -Algorithm SHA256).Hash }
    $gb  = (Get-Item -LiteralPath $Path).Length / 1GB
    Wait-Spinner -Job $job -Text ("Hashing {0} ({1:N1} GB)" -f (Split-Path $Path -Leaf), $gb) | Out-Null
    $hash = Receive-Job -Job $job -ErrorAction Stop
    Remove-Job -Job $job -Force
    return [string]$hash
}
function Get-IsoManifest {
    if (-not (Test-Path -LiteralPath $script:IsoManifest)) { return @() }
    Get-Content -LiteralPath $script:IsoManifest | Where-Object { $_ -match '^[0-9A-F]{64} \d+ \S' } | ForEach-Object {
        $h, $s, $n = $_ -split ' ', 3
        [pscustomobject]@{ Hash = $h; Size = [int64]$s; Name = $n }
    }
}
function Add-IsoManifest {
    param([string]$Path,[string]$Hash)
    $size = (Get-Item -LiteralPath $Path).Length
    Add-Content -LiteralPath $script:IsoManifest -Value ("{0} {1} {2}" -f $Hash, $size, (Split-Path $Path -Leaf)) -Encoding ASCII
}
function Find-CachedIso {
    # Returns the newest cached ISO whose size and SHA256 still match the manifest.
    $known = @(Get-IsoManifest)
    if (-not $known) { return $null }
    $isos = Get-ChildItem -LiteralPath $script:IsoCache -Filter *.iso -File -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending
    foreach ($iso in $isos) {
        $entry = $known | Where-Object { $_.Name -eq $iso.Name -and $_.Size -eq $iso.Length } | Select-Object -Last 1
        if (-not $entry) { continue }
        if (Write-HashCheck "$($iso.Name) vs the SHA256 recorded at download" $entry.Hash (Get-IsoHash -Path $iso.FullName)) {
            return $iso.FullName
        }
        Write-Warn "$($iso.Name) no longer matches. Ignoring it."
    }
    return $null
}

function Convert-ToXmlText {
    # Escape a string so it is safe as XML element text / attribute value.
    param([string]$Text)
    if ($null -eq $Text) { return '' }
    return ($Text -replace '&','&amp;' -replace '<','&lt;' -replace '>','&gt;' -replace '"','&quot;' -replace "'",'&apos;')
}

# ----------------------------------------------------------------------------
#  Download helper (foreground streaming download with progress bar)
# ----------------------------------------------------------------------------
function Get-RemoteFile {
    param([Parameter(Mandatory)][string]$Url,[Parameter(Mandatory)][string]$Dest)
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12   # no TLS 1.0/1.1
    $name = (Split-Path ($Url -replace '\?.*$', '') -Leaf)
    try {
        try { Add-Type -AssemblyName System.Net.Http -ErrorAction SilentlyContinue } catch {}
        $client = [System.Net.Http.HttpClient]::new()
        $client.Timeout = [TimeSpan]::FromHours(3)
        $resp = $client.GetAsync($Url, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
        $resp.EnsureSuccessStatusCode() | Out-Null
        $total = $resp.Content.Headers.ContentLength
        $in  = $resp.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
        $out = [System.IO.File]::Create($Dest)
        try {
            $buf = New-Object byte[] (1MB)
            $sum = 0L; $sw = [Diagnostics.Stopwatch]::StartNew(); $tick = 0L
            while (($n = $in.Read($buf, 0, $buf.Length)) -gt 0) {
                $out.Write($buf, 0, $n); $sum += $n
                if (($sw.ElapsedMilliseconds - $tick) -ge 300) {
                    $tick = $sw.ElapsedMilliseconds
                    $spd = if ($sw.Elapsed.TotalSeconds -gt 0) { ($sum / 1MB) / $sw.Elapsed.TotalSeconds } else { 0 }
                    if ($total -and $total -gt 0) {
                        # ETA from the average speed so far; steadier than the instant rate.
                        $eta = if ($spd -gt 0) { [int]((($total - $sum) / 1MB) / $spd) } else { -1 }
                        $etaText = if ($eta -ge 0) { [TimeSpan]::FromSeconds($eta).ToString('hh\:mm\:ss') } else { '--:--:--' }
                        Write-Progress -Activity "Downloading $name" `
                            -Status ("{0:N0}%   {1:N1} / {2:N1} GB   {3:N1} MB/s   ETA {4}" -f (($sum * 100) / $total), ($sum/1GB), ($total/1GB), $spd, $etaText) `
                            -PercentComplete ([int](($sum * 100) / $total)) -SecondsRemaining $eta
                    } else {
                        Write-Progress -Activity "Downloading $name" -Status ("{0:N1} MB   {1:N1} MB/s" -f ($sum/1MB), $spd)
                    }
                }
            }
        } finally { $out.Dispose(); $in.Dispose(); $client.Dispose() }
        Write-Progress -Activity "Downloading $name" -Completed
        return
    } catch {
        Write-Warn "Streaming download failed ($($_.Exception.Message)); trying Invoke-WebRequest..."
        if (Test-Path $Dest) { Remove-Item $Dest -Force -ErrorAction SilentlyContinue }
        $old = $ProgressPreference; $ProgressPreference = 'Continue'
        try { Invoke-WebRequest -Uri $Url -OutFile $Dest -UseBasicParsing } finally { $ProgressPreference = $old }
    }
}

# ----------------------------------------------------------------------------
#  ISO builder  (native IMAPI) - builds the UNATTEND ISO
# ----------------------------------------------------------------------------
function New-DataIso {
    param(
        [Parameter(Mandatory)][string]$SourceDir,     # folder whose CONTENTS go at the ISO root
        [Parameter(Mandatory)][string]$VolumeLabel,
        [Parameter(Mandatory)][string]$OutputIso
    )
    if (Test-Path $OutputIso) { Remove-Item $OutputIso -Force }
    # Built-in IMAPI only. No oscdimg: running whatever oscdimg.exe is first on
    # PATH from an elevated shell is a binary-planting hole.
    try {
        Write-Info "Building ISO natively (Windows IMAPI)..."
        if (-not ([System.Management.Automation.PSTypeName]'IsoBuild.IsoWriter').Type) {
            Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;
namespace IsoBuild {
    public static class IsoWriter {
        public static void Write(object comStream, string path, int blockSize, long totalBlocks) {
            IStream stream = (IStream)comStream;
            using (FileStream fs = File.Create(path)) {
                byte[] buf = new byte[blockSize];
                IntPtr pcb = Marshal.AllocCoTaskMem(4);
                try {
                    for (long i = 0; i < totalBlocks; i++) {
                        stream.Read(buf, blockSize, pcb);
                        int read = Marshal.ReadInt32(pcb);
                        if (read <= 0) break;
                        fs.Write(buf, 0, read);
                    }
                } finally { Marshal.FreeCoTaskMem(pcb); }
            }
        }
    }
}
'@
        }
        $image = New-Object -ComObject IMAPI2FS.MsftFileSystemImage
        $image.FileSystemsToCreate = 3          # ISO9660 + Joliet
        $image.VolumeName = $VolumeLabel
        $image.Root.AddTree($SourceDir, $false) # add folder *contents* at ISO root
        $result = $image.CreateResultImage()
        [IsoBuild.IsoWriter]::Write($result.ImageStream, $OutputIso, [int]$result.BlockSize, [long]$result.TotalBlocks)
    } catch {
        throw "ISO creation failed: $($_.Exception.Message)"
    }
    if (-not (Test-Path $OutputIso)) { throw "ISO creation failed - no output produced." }
    return (Resolve-Path $OutputIso).Path
}

# ----------------------------------------------------------------------------
#  autounattend.xml generator
# ----------------------------------------------------------------------------
function New-AutounattendXml {
    # Windows Setup only takes the password in plain text inside autounattend.xml.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingUsernameAndPasswordParams', '')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', '')]
    param(
        [Parameter(Mandatory)][int]$Generation,       # 2 = UEFI/GPT, 1 = BIOS/MBR
        [Parameter(Mandatory)][string]$ImageName,     # e.g. "Windows 11 Pro"
        [Parameter(Mandatory)][string]$ProductKey,    # generic/KMS client key for that edition
        [Parameter(Mandatory)][string]$ComputerName,
        [Parameter(Mandatory)][string]$UserName,
        [Parameter(Mandatory)][string]$PlainPassword,
        [Parameter(Mandatory)][string]$Locale,        # e.g. en-US
        [bool]$EnableRdp = $false
    )

    $userXml = Convert-ToXmlText $UserName
    $passXml = Convert-ToXmlText $PlainPassword
    $compXml = Convert-ToXmlText $ComputerName
    $imgXml  = Convert-ToXmlText $ImageName

    # --- Disk layout differs by firmware ------------------------------------
    if ($Generation -eq 2) {
        $diskConfig = @"
                <Disk wcm:action="add">
                    <DiskID>0</DiskID>
                    <WillWipeDisk>true</WillWipeDisk>
                    <CreatePartitions>
                        <CreatePartition wcm:action="add"><Order>1</Order><Type>EFI</Type><Size>300</Size></CreatePartition>
                        <CreatePartition wcm:action="add"><Order>2</Order><Type>MSR</Type><Size>16</Size></CreatePartition>
                        <CreatePartition wcm:action="add"><Order>3</Order><Type>Primary</Type><Extend>true</Extend></CreatePartition>
                    </CreatePartitions>
                    <ModifyPartitions>
                        <ModifyPartition wcm:action="add"><Order>1</Order><PartitionID>1</PartitionID><Format>FAT32</Format><Label>System</Label></ModifyPartition>
                        <ModifyPartition wcm:action="add"><Order>2</Order><PartitionID>2</PartitionID></ModifyPartition>
                        <ModifyPartition wcm:action="add"><Order>3</Order><PartitionID>3</PartitionID><Format>NTFS</Format><Label>Windows</Label><Letter>C</Letter></ModifyPartition>
                    </ModifyPartitions>
                </Disk>
"@
        $installPartition = 3
    } else {
        $diskConfig = @"
                <Disk wcm:action="add">
                    <DiskID>0</DiskID>
                    <WillWipeDisk>true</WillWipeDisk>
                    <CreatePartitions>
                        <CreatePartition wcm:action="add"><Order>1</Order><Type>Primary</Type><Extend>true</Extend></CreatePartition>
                    </CreatePartitions>
                    <ModifyPartitions>
                        <ModifyPartition wcm:action="add"><Order>1</Order><PartitionID>1</PartitionID><Format>NTFS</Format><Label>Windows</Label><Letter>C</Letter><Active>true</Active></ModifyPartition>
                    </ModifyPartitions>
                </Disk>
"@
        $installPartition = 1
    }

    # --- Optional: turn on Remote Desktop at first logon --------------------
    $firstLogon = ""
    if ($EnableRdp) {
        $firstLogon = @"
                <FirstLogonCommands>
                    <SynchronousCommand wcm:action="add"><Order>1</Order><CommandLine>reg add "HKLM\System\CurrentControlSet\Control\Terminal Server" /v fDenyTSConnections /t REG_DWORD /d 0 /f</CommandLine><Description>Enable RDP</Description></SynchronousCommand>
                    <SynchronousCommand wcm:action="add"><Order>2</Order><CommandLine>netsh advfirewall firewall set rule group="remote desktop" new enable=Yes</CommandLine><Description>Allow RDP through firewall</Description></SynchronousCommand>
                </FirstLogonCommands>
"@
    }

    # NOTE: the LabConfig reg-adds in windowsPE let Setup run on a Gen1 VM (no
    # TPM/SecureBoot) and on under-spec hardware; harmless on a compliant Gen2.
    $xml = @"
<?xml version="1.0" encoding="utf-8"?>
<unattend xmlns="urn:schemas-microsoft-com:unattend" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
    <settings pass="windowsPE">
        <component name="Microsoft-Windows-International-Core-WinPE" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
            <SetupUILanguage><UILanguage>$Locale</UILanguage></SetupUILanguage>
            <InputLocale>$Locale</InputLocale>
            <SystemLocale>$Locale</SystemLocale>
            <UILanguage>$Locale</UILanguage>
            <UserLocale>$Locale</UserLocale>
        </component>
        <component name="Microsoft-Windows-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
            <RunSynchronous>
                <RunSynchronousCommand wcm:action="add"><Order>1</Order><Path>reg add HKLM\System\Setup\LabConfig /v BypassTPMCheck /t REG_DWORD /d 1 /f</Path></RunSynchronousCommand>
                <RunSynchronousCommand wcm:action="add"><Order>2</Order><Path>reg add HKLM\System\Setup\LabConfig /v BypassSecureBootCheck /t REG_DWORD /d 1 /f</Path></RunSynchronousCommand>
                <RunSynchronousCommand wcm:action="add"><Order>3</Order><Path>reg add HKLM\System\Setup\LabConfig /v BypassRAMCheck /t REG_DWORD /d 1 /f</Path></RunSynchronousCommand>
                <RunSynchronousCommand wcm:action="add"><Order>4</Order><Path>reg add HKLM\System\Setup\LabConfig /v BypassStorageCheck /t REG_DWORD /d 1 /f</Path></RunSynchronousCommand>
                <RunSynchronousCommand wcm:action="add"><Order>5</Order><Path>reg add HKLM\System\Setup\LabConfig /v BypassCPUCheck /t REG_DWORD /d 1 /f</Path></RunSynchronousCommand>
            </RunSynchronous>
            <DiskConfiguration>
                <WillShowUI>OnError</WillShowUI>
$diskConfig
            </DiskConfiguration>
            <ImageInstall>
                <OSImage>
                    <InstallTo><DiskID>0</DiskID><PartitionID>$installPartition</PartitionID></InstallTo>
                    <InstallFrom>
                        <MetaData wcm:action="add"><Key>/IMAGE/NAME</Key><Value>$imgXml</Value></MetaData>
                    </InstallFrom>
                    <WillShowUI>OnError</WillShowUI>
                </OSImage>
            </ImageInstall>
            <UserData>
                <ProductKey><Key>$ProductKey</Key><WillShowUI>OnError</WillShowUI></ProductKey>
                <AcceptEula>true</AcceptEula>
            </UserData>
        </component>
    </settings>
    <settings pass="specialize">
        <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
            <ComputerName>$compXml</ComputerName>
        </component>
    </settings>
    <settings pass="oobeSystem">
        <component name="Microsoft-Windows-International-Core" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
            <InputLocale>$Locale</InputLocale>
            <SystemLocale>$Locale</SystemLocale>
            <UILanguage>$Locale</UILanguage>
            <UserLocale>$Locale</UserLocale>
        </component>
        <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
            <OOBE>
                <HideEULAPage>true</HideEULAPage>
                <HideLocalAccountScreen>true</HideLocalAccountScreen>
                <HideOEMRegistrationScreen>true</HideOEMRegistrationScreen>
                <HideOnlineAccountScreens>true</HideOnlineAccountScreens>
                <HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE>
                <ProtectYourPC>3</ProtectYourPC>
            </OOBE>
            <UserAccounts>
                <LocalAccounts>
                    <LocalAccount wcm:action="add">
                        <Name>$userXml</Name>
                        <Group>Administrators</Group>
                        <DisplayName>$userXml</DisplayName>
                        <Password><Value>$passXml</Value><PlainText>true</PlainText></Password>
                    </LocalAccount>
                </LocalAccounts>
            </UserAccounts>
            <AutoLogon>
                <Username>$userXml</Username>
                <Enabled>true</Enabled>
                <LogonCount>1</LogonCount>
                <Password><Value>$passXml</Value><PlainText>true</PlainText></Password>
            </AutoLogon>
$firstLogon
        </component>
    </settings>
</unattend>
"@
    return $xml
}

# ============================================================================
#  MAIN
# ============================================================================
# ----------------------------------------------------------------------------
#  Hyper-V services: make sure they exist, are not disabled, and are running
# ----------------------------------------------------------------------------
function Start-HyperVServices {
    # vmms     = Hyper-V Virtual Machine Management (required for every *-VM cmdlet)
    # vmcompute= Hyper-V Host Compute Service (required on Win10 1809+/Win11)
    $required = @(
        @{ Name = 'vmms';      Label = 'Hyper-V Virtual Machine Management' },
        @{ Name = 'vmcompute'; Label = 'Hyper-V Host Compute Service' }
    )
    $problems = @()
    foreach ($r in $required) {
        $svc = Get-Service -Name $r.Name -ErrorAction SilentlyContinue
        if (-not $svc) {
            Write-Err "Service '$($r.Name)' ($($r.Label)) is not installed."
            $problems += $r.Name
            continue
        }
        if ($svc.Status -eq 'Running') { Write-Ok "$($r.Label) ($($r.Name)) is running."; continue }

        Write-Warn "$($r.Label) ($($r.Name)) is $($svc.Status) [StartType: $($svc.StartType)] - trying to start it..."
        try {
            if ($svc.StartType -eq 'Disabled') {
                Set-Service -Name $r.Name -StartupType Automatic -ErrorAction Stop
                Write-Info "Changed StartType from Disabled to Automatic."
            }
            Start-Service -Name $r.Name -ErrorAction Stop
            $svc.WaitForStatus('Running', [TimeSpan]::FromSeconds(30))
            Write-Ok "$($r.Label) ($($r.Name)) started."
        } catch {
            Write-Err "Could not start '$($r.Name)': $($_.Exception.Message)"
            $problems += $r.Name
        }
    }

    # The hypervisor itself must be loaded, otherwise vmms often refuses to start / VMs won't run.
    try {
        $hvPresent = (Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop).HypervisorPresent
        if (-not $hvPresent) {
            Write-Warn "The Hyper-V hypervisor is NOT running on this host."
            Write-Info "Fix (then reboot):  bcdedit /set hypervisorlaunchtype auto"
            Write-Info "Also check that virtualization (VT-x/AMD-V) is enabled in BIOS/UEFI."
        }
    } catch { Add-Log "Could not query HypervisorPresent: $($_.Exception.Message)" 'WARN' }

    if ($problems.Count -gt 0) {
        Write-Info "Manual fix - run in an elevated PowerShell:"
        Write-Info "  Set-Service vmms -StartupType Automatic; Start-Service vmms"
        Write-Info "  Set-Service vmcompute -StartupType Manual; Start-Service vmcompute"
        Write-Info "If a service is missing, (re)enable Hyper-V and reboot:"
        Write-Info "  Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V -All"
        Write-Info "Why it won't start:  Get-WinEvent -LogName 'Microsoft-Windows-Hyper-V-VMMS-Admin' -MaxEvents 10"
        throw "Required Hyper-V service(s) not running: $($problems -join ', ')"
    }

    # Final sanity check that VMMS actually answers.
    try { Get-VMHost -ErrorAction Stop | Out-Null; Write-Ok "Hyper-V management service responds." }
    catch {
        Write-Err "vmms is running but Get-VMHost fails: $($_.Exception.Message)"
        Write-Info "Usually the Hyper-V WMI namespace is broken. Try (elevated):"
        Write-Info "  Restart-Service vmms -Force"
        Write-Info "  mofcomp `"$env:windir\System32\WindowsVirtualization.V2.mof`""
        Write-Info "Still failing? Disable + re-enable Hyper-V and reboot."
        throw "Hyper-V services are running but not responding: $($_.Exception.Message)"
    }
}

# ----------------------------------------------------------------------------
#  Self-elevation (works for `irm ... | iex` too)
# ----------------------------------------------------------------------------
$script:RawScriptUrl = 'https://github.com/PhilippRieth/windows11-hyperv-deploy/releases/latest/download/Deploy-Windows11VM.ps1'

function Invoke-SelfElevation {
    # Returns $true if we're already admin (carry on), otherwise relaunches
    # elevated (or bails) and returns $false so the caller stops.
    param([string]$WorkRoot)

    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    if ($principal.IsInRole([Security.Principal.WindowsBuiltinRole]::Administrator)) {
        Write-Ok "Running as Administrator."
        return $true
    }

    Write-Warn "Not elevated. Creating VMs needs admin, so this needs a UAC prompt."

    # Get the script as a file on disk: the one we were launched from, or (when
    # piped via irm | iex) a fresh copy. That file is exactly what runs elevated.
    if ($PSCommandPath) {
        $scriptFile = $PSCommandPath
    } else {
        New-Item -ItemType Directory -Path $WorkRoot -Force | Out-Null
        $scriptFile = Join-Path $WorkRoot 'Deploy-Windows11VM.ps1'
        Write-Info "Downloading the release copy that will run elevated"
        $sumsUrl = ($script:RawScriptUrl -replace '[^/]+$', 'SHA256SUMS')
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            Invoke-WebRequest -Uri $script:RawScriptUrl -OutFile $scriptFile -UseBasicParsing -ErrorAction Stop
            $sums = (Invoke-WebRequest -Uri $sumsUrl -UseBasicParsing -ErrorAction Stop).Content
        } catch {
            throw "Could not download the script for elevation: $($_.Exception.Message)"
        }
        if ($sums -is [byte[]]) { $sums = [Text.Encoding]::UTF8.GetString($sums) }
        $want = ($sums -split "`n" | Where-Object { $_ -match 'Deploy-Windows11VM\.ps1' } | Select-Object -First 1) -replace '\s.*$', ''
        $have = (Get-FileHash -Path $scriptFile -Algorithm SHA256).Hash
        if (-not (Write-HashCheck "Script SHA256 vs the release SHA256SUMS" $want $have)) {
            Remove-Item $scriptFile -Force -ErrorAction SilentlyContinue
            throw "Downloaded script does not match the release SHA256SUMS. Not elevating."
        }
    }
    $hash = (Get-FileHash -Path $scriptFile -Algorithm SHA256).Hash
    Write-Panel 'Script' ([ordered]@{
        'File'   = Get-ShortPath $scriptFile
        'SHA256' = $hash
        'Verify' = 'gh attestation verify <file> --repo PhilippRieth/windows11-hyperv-deploy'
    })
    Write-Host ""

    if (Read-YesNo "Open it in Notepad for review first?" $true) {
        Start-Process -FilePath 'notepad.exe' -ArgumentList "`"$scriptFile`""
        Write-Question "Press Enter when you're done reading"
        Read-Host | Out-Null
    } else {
        Write-Host ("    It's 'trust but verify', not 'trust and just do it'. But anyway.") -ForegroundColor DarkYellow
        Write-Host ""
    }
    if (-not (Read-YesNo "Elevate and continue?" $true)) {
        Write-Info "Aborted. Nothing was changed."
        return $false
    }
    # Last check right before UAC, on every path. The copy sits in your own
    # profile, so this narrows the window for same-user tampering; it can't close
    # it (UAC is not a security boundary against code already running as you).
    $newHash = (Get-FileHash -Path $scriptFile -Algorithm SHA256).Hash
    if ($newHash -ne $hash) {
        Write-Err "File changed since the checksum check (SHA256 now $newHash). Not elevating."
        return $false
    }

    $exe = (Get-Process -Id $PID).Path
    $psArgs = "-NoExit -NoProfile -ExecutionPolicy Bypass -File `"$scriptFile`""
    # Already in Windows Terminal? Open the elevated session there too, so it gets
    # the same fonts and colours instead of a bare console window. Never elevate a
    # bare 'wt.exe': PATH finds the alias in %LOCALAPPDATA%\Microsoft\WindowsApps,
    # which your user can write to. Use the installed package's own binary, and
    # only if it carries a valid Microsoft signature.
    $launched = $false
    $wt = $null
    if ($env:WT_SESSION) {
        $pkg = Get-AppxPackage -Name Microsoft.WindowsTerminal -ErrorAction SilentlyContinue |
               Sort-Object Version -Descending | Select-Object -First 1
        if ($pkg) {
            $cand = Join-Path $pkg.InstallLocation 'wt.exe'
            $sig  = Get-AuthenticodeSignature -FilePath $cand -ErrorAction SilentlyContinue
            if ($sig -and $sig.Status -eq 'Valid' -and $sig.SignerCertificate.Subject -match '^CN=Microsoft Corporation,') { $wt = $cand }
            else { Add-Log "Windows Terminal at '$cand' is not validly Microsoft-signed; using a plain console." 'WARN' }
        }
    }
    if ($wt) {
        try {
            # wt treats ';' as a command separator, so escape any in the paths.
            Start-Process -FilePath $wt -Verb RunAs -ErrorAction Stop -ArgumentList ("`"$exe`" $psArgs" -replace ';', '\;')
            $launched = $true
        } catch {
            # 1223 = the user said no at the UAC prompt; don't ask twice.
            if ($_.Exception.InnerException.NativeErrorCode -eq 1223 -or $_.Exception.NativeErrorCode -eq 1223) {
                throw "UAC elevation was cancelled."
            }
            Add-Log "Elevating via Windows Terminal failed ($($_.Exception.Message)); using a plain console." 'WARN'
        }
    }
    if (-not $launched) {
        try {
            Start-Process -FilePath $exe -Verb RunAs -ErrorAction Stop -ArgumentList $psArgs
        } catch {
            throw "UAC elevation was cancelled or failed: $($_.Exception.Message)"
        }
    }
    Write-Ok "Elevated window launched. The setup continues there; this one is done."
    return $false
}

function Deploy-Windows11HyperVVM {
    [CmdletBinding()]
    param()

    $ErrorActionPreference = 'Stop'

    # ---- Config you can tweak -------------------------------------------------
    $WorkRoot = Join-Path $env:TEMP 'windows11-hyperv-deploy'
    # Fido v1.72, pinned to its commit and hash: a new upstream version is not
    # run until someone reviews it and bumps these two lines.
    $FidoUrl    = 'https://raw.githubusercontent.com/pbatard/Fido/266084e3765ab8bf96767bd55c51b0ee70934551/Fido.ps1'
    $FidoSha256 = '89A26B4A8BE2721E610BA3F563EC44024E6CF7975938EE5B61D624D2BFBF4643'
    $Locale   = 'en-US'
    # Microsoft-published GENERIC / KMS-client keys - only skip the key prompt,
    # they do NOT activate. Map edition -> (image name, key).
    $Editions = @{
        'Windows 11 Home' = @{ Image = 'Windows 11 Home'; Key = 'TX9XD-98N7V-6WMQ6-BX7FG-H8Q99' }
        'Windows 11 Pro'  = @{ Image = 'Windows 11 Pro';  Key = 'VK7JG-NPHTM-C97JM-9MPGT-3V66T' }
    }
    # ---------------------------------------------------------------------------

    # Log next to the script (in a 'logs' folder) - never into the current dir
    # (which is often C:\Windows\System32 in an elevated shell). Fallback: %TEMP%.
    $logDir = if ($PSScriptRoot) { Join-Path $PSScriptRoot 'logs' } else { Join-Path $WorkRoot 'logs' }
    if ($logDir -like "$env:windir*") { $logDir = Join-Path $WorkRoot 'logs' }
    try { New-Item -ItemType Directory -Path $logDir -Force -ErrorAction Stop | Out-Null }
    catch { $logDir = Join-Path $WorkRoot 'logs'; New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
    $logPath = Initialize-Log -Directory $logDir

    Write-Banner "windows11-hyperv-deploy  v$script:Version" "Unattended Windows 11 VMs on Hyper-V. Answer, then walk away."
    Write-Host "    Enter takes the default. Ctrl+C bails out, nothing changes until the review." -ForegroundColor DarkGray
    if ($logPath) { Write-Host ("    Log  " + (Get-ShortPath $logPath)) -ForegroundColor DarkGray }

    # ---- 1. Prerequisites -----------------------------------------------------
    Write-Step 1 "Checking prerequisites"
    if (-not (Invoke-SelfElevation -WorkRoot $WorkRoot)) { return }

    if (-not (Get-Command New-VM -ErrorAction SilentlyContinue)) {
        Write-Err "Hyper-V PowerShell module not found."
        Write-Info "Enable it with (then reboot):"
        Write-Info "  Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V -All"
        throw "Hyper-V is not available on this machine."
    }
    Write-Ok "Hyper-V module present."
    Start-HyperVServices
    New-Item -ItemType Directory -Path $WorkRoot -Force | Out-Null

    # ---- 2. VM settings -------------------------------------------------------
    Write-Step 2 "VM settings"
    $vmName = Read-DefaultString "Name for the Hyper-V VM" "win11-01"
    while (Get-VM -Name $vmName -ErrorAction SilentlyContinue) {
        Write-Warn "A VM named '$vmName' already exists."
        $vmName = Read-DefaultString "Enter a different VM name" "$vmName-2"
    }

    $genIdx = Read-Menu "VM generation:" @('Generation 2 - UEFI + vTPM + Secure Boot (recommended for Win11)','Generation 1 - BIOS (legacy)') 1
    $generation = if ($genIdx -eq 0) { 2 } else { 1 }

    $cpuCount = Read-DefaultInt "How many vCPUs?" 2 1 64
    $memMB    = Read-DefaultInt "How much RAM in MB (fixed / dynamic OFF)?" 4096 2048 1048576
    $diskGB   = Read-DefaultInt "Virtual disk size in GB?" 64 32 4096

    $defaultVhdRoot = (Get-VMHost).VirtualHardDiskPath
    if ([string]::IsNullOrWhiteSpace($defaultVhdRoot)) { $defaultVhdRoot = 'C:\Hyper-V' }
    $storageRoot = Read-DefaultString "Storage location (a subfolder '$vmName' is created here)" $defaultVhdRoot

    $switches = @(Get-VMSwitch | Select-Object -ExpandProperty Name)
    if ($switches.Count -eq 0) {
        Write-Warn "No Hyper-V virtual switches found. The VM will have no network."
        Write-Info "Tip: create the built-in 'Default Switch' or an External switch in Hyper-V Manager."
        $switchName = $null
    } else {
        $defSwitchIdx = [Array]::IndexOf($switches, ($switches | Where-Object { $_ -eq 'Default Switch' } | Select-Object -First 1))
        if ($defSwitchIdx -lt 0) { $defSwitchIdx = 0 }
        $swIdx = Read-Menu "Connect the VM to which virtual switch?" $switches ($defSwitchIdx + 1)
        $switchName = $switches[$swIdx]
    }

    # ---- 3. Windows edition + account ----------------------------------------
    Write-Step 3 "Edition and local account"
    $edNames = @($Editions.Keys | Sort-Object)
    $edIdx   = Read-Menu "Which Windows 11 edition?" $edNames ([Array]::IndexOf($edNames,'Windows 11 Pro') + 1)
    $edition = $edNames[$edIdx]
    $imageName  = $Editions[$edition].Image
    $productKey = $Editions[$edition].Key

    $winUser  = Read-DefaultString "Windows username (local admin)" "admin"
    $winPass  = Read-Password "Password for '$winUser'"
    $compName = Read-DefaultString "Computer name" ($vmName -replace '[^a-zA-Z0-9-]','-')
    if ($compName.Length -gt 15) { $compName = $compName.Substring(0,15); Write-Warn "Computer name trimmed to 15 chars: $compName" }
    $enableRdp = Read-YesNo "Enable Remote Desktop (RDP) at first boot?" $true

    # ---- 4. Install ISO (existing path, or Fido auto-download) ----------------
    Write-Step 4 "Install media"
    Initialize-IsoCache
    $installIso = $null

    # An ISO left in %TEMP% by v1.0.x is offered as "your own ISO": attached where it
    # is and only hashed. It is never copied into the cache or deleted from here,
    # because elevated copies/deletes through a user-writable folder can be
    # redirected with a junction (read or delete any file as admin).
    $legacyIso = Join-Path $WorkRoot ("Win11_{0}_x64.iso" -f $Locale)
    $legacy = Get-Item -LiteralPath $legacyIso -Force -ErrorAction SilentlyContinue

    # Your own ISO: hashed and shown, never copied, recorded or deleted.
    $useOwnIso = {
        param([string]$Path)
        if (-not $Path) { return $null }
        $Path = $Path.Trim('"', ' ')
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { Write-Warn "'$Path' not found."; return $null }
        $h = Get-IsoHash -Path $Path
        $known = @(Get-IsoManifest | Where-Object { $_.Hash -eq $h })
        if ($known) { Write-HashCheck "Matches a download this script verified before ($($known[-1].Name))" $known[-1].Hash $h | Out-Null }
        else {
            Write-Info "SHA256 of your ISO, compare it with the one Microsoft publishes for that file:"
            Write-Host "        $h" -ForegroundColor White
        }
        Add-Log "Own ISO: $Path SHA256=$h"
        return $Path
    }

    $cached = Find-CachedIso
    if ($cached -and (Read-YesNo "Use the verified ISO $(Split-Path $cached -Leaf)?" $true)) {
        $installIso = $cached
    } elseif ($legacy -and $legacy.Length -gt 3GB -and
              (Read-YesNo ("Use the ISO from an earlier run in your temp folder ({0:N1} GB)?" -f ($legacy.Length / 1GB)) $true)) {
        $installIso = & $useOwnIso $legacy.FullName
    } else {
        Write-Info "Bring your own ISO, or leave it blank to fetch the official one from Microsoft via Fido (~5-6 GB)."
        Write-Question "Path to a Windows 11 ISO" "(blank = download)"
        $installIso = & $useOwnIso (Read-Host)
    }

    if (-not $installIso) {
        Write-Info "Fetching Fido v1.72 (pinned)"
        # Unguessable name in C:\Windows\Temp: standard users can't list, change or
        # replace files an admin creates there, so the hashed file is the one that runs.
        $fido = Join-Path $env:WINDIR ("Temp\Fido-{0}.ps1" -f [guid]::NewGuid().ToString('N'))
        try { Get-RemoteFile -Url $FidoUrl -Dest $fido } catch { throw "Could not download Fido from $FidoUrl : $($_.Exception.Message)" }
        if (-not (Write-HashCheck "Fido.ps1 SHA256 vs the pinned hash" $FidoSha256 (Get-FileHash -Path $fido -Algorithm SHA256).Hash)) {
            Remove-Item $fido -Force -ErrorAction SilentlyContinue
            throw "Fido.ps1 does not match its pinned SHA256. Not running it."
        }

        # Fido runs best under Windows PowerShell 5.1; -GetUrl prints just the URL.
        $ps51 = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $fidoHost = if (Test-Path $ps51) { $ps51 } else { (Get-Process -Id $PID).Path }
        $isoUrl = $null
        try {
            $job = Start-Job -ArgumentList $fidoHost, $fido -ScriptBlock {
                param($PsHost, $Script)
                & $PsHost -NoProfile -ExecutionPolicy Bypass -File $Script -Win 11 -Lang English -Arch x64 -GetUrl 2>&1 | ForEach-Object { "$_" }
            }
            Wait-Spinner -Job $job -Text "Asking Microsoft for a download link (usually 15-30 s)"
            $out = @(Receive-Job -Job $job -ErrorAction SilentlyContinue)
            Remove-Job -Job $job -Force
            $isoUrl = ($out | Where-Object { $_ -match '^https?://' } | Select-Object -Last 1)
            if ($isoUrl) { $isoUrl = $isoUrl.Trim() }
            else { $out | ForEach-Object { Add-Log "Fido: $_" 'WARN' } }
        } catch { Write-Warn "Fido failed: $($_.Exception.Message)"; $out = @($_.Exception.Message) }
        finally { Remove-Item $fido -Force -ErrorAction SilentlyContinue }

        if ($isoUrl -and $isoUrl -notmatch '^https://') { Write-Warn "Ignoring non-HTTPS ISO URL from Fido."; $isoUrl = $null }
        if (-not $isoUrl) {
            $why = ($out | Where-Object { $_ -match '\S' } | Select-Object -Last 1)
            Write-Err "Microsoft didn't hand out a download link."
            if ($why) { Write-Info "Fido said: $why" }
            if ($why -match 'Sentinel|rejected|banned|unable to complete') {
                Write-Info "That's Microsoft's anti-abuse check. It blocks link requests after too many from one IP;"
                Write-Info "it usually clears within 24 hours, or right away from another network or VPN."
            }
            Write-Info "Or download it in a browser: https://www.microsoft.com/software-download/windows11"
            Write-Host ""
            Write-Question "Path to a Windows 11 ISO you already have" "(blank = give up)"
            $installIso = & $useOwnIso (Read-Host)
            if (-not $installIso) { throw "No Windows 11 ISO available." }
        } else {
            Write-Ok "Got an official download link (expires after a while)."
            Add-Log "ISO URL host: $([uri]$isoUrl | Select-Object -ExpandProperty Host)"
            # Keep Microsoft's file name (it carries the build number), minus anything odd.
            $isoName = (Split-Path ($isoUrl -replace '\?.*$', '') -Leaf) -replace '[^\w.-]', '_'
            if ($isoName -notlike '*.iso') { $isoName = "Win11_{0}_x64.iso" -f $Locale }
            $installIso = Join-Path $script:IsoCache $isoName
            $partial = "$installIso.partial"
            Get-RemoteFile -Url $isoUrl -Dest $partial
            Move-Item -LiteralPath $partial -Destination $installIso -Force
            $isoHash = Get-IsoHash -Path $installIso
            Add-IsoManifest -Path $installIso -Hash $isoHash
            Write-Ok "Downloaded to $(Get-ShortPath $installIso). SHA256 recorded for next time:"
            Write-Host "        $isoHash" -ForegroundColor DarkGray
        }
    }

    # ---- Review ---------------------------------------------------------------
    Write-Panel 'Review' ([ordered]@{
        'VM name'        = $vmName
        'Generation'     = "Gen$generation  " + $(if ($generation -eq 2) { 'UEFI, vTPM, Secure Boot' } else { 'BIOS / MBR' })
        'CPU / RAM'      = "$cpuCount vCPU  /  $memMB MB fixed"
        'Disk'           = "$diskGB GB dynamic VHDX"
        'Storage'        = Join-Path $storageRoot $vmName
        'Switch'         = $(if ($switchName) { $switchName } else { 'none' })
        'Edition'        = $edition
        'Local admin'    = $winUser
        'Computer name'  = $compName
        'Remote Desktop' = $(if ($enableRdp) { 'on' } else { 'off' })
        'Install ISO'    = Get-ShortPath $installIso
    })
    Add-Log "Settings: name=$vmName gen=$generation cpu=$cpuCount memMB=$memMB diskGB=$diskGB switch=$(if($switchName){$switchName}else{'<none>'}) edition=$edition user=$winUser comp=$compName rdp=$enableRdp iso=$installIso"
    Write-Host ""
    if (-not (Read-YesNo "Deploy it?")) { Write-Warn "Aborted. Nothing was changed."; Add-Log "RESULT: ABORTED by user at review." 'WARN'; return }

    # ---- Paths ----------------------------------------------------------------
    $vmFolder = Join-Path $storageRoot $vmName
    New-Item -ItemType Directory -Path $vmFolder -Force | Out-Null
    $vhdxPath  = Join-Path $vmFolder "$vmName.vhdx"
    # The unattend ISO holds the password in plain text. It is built in a brand-new,
    # randomly named folder, created already locked (see New-LockedDirectory), inside
    # the admin-owned cache rather than the VM folder: whoever can write to the VM
    # folder could otherwise rename the locked folder away and plant a junction.
    $isoDir    = Join-Path $script:IsoCache ("unattend-{0}-{1}" -f $vmName, [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-LockedDirectory -Path $isoDir
    $unattIso  = Join-Path $isoDir "$vmName-unattend.iso"

    # ---- 5. Build the unattend ISO -------------------------------------------
    Write-Step 5 "Building the answer file ISO"
    $seed = Join-Path $isoDir 'seed'    # inherits the locked-down ACL
    try {
        New-Item -ItemType Directory -Path $seed -ErrorAction Stop | Out-Null
        $xml = New-AutounattendXml -Generation $generation -ImageName $imageName -ProductKey $productKey `
                 -ComputerName $compName -UserName $winUser -PlainPassword $winPass -Locale $Locale -EnableRdp $enableRdp
        $enc = New-Object System.Text.UTF8Encoding($false)   # UTF-8, no BOM
        [System.IO.File]::WriteAllText((Join-Path $seed 'autounattend.xml'), $xml, $enc)
        $unattIso = New-DataIso -SourceDir $seed -VolumeLabel 'UNATTEND' -OutputIso $unattIso
    } finally {
        Remove-Item $seed -Recurse -Force -ErrorAction SilentlyContinue
        if (Test-Path $seed) { Write-Warn "Could not delete the answer file folder: $seed" }
    }
    Write-Ok "Answer file ISO built, locked to Administrators + SYSTEM."
    # Wipe the plaintext password from memory (it now lives only on the ISO).
    $winPass = $null; $xml = $null

    # ---- 6. Create the disk + VM ---------------------------------------------
    Write-Step 6 "Creating the VM"
    if (Test-Path $vhdxPath) { Remove-Item $vhdxPath -Force }
    New-VHD -Path $vhdxPath -SizeBytes ([int64]$diskGB * 1GB) -Dynamic | Out-Null
    Write-Ok "Created dynamic disk: $vhdxPath ($diskGB GB max)"

    $memBytes = [int64]$memMB * 1MB
    $newVmArgs = @{
        Name               = $vmName
        MemoryStartupBytes = $memBytes
        Generation         = $generation
        VHDPath            = $vhdxPath
        Path               = $storageRoot
    }
    if ($switchName) { $newVmArgs['SwitchName'] = $switchName }
    New-VM @newVmArgs | Out-Null
    Set-VMMemory    -VMName $vmName -DynamicMemoryEnabled $false -StartupBytes $memBytes
    Set-VMProcessor -VMName $vmName -Count $cpuCount
    Set-VM          -VMName $vmName -AutomaticStartAction Nothing -CheckpointType Disabled
    Write-Ok "VM created: $cpuCount vCPU(s), $memMB MB fixed memory."

    # Let this VM's own virtual account (and nobody else new) read the unattend ISO.
    $vmAccount = "NT VIRTUAL MACHINE\$((Get-VM -Name $vmName).Id)"
    & icacls.exe $isoDir /grant "${vmAccount}:(OI)(CI)RX" | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Could not give the VM read access to its unattend ISO (icacls exit $LASTEXITCODE)." }
    Write-Ok "Unattend ISO readable by Administrators, SYSTEM and this VM only."

    # Attach install ISO + unattend ISO
    $installDvd = Add-VMDvdDrive -VMName $vmName -Path $installIso -Passthru
    $unattDvd   = Add-VMDvdDrive -VMName $vmName -Path $unattIso   -Passthru
    Write-Ok "Mounted install ISO + unattend ISO (Setup auto-finds autounattend.xml)."

    if ($generation -eq 2) {
        # Native Win11 compliance: Secure Boot ON (MS template) + vTPM.
        Set-VMFirmware -VMName $vmName -EnableSecureBoot On -SecureBootTemplate 'MicrosoftWindows'
        try {
            Set-VMKeyProtector -VMName $vmName -NewLocalKeyProtector
            Enable-VMTPM -VMName $vmName
            Write-Ok "Gen2: vTPM enabled, Secure Boot ON."
        } catch {
            Write-Warn "Could not enable vTPM ($($_.Exception.Message)). The autounattend bypass keys will still let Setup run."
        }
        # Explicit boot order: install DVD -> hard disk -> unattend DVD -> network.
        # (Matching by path is unreliable - Hyper-V expands 8.3 short paths - so use
        # the drive objects returned by Add-VMDvdDrive.)
        $hdd = Get-VMHardDiskDrive -VMName $vmName | Select-Object -First 1
        $nic = Get-VMNetworkAdapter -VMName $vmName | Select-Object -First 1
        $order = @($installDvd, $hdd, $unattDvd, $nic) | Where-Object { $_ }
        Set-VMFirmware -VMName $vmName -BootOrder $order
        $first = (Get-VMFirmware -VMName $vmName).BootOrder | Select-Object -First 1
        if ($first -and $first.Device -and $first.Device.Id -eq $installDvd.Id) {
            Write-Ok "Boot order: install DVD -> disk -> unattend DVD -> network."
        } else {
            Write-Warn "Could not verify the install DVD is first in the boot order - check VM Settings > Firmware."
        }
    } else {
        Write-Ok "Gen1: BIOS boot order will try the DVD automatically."
    }

    # ---- 7. Power on ----------------------------------------------------------
    Write-Step 7 "Powering on"
    Start-VM -Name $vmName
    if ($generation -eq 2) {
        # Gen2 UEFI shows "Press any key to boot from CD or DVD..." for a few seconds;
        # nobody pressing it = falls through to PXE. Tap Enter via the Hyper-V
        # virtual keyboard for ~12 s to get past it (later reboots then boot the disk).
        try {
            $cs  = Get-CimInstance -Namespace root\virtualization\v2 -ClassName Msvm_ComputerSystem -Filter "ElementName='$vmName'" | Select-Object -First 1
            $kbd = $null
            $kbdDeadline = (Get-Date).AddSeconds(15)
            while (-not $kbd -and (Get-Date) -lt $kbdDeadline) {
                $kbd = Get-CimAssociatedInstance -InputObject $cs -ResultClassName Msvm_Keyboard -ErrorAction SilentlyContinue | Select-Object -First 1
                if (-not $kbd) { Start-Sleep -Milliseconds 250 }
            }
            if ($kbd) {
                $stop = (Get-Date).AddSeconds(12)
                while ((Get-Date) -lt $stop) {
                    Invoke-CimMethod -InputObject $kbd -MethodName TypeKey -Arguments @{ keyCode = [uint32]0x0D } -ErrorAction SilentlyContinue | Out-Null
                    Start-Sleep -Milliseconds 400
                }
                Write-Ok "Sent keypresses to get past 'Press any key to boot from CD or DVD'."
            } else {
                Write-Warn "Virtual keyboard not available - if you see 'Press any key to boot from CD', press a key in the console."
            }
        } catch {
            Write-Warn "Could not send boot keypress ($($_.Exception.Message)). Press a key in the console at the 'boot from CD' prompt."
        }
    }
    Write-Ok "VM started. Setup runs hands-off and lands on the desktop as '$winUser' (~10-20 min)."

    if (Read-YesNo "Open the VM console now to watch it?" $true) {
        Start-Process -FilePath 'vmconnect.exe' -ArgumentList @('localhost', "`"$vmName`"") -ErrorAction SilentlyContinue
    }

    # ---- Optional: wait for the guest to come up, then eject the ISOs ---------
    $waited = $false
    $ip = $null
    if ($switchName -and (Read-YesNo "Wait until Windows is up, then eject both ISOs? (up to 30 min)" $false)) {
        $ip = Wait-Spinner -Text "Waiting for Windows to report an IP (usually 10-20 min)" -TimeoutSec 1800 -Until {
            Get-VMNetworkAdapter -VMName $vmName |
                Select-Object -ExpandProperty IPAddresses -ErrorAction SilentlyContinue |
                Where-Object { $_ -match '^\d{1,3}(\.\d{1,3}){3}$' -and $_ -ne '127.0.0.1' } |
                Select-Object -First 1
        }
        if ($ip) {
            Get-VMDvdDrive -VMName $vmName | Remove-VMDvdDrive
            Remove-Item $isoDir -Recurse -Force -ErrorAction SilentlyContinue
            Write-Ok "Windows is up at $ip. Both ISOs ejected, answer file deleted."
            $waited = $true
        } else {
            Write-Warn "Timed out waiting. The ISOs are still attached; eject them yourself (below)."
        }
    }

    # ---- Done -----------------------------------------------------------------
    $done = [ordered]@{
        'VM'      = $vmName
        'Login'   = "$winUser  (the password you set)"
        'Console' = "vmconnect localhost `"$vmName`""
        'Disk'    = Get-ShortPath $vhdxPath
    }
    if ($ip) { $done['IP'] = $ip }
    if ($script:LogFile) { $done['Log'] = Get-ShortPath $script:LogFile }
    Write-Panel 'Deployed' $done 'Green'
    if (-not $waited) {
        Write-Host ""
        Write-Warn "The answer file ISO holds your password in plain text. Once you're on the desktop:"
        Write-Host "      Get-VMDvdDrive -VMName '$vmName' | Remove-VMDvdDrive" -ForegroundColor White
        Write-Host "      Remove-Item '$isoDir' -Recurse -Force" -ForegroundColor White
    }
    Write-Host ""
    Add-Log "VM disk: $vhdxPath"
    Add-Log "RESULT: SUCCESS - VM '$vmName' created and started."
}

# ----------------------------------------------------------------------------
#  Auto-run unless the script was dot-sourced (. .\Deploy-Windows11VM.ps1)
# ----------------------------------------------------------------------------
if ($MyInvocation.InvocationName -ne '.') {
    try {
        Deploy-Windows11HyperVVM
    } catch {
        Add-Log ("RESULT: FAILED - " + $_.Exception.Message) 'ERROR'
        Add-Log ("At: " + $_.InvocationInfo.PositionMessage.Trim()) 'ERROR'
        $inv = $_.InvocationInfo
        $fail = [ordered]@{ 'Error' = $_.Exception.Message; 'Type' = $_.Exception.GetType().FullName }
        if ($inv -and $inv.MyCommand)        { $fail['Command'] = $inv.MyCommand.Name }
        if ($inv -and $inv.ScriptLineNumber) { $fail['Line'] = $inv.ScriptLineNumber }
        if ($inv -and $inv.Line)             { $fail['Code'] = $inv.Line.Trim() }
        if ($_.Exception.InnerException)     { $fail['Inner'] = $_.Exception.InnerException.Message }
        Write-Panel 'Deployment failed' $fail 'Red'
        if ($_.Exception.Message -match 'Virtual Machine Management service|object was not found') {
            Write-Warn "Looks like the Hyper-V service (vmms) is not running. Try:"
            Write-Info "  Set-Service vmms -StartupType Automatic; Start-Service vmms"
            Write-Info "  Get-Service vmms, vmcompute"
        }
        if ($_.ScriptStackTrace) { Add-Log ("Stack: " + $_.ScriptStackTrace) 'ERROR' }
        if ($script:LogFile) { Write-Err "Full log: $script:LogFile" }
        if ($PSCommandPath) { exit 1 }
    }
}
