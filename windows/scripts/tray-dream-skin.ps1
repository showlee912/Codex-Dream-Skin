[CmdletBinding()]
param([int]$Port = 9335)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName Microsoft.VisualBasic
. (Join-Path $PSScriptRoot 'common-windows.ps1')
. (Join-Path $PSScriptRoot 'theme-windows.ps1')

Assert-DreamSkinPort -Port $Port
$SkillRoot = Split-Path -Parent $PSScriptRoot
$StateRoot = Join-Path $env:LOCALAPPDATA 'CodexDreamSkin'
$paths = Initialize-DreamSkinThemeStore -SkillRoot $SkillRoot -StateRoot $StateRoot
$powershell = (Get-Command powershell.exe -ErrorAction Stop).Source
$startScript = Join-Path $PSScriptRoot 'start-dream-skin.ps1'
$restoreScript = Join-Path $PSScriptRoot 'restore-dream-skin.ps1'

$sid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$mutex = [System.Threading.Mutex]::new($false, "Local\CodexDreamSkin.$sid.Tray")
$acquired = $false
try {
  try { $acquired = $mutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $acquired = $true }
  if (-not $acquired) {
    # 已有托盘实例时快捷方式会立刻退出；给用户可见提示，避免误以为“打不开”。
    [void][System.Windows.Forms.MessageBox]::Show(
      "Codex Dream Skin 托盘已在运行。`r`n`r`n请点任务栏右下角「^ / 显示隐藏的图标」，找到「Codex Dream Skin」后右键打开菜单。",
      'Codex Dream Skin',
      [System.Windows.Forms.MessageBoxButtons]::OK,
      [System.Windows.Forms.MessageBoxIcon]::Information
    )
    exit 0
  }

  $notify = [System.Windows.Forms.NotifyIcon]::new()
  $notify.Icon = [System.Drawing.SystemIcons]::Application
  $notify.Text = 'Codex Dream Skin'
  $notify.Visible = $true
  $menu = [System.Windows.Forms.ContextMenuStrip]::new()
  $notify.ContextMenuStrip = $menu
  $notify.ShowBalloonTip(
    4000,
    'Codex Dream Skin',
    '托盘已启动。请在任务栏右下角「^」中找到本图标，右键可换肤。',
    [System.Windows.Forms.ToolTipIcon]::Info
  )

  function Show-DreamSkinTrayError {
    param([string]$Message)
    [void][System.Windows.Forms.MessageBox]::Show(
      $Message,
      'Codex Dream Skin',
      [System.Windows.Forms.MessageBoxButtons]::OK,
      [System.Windows.Forms.MessageBoxIcon]::Error
    )
  }

  # 主题/壁纸变更后：CDP 已就绪则热注入，否则才重启 Codex。
  function Invoke-DreamSkinThemeReapply {
    param([string]$BalloonText)
    Set-DreamSkinPaused -Paused $false -StateRoot $StateRoot | Out-Null
    $codex = $null
    $identity = $null
    try {
      $codex = Get-DreamSkinCodexInstall
      $identity = Get-DreamSkinVerifiedCdpIdentity -Port $Port -Codex $codex
    } catch {}
    if ($null -ne $identity) {
      try {
        $node = Get-DreamSkinNodeRuntime
        $injector = Join-Path $PSScriptRoot 'injector.mjs'
        $once = Invoke-DreamSkinNative -FilePath $node.Path -ArgumentList @(
          $injector, '--once', '--port', "$Port",
          '--browser-id', $identity.BrowserId,
          '--theme-dir', $paths.Active,
          '--timeout-ms', '45000'
        )
        if ($once.ExitCode -eq 0) {
          # 顺带确保 watcher 还在；不在则无重启 Codex 地拉起
          $watchAlive = $false
          try {
            $state = Read-DreamSkinState -Path $paths.State
            if ($null -ne $state -and $state.injectorPid) {
              $proc = Get-Process -Id ([int]$state.injectorPid) -ErrorAction SilentlyContinue
              $watchAlive = $null -ne $proc
            }
          } catch {}
          if (-not $watchAlive) {
            Start-DreamSkinPowerShell -Script $startScript -Arguments @('-Port', "$Port")
          }
          if ($BalloonText) {
            $notify.ShowBalloonTip(1800, 'Codex Dream Skin', $BalloonText, [System.Windows.Forms.ToolTipIcon]::Info)
          }
          return
        }
        Write-Warning 'Hot theme reapply failed; falling back to full restart.'
      } catch {
        Write-Warning $_.Exception.Message
      }
    }
    Start-DreamSkinPowerShell -Script $startScript -Arguments @('-Port', "$Port", '-RestartExisting')
    if ($BalloonText) {
      $notify.ShowBalloonTip(1800, 'Codex Dream Skin', $BalloonText, [System.Windows.Forms.ToolTipIcon]::Info)
    }
  }

  function Start-DreamSkinPowerShell {
    param([Parameter(Mandatory = $true)][string]$Script, [string[]]$Arguments = @())
    $scriptToken = ConvertTo-DreamSkinProcessArgument -Value $Script
    $argumentLine = '-NoProfile -ExecutionPolicy Bypass -File ' + $scriptToken
    if ($Arguments.Count -gt 0) { $argumentLine += ' ' + ($Arguments -join ' ') }
    # Windows Terminal 作默认终端时会忽略 -WindowStyle Hidden，弹出空白黑窗。
    # 用 wscript Run(style=0) 启动，确保无控制台窗口。
    $vbs = Join-Path $env:TEMP ('dream-skin-run-' + [guid]::NewGuid().ToString('N') + '.vbs')
    $command = '"{0}" {1}' -f $powershell, $argumentLine
    $escaped = $command.Replace('"', '""')
    $vbsLines = @(
      'Set sh = CreateObject("WScript.Shell")'
      ('sh.Run "{0}", 0, False' -f $escaped)
    )
    [System.IO.File]::WriteAllLines($vbs, $vbsLines, [System.Text.UTF8Encoding]::new($false))
    $wscript = Join-Path $env:SystemRoot 'System32\wscript.exe'
    Start-Process -FilePath $wscript -ArgumentList @('//B', $vbs) | Out-Null
  }

  function Add-DreamSkinTrayItem {
    param(
      # Clear() 后 Items / DropDownItems 为空集合；不加 AllowEmptyCollection 会触发参数绑定失败。
      [Parameter(Mandatory = $true)]
      [AllowEmptyCollection()]
      [System.Windows.Forms.ToolStripItemCollection]$Items,
      [Parameter(Mandatory = $true)][string]$Text,
      [AllowNull()][scriptblock]$Action,
      [bool]$Enabled = $true
    )
    $item = [System.Windows.Forms.ToolStripMenuItem]::new($Text)
    $item.Enabled = $Enabled
    if ($null -ne $Action) {
      $item.add_Click({
        try { & $Action } catch { Show-DreamSkinTrayError -Message $_.Exception.Message }
      }.GetNewClosure())
    }
    [void]$Items.Add($item)
    return $item
  }

  function Rebuild-DreamSkinTrayMenu {
    $menu.Items.Clear()
    $paused = Test-DreamSkinPaused -StateRoot $StateRoot
    $state = $null
    try { $state = Read-DreamSkinState -Path $paths.State } catch {}
    $active = $null
    try { $active = Read-DreamSkinTheme -ThemeDirectory $paths.Active -SkipImageMetadata } catch {}
    $status = if ($paused) { '状态：已暂停' } elseif ($state) { '状态：运行中' } else { '状态：未运行' }
    if ($null -ne $active -and $null -ne $active.Theme -and $active.Theme.name) {
      $status += " · $($active.Theme.name)"
    }
    $null = Add-DreamSkinTrayItem -Items $menu.Items -Text $status -Action $null -Enabled $false
    [void]$menu.Items.Add([System.Windows.Forms.ToolStripSeparator]::new())

    $null = Add-DreamSkinTrayItem -Items $menu.Items -Text '应用或重新应用' -Action {
      Set-DreamSkinPaused -Paused $false -StateRoot $StateRoot | Out-Null
      Start-DreamSkinPowerShell -Script $startScript -Arguments @('-Port', "$Port", '-PromptRestart')
    }
    $pauseText = if ($paused) { '继续显示皮肤' } else { '暂停皮肤' }
    $nextPaused = -not $paused
    $pauseAction = {
      Set-DreamSkinPaused -Paused $nextPaused -StateRoot $StateRoot | Out-Null
    }.GetNewClosure()
    $null = Add-DreamSkinTrayItem -Items $menu.Items -Text $pauseText -Action $pauseAction
    $null = Add-DreamSkinTrayItem -Items $menu.Items -Text '更换背景图' -Action {
      $dialog = [System.Windows.Forms.OpenFileDialog]::new()
      $dialog.Title = '选择 Codex Dream Skin 背景图'
      $dialog.Filter = 'Image files|*.png;*.jpg;*.jpeg;*.webp;*.gif|All files|*.*'
      $dialog.Multiselect = $false
      try {
        if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
          $null = Set-DreamSkinActiveTheme -ImagePath $dialog.FileName -Theme $null -StateRoot $StateRoot
          Invoke-DreamSkinThemeReapply -BalloonText '背景图已更新。'
        }
      } finally {
        $dialog.Dispose()
      }
    }
    $null = Add-DreamSkinTrayItem -Items $menu.Items -Text '保存当前主题' -Action {
      $name = [Microsoft.VisualBasic.Interaction]::InputBox('输入主题名称：', '保存 Codex Dream Skin 主题', '')
      if ($name.Trim()) {
        $saved = Save-DreamSkinCurrentTheme -Name $name -StateRoot $StateRoot
        $notify.ShowBalloonTip(1800, 'Codex Dream Skin', "已保存：$($saved.Theme.name)", [System.Windows.Forms.ToolTipIcon]::Info)
      }
    }

    $savedMenu = [System.Windows.Forms.ToolStripMenuItem]::new('已保存主题')
    $savedThemes = @(Get-DreamSkinSavedThemes -StateRoot $StateRoot -SkipImageMetadata)
    if ($savedThemes.Count -eq 0) {
      $empty = [System.Windows.Forms.ToolStripMenuItem]::new('暂无已保存主题')
      $empty.Enabled = $false
      [void]$savedMenu.DropDownItems.Add($empty)
    } else {
      foreach ($saved in $savedThemes) {
        $savedPath = $saved.Path
        $savedName = $saved.Name
        $savedAction = {
          $null = Use-DreamSkinSavedTheme -ThemeDirectory $savedPath -StateRoot $StateRoot
          Invoke-DreamSkinThemeReapply -BalloonText ("已应用：{0}" -f $savedName)
        }.GetNewClosure()
        $null = Add-DreamSkinTrayItem -Items $savedMenu.DropDownItems -Text $savedName -Action $savedAction
      }
    }
    [void]$menu.Items.Add($savedMenu)

    $null = Add-DreamSkinTrayItem -Items $menu.Items -Text '打开图片文件夹' -Action {
      Start-Process -FilePath explorer.exe -ArgumentList @($paths.Images) | Out-Null
    }
    [void]$menu.Items.Add([System.Windows.Forms.ToolStripSeparator]::new())
    $null = Add-DreamSkinTrayItem -Items $menu.Items -Text '完全恢复 Codex' -Action {
      Start-DreamSkinPowerShell -Script $restoreScript -Arguments @(
        '-Port', "$Port", '-RestoreBaseTheme', '-PromptRestart'
      )
      $notify.Visible = $false
      [System.Windows.Forms.Application]::Exit()
    }
    $null = Add-DreamSkinTrayItem -Items $menu.Items -Text '退出托盘' -Action {
      $notify.Visible = $false
      [System.Windows.Forms.Application]::Exit()
    }
  }

  $menu.add_Opening({ Rebuild-DreamSkinTrayMenu })
  $notify.add_DoubleClick({
    try {
      Set-DreamSkinPaused -Paused $false -StateRoot $StateRoot | Out-Null
      Start-DreamSkinPowerShell -Script $startScript -Arguments @('-Port', "$Port", '-PromptRestart')
    } catch {
      Show-DreamSkinTrayError -Message $_.Exception.Message
    }
  })
  [System.Windows.Forms.Application]::Run()
} finally {
  if ($null -ne $notify) { $notify.Dispose() }
  if ($acquired) { try { $mutex.ReleaseMutex() } catch {} }
  $mutex.Dispose()
}
