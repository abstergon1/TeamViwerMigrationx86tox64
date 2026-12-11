<#
    Migracja TeamViewer Host: EXE x86 -> MSI x64
    z zachowaniem hasla do dostepu nienadzorowanego (PermanentPassword).

    Kolejnosc:
      1. Zapamietanie hasla z galezi 32-bit (w pamieci + kopia w chronionym katalogu)
      2. Deinstalacja wersji x86 (EXE)
      3. Instalacja MSI x64
      4. Wgranie hasla do galezi 64-bit (przy zatrzymanej usludze)
      5. Przypisanie do firmy (0 lub 409 = OK)
      6. Usuniecie kopii hasla

    Uruchamiac jako SYSTEM lub administrator.
    NIE uruchamiac z sesji TeamViewer na tym komputerze - deinstalacja zerwie polaczenie.
    Dziala zarowno w 32-, jak i 64-bitowym PowerShell (rejestr otwierany przez jawne widoki).
#>

$ErrorActionPreference = 'Stop'

# ---------------- Parametry ----------------
$msiPath      = 'C:\Temp\TeamViewer_Host.msi'   # MSI x64 z Management Console
$configId     = ''              # CUSTOMCONFIGID; zostaw puste, jesli nie uzywacie
$assignmentId = ''              # assignment ID z Management Console; puste = pomin przypisanie
# Agent nVision moze uruchamiac skrypt bez pelnego srodowiska - ProgramData z kilku zrodel
$programData  = $env:ProgramData
if (-not $programData) { $programData = [Environment]::GetFolderPath('CommonApplicationData') }
if (-not $programData) { $programData = 'C:\ProgramData' }
$workDir      = Join-Path $programData 'TVMigration'
$backupFile   = Join-Path $workDir 'tv_password.xml'
$logFile      = Join-Path $workDir 'migration.log'
$msiLog       = Join-Path $workDir 'msi_install.log'
$valueNames   = @('PermanentPassword', 'PermanentPasswordDate')
$uninstPath   = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\TeamViewer'
$tvExe        = 'C:\Program Files\TeamViewer\TeamViewer.exe'

# ---------------- Funkcje pomocnicze ----------------
function Write-Log([string]$Message) {
    $line = '{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $Message
    Add-Content -Path $logFile -Value $line
    Write-Output $line
}

function Test-RegKey($BaseKey, [string]$Path) {
    $k = $BaseKey.OpenSubKey($Path)
    if ($k) { $k.Close(); return $true }
    return $false
}

# Widoki rejestru niezalezne od bitowosci procesu PowerShell
$hklm32 = [Microsoft.Win32.RegistryKey]::OpenBaseKey('LocalMachine', 'Registry32')
$hklm64 = [Microsoft.Win32.RegistryKey]::OpenBaseKey('LocalMachine', 'Registry64')

# Katalog roboczy dostepny tylko dla SYSTEM i Administratorow (SID-y - dziala na polskim Windows)
if (-not (Test-Path $workDir)) { New-Item -ItemType Directory -Path $workDir | Out-Null }
icacls $workDir /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' | Out-Null

try {
    if (-not (Test-Path $msiPath)) { throw "Brak pliku MSI: $msiPath" }

    # ---------------- 1. Zapamietanie hasla ----------------
    $saved = @()
    if (Test-Path $backupFile) {
        # Poprzednie uruchomienie przerwalo sie po deinstalacji - bierzemy haslo z kopii
        $saved = @(Import-Clixml -Path $backupFile)
        Write-Log 'Wczytano haslo z kopii po poprzednim, przerwanym uruchomieniu.'
    }
    else {
        $src = $hklm32.OpenSubKey('SOFTWARE\TeamViewer')   # = WOW6432Node\TeamViewer
        if ($src) {
            foreach ($name in $valueNames) {
                $val = $src.GetValue($name, $null, 'DoNotExpandEnvironmentNames')
                if ($null -ne $val) {
                    $saved += [pscustomobject]@{
                        Name  = $name
                        Kind  = $src.GetValueKind($name).ToString()
                        Value = $val
                    }
                }
            }
            $src.Close()
        }
        if ($saved.Count -gt 0) {
            $saved | Export-Clixml -Path $backupFile
            Write-Log "Zapamietano wartosci: $($saved.Name -join ', ')"
        }
        else {
            Write-Log 'Brak hasla w galezi 32-bit - pomijam przenoszenie hasla.'
        }
    }

    # ---------------- 2. Deinstalacja wersji x86 (EXE) ----------------
    if (Test-RegKey $hklm32 $uninstPath) {
        $k = $hklm32.OpenSubKey($uninstPath)
        $uninstaller = ([string]$k.GetValue('UninstallString')).Trim('"')
        $k.Close()

        Write-Log "Deinstalacja: $uninstaller /S"
        Start-Process -FilePath $uninstaller -ArgumentList '/S' -Wait

        # Deinstalator NSIS moze dzialac dalej w tle - czekamy na znikniecie wpisu
        $deadline = (Get-Date).AddMinutes(5)
        while ((Test-RegKey $hklm32 $uninstPath) -and ((Get-Date) -lt $deadline)) { Start-Sleep -Seconds 5 }
        if (Test-RegKey $hklm32 $uninstPath) { throw 'Deinstalacja wersji x86 nie zakonczyla sie w ciagu 5 minut.' }

        Start-Sleep -Seconds 10
        Write-Log 'Wersja x86 odinstalowana.'
    }
    else {
        Write-Log 'Nie znaleziono instalacji x86 (EXE) - pomijam deinstalacje.'
    }

    # ---------------- 3. Instalacja MSI x64 ----------------
    if (Test-Path $tvExe) {
        Write-Log 'TeamViewer x64 jest juz zainstalowany - pomijam instalacje MSI.'
    }
    else {
        $msiArgs = @('/i', "`"$msiPath`"", '/qn', '/norestart', '/l*v', "`"$msiLog`"")
        if ($configId) { $msiArgs += "CUSTOMCONFIGID=$configId" }

        Write-Log 'Instalacja MSI x64...'
        $p = Start-Process -FilePath 'msiexec.exe' -ArgumentList $msiArgs -Wait -PassThru
        if ($p.ExitCode -notin 0, 3010) { throw "msiexec zakonczyl sie kodem $($p.ExitCode) - sprawdz $msiLog" }
        Write-Log "MSI zainstalowane (kod $($p.ExitCode))."
    }

    # Usluga mogla zostac zatrzymana przez poprzednie, przerwane uruchomienie
    $svc = Get-Service -Name 'TeamViewer' -ErrorAction SilentlyContinue
    if ($svc -and $svc.Status -ne 'Running') { Start-Service -Name 'TeamViewer' }

    # Czekamy, az usluga wystartuje i utworzy swoja galaz w rejestrze
    $deadline = (Get-Date).AddMinutes(3)
    do {
        Start-Sleep -Seconds 5
        $svc = Get-Service -Name 'TeamViewer' -ErrorAction SilentlyContinue
        $ready = $svc -and $svc.Status -eq 'Running' -and (Test-RegKey $hklm64 'SOFTWARE\TeamViewer')
    } until ($ready -or ((Get-Date) -gt $deadline))
    if (-not $ready) { throw 'Usluga TeamViewer nie uruchomila sie po instalacji (lub brak galezi HKLM\SOFTWARE\TeamViewer).' }
    Start-Sleep -Seconds 20

    # ---------------- 4. Wgranie hasla do galezi 64-bit ----------------
    if ($saved.Count -gt 0) {
        Stop-Service -Name 'TeamViewer' -Force
        $dst = $hklm64.CreateSubKey('SOFTWARE\TeamViewer')
        foreach ($item in $saved) {
            $kind = [Microsoft.Win32.RegistryValueKind]$item.Kind
            # Wartosc przekazywana bezposrednio do SetValue - przypisanie wyniku "if" do zmiennej
            # rozwija tablice bajtow do object[], czego SetValue nie akceptuje dla REG_BINARY
            if ($kind -eq [Microsoft.Win32.RegistryValueKind]::Binary) {
                $dst.SetValue($item.Name, [byte[]]$item.Value, $kind)
            }
            else {
                $dst.SetValue($item.Name, $item.Value, $kind)
            }
            Write-Log "Zapisano $($item.Name) ($kind)."
        }
        $dst.Close()
        Start-Service -Name 'TeamViewer'
        Write-Log 'Haslo wgrane do HKLM\SOFTWARE\TeamViewer (64-bit).'
        Start-Sleep -Seconds 10
    }

    # ---------------- 5. Przypisanie do firmy ----------------
    if ($assignmentId) {
        $a = Start-Process -FilePath $tvExe -ArgumentList 'assignment', '--id', $assignmentId -Wait -PassThru
        if ($a.ExitCode -notin 0, 409) { throw "Przypisanie nie powiodlo sie, kod: $($a.ExitCode)" }
        Write-Log "Przypisanie: kod $($a.ExitCode) (0 = przypisano, 409 = juz przypisane)."
    }

    # ---------------- 6. Sprzatanie ----------------
    Remove-Item -Path $backupFile -Force -ErrorAction SilentlyContinue
    Write-Log 'Migracja zakonczona.'
    exit 0
}
catch {
    Write-Log "BLAD: $($_.Exception.Message)"
    if (Test-Path $backupFile) {
        Write-Log "Kopia hasla zostaje w $backupFile - ponowne uruchomienie skryptu ja wykorzysta."
    }
    exit 1
}
finally {
    # Niezaleznie od wyniku - usluga TeamViewer ma zostac uruchomiona (zdalny dostep)
    $svc = Get-Service -Name 'TeamViewer' -ErrorAction SilentlyContinue
    if ($svc -and $svc.Status -ne 'Running') {
        try { Start-Service -Name 'TeamViewer'; Write-Log 'Usluga TeamViewer uruchomiona ponownie.' }
        catch { Write-Log "Nie udalo sie uruchomic uslugi TeamViewer: $($_.Exception.Message)" }
    }
    $hklm32.Close()
    $hklm64.Close()
}
