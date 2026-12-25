<#
  CozyTV 卸载程序（带校验）。

  由 CozyTV 复制到临时目录后启动，因此可以删除安装目录而不受文件占用影响。
  每一步删除前都会校验目标，任何一项不符合预期就整体放弃，不做部分删除。

  清理范围：
    1. 安装目录（必须含 CozyTV.exe，且不是盘根或系统目录）
    2. %APPDATA%\app.cozytv（设置、观看历史、搜索历史、网盘令牌）
    3. 指向安装目录内 CozyTV.exe 的桌面快捷方式
    4. %TEMP%\cozytv-* 残留
#>
param(
  [Parameter(Mandatory = $true)][string]$InstallDir,
  [string]$DataDir,
  [int]$WaitSeconds = 30
)

$ErrorActionPreference = 'SilentlyContinue'
$Log = Join-Path $env:TEMP 'cozytv-uninstall.log'

function Write-Log([string]$Message) {
  $line = '{0} {1}' -f (Get-Date).ToString('s'), $Message
  Add-Content -LiteralPath $Log -Value $line -Encoding UTF8
}

function Show-Message([string]$Text) {
  Write-Log $Text
  Add-Type -AssemblyName System.Windows.Forms
  [System.Windows.Forms.MessageBox]::Show($Text, 'CozyTV') | Out-Null
}

function Wait-ForExit([int]$Seconds) {
  $deadline = (Get-Date).AddSeconds($Seconds)
  while ((Get-Date) -lt $deadline) {
    if (-not (Get-Process -Name 'CozyTV' -ErrorAction SilentlyContinue)) {
      return $true
    }
    Start-Sleep -Milliseconds 500
  }
  return $false
}

function Remove-Tree([string]$Path) {
  for ($attempt = 0; $attempt -lt 5; $attempt++) {
    Remove-Item -LiteralPath $Path -Recurse -Force
    if (-not (Test-Path -LiteralPath $Path)) { return $true }
    Start-Sleep -Seconds 1
  }
  return -not (Test-Path -LiteralPath $Path)
}

function Test-ForbiddenLocation([string]$Path) {
  $normalized = $Path.TrimEnd('\', '/').ToLower()
  $driveRoot = (Split-Path -Path $Path -Qualifier)
  $candidates = @(
    ($driveRoot + ':\'),
    $env:WINDIR,
    (Join-Path $env:WINDIR 'System32'),
    $env:ProgramFiles,
    ${env:ProgramFiles(x86)},
    $env:ProgramData,
    $env:APPDATA,
    $env:LOCALAPPDATA,
    $env:USERPROFILE,
    [Environment]::GetFolderPath('Desktop'),
    [Environment]::GetFolderPath('MyDocuments')
  )
  foreach ($candidate in $candidates) {
    if ([string]::IsNullOrWhiteSpace($candidate)) { continue }
    if ($normalized -eq $candidate.TrimEnd('\', '/').ToLower()) { return $true }
  }
  return $false
}

# ---- 校验安装目录 ----
$InstallDir = $InstallDir.TrimEnd('\', '/')
$exe = Join-Path $InstallDir 'CozyTV.exe'

if ([string]::IsNullOrWhiteSpace($InstallDir)) {
  Show-Message '安装目录为空，已取消卸载。'
  exit 1
}
if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) {
  Show-Message "安装目录中没有 CozyTV.exe，已取消卸载：`n$InstallDir"
  exit 1
}
if (Test-ForbiddenLocation $InstallDir) {
  Show-Message "安装目录位于系统关键位置，已取消卸载：`n$InstallDir"
  exit 1
}

$info = (Get-Item -LiteralPath $exe).VersionInfo
if ($info.ProductName -notmatch 'CozyTV') {
  Show-Message "CozyTV.exe 的产品名不是 CozyTV（实际：$($info.ProductName)），已取消卸载。"
  exit 1
}
if (-not (Test-Path -LiteralPath (Join-Path $InstallDir 'data'))) {
  Show-Message "安装目录缺少 data 子目录，不像完整的 CozyTV 安装，已取消卸载：`n$InstallDir"
  exit 1
}

# ---- 校验数据目录 ----
if ([string]::IsNullOrWhiteSpace($DataDir)) {
  $DataDir = Join-Path $env:APPDATA 'app.cozytv'
}
$DataDir = $DataDir.TrimEnd('\', '/')
if ((Split-Path -Leaf $DataDir) -ne 'app.cozytv') {
  Show-Message "数据目录名不是 app.cozytv，已取消卸载：`n$DataDir"
  exit 1
}
if (Test-Path -LiteralPath $DataDir) {
  $hasPrefs = Test-Path -LiteralPath (Join-Path $DataDir 'shared_preferences.json')
  $hasTokens = (Get-ChildItem -LiteralPath $DataDir -Filter '*.secure' -File).Count -gt 0
  if (-not ($hasPrefs -or $hasTokens)) {
    Write-Log "数据目录不像 CozyTV 数据，跳过：$DataDir"
    $DataDir = $null
  }
}

# ---- 等待应用退出 ----
if (-not (Wait-ForExit $WaitSeconds)) {
  Show-Message 'CozyTV 仍在运行，请先关闭应用，然后重新运行卸载。'
  exit 1
}

# ---- 删除指向安装目录的快捷方式 ----
$shell = New-Object -ComObject WScript.Shell
$desktops = @(
  [Environment]::GetFolderPath('Desktop'),
  [Environment]::GetFolderPath('CommonDesktopDirectory')
)
foreach ($dir in $desktops) {
  if ([string]::IsNullOrWhiteSpace($dir)) { continue }
  foreach ($link in Get-ChildItem -LiteralPath $dir -Filter '*.lnk' -File) {
    $target = $shell.CreateShortcut($link.FullName).TargetPath
    if ($target -and ($target.TrimEnd('\', '/').ToLower() -eq $exe.ToLower())) {
      Remove-Item -LiteralPath $link.FullName -Force
      Write-Log "已删除快捷方式：$($link.FullName)"
    }
  }
}

# ---- 执行删除 ----
$ok = $true
if (-not (Remove-Tree $InstallDir)) {
  Write-Log "安装目录未能删除：$InstallDir"
  $ok = $false
}
if ($DataDir -and (Test-Path -LiteralPath $DataDir)) {
  if (-not (Remove-Tree $DataDir)) {
    Write-Log "数据目录未能删除：$DataDir"
    $ok = $false
  }
}
if ($env:TEMP -and (Test-Path -LiteralPath $env:TEMP)) {
  foreach ($item in Get-ChildItem -LiteralPath $env:TEMP -Filter 'cozytv-*' -Force) {
    if ($item.Name -eq 'cozytv-uninstall.log') { continue }
    Remove-Item -LiteralPath $item.FullName -Recurse -Force
  }
}

if ($ok) {
  Remove-Item -LiteralPath $Log -Force
  Show-Message 'CozyTV 及其全部数据已卸载。'
  exit 0
}

$left = @()
if (Test-Path -LiteralPath $InstallDir) { $left += $InstallDir }
if ($DataDir -and (Test-Path -LiteralPath $DataDir)) { $left += $DataDir }
Show-Message "卸载未完成，以下内容仍然存在：`n$($left -join "`n")`n日志：$Log"
exit 1