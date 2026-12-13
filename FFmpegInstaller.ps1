# ================= Логирование =================
$script:LogPath = Join-Path $env:TEMP ("Install-FFmpeg_{0:yyyyMMdd_HHmmss}.log" -f (Get-Date))
function Write-Log {
    param([string]$Message = "", [string]$Color = "Gray")
    if ($Message) { Write-Host $Message -ForegroundColor $Color }
    try {
        $ts = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
        Add-Content -Path $script:LogPath -Value "[$ts] $Message" -ErrorAction SilentlyContinue
    } catch { }
}

# ================= Авто-повышение =================
try {
    $principal = New-Object Security.Principal.WindowsPrincipal(
        [Security.Principal.WindowsIdentity]::GetCurrent())
    $isAdmin = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
} catch { $isAdmin = $false }

if (-not $isAdmin) {
    $scriptPath = $MyInvocation.MyCommand.Path
    if (-not $scriptPath) {
        Write-Log "Не удалось определить путь к скрипту. Запустите от администратора вручную." "Red"
        exit 1
    }
    Write-Log "Запрос прав администратора..." "Yellow"
    try {
        Start-Process powershell.exe -Verb RunAs -ArgumentList @(
            "-NoProfile",
            "-ExecutionPolicy", "Bypass",
            "-File", "`"$scriptPath`""
        ) | Out-Null
    } catch {
        Write-Log "Не удалось повысить права: $_" "Red"
        try { $null = Read-Host } catch { Start-Sleep -Seconds 10 }
    }
    exit
}

# ================= Основная логика =================
try {
    $ErrorActionPreference = "Stop"
    $ProgressPreference    = "Continue"
    try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }

    # ---- пути ----
    $systemDrive = $env:SystemDrive
    $ffmpegDir   = "$systemDrive\ffmpeg"
    $ffmpegBin   = "$ffmpegDir\bin"

    # ---- утилиты ----
    function Clear-CurrentLine {
        try {
            $w = [Console]::BufferWidth
            if ($w -lt 2) { $w = 80 }
            $blank = ' ' * ($w - 1)
            Write-Host ("`r" + $blank + "`r") -NoNewline
        } catch { }
    }

    function Clear-From {
        param([int]$Top)
        try {
            $cur = [Console]::CursorTop
            if ($cur -lt $Top) { return }
            $w = [Console]::BufferWidth
            if ($w -lt 2) { $w = 80 }
            $blank = ' ' * ($w - 1)
            for ($y = $Top; $y -le $cur; $y++) {
                [Console]::SetCursorPosition(0, $y)
                [Console]::Write($blank)
            }
            [Console]::SetCursorPosition(0, $Top)
        } catch { }
    }

    # Полная очистка экрана + опциональное сообщение
    function Clear-Step {
        param([string]$Message = "", [string]$Color = "DarkGray")
        try { [Console]::Clear() }
        catch {
            try { Clear-Host }
            catch { try { Clear-CurrentLine } catch { } }
        }
        if ($Message) { Write-Log $Message $Color }
    }

    function Wait-AnyKey {
        if ($script:_AlreadyWaited) { return }
        $script:_AlreadyWaited = $true
        Write-Log ""
        Write-Log "Нажмите любую клавишу для выхода..." "Gray"
        try {
            $null = $Host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown")
        } catch {
            try { $null = Read-Host } catch { Start-Sleep -Seconds 20 }
        }
    }

    function Exit-Script {
        param([string]$Message, [string]$Color = "Red")
        if ($Message) { Write-Log $Message $Color }
        Wait-AnyKey
        exit 1
    }

    function Remove-PathEntry {
        param(
            [string]$EntryToRemove,
            [ValidateSet("Machine", "User")] [string]$Scope
        )
        try {
            $current = [Environment]::GetEnvironmentVariable("PATH", $Scope)
            if ([string]::IsNullOrEmpty($current)) { return $false }
            $target = $EntryToRemove.TrimEnd('\').Trim()
            $kept = @(); $removed = $false
            foreach ($p in ($current -split ';')) {
                if ([string]::IsNullOrWhiteSpace($p)) { continue }
                if ($p.TrimEnd('\').Trim() -ieq $target) { $removed = $true; continue }
                $kept += $p
            }
            if (-not $removed) { return $false }
            [Environment]::SetEnvironmentVariable("PATH", ($kept -join ';'), $Scope)
            return $true
        } catch {
            Write-Log "Remove-PathEntry ($Scope) error: $_" "Yellow"
            return $false
        }
    }

    function Get-FFmpegVersionSafe {
        param([string]$ExePath)
        try {
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName               = $ExePath
            $psi.Arguments              = "-version"
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError  = $true
            $psi.UseShellExecute        = $false
            $psi.CreateNoWindow         = $true
            $p = [System.Diagnostics.Process]::Start($psi)
            $stdout = $p.StandardOutput.ReadToEnd()
            $null   = $p.StandardError.ReadToEnd()
            if (-not $p.WaitForExit(5000)) { try { $p.Kill() } catch { } }
            try { $p.Dispose() } catch { }
            if ($stdout -match 'ffmpeg version\s+(\S+)') { return $Matches[1] }
        } catch { }
        return $null
    }

    function Get-FFmpegStatus {
        $st = [PSCustomObject]@{
            InPath          = $false
            PathExe         = $null
            PathSource      = $null
            Version         = $null
            WingetInstalled = $false
            FolderExists    = $false
            ManualInstalled = $false
            MachineHasBin   = $false
            UserHasBin      = $false
        }
        try {
            $cmd = $null
            try {
                $cmd = Get-Command ffmpeg.exe -CommandType Application -ErrorAction SilentlyContinue |
                       Select-Object -First 1
            } catch { }

            if ($cmd -and $cmd.Source -and (Test-Path -LiteralPath $cmd.Source)) {
                $st.InPath  = $true
                $st.PathExe = $cmd.Source
                try {
                    $exeDir      = Split-Path -LiteralPath $cmd.Source -Parent
                    $machinePath = [Environment]::GetEnvironmentVariable("PATH", "Machine")
                    $userPath    = [Environment]::GetEnvironmentVariable("PATH", "User")
                    foreach ($p in ($machinePath -split ';')) {
                        if ($p.TrimEnd('\') -ieq $exeDir.TrimEnd('\')) { $st.PathSource = "Machine"; break }
                    }
                    if (-not $st.PathSource) {
                        foreach ($p in ($userPath -split ';')) {
                            if ($p.TrimEnd('\') -ieq $exeDir.TrimEnd('\')) { $st.PathSource = "User"; break }
                        }
                    }
                } catch { }
                $st.Version = Get-FFmpegVersionSafe -ExePath $cmd.Source
            }
        } catch { Write-Log "Get-FFmpegStatus [cmd]: $_" "Yellow" }

        try {
            if (Get-Command winget -ErrorAction SilentlyContinue) {
                $out = & winget list --id Gyan.FFmpeg -e --accept-source-agreements 2>$null | Out-String
                if ($LASTEXITCODE -eq 0 -and $out -match "Gyan\.FFmpeg") {
                    $st.WingetInstalled = $true
                }
            }
        } catch { Write-Log "Get-FFmpegStatus [winget]: $_" "Yellow" }

        try {
            if (Test-Path -LiteralPath $ffmpegDir) { $st.FolderExists = $true }
            $machinePath = [Environment]::GetEnvironmentVariable("PATH", "Machine")
            $userPath    = [Environment]::GetEnvironmentVariable("PATH", "User")
            foreach ($p in ($machinePath -split ';')) {
                if ($p.TrimEnd('\') -ieq $ffmpegBin.TrimEnd('\')) { $st.MachineHasBin = $true; break }
            }
            foreach ($p in ($userPath -split ';')) {
                if ($p.TrimEnd('\') -ieq $ffmpegBin.TrimEnd('\')) { $st.UserHasBin = $true; break }
            }
            $st.ManualInstalled = $st.FolderExists -and
                                  (Test-Path -LiteralPath "$ffmpegBin\ffmpeg.exe") -and
                                  ($st.MachineHasBin -or $st.UserHasBin)
        } catch { Write-Log "Get-FFmpegStatus [paths]: $_" "Yellow" }

        return $st
    }

    function Show-FFmpegStatus {
        param($Status)
        Write-Log ""
        Write-Log "Проверка текущей установки FFmpeg:" "Cyan"
        Write-Log ""
        if ($Status.InPath) {
            Write-Log "  [V] Найден в PATH: $($Status.PathExe)" "Green"
            if ($Status.Version)    { Write-Log "      Версия: $($Status.Version)" "DarkGray" }
            if ($Status.PathSource) { Write-Log "      Источник PATH: $($Status.PathSource)" "DarkGray" }
        } else { Write-Log "  [ ] ffmpeg.exe в PATH не найден" "DarkGray" }

        if ($Status.WingetInstalled) { Write-Log "  [V] Установлен через winget (Gyan.FFmpeg)" "Green" }
        else                         { Write-Log "  [ ] Не зарегистрирован в winget" "DarkGray" }

        if ($Status.ManualInstalled) {
            Write-Log "  [V] Ручная установка в $ffmpegDir (подключена к PATH)" "Green"
        } elseif ($Status.FolderExists) {
            Write-Log "  [!] Папка $ffmpegDir существует, но не подключена к PATH" "Yellow"
        } else {
            Write-Log "  [ ] Папки $ffmpegDir нет" "DarkGray"
        }
        Write-Log ""
    }

    # ---- Скачивание с прогресс-баром ----
    function Download-WithProgress {
        param(
            [Parameter(Mandatory)][string]$Url,
            [Parameter(Mandatory)][string]$OutFile
        )

        $total = -1
        try {
            $head = [System.Net.HttpWebRequest]::Create($Url)
            $head.Method            = "HEAD"
            $head.UserAgent         = "Mozilla/5.0 (compatible; FFmpegInstaller/1.5)"
            $head.AllowAutoRedirect = $true
            $head.Timeout           = 30000
            $hres  = $head.GetResponse()
            $total = $hres.ContentLength
            $hres.Close()
        } catch { }

        $req = [System.Net.HttpWebRequest]::Create($Url)
        $req.UserAgent         = "Mozilla/5.0 (compatible; FFmpegInstaller/1.5)"
        $req.AllowAutoRedirect = $true
        $req.Timeout           = 30000
        $resp = $req.GetResponse()
        if ($total -le 0) { $total = $resp.ContentLength }

        $inStream  = $resp.GetResponseStream()
        $outStream = [System.IO.File]::Create($OutFile)
        try {
            $buffer      = New-Object byte[] 1048576
            $readTotal   = [long]0
            $lastPercent = -1
            $start       = Get-Date
            while (($n = $inStream.Read($buffer, 0, $buffer.Length)) -gt 0) {
                $outStream.Write($buffer, 0, $n)
                $readTotal += $n
                if ($total -gt 0) {
                    $percent = [int]([math]::Floor($readTotal * 100 / $total))
                    if ($percent -ne $lastPercent) {
                        $lastPercent = $percent
                        $elapsed = ((Get-Date) - $start).TotalSeconds
                        $speed   = if ($elapsed -gt 0.5) { ($readTotal / 1MB) / $elapsed } else { 0 }
                        $barLen  = 40
                        $filled  = [int]($percent * $barLen / 100)
                        $bar     = ("#" * $filled).PadRight($barLen, "-")
                        $readMB  = [math]::Round($readTotal / 1MB, 1)
                        $totalMB = [math]::Round($total     / 1MB, 1)
                        Write-Host ("`r  [{0}] {1,3}%  {2,7} / {3,7} MB  {4,5:N1} MB/s " -f `
                            $bar, $percent, $readMB, $totalMB, $speed) -NoNewline
                    }
                } else {
                    $readMB = [math]::Round($readTotal / 1MB, 1)
                    Write-Host ("`r  Скачано {0,7} MB..." -f $readMB) -NoNewline
                }
            }
            Clear-CurrentLine
        } finally {
            try { $outStream.Close() } catch { }
            try { $inStream.Close()  } catch { }
            try { $resp.Close()      } catch { }
        }
    }

    # ---- Распаковка ZIP с прогресс-баром ----
    function Expand-ArchiveWithProgress {
        param(
            [Parameter(Mandatory)][string]$ArchivePath,
            [Parameter(Mandatory)][string]$DestinationPath
        )
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip = [System.IO.Compression.ZipFile]::OpenRead($ArchivePath)
        try {
            $total = $zip.Entries.Count
            $i     = 0
            foreach ($entry in $zip.Entries) {
                $i++
                $relPath  = $entry.FullName -replace '/', '\'
                $destPath = Join-Path $DestinationPath $relPath

                if ([string]::IsNullOrEmpty($entry.Name)) {
                    New-Item -ItemType Directory -Path $destPath -Force | Out-Null
                } else {
                    $destDir = Split-Path -Parent $destPath
                    if (-not (Test-Path -LiteralPath $destDir)) {
                        New-Item -ItemType Directory -Path $destDir -Force | Out-Null
                    }
                    [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $destPath, $true)
                }

                $percent = [int]($i * 100 / $total)
                $barLen  = 40
                $filled  = [int]($percent * $barLen / 100)
                $bar     = ("#" * $filled).PadRight($barLen, "-")
                Write-Host ("`r  [{0}] {1,3}%  ({2}/{3})" -f $bar, $percent, $i, $total) -NoNewline
            }
            Clear-CurrentLine
        } finally {
            $zip.Dispose()
        }
    }

    function Invoke-FFmpegUninstall {
        param([switch]$Silent)
        $status   = Get-FFmpegStatus
        $anyFound = $status.InPath -or $status.WingetInstalled -or $status.FolderExists `
                    -or $status.MachineHasBin -or $status.UserHasBin
        if (-not $anyFound) { Write-Log "FFmpeg не найден — нечего удалять." "Green"; return }

        if (-not $Silent) {
            $blockTop = 0
            try { $blockTop = [Console]::CursorTop } catch { }
            Show-FFmpegStatus -Status $status
            $confirm = Read-Host "Удалить FFmpeg? Введите Y для подтверждения"
            Clear-From -Top $blockTop
            if ($confirm -notmatch '^[Yy]$') { Write-Log "Отменено пользователем." "Yellow"; return }
        }

        if ($status.WingetInstalled) {
            Write-Log "Удаление пакета через winget..." "Cyan"
            try {
                & winget uninstall --id Gyan.FFmpeg -e --accept-source-agreements
                if ($LASTEXITCODE -ne 0) { Write-Log "  ПРЕДУПРЕЖДЕНИЕ: winget uninstall вернул $LASTEXITCODE." "Yellow" }
                else                     { Write-Log "  Пакет winget удалён." "Green" }
            } catch { Write-Log "  Ошибка winget uninstall: $_" "Yellow" }
            Clear-Step
        }

        if (Test-Path -LiteralPath $ffmpegDir) {
            Write-Log "Удаление папки $ffmpegDir ..." "Cyan"
            try { Remove-Item -LiteralPath $ffmpegDir -Recurse -Force -ErrorAction Stop
                  Write-Log "  Папка удалена." "Green" }
            catch { Write-Log "  Не удалось полностью удалить папку: $_" "Yellow" }
            Clear-Step
        }

        Write-Log "Очистка PATH..." "Cyan"
        $rm = Remove-PathEntry -EntryToRemove $ffmpegBin -Scope "Machine"
        $ru = Remove-PathEntry -EntryToRemove $ffmpegBin -Scope "User"
        if ($rm) { Write-Log "  Удалено из системного PATH." "Green" }
        if ($ru) { Write-Log "  Удалено из PATH пользователя." "Green" }
        if (-not $rm -and -not $ru) { Write-Log "  $ffmpegBin в PATH не найден." "DarkGray" }

        Clear-Step -Message "Удаление завершено." -Color "Green"
    }

    function Assert-CanInstall {
        $status   = Get-FFmpegStatus
        $anyFound = $status.InPath -or $status.WingetInstalled -or $status.FolderExists `
                    -or $status.MachineHasBin -or $status.UserHasBin
        if (-not $anyFound) {
            Write-Log "FFmpeg не обнаружен — можно устанавливать." "Green"
            return $true
        }

        $blockTop = 0
        try { $blockTop = [Console]::CursorTop } catch { }
        Show-FFmpegStatus -Status $status
        if ($status.WingetInstalled -and $status.ManualInstalled) {
            Write-Log "ВНИМАНИЕ: обнаружены ОБЕ установки — конфликт в PATH." "Yellow"
            Write-Log ""
        }
        $answer = Read-Host "Переустановить? Текущая установка будет полностью удалена (Y/N)"
        Clear-From -Top $blockTop

        if ($answer -notmatch '^[Yy]$') {
            Write-Log "Установка отменена — FFmpeg уже установлен." "Yellow"
            return $false
        }
        Invoke-FFmpegUninstall -Silent
        return $true
    }

    function Invoke-FFmpegInstallWinget {
        Write-Log ""
        Write-Log "Установка FFmpeg через winget..." "Cyan"
        if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
            Exit-Script "ОШИБКА: winget не найден в системе."
        }
        & winget install --id Gyan.FFmpeg -e --scope machine --accept-source-agreements --accept-package-agreements
        if ($LASTEXITCODE -ne 0) {
            Write-Log "ПРИМЕЧАНИЕ: winget завершился с кодом $LASTEXITCODE." "Yellow"
        }
        Clear-Step
    }

    function Invoke-FFmpegInstallGitHub {
        Write-Log ""
        Write-Log "Определяем последний релиз на GitHub..." "Cyan"
        $tag = $null
        try {
            $req = [System.Net.HttpWebRequest]::Create("https://github.com/GyanD/codexffmpeg/releases/latest")
            $req.Method            = "HEAD"
            $req.AllowAutoRedirect = $false
            $req.UserAgent         = "Mozilla/5.0 (compatible; FFmpegInstaller/1.5)"
            $req.Timeout           = 30000
            $resp     = $req.GetResponse()
            $location = $resp.Headers["Location"]
            $resp.Close()
            if ($location -match '/tag/([^/]+)/?$') { $tag = $Matches[1] }
        } catch { Write-Log "Ошибка определения тега: $_" "Yellow" }

        if (-not $tag) { Exit-Script "ОШИБКА: не удалось определить последний тег релиза." }
        Write-Log "Последний тег: $tag" "Green"

        $assetName   = "ffmpeg-$tag-full_build.zip"
        $downloadUrl = "https://github.com/GyanD/codexffmpeg/releases/download/$tag/$assetName"
        $tempArchive = Join-Path $env:TEMP $assetName
        Write-Log "URL загрузки: $downloadUrl" "DarkGray"
        Write-Log ""

        if (Test-Path -LiteralPath $tempArchive) { Remove-Item -LiteralPath $tempArchive -Force }
        Write-Log "Скачивание ZIP-архива (это может занять время)..." "Cyan"
        try { Download-WithProgress -Url $downloadUrl -OutFile $tempArchive }
        catch { Exit-Script "ОШИБКА: скачивание не удалось: $_" }

        if (-not (Test-Path -LiteralPath $tempArchive) -or (Get-Item -LiteralPath $tempArchive).Length -eq 0) {
            Exit-Script "ОШИБКА: скачанный архив пуст или отсутствует."
        }
        Clear-Step -Message "Скачивание завершено." -Color "Green"
        Write-Log ""

        Write-Log "Распаковка ZIP-архива..." "Cyan"
        $tempExtract = Join-Path $env:TEMP "ffmpeg_extract_$(Get-Random)"
        New-Item -ItemType Directory -Path $tempExtract -Force | Out-Null
        try { Expand-ArchiveWithProgress -ArchivePath $tempArchive -DestinationPath $tempExtract }
        catch {
            Remove-Item -LiteralPath $tempExtract -Recurse -Force -ErrorAction SilentlyContinue
            Exit-Script "ОШИБКА: распаковка ZIP не удалась: $_"
        }
        Clear-Step -Message "Распаковка завершена." -Color "Green"

        Write-Log ""
        Write-Log "Установка в $ffmpegDir ..." "Cyan"
        if (Test-Path -LiteralPath $ffmpegDir) { Remove-Item -LiteralPath $ffmpegDir -Recurse -Force }

        try {
            $inner = Get-ChildItem -LiteralPath $tempExtract -Directory | Select-Object -First 1
            if ($inner) {
                Move-Item -LiteralPath $inner.FullName -Destination $ffmpegDir -Force
            } else {
                Move-Item -LiteralPath $tempExtract -Destination $ffmpegDir -Force
            }
        } finally {
            if (Test-Path -LiteralPath $tempExtract) {
                Remove-Item -LiteralPath $tempExtract -Recurse -Force -ErrorAction SilentlyContinue
            }
        }

        if (-not (Test-Path -LiteralPath "$ffmpegBin\ffmpeg.exe")) {
            Exit-Script "ОШИБКА: после распаковки не найден $ffmpegBin\ffmpeg.exe"
        }
        Clear-Step -Message "Установлено в $ffmpegDir" -Color "Green"

        Write-Log "Удаление временного архива..." "Cyan"
        Remove-Item -LiteralPath $tempArchive -Force -ErrorAction SilentlyContinue
        Clear-Step
        if (Test-Path -LiteralPath $tempArchive) {
            Write-Log "  ПРЕДУПРЕЖДЕНИЕ: файл $tempArchive всё ещё существует." "Yellow"
        }

        Write-Log ""
        Write-Log "Обновление системного PATH (псевдонимы команд ffmpeg/ffprobe/ffplay)..." "Cyan"
        $machinePath = [Environment]::GetEnvironmentVariable("PATH", "Machine")
        $alreadyIn = $false
        foreach ($p in ($machinePath -split ';')) {
            if ($p.TrimEnd('\') -ieq $ffmpegBin.TrimEnd('\')) { $alreadyIn = $true; break }
        }
        if ($alreadyIn) {
            Write-Log "$ffmpegBin уже присутствует в системном PATH." "Green"
        } else {
            $newPath = "$machinePath;$ffmpegBin"
            if ($newPath.Length -gt 1024) {
                Write-Log "PATH > 1024 симв. Используем .NET вместо setx." "Yellow"
                [Environment]::SetEnvironmentVariable("PATH", $newPath, "Machine")
            } else {
                & setx /M PATH "$newPath" | Out-Null
                if ($LASTEXITCODE -ne 0) {
                    Write-Log "setx не сработал, используем .NET..." "Yellow"
                    [Environment]::SetEnvironmentVariable("PATH", $newPath, "Machine")
                }
            }
            Write-Log "Системный PATH обновлён." "Green"
            Write-Log "(перезапустите открытые терминалы, чтобы PATH подхватился)" "DarkGray"
        }
        Clear-Step
    }

    # ================= Меню =================
    $menuTop = 0
    try { $menuTop = [Console]::CursorTop } catch { }

    Write-Log ""
    Write-Log "=============================================" "Cyan"
    Write-Log "      Установка / удаление FFmpeg" "Cyan"
    Write-Log "=============================================" "Cyan"
    Write-Log ""
    Write-Log "Выберите действие:"
    Write-Log "  [1] Установить через winget"
    Write-Log "  [2] Установить с GitHub (полный ZIP, в $ffmpegDir)"
    Write-Log "  [3] Удалить FFmpeg"
    Write-Log ""

    do { $choice = Read-Host "Введите 1, 2 или 3" } while ($choice -notin @("1", "2", "3"))
    Clear-From -Top $menuTop

    switch ($choice) {
        "1" {
            if (-not (Assert-CanInstall)) { break }
            Invoke-FFmpegInstallWinget
            Write-Log ""
            Write-Log "=============================================" "Green"
            Write-Log "   Установка завершена успешно!" "Green"
            Write-Log "=============================================" "Green"
        }
        "2" {
            if (-not (Assert-CanInstall)) { break }
            Invoke-FFmpegInstallGitHub
            Write-Log ""
            Write-Log "=============================================" "Green"
            Write-Log "   Установка завершена успешно!" "Green"
            Write-Log "=============================================" "Green"
        }
        "3" {
            Invoke-FFmpegUninstall
            Write-Log ""
            Write-Log "=============================================" "Green"
            Write-Log "         FFmpeg успешно удалён!" "Green"
            Write-Log "=============================================" "Green"
        }
    }
}
catch {
    Write-Log ""
    Write-Log "=============================================" "Red"
    Write-Log " ПРОИЗОШЛА ОШИБКА:" "Red"
    Write-Log " $($_.Exception.Message)" "Red"
    Write-Log "=============================================" "Red"
    if ($_.ScriptStackTrace) {
        Write-Log "Стек вызовов:" "DarkRed"
        Write-Log $_.ScriptStackTrace "DarkRed"
    }
    Write-Log ""
    Write-Log "Полный лог сохранён: $script:LogPath" "Yellow"
}
finally {
    Wait-AnyKey
}