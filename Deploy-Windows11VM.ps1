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
function Write-Banner {
    param([string]$Text)
    $line = ('=' * ($Text.Length + 6))
    Write-Host ""
    Write-Host $line              -ForegroundColor Cyan
    Write-Host "   $Text"         -ForegroundColor Cyan
    Write-Host $line              -ForegroundColor Cyan
    Add-Log "=== $Text ==="
}
function Write-Step { param([int]$N,[string]$Text) Write-Host "`n[$N] $Text" -ForegroundColor Magenta; Add-Log "STEP $N - $Text" }
function Write-Info { param([string]$T) Write-Host "    $T"            -ForegroundColor Gray;   Add-Log $T }
function Write-Ok   { param([string]$T) Write-Host "  [OK] $T"         -ForegroundColor Green;  Add-Log "OK: $T" }
function Write-Warn { param([string]$T) Write-Host "  [!] $T"          -ForegroundColor Yellow; Add-Log $T 'WARN' }
function Write-Err  { param([string]$T) Write-Host "  [X] $T"          -ForegroundColor Red;    Add-Log $T 'ERROR' }

# ----------------------------------------------------------------------------
#  Interactive prompt helpers
# ----------------------------------------------------------------------------
function Read-DefaultString {
    param([string]$Prompt,[string]$Default)
    $suffix = if ($Default) { " [default: $Default]" } else { "" }
    $ans = Read-Host "  > $Prompt$suffix"
    if ([string]::IsNullOrWhiteSpace($ans)) { return $Default }
    return $ans.Trim()
}
function Read-DefaultInt {
    param([string]$Prompt,[int]$Default,[int]$Min=1,[int]$Max=[int]::MaxValue)
    while ($true) {
        $ans = Read-Host "  > $Prompt [default: $Default]"
        if ([string]::IsNullOrWhiteSpace($ans)) { return $Default }
        $n = 0
        if ([int]::TryParse($ans.Trim(),[ref]$n) -and $n -ge $Min -and $n -le $Max) { return $n }
        Write-Warn "Enter a whole number between $Min and $Max (or press Enter for $Default)."
    }
}
function Read-Menu {
    param([string]$Prompt,[string[]]$Options,[int]$Default=1)
    Write-Host "  $Prompt" -ForegroundColor White
    for ($i=0; $i -lt $Options.Count; $i++) {
        $mark = if (($i+1) -eq $Default) { " (default)" } else { "" }
        Write-Host ("     {0}. {1}{2}" -f ($i+1), $Options[$i], $mark) -ForegroundColor Gray
    }
    while ($true) {
        $ans = Read-Host "  > Select 1-$($Options.Count) [default: $Default]"
        if ([string]::IsNullOrWhiteSpace($ans)) { return ($Default-1) }
        $n = 0
        if ([int]::TryParse($ans.Trim(),[ref]$n) -and $n -ge 1 -and $n -le $Options.Count) { return ($n-1) }
        Write-Warn "Pick a number from 1 to $($Options.Count)."
    }
}
function Read-YesNo {
    param([string]$Prompt,[bool]$DefaultYes=$true)
    $d = if ($DefaultYes) { "Y/n" } else { "y/N" }
    while ($true) {
        $ans = (Read-Host "  > $Prompt [$d]").Trim().ToLower()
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
        $s1 = Read-Host "  > $Prompt" -AsSecureString
        $s2 = Read-Host "  > Confirm password" -AsSecureString
        $p1 = ConvertFrom-SecureText $s1
        $p2 = ConvertFrom-SecureText $s2
        $s1.Dispose(); $s2.Dispose()
        if ([string]::IsNullOrEmpty($p1)) { Write-Warn "Password cannot be empty."; continue }
        if ($p1 -cne $p2)                 { Write-Warn "Passwords do not match, try again."; continue }
        return $p1
    }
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
    $name = Split-Path $Url -Leaf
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
                        Write-Progress -Activity "Downloading $name" `
                            -Status ("{0:N1} / {1:N1} MB   {2:N1} MB/s" -f ($sum/1MB), ($total/1MB), $spd) `
                            -PercentComplete ([int](($sum * 100) / $total))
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

    Write-Warn "Not elevated. Creating VMs needs Administrator, so we need a UAC prompt."
    Write-Info "You can review the script before it gets admin rights."

    # Get the script as a file on disk: the one we were launched from, or (when
    # piped via irm | iex) a fresh copy. That file is exactly what runs elevated.
    if ($PSCommandPath) {
        $scriptFile = $PSCommandPath
    } else {
        New-Item -ItemType Directory -Path $WorkRoot -Force | Out-Null
        $scriptFile = Join-Path $WorkRoot 'Deploy-Windows11VM.ps1'
        Write-Info "Downloading a copy to review: $scriptFile"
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
        if (-not $want -or $want -ne (Get-FileHash -Path $scriptFile -Algorithm SHA256).Hash) {
            Remove-Item $scriptFile -Force -ErrorAction SilentlyContinue
            throw "Downloaded script does not match the release SHA256SUMS. Not elevating."
        }
        Write-Ok "Checksum matches the release SHA256SUMS."
    }
    $hash = (Get-FileHash -Path $scriptFile -Algorithm SHA256).Hash
    Write-Info "File   : $scriptFile"
    Write-Info "SHA256 : $hash"
    Write-Info "Provenance (optional): gh attestation verify `"$scriptFile`" --repo PhilippRieth/windows11-hyperv-deploy"

    $choice = Read-Menu "What now?" @(
        'Open the script so I can review it first (recommended)',
        'Skip review and elevate',
        'Abort'
    ) 1
    if ($choice -eq 2) { Write-Info "Aborted. Nothing was changed."; return $false }
    if ($choice -eq 0) {
        Start-Process -FilePath 'notepad.exe' -ArgumentList "`"$scriptFile`""
        Read-Host "  > Opened in Notepad. Press Enter when you're done reading" | Out-Null
        $newHash = (Get-FileHash -Path $scriptFile -Algorithm SHA256).Hash
        if ($newHash -ne $hash) {
            Write-Err "File changed since the checksum check (SHA256 now $newHash). Not elevating."
            return $false
        }
        if (-not (Read-YesNo "Reviewed. Elevate and run it?" $true)) {
            Write-Info "Fair enough. Nothing was changed on this machine."
            return $false
        }
    } else {
        Write-Info "Elevating without review."
    }

    $exe = (Get-Process -Id $PID).Path
    try {
        Start-Process -FilePath $exe -Verb RunAs -ErrorAction Stop -ArgumentList @(
            '-NoExit', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$scriptFile`"")
    } catch {
        throw "UAC elevation was cancelled or failed: $($_.Exception.Message)"
    }
    Write-Ok "Elevated window launched - the setup continues there. This window is done."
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

    Write-Banner "Deploy an unattended Windows 11 VM on Hyper-V"
    if ($logPath) { Write-Info "Logging this run to: $logPath" }
    Write-Host @"
    This wizard gets a Windows 11 ISO (yours, or auto-downloaded via Fido),
    bakes your local account / computer name / settings into an autounattend.xml
    ISO, then creates and boots the VM. Windows Setup runs completely hands-off
    and drops you on the desktop. Just answer the prompts (Enter = the default).
"@ -ForegroundColor DarkGray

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
    Write-Step 3 "Windows edition and local account (baked into autounattend.xml)"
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
    Write-Step 4 "Windows 11 install ISO"
    Write-Info "You can point at an ISO you already have, or leave blank to auto-download"
    Write-Info "the OFFICIAL Microsoft consumer ISO via Fido (pbatard/Fido, ~5-6 GB)."
    $installIso = Read-DefaultString "Path to an existing Windows 11 ISO (blank = auto-download)" ""

    if ($installIso -and (Test-Path $installIso)) {
        Write-Ok "Using existing ISO: $installIso"
    } else {
        if ($installIso) { Write-Warn "'$installIso' not found - falling back to auto-download." }
        Write-Info "Fetching Fido and asking Microsoft for the current Windows 11 download link..."
        # Unguessable name in C:\Windows\Temp: standard users can't list, change or
        # replace files an admin creates there, so the hashed file is the one that runs.
        $fido = Join-Path $env:WINDIR ("Temp\Fido-{0}.ps1" -f [guid]::NewGuid().ToString('N'))
        try { Get-RemoteFile -Url $FidoUrl -Dest $fido } catch { throw "Could not download Fido from $FidoUrl : $($_.Exception.Message)" }
        if ((Get-FileHash -Path $fido -Algorithm SHA256).Hash -ne $FidoSha256) {
            Remove-Item $fido -Force -ErrorAction SilentlyContinue
            throw "Fido.ps1 does not match its pinned SHA256. Not running it."
        }
        Write-Ok "Fido.ps1 matches its pinned SHA256."

        # Fido runs best under Windows PowerShell 5.1; -GetUrl prints just the URL.
        $ps51 = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $fidoHost = if (Test-Path $ps51) { $ps51 } else { (Get-Process -Id $PID).Path }
        Write-Info "Requesting the direct download URL (this can take ~15-30s)..."
        $isoUrl = $null
        try {
            $out = & $fidoHost -NoProfile -ExecutionPolicy Bypass -File $fido -Win 11 -Lang English -Arch x64 -GetUrl 2>&1
            $isoUrl = ($out | Where-Object { $_ -match '^https?://' } | Select-Object -Last 1)
            if ($isoUrl) { $isoUrl = $isoUrl.Trim() }
        } catch { Write-Warn "Fido failed: $($_.Exception.Message)" }
        finally { Remove-Item $fido -Force -ErrorAction SilentlyContinue }

        if ($isoUrl -and $isoUrl -notmatch '^https://') { Write-Warn "Ignoring non-HTTPS ISO URL from Fido."; $isoUrl = $null }
        if (-not $isoUrl) {
            Write-Err "Could not get a download URL from Fido automatically."
            Write-Info "Download a Windows 11 ISO manually, then re-run and give its path:"
            Write-Info "  https://www.microsoft.com/software-download/windows11"
            throw "No Windows 11 ISO available."
        }
        Write-Ok "Got official download URL (valid for a limited time)."
        Add-Log "ISO URL host: $([uri]$isoUrl | Select-Object -ExpandProperty Host)"
        $installIso = Join-Path $WorkRoot ("Win11_{0}_x64.iso" -f $Locale)
        if (Test-Path $installIso) {
            if (Read-YesNo "A previously downloaded ISO exists at $installIso - reuse it?") {
                Write-Ok "Reusing $installIso"
            } else { Remove-Item $installIso -Force; Write-Info "Downloading fresh ISO..."; Get-RemoteFile -Url $isoUrl -Dest $installIso }
        } else {
            Write-Info "Downloading Windows 11 ISO (~5-6 GB)..."
            Get-RemoteFile -Url $isoUrl -Dest $installIso
        }
        Write-Ok "ISO ready: $installIso"
    }

    # ---- Review ---------------------------------------------------------------
    Write-Banner "Review"
    Write-Host ("    VM name        : {0}" -f $vmName)   -ForegroundColor White
    Write-Host ("    Generation     : Gen{0} ({1})" -f $generation, ($(if($generation -eq 2){'UEFI + vTPM + Secure Boot'}else{'BIOS/MBR'}))) -ForegroundColor White
    Write-Host ("    vCPUs          : {0}" -f $cpuCount) -ForegroundColor White
    Write-Host ("    Memory         : {0} MB (FIXED)" -f $memMB) -ForegroundColor White
    Write-Host ("    Disk           : {0} GB (dynamic vhdx)" -f $diskGB) -ForegroundColor White
    Write-Host ("    Storage        : {0}\{1}" -f $storageRoot, $vmName) -ForegroundColor White
    Write-Host ("    Switch         : {0}" -f ($(if($switchName){$switchName}else{'<none>'}))) -ForegroundColor White
    Write-Host ("    Edition        : {0}" -f $edition)  -ForegroundColor White
    Write-Host ("    Local admin    : {0}" -f $winUser)  -ForegroundColor White
    Write-Host ("    Computer name  : {0}" -f $compName) -ForegroundColor White
    Write-Host ("    Remote Desktop : {0}" -f ($(if($enableRdp){'enabled'}else{'off'}))) -ForegroundColor White
    Write-Host ("    Install ISO    : {0}" -f $installIso) -ForegroundColor White
    Add-Log "Settings: name=$vmName gen=$generation cpu=$cpuCount memMB=$memMB diskGB=$diskGB switch=$(if($switchName){$switchName}else{'<none>'}) edition=$edition user=$winUser comp=$compName rdp=$enableRdp iso=$installIso"
    if (-not (Read-YesNo "`n  Proceed with deployment?")) { Write-Warn "Aborted by user."; Add-Log "RESULT: ABORTED by user at review." 'WARN'; return }

    # ---- Paths ----------------------------------------------------------------
    $vmFolder = Join-Path $storageRoot $vmName
    New-Item -ItemType Directory -Path $vmFolder -Force | Out-Null
    $vhdxPath  = Join-Path $vmFolder "$vmName.vhdx"
    # The unattend ISO holds the password in plain text, so it is built in a folder
    # locked to Administrators + SYSTEM before a single byte is written.
    $isoDir    = Join-Path $vmFolder 'unattend'
    New-Item -ItemType Directory -Path $isoDir -Force | Out-Null
    & icacls.exe $isoDir /inheritance:r /grant:r '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-18:(OI)(CI)F' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Could not lock down '$isoDir' (icacls exit $LASTEXITCODE). Not writing the password to disk." }
    $unattIso  = Join-Path $isoDir "$vmName-unattend.iso"

    # ---- 5. Build the unattend ISO -------------------------------------------
    Write-Step 5 "Building autounattend.xml ISO (edition / account / settings)"
    $seed = Join-Path $WorkRoot ("unattend-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $seed -Force | Out-Null
    $xml = New-AutounattendXml -Generation $generation -ImageName $imageName -ProductKey $productKey `
             -ComputerName $compName -UserName $winUser -PlainPassword $winPass -Locale $Locale -EnableRdp $enableRdp
    $enc = New-Object System.Text.UTF8Encoding($false)   # UTF-8, no BOM
    [System.IO.File]::WriteAllText((Join-Path $seed 'autounattend.xml'), $xml, $enc)
    $unattIso = New-DataIso -SourceDir $seed -VolumeLabel 'UNATTEND' -OutputIso $unattIso
    Remove-Item $seed -Recurse -Force -ErrorAction SilentlyContinue
    Write-Ok "Unattend ISO: $unattIso"
    # Wipe the plaintext password from memory (it now lives only on the ISO).
    $winPass = $null; $xml = $null

    # ---- 6. Create the disk + VM ---------------------------------------------
    Write-Step 6 "Creating the Hyper-V VM"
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
    Write-Step 7 "Powering on - Windows Setup will run unattended"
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
    Write-Ok "VM started. Setup partitions the disk, installs Windows, reboots a few"
    Write-Info "times, creates '$winUser', and autologs in to the desktop (~10-20 min)."

    if (Read-YesNo "Open the VM console now to watch it?" $true) {
        Start-Process -FilePath 'vmconnect.exe' -ArgumentList @('localhost', "`"$vmName`"") -ErrorAction SilentlyContinue
    }

    # ---- Optional: wait for the guest to come up, then eject the ISOs ---------
    $waited = $false
    if ($switchName -and (Read-YesNo "Wait here until the VM is up, then auto-eject both ISOs? (up to 30 min)" $false)) {
        Write-Info "Waiting for the VM to report an IP (means Windows is up and running)..."
        $deadline = (Get-Date).AddMinutes(30)
        do {
            Start-Sleep -Seconds 10
            $ip = Get-VMNetworkAdapter -VMName $vmName |
                    Select-Object -ExpandProperty IPAddresses -ErrorAction SilentlyContinue |
                    Where-Object { $_ -match '^\d{1,3}(\.\d{1,3}){3}$' -and $_ -ne '127.0.0.1' } |
                    Select-Object -First 1
            Write-Host "." -NoNewline -ForegroundColor $(if($ip){'Green'}else{'DarkGray'})
        } while (-not $ip -and (Get-Date) -lt $deadline)
        Write-Host ""
        if ($ip) {
            Get-VMDvdDrive -VMName $vmName | Remove-VMDvdDrive
            Remove-Item $isoDir -Recurse -Force -ErrorAction SilentlyContinue
            Write-Ok "VM is up at $ip. Ejected both ISOs and deleted the unattend ISO."
            $waited = $true
        } else {
            Write-Warn "Timed out waiting. Leaving the ISOs mounted - eject them manually (see below)."
        }
    }

    # ---- Done -----------------------------------------------------------------
    Write-Banner "Done - your Windows 11 VM is deploying"
    Write-Host ("    VM name   : {0}" -f $vmName)   -ForegroundColor White
    Write-Host ("    Login     : {0} / (the password you set)" -f $winUser) -ForegroundColor Green
    Write-Host ("    Console   : vmconnect.exe localhost `"{0}`"" -f $vmName) -ForegroundColor Gray
    Write-Host ("    Disk      : {0}" -f $vhdxPath) -ForegroundColor Gray
    if (-not $waited) {
        Write-Host ""
        Write-Warn "SECURITY: the unattend ISO holds your password in plain text."
        Write-Info "Once you're on the desktop, eject + delete it with:"
        Write-Info "  Get-VMDvdDrive -VMName '$vmName' | Remove-VMDvdDrive"
        Write-Info "  Remove-Item '$isoDir' -Recurse -Force"
    }
    Write-Host ""
    Add-Log "VM disk: $vhdxPath"
    Add-Log "RESULT: SUCCESS - VM '$vmName' created and started."
    if ($script:LogFile) { Write-Info "Log saved to: $script:LogFile" }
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
        Write-Host ""
        Write-Err "Deployment failed: $($_.Exception.Message)"
        Write-Host ("      Error type : {0}" -f $_.Exception.GetType().FullName) -ForegroundColor DarkRed
        if ($inv) {
            if ($inv.MyCommand)    { Write-Host ("      Command    : {0}" -f $inv.MyCommand.Name) -ForegroundColor DarkRed }
            if ($inv.ScriptLineNumber) { Write-Host ("      Line       : {0}" -f $inv.ScriptLineNumber) -ForegroundColor DarkRed }
            if ($inv.Line)         { Write-Host ("      Code       : {0}" -f $inv.Line.Trim()) -ForegroundColor DarkRed }
        }
        if ($_.Exception.InnerException) {
            Write-Host ("      Inner      : {0}" -f $_.Exception.InnerException.Message) -ForegroundColor DarkRed
        }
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
