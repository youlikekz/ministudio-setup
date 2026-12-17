<#
  MiniStudio: идемпотентный установщик.
  Ставит только то, чего нет или что устарело. Повторный запуск ничего не ломает и ничего лишнего не качает.

  Установка на новом ПК (PowerShell, обычный пользователь):
    irm https://raw.githubusercontent.com/youlikekz/ministudio-setup/v0.1.0/setup.ps1 | iex

  С параметрами:
    & ([scriptblock]::Create((irm https://raw.githubusercontent.com/youlikekz/ministudio-setup/v0.1.0/setup.ps1))) -Check
    -Check          только показать, что есть и чего не хватает, ничего не меняя
    -WithBlender    дополнительно поставить Blender
    -SetSecret heygen|telegram   заново ввести ключ
    -Dir <путь>     папка студии (по умолчанию C:\AI_Projects\MiniStudio)
    -SkipDrive      не подключать Google Диск
#>
[CmdletBinding()]
param(
  [switch]$Check,
  [switch]$WithBlender,
  [ValidateSet('', 'heygen', 'telegram')][string]$SetSecret = '',
  [string]$Dir = 'C:\AI_Projects\MiniStudio',
  [string]$Repo = 'youlikekz/ministudio',
  [string]$DriveRemote = 'gdrive',
  [string]$DriveFolder = 'Claude/MiniStudio',
  [switch]$SkipDrive
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }
$ProgressPreference = 'SilentlyContinue'

$Script:Report = New-Object System.Collections.Generic.List[object]
$Script:Mode = if ($Check) { 'проверка' } else { 'установка' }

function Invoke-Native([scriptblock]$Block) {
  # В Windows PowerShell 5.1 вывод программы в stderr при ErrorActionPreference=Stop становится исключением.
  $old = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try { & $Block } finally { $ErrorActionPreference = $old }
}

function Write-Step([string]$Text) { Write-Host ''; Write-Host "== $Text" -ForegroundColor Cyan }

function Add-Result([string]$Item, [string]$Status, [string]$Info = '') {
  $Script:Report.Add([pscustomobject]@{ Item = $Item; Status = $Status; Info = $Info })
  $color = switch ($Status) { 'уже было' { 'DarkGray' } 'установлено' { 'Green' } 'обновлено' { 'Green' } 'нет' { 'Yellow' } 'пропущено' { 'DarkYellow' } default { 'Red' } }
  Write-Host ("   {0,-28} {1,-12} {2}" -f $Item, $Status, $Info) -ForegroundColor $color
}

function Update-SessionPath {
  $machine = [Environment]::GetEnvironmentVariable('Path', 'Machine')
  $user = [Environment]::GetEnvironmentVariable('Path', 'User')
  $extra = @("$env:USERPROFILE\.local\bin", "$env:LOCALAPPDATA\Microsoft\WinGet\Links")
  $env:Path = (@($machine, $user) + $extra | Where-Object { $_ }) -join ';'
}

function Get-ToolVersion([string]$Cmd, [string[]]$Arguments, [string]$Regex) {
  $ErrorActionPreference = 'Continue'
  $c = Get-Command $Cmd -ErrorAction SilentlyContinue
  if (-not $c) { return $null }
  try {
    $out = (& $c.Source @Arguments 2>&1 | Out-String)
    $m = [regex]::Match($out, $Regex)
    if ($m.Success) { return $m.Groups[1].Value }
    return '?'
  } catch { return '?' }
}

function Test-VersionAtLeast([string]$Have, [string]$Need) {
  if ($Have -eq '?') { return $true }
  $a = @($Have -split '[.-]' | ForEach-Object { [int]($_ -replace '\D', '0') })
  $b = @($Need -split '[.-]' | ForEach-Object { [int]($_ -replace '\D', '0') })
  for ($i = 0; $i -lt [Math]::Max($a.Count, $b.Count); $i++) {
    $x = if ($i -lt $a.Count) { $a[$i] } else { 0 }
    $y = if ($i -lt $b.Count) { $b[$i] } else { 0 }
    if ($x -gt $y) { return $true }
    if ($x -lt $y) { return $false }
  }
  return $true
}

function Invoke-Winget([string]$Id, [string]$Verb = 'install') {
  $args2 = @($Verb, '--id', $Id, '-e', '--silent', '--accept-source-agreements', '--accept-package-agreements', '--disable-interactivity')
  Invoke-Native { & winget @args2 | Out-Host }
  # 0 = ok; -1978335189 = already installed / no newer version
  if ($LASTEXITCODE -ne 0 -and $LASTEXITCODE -ne -1978335189) { throw "winget ${Verb} ${Id}: код $LASTEXITCODE" }
  Update-SessionPath
}

function Write-Utf8NoBom([string]$Path, [string]$Text) {
  $dir = Split-Path -Parent $Path
  if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
  [IO.File]::WriteAllText($Path, $Text, (New-Object Text.UTF8Encoding($false)))
}

# Минимальные версии. После клонирования сверяются с config\requirements.json из репозитория.
$Tools = @(
  @{ Name = 'Node.js';    Cmd = 'node';   Args = @('--version'); Re = 'v(\d+\.\d+\.\d+)';           Min = '22.19.0'; Winget = 'OpenJS.NodeJS.LTS'; Required = $true },
  @{ Name = 'Git';        Cmd = 'git';    Args = @('--version'); Re = 'version (\d+\.\d+\.\d+)';    Min = '2.40.0';  Winget = 'Git.Git';           Required = $true },
  @{ Name = 'GitHub CLI'; Cmd = 'gh';     Args = @('--version'); Re = 'version (\d+\.\d+\.\d+)';    Min = '2.40.0';  Winget = 'GitHub.cli';        Required = $true },
  @{ Name = 'FFmpeg';     Cmd = 'ffmpeg'; Args = @('-version');  Re = 'version (?:n|N-)?(\d+\.\d+(?:\.\d+)?)'; Min = '6.0'; Winget = 'Gyan.FFmpeg'; Required = $true },
  @{ Name = 'rclone';     Cmd = 'rclone'; Args = @('version');   Re = 'rclone v(\d+\.\d+\.\d+)';    Min = '1.65.0';  Winget = 'Rclone.Rclone';     Required = $false },
  @{ Name = 'aria2';      Cmd = 'aria2c'; Args = @('--version'); Re = 'aria2 version (\d+\.\d+\.\d+)'; Min = '1.36.0'; Winget = 'aria2.aria2';     Required = $false },
  @{ Name = 'PowerShell 7'; Cmd = 'pwsh'; Args = @('--version'); Re = 'PowerShell (\d+\.\d+\.\d+)'; Min = '7.4.0';   Winget = 'Microsoft.PowerShell'; Required = $false }
)
if ($WithBlender) {
  $Tools += @{ Name = 'Blender'; Cmd = 'blender'; Args = @('--version'); Re = 'Blender (\d+\.\d+\.\d+)'; Min = '4.2.0'; Winget = 'BlenderFoundation.Blender'; Required = $false }
}

function Get-SecretPath([string]$Name) { Join-Path $env:LOCALAPPDATA "MiniStudio\secrets\$Name.dpapi" }

function Set-StudioSecret([string]$Name, [string]$Prompt, [switch]$Optional) {
  $path = Get-SecretPath $Name
  if ((Test-Path $path) -and $SetSecret -ne $Name) { Add-Result "Ключ $Name" 'уже было' 'зашифрован DPAPI'; return $true }
  if ($Check) { Add-Result "Ключ $Name" 'нет'; return $false }
  $sec = Read-Host -AsSecureString $Prompt
  $plain = [Net.NetworkCredential]::new('', $sec).Password
  if (-not $plain) {
    if ($Optional) { Add-Result "Ключ $Name" 'пропущено'; return $false }
    throw "Ключ $Name обязателен"
  }
  $dir = Split-Path -Parent $path
  if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
  $sec | ConvertFrom-SecureString | Set-Content -LiteralPath $path -Encoding ascii
  Add-Result "Ключ $Name" 'установлено' 'зашифрован DPAPI (только этот пользователь на этом ПК)'
  return $true
}

function Get-StudioSecret([string]$Name) {
  $path = Get-SecretPath $Name
  if (-not (Test-Path $path)) { return $null }
  $s = (Get-Content -Raw -LiteralPath $path).Trim() | ConvertTo-SecureString
  return [Net.NetworkCredential]::new('', $s).Password
}

Write-Host "MiniStudio: $Script:Mode, папка $Dir" -ForegroundColor White
Update-SessionPath

# 1. Системные настройки
Write-Step 'Системные настройки'
$policy = Get-ExecutionPolicy -Scope CurrentUser
if ($policy -in @('RemoteSigned', 'Unrestricted', 'Bypass')) { Add-Result 'Политика скриптов' 'уже было' $policy }
elseif ($Check) { Add-Result 'Политика скриптов' 'нет' $policy }
else { Set-ExecutionPolicy -Scope CurrentUser RemoteSigned -Force; Add-Result 'Политика скриптов' 'установлено' 'RemoteSigned' }

$lp = (Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem' -Name LongPathsEnabled -ErrorAction SilentlyContinue).LongPathsEnabled
if ($lp -eq 1) { Add-Result 'Длинные пути' 'уже было' }
elseif ($Check) { Add-Result 'Длинные пути' 'нет' }
else {
  Write-Host '   Нужно разрешение администратора, чтобы включить длинные пути (один раз).'
  Start-Process -FilePath 'powershell.exe' -Verb RunAs -Wait -ArgumentList '-NoProfile', '-Command', "Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem' -Name LongPathsEnabled -Value 1 -Type DWord"
  Add-Result 'Длинные пути' 'установлено'
}

# 2. Программы
Write-Step 'Программы'
if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
  Add-Result 'winget' 'ошибка' 'Установи "Установщик приложений" (App Installer) из Microsoft Store и запусти снова'
  if (-not $Check) { throw 'Нет winget' }
} else {
  foreach ($t in $Tools) {
    $v = Get-ToolVersion $t.Cmd $t.Args $t.Re
    if ($v -and (Test-VersionAtLeast $v $t.Min)) { Add-Result $t.Name 'уже было' $v; continue }
    if ($Check) { Add-Result $t.Name 'нет' ($(if ($v) { "$v, нужно $($t.Min)" } else { 'не найден' })); continue }
    try {
      if ($v) { Invoke-Winget $t.Winget 'upgrade'; $st = 'обновлено' } else { Invoke-Winget $t.Winget 'install'; $st = 'установлено' }
      $v2 = Get-ToolVersion $t.Cmd $t.Args $t.Re
      Add-Result $t.Name $st ($(if ($v2) { $v2 } else { 'перезапусти PowerShell, если команда не видна' }))
    } catch {
      Add-Result $t.Name 'ошибка' $_.Exception.Message
      if ($t.Required) { throw }
    }
  }
}

# 3. Claude Code
Write-Step 'Claude Code'
$cv = Get-ToolVersion 'claude' @('--version') '(\d+\.\d+\.\d+)'
if ($cv) { Add-Result 'Claude Code' 'уже было' $cv }
elseif ($Check) { Add-Result 'Claude Code' 'нет' }
else {
  Invoke-RestMethod https://claude.ai/install.ps1 | Invoke-Expression
  Update-SessionPath
  $cv = Get-ToolVersion 'claude' @('--version') '(\d+\.\d+\.\d+)'
  Add-Result 'Claude Code' 'установлено' "$cv"
}
if ($cv -and -not $Check) {
  $probe = Invoke-Native { & claude -p 'Ответь одним словом: ok' --output-format json --model haiku 2>&1 | Out-String }
  if ($probe -match '"is_error"\s*:\s*false') { Add-Result 'Вход в Claude' 'уже было' }
  else {
    Write-Host '   Нужно войти в Claude: сейчас откроется claude. Войди в аккаунт, затем введи /exit.' -ForegroundColor Yellow
    & claude
    Add-Result 'Вход в Claude' 'установлено'
  }
}

# 4. GitHub и репозиторий
Write-Step 'GitHub и репозиторий'
if (Get-Command gh -ErrorAction SilentlyContinue) {
  Invoke-Native { & gh auth status 2>&1 | Out-Null }
  if ($LASTEXITCODE -eq 0) { Add-Result 'Вход в GitHub' 'уже было' }
  elseif ($Check) { Add-Result 'Вход в GitHub' 'нет' }
  else {
    Invoke-Native { & gh auth login --web --git-protocol https --hostname github.com }
    Invoke-Native { & gh auth setup-git }
    Add-Result 'Вход в GitHub' 'установлено'
  }
}
$repoUrl = "https://github.com/$Repo"
if (Test-Path (Join-Path $Dir '.git')) {
  $origin = Invoke-Native { & git -C $Dir remote get-url origin 2>&1 | Out-String }
  if ($origin -notmatch [regex]::Escape($Repo)) { Add-Result 'Репозиторий' 'ошибка' "в $Dir другой репозиторий: $origin" }
  elseif ($Check) { Add-Result 'Репозиторий' 'уже было' $Dir }
  else {
    Invoke-Native { & git -C $Dir pull --ff-only -q 2>&1 | Out-Host }
    Add-Result 'Репозиторий' 'уже было' 'обновлён git pull'
  }
} elseif ($Check) { Add-Result 'Репозиторий' 'нет' $Dir }
else {
  # Пустая папка logs могла остаться от прошлого запуска: она клонированию не мешает.
  $stale = Join-Path $Dir 'logs'
  if ((Test-Path $stale) -and -not (Get-ChildItem -Force $stale | Select-Object -First 1)) { Remove-Item $stale }
  if ((Test-Path $Dir) -and (Get-ChildItem -Force $Dir | Select-Object -First 1)) { throw "Папка $Dir не пустая и это не репозиторий студии" }
  New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Dir) | Out-Null
  Invoke-Native { & gh repo clone $Repo $Dir 2>&1 | Out-Host }
  if ($LASTEXITCODE -ne 0) { throw "Не удалось клонировать $Repo" }
  Add-Result 'Репозиторий' 'установлено' $Dir
}

# 5. Google Диск (ассеты, бэкапы)
Write-Step 'Google Диск'
if ($SkipDrive) { Add-Result 'Google Диск' 'пропущено' '-SkipDrive' }
elseif (-not (Get-Command rclone -ErrorAction SilentlyContinue)) { Add-Result 'Google Диск' 'нет' 'нет rclone' }
else {
  $remotes = Invoke-Native { & rclone listremotes 2>&1 | Out-String }
  if ($remotes -match "(?m)^$DriveRemote`:") { Add-Result 'Подключение Диска' 'уже было' "$DriveRemote`:" }
  elseif ($Check) { Add-Result 'Подключение Диска' 'нет' }
  else {
    Write-Host '   Откроется браузер: разреши rclone доступ к Google Диску.' -ForegroundColor Yellow
    Invoke-Native { & rclone config create $DriveRemote drive scope drive 2>&1 | Out-Host }
    Add-Result 'Подключение Диска' 'установлено' "$DriveRemote`:"
  }
  if (-not $Check -and (Test-Path (Join-Path $Dir '.git'))) {
    Invoke-Native { & rclone mkdir "$DriveRemote`:$DriveFolder/assets" 2>&1 | Out-Null }
    foreach ($d in @('assets', 'characters', 'vehicles', 'locations', 'pilot', 'archive')) {
      Invoke-Native { & rclone copy "$DriveRemote`:$DriveFolder/$d" (Join-Path $Dir $d) --update --transfers 8 2>&1 | Out-Null }
    }
    Add-Result 'Ассеты и библиотеки с Диска' 'уже было' 'скопированы только изменённые'
  }
}

# 6. npm-пакеты по lock-файлу
Write-Step 'Пакеты студии'
$lock = Join-Path $Dir 'package-lock.json'
if (Test-Path $lock) {
  $hash = (Get-FileHash -Algorithm SHA256 $lock).Hash
  $marker = Join-Path $Dir 'runtime\npm-lock.sha256'
  $old = if (Test-Path $marker) { (Get-Content -Raw $marker).Trim() } else { '' }
  if ($old -eq $hash -and (Test-Path (Join-Path $Dir 'node_modules\hyperframes'))) { Add-Result 'npm-пакеты' 'уже было' 'lock не менялся' }
  elseif ($Check) { Add-Result 'npm-пакеты' 'нет' 'нужен npm ci' }
  else {
    Push-Location $Dir
    try { Invoke-Native { & npm ci --no-audit --no-fund 2>&1 | Out-Host }; if ($LASTEXITCODE -ne 0) { throw 'npm ci завершился с ошибкой' } } finally { Pop-Location }
    Write-Utf8NoBom $marker $hash
    Add-Result 'npm-пакеты' 'установлено'
  }
  $hf = Join-Path $Dir 'node_modules\hyperframes\bin\hyperframes.mjs'
  if ((Test-Path $hf) -and -not $Check) {
    $env:HYPERFRAMES_NO_TELEMETRY = '1'; $env:DO_NOT_TRACK = '1'; $env:HYPERFRAMES_NO_UPDATE_CHECK = '1'
    Invoke-Native { & node $hf browser ensure 2>&1 | Out-Null }
    Add-Result 'Браузер для рендера' 'уже было' 'hyperframes browser ensure'
  }
} else { Add-Result 'npm-пакеты' 'нет' 'нет репозитория' }

# 7. Ключи
Write-Step 'Ключи (хранятся зашифрованными, не попадают в GitHub и на Диск)'
[void](Set-StudioSecret 'heygen' 'Ключ HeyGen API (heygen.com → API → API Key)')
$tg = Set-StudioSecret 'telegram' 'Токен Telegram-бота от BotFather (Enter, чтобы пропустить)' -Optional
$cfgPath = Join-Path $Dir 'config\studio.json'
if ((Test-Path $cfgPath) -and (Test-Path (Get-SecretPath 'telegram'))) {
  $cfg = Get-Content -Raw -Encoding UTF8 $cfgPath | ConvertFrom-Json
  if ($cfg.telegram.chat_id) { Add-Result 'Telegram-чат' 'уже было' "$($cfg.telegram.chat_id)" }
  elseif ($Check) { Add-Result 'Telegram-чат' 'нет' }
  else {
    Read-Host '   Напиши своему боту в Telegram любое сообщение и нажми Enter' | Out-Null
    $token = Get-StudioSecret 'telegram'
    $upd = Invoke-RestMethod "https://api.telegram.org/bot$token/getUpdates"
    $chat = $null
    foreach ($u in @($upd.result)) { if ($u.message -and $u.message.chat.type -eq 'private') { $chat = $u.message.chat.id } }
    if ($chat) {
      $cfg.telegram.chat_id = $chat
      Write-Utf8NoBom $cfgPath (($cfg | ConvertTo-Json -Depth 10) + "`n")
      Add-Result 'Telegram-чат' 'установлено' "$chat"
    } else { Add-Result 'Telegram-чат' 'ошибка' 'сообщение боту не найдено, запусти установщик ещё раз' }
  }
}

# 8. Команда studio, служба, кнопки
Write-Step 'Команда studio, служба и кнопки'
$bin = Join-Path $Dir 'bin'
$studioCmd = Join-Path $bin 'studio.cmd'
if (Test-Path (Join-Path $Dir 'src\cli.ts')) {
  $cmdText = "@echo off`r`nchcp 65001 >nul`r`nnode --no-warnings `"%~dp0..\src\cli.ts`" %*`r`n"
  if ((Test-Path $studioCmd) -and ((Get-Content -Raw $studioCmd) -eq $cmdText)) { Add-Result 'Команда studio' 'уже было' }
  elseif ($Check) { Add-Result 'Команда studio' 'нет' }
  else { Write-Utf8NoBom $studioCmd $cmdText; Add-Result 'Команда studio' 'установлено' $studioCmd }

  $userPath = '' + [Environment]::GetEnvironmentVariable('Path', 'User')
  if (($userPath -split ';') -contains $bin) { Add-Result 'studio в PATH' 'уже было' }
  elseif ($Check) { Add-Result 'studio в PATH' 'нет' }
  else { [Environment]::SetEnvironmentVariable('Path', (($userPath.TrimEnd(';') + ";$bin").TrimStart(';')), 'User'); Update-SessionPath; Add-Result 'studio в PATH' 'установлено' }

  $taskName = 'MiniStudio Daemon'
  $nodeExe = (Get-Command node -ErrorAction SilentlyContinue).Source
  $taskArgs = "-NoProfile -WindowStyle Hidden -Command `"& '$nodeExe' --no-warnings '$Dir\src\cli.ts' daemon`""
  $existing = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
  $same = $existing -and ($existing.Actions[0].Arguments -eq $taskArgs)
  if ($same) { Add-Result 'Служба (Планировщик)' 'уже было' $taskName }
  elseif ($Check) { Add-Result 'Служба (Планировщик)' 'нет' }
  elseif (-not $nodeExe) { Add-Result 'Служба (Планировщик)' 'ошибка' 'нет node в PATH' }
  else {
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $taskArgs -WorkingDirectory $Dir
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
      -RestartCount 5 -RestartInterval (New-TimeSpan -Minutes 1) -ExecutionTimeLimit (New-TimeSpan -Seconds 0) -MultipleInstances IgnoreNew
    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Settings $settings -Description 'MiniStudio: очередь заданий' -Force | Out-Null
    Start-ScheduledTask -TaskName $taskName
    Add-Result 'Служба (Планировщик)' $(if ($existing) { 'обновлено' } else { 'установлено' }) $taskName
  }

  $desk = Join-Path ([Environment]::GetFolderPath('Desktop')) 'CloudeSet'
  $buttons = [ordered]@{
    'Хохма.cmd'           = "@echo off`r`nchcp 65001 >nul`r`ntitle Хохма`r`npowershell -NoProfile -Command `"`$b = Read-Host 'Тема ролика'; if (`$b) { & '$studioCmd' `$b --open }`"`r`npause`r`n"
    'Сделать рилс.cmd'    = "@echo off`r`nchcp 65001 >nul`r`nset /p BRIEF=Что снять? `r`ncall `"$studioCmd`" `"%BRIEF%`"`r`npause`r`n"
    'Студия статус.cmd'   = "@echo off`r`nchcp 65001 >nul`r`ncall `"$studioCmd`" queue`r`ncall `"$studioCmd`" costs`r`npause`r`n"
    'Бэкап студии.cmd'    = "@echo off`r`nchcp 65001 >nul`r`ncall `"$studioCmd`" sync`r`ncall `"$studioCmd`" backup`r`npause`r`n"
    'Обновить студию.cmd' = "@echo off`r`nchcp 65001 >nul`r`npowershell -NoProfile -ExecutionPolicy Bypass -Command `"& ([scriptblock]::Create([IO.File]::ReadAllText('$Dir\bootstrap\setup.ps1', [Text.Encoding]::UTF8)))`"`r`npause`r`n"
  }
  $made = 0
  foreach ($k in $buttons.Keys) {
    $p = Join-Path $desk $k
    if ((Test-Path $p) -and ((Get-Content -Raw -Encoding UTF8 $p) -eq $buttons[$k])) { continue }
    if ($Check) { $made++; continue }
    Write-Utf8NoBom $p $buttons[$k]
    $made++
  }
  if ($made -eq 0) { Add-Result 'Кнопки в CloudeSet' 'уже было' }
  elseif ($Check) { Add-Result 'Кнопки в CloudeSet' 'нет' "$made шт." }
  else { Add-Result 'Кнопки в CloudeSet' 'установлено' "$made шт. в $desk" }
}

# 9. Проверка студии
Write-Step 'Проверка'
if ((Test-Path $studioCmd) -and -not $Check) {
  Invoke-Native { & $studioCmd models 2>&1 | Out-Host }
  Invoke-Native { & $studioCmd doctor 2>&1 | Out-Host }
}

# Отчёт
$logDir = Join-Path $Dir 'logs'
if (-not $Check -and -not (Test-Path $logDir)) { New-Item -ItemType Directory -Force -Path $logDir | Out-Null }
$logFile = Join-Path $logDir ("setup-{0:yyyy-MM-dd_HHmm}.txt" -f (Get-Date))
$text = ($Script:Report | ForEach-Object { "{0,-28} {1,-12} {2}" -f $_.Item, $_.Status, $_.Info }) -join "`r`n"
if (-not $Check) { Write-Utf8NoBom $logFile $text }
$errors = @($Script:Report | Where-Object { $_.Status -eq 'ошибка' }).Count
$missing = @($Script:Report | Where-Object { $_.Status -eq 'нет' }).Count
Write-Host ''
if ($Check) { Write-Host "Проверка завершена: не хватает $missing, ошибок $errors." -ForegroundColor White }
else { Write-Host "Готово. Ошибок: $errors. Отчёт: $logFile" -ForegroundColor White; Write-Host 'Первый рилс: studio "сделай рилс смешной" (или кнопка в CloudeSet). Сначала выбери голос: studio voices' }
