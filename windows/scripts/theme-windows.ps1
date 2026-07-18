if (-not (Get-Command Read-DreamSkinUtf8File -ErrorAction SilentlyContinue)) {
  . (Join-Path $PSScriptRoot 'config-utf8.ps1')
}

$script:DreamSkinMaxImageBytes = 16 * 1024 * 1024

function Assert-DreamSkinNoReparseComponents {
  param([Parameter(Mandatory = $true)][string]$Path)
  $fullPath = [System.IO.Path]::GetFullPath($Path)
  $root = [System.IO.Path]::GetPathRoot($fullPath)
  $current = $fullPath
  while ($true) {
    if (Test-Path -LiteralPath $current) {
      $item = Get-Item -LiteralPath $current -Force -ErrorAction Stop
      if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Managed Dream Skin path contains a junction or symbolic link: $current"
      }
    }
    $currentNormalized = $current.TrimEnd('\')
    $rootNormalized = $root.TrimEnd('\')
    if ($currentNormalized.Equals($rootNormalized, [System.StringComparison]::OrdinalIgnoreCase)) { break }
    $parent = [System.IO.Path]::GetDirectoryName($current)
    if (-not $parent -or $parent.Equals($current, [System.StringComparison]::OrdinalIgnoreCase)) { break }
    $current = $parent
  }
}

function Ensure-DreamSkinManagedDirectory {
  param(
    [Parameter(Mandatory = $true)][string]$Path,
    [Parameter(Mandatory = $true)][string]$Root
  )
  $fullPath = [System.IO.Path]::GetFullPath($Path)
  $fullRoot = [System.IO.Path]::GetFullPath($Root).TrimEnd('\')
  if (-not ($fullPath.Equals($fullRoot, [System.StringComparison]::OrdinalIgnoreCase) -or
      $fullPath.StartsWith($fullRoot + '\', [System.StringComparison]::OrdinalIgnoreCase))) {
    throw "Managed Dream Skin path escaped its state root: $fullPath"
  }
  Assert-DreamSkinNoReparseComponents -Path $fullPath
  if (Test-Path -LiteralPath $fullPath -PathType Leaf) {
    throw "Managed Dream Skin path is a file, not a directory: $fullPath"
  }
  New-Item -ItemType Directory -Force -Path $fullPath | Out-Null
  Assert-DreamSkinNoReparseComponents -Path $fullPath
  if (-not (Test-Path -LiteralPath $fullPath -PathType Container)) {
    throw "Managed Dream Skin directory could not be created: $fullPath"
  }
}

function Get-DreamSkinValidatedImageMetadata {
  param([Parameter(Mandatory = $true)][string]$Path)
  if (-not (Get-Command Get-DreamSkinNodeRuntime -ErrorAction SilentlyContinue)) {
    throw 'Node.js runtime validation is unavailable for image metadata checks.'
  }
  $node = Get-DreamSkinNodeRuntime
  $metadataScript = Join-Path $PSScriptRoot 'image-metadata.mjs'
  $output = @(& $node.Path $metadataScript '--check' ([System.IO.Path]::GetFullPath($Path)) 2>&1)
  if ($LASTEXITCODE -ne 0) {
    throw "Image metadata is invalid or exceeds the 16384px / 50MP safety limit: $Path"
  }
  try { $metadata = ($output -join "`n") | ConvertFrom-Json -ErrorAction Stop } catch {
    throw "Image metadata helper returned invalid output: $Path"
  }
  if ($null -eq $metadata -or $null -eq $metadata.width -or $null -eq $metadata.height) {
    throw "Image metadata is invalid or exceeds the 16384px / 50MP safety limit: $Path"
  }
}

function Assert-DreamSkinImageFile {
  param(
    [Parameter(Mandatory = $true)][string]$Path,
    [switch]$SkipImageMetadata
  )
  $fullPath = [System.IO.Path]::GetFullPath($Path)
  if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf)) {
    throw "Image does not exist: $fullPath"
  }
  $extension = [System.IO.Path]::GetExtension($fullPath).ToLowerInvariant()
  if ($extension -notin @('.png', '.jpg', '.jpeg', '.webp', '.gif')) {
    throw "Unsupported image format: $extension"
  }
  $length = (Get-Item -LiteralPath $fullPath -Force).Length
  if ($length -lt 1) { throw 'Theme image cannot be empty.' }
  if ($length -gt $script:DreamSkinMaxImageBytes) {
    throw 'Theme image exceeds the 16 MB limit.'
  }
  if (-not $SkipImageMetadata) {
    Get-DreamSkinValidatedImageMetadata -Path $fullPath
  }
}

function Get-DreamSkinThemePaths {
  param([string]$StateRoot = (Join-Path $env:LOCALAPPDATA 'CodexDreamSkin'))
  $fullRoot = [System.IO.Path]::GetFullPath($StateRoot)
  return [pscustomobject]@{
    Root = $fullRoot
    Active = Join-Path $fullRoot 'active-theme'
    Saved = Join-Path $fullRoot 'themes'
    Images = Join-Path $fullRoot 'images'
    PauseFile = Join-Path $fullRoot 'paused'
    State = Join-Path $fullRoot 'state.json'
  }
}

function Test-DreamSkinThemePathWithin {
  param([string]$Path, [string]$Root)
  if (-not $Path -or -not $Root) { return $false }
  try {
    $fullPath = [System.IO.Path]::GetFullPath($Path)
    $fullRoot = [System.IO.Path]::GetFullPath($Root).TrimEnd('\')
    $inside = $fullPath.Equals($fullRoot, [System.StringComparison]::OrdinalIgnoreCase) -or
      $fullPath.StartsWith($fullRoot + '\', [System.StringComparison]::OrdinalIgnoreCase)
    if (-not $inside) { return $false }

    $current = $fullPath.TrimEnd('\')
    while ($true) {
      if (-not (Test-Path -LiteralPath $current)) { return $false }
      $item = Get-Item -LiteralPath $current -Force -ErrorAction Stop
      if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        return $false
      }
      if ($current.Equals($fullRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $true
      }
      $parent = [System.IO.Path]::GetDirectoryName($current)
      if (-not $parent -or $parent.Equals($current, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $false
      }
      $current = $parent.TrimEnd('\')
    }
  } catch {
    return $false
  }
}

function Read-DreamSkinTheme {
  param(
    [Parameter(Mandatory = $true)][string]$ThemeDirectory,
    [switch]$SkipImageMetadata
  )
  $directory = [System.IO.Path]::GetFullPath($ThemeDirectory)
  Assert-DreamSkinNoReparseComponents -Path $directory
  $themePath = Join-Path $directory 'theme.json'
  Assert-DreamSkinNoReparseComponents -Path $themePath
  if (-not (Test-Path -LiteralPath $themePath -PathType Leaf)) {
    throw "Theme metadata is missing: $themePath"
  }
  try {
    $theme = (Read-DreamSkinUtf8File -Path $themePath) | ConvertFrom-Json -ErrorAction Stop
  } catch {
    throw "Theme metadata is invalid JSON: $themePath"
  }
  if ($null -eq $theme -or $theme -is [string] -or $theme -is [array] -or -not $theme.image) {
    throw "Theme metadata must be an object with a relative image path: $themePath"
  }
  $image = "$($theme.image)"
  if ([System.IO.Path]::IsPathRooted($image)) { throw 'Theme image path must be relative.' }
  $imagePath = [System.IO.Path]::GetFullPath((Join-Path $directory $image))
  if (-not (Test-DreamSkinThemePathWithin -Path $imagePath -Root $directory) -or
    -not (Test-Path -LiteralPath $imagePath -PathType Leaf)) {
    throw 'Theme image must remain inside its theme directory and exist.'
  }
  Assert-DreamSkinImageFile -Path $imagePath -SkipImageMetadata:$SkipImageMetadata
  return [pscustomobject]@{
    Directory = $directory
    ThemePath = $themePath
    ImagePath = $imagePath
    Theme = $theme
  }
}

function Write-DreamSkinTheme {
  param(
    [Parameter(Mandatory = $true)][string]$ThemeDirectory,
    [Parameter(Mandatory = $true)][object]$Theme
  )
  Assert-DreamSkinNoReparseComponents -Path $ThemeDirectory
  New-Item -ItemType Directory -Force -Path $ThemeDirectory | Out-Null
  Assert-DreamSkinNoReparseComponents -Path $ThemeDirectory
  $json = $Theme | ConvertTo-Json -Depth 8
  $themePath = Join-Path $ThemeDirectory 'theme.json'
  Assert-DreamSkinNoReparseComponents -Path $themePath
  Write-DreamSkinUtf8FileAtomically -Path $themePath -Content ($json + "`r`n")
}

function Get-DreamSkinThemeCssPath {
  param([Parameter(Mandatory = $true)][string]$ThemeDirectory)
  return Join-Path $ThemeDirectory 'skin.css'
}

function Sync-DreamSkinThemeCss {
  # Copy skin.css from SourceDirectory into DestinationDirectory.
  # When the source has no CSS, use FallbackCss instead.
  param(
    [Parameter(Mandatory = $true)][string]$DestinationDirectory,
    [string]$SourceDirectory,
    [string]$FallbackCss
  )
  $destinationCss = Get-DreamSkinThemeCssPath -ThemeDirectory $DestinationDirectory
  Assert-DreamSkinNoReparseComponents -Path $destinationCss
  $sourceCss = $null
  if ($SourceDirectory) {
    $candidate = Get-DreamSkinThemeCssPath -ThemeDirectory $SourceDirectory
    if (Test-Path -LiteralPath $candidate -PathType Leaf) { $sourceCss = $candidate }
  }
  if (-not $sourceCss -and $FallbackCss -and (Test-Path -LiteralPath $FallbackCss -PathType Leaf)) {
    $sourceCss = $FallbackCss
  }
  if ($sourceCss) {
    Assert-DreamSkinNoReparseComponents -Path $sourceCss
    Copy-Item -LiteralPath $sourceCss -Destination $destinationCss -Force
    Assert-DreamSkinNoReparseComponents -Path $destinationCss
  } elseif (Test-Path -LiteralPath $destinationCss -PathType Leaf) {
    Remove-Item -LiteralPath $destinationCss -Force -ErrorAction SilentlyContinue
  }
}

function Initialize-DreamSkinThemeStore {
  param(
    [Parameter(Mandatory = $true)][string]$SkillRoot,
    [string]$StateRoot = (Join-Path $env:LOCALAPPDATA 'CodexDreamSkin')
  )
  $paths = Get-DreamSkinThemePaths -StateRoot $StateRoot
  foreach ($directory in @($paths.Root, $paths.Active, $paths.Saved, $paths.Images)) {
    Ensure-DreamSkinManagedDirectory -Path $directory -Root $paths.Root
  }
  $assetRoot = Join-Path $SkillRoot 'assets'
  $appleCss = Join-Path $assetRoot 'skins\apple-liquid.css'
  $appleAssetTheme = Join-Path $assetRoot 'theme-apple-liquid.json'
  $appleAssetImage = Join-Path $assetRoot 'apple-liquid-wallpaper.jpg'
  $fallbackCss = Join-Path $assetRoot 'dream-skin.css'
  $popCss = Join-Path $assetRoot 'skins\pop-art.css'
  Assert-DreamSkinImageFile -Path $appleAssetImage
  $activeTheme = Join-Path $paths.Active 'theme.json'
  Assert-DreamSkinNoReparseComponents -Path $activeTheme
  if (-not (Test-Path -LiteralPath $activeTheme -PathType Leaf)) {
    Ensure-DreamSkinManagedDirectory -Path $paths.Active -Root $paths.Root
    Assert-DreamSkinNoReparseComponents -Path (Join-Path $paths.Active 'apple-liquid-wallpaper.jpg')
    $activeImage = Join-Path $paths.Active 'apple-liquid-wallpaper.jpg'
    Copy-Item -LiteralPath $appleAssetImage -Destination $activeImage -Force
    Assert-DreamSkinNoReparseComponents -Path $activeImage
    Assert-DreamSkinImageFile -Path $activeImage
    $imageArchive = Join-Path $paths.Images 'apple-liquid-wallpaper.jpg'
    Assert-DreamSkinNoReparseComponents -Path $imageArchive
    Copy-Item -LiteralPath $appleAssetImage -Destination $imageArchive -Force
    Assert-DreamSkinNoReparseComponents -Path $imageArchive
    Assert-DreamSkinImageFile -Path $imageArchive
    Assert-DreamSkinNoReparseComponents -Path $activeTheme
    Copy-Item -LiteralPath $appleAssetTheme -Destination $activeTheme -Force
    $activeCssFallback = if (Test-Path -LiteralPath $appleCss -PathType Leaf) { $appleCss } else { $fallbackCss }
    Sync-DreamSkinThemeCss -DestinationDirectory $paths.Active -FallbackCss $activeCssFallback
  }

  # 移除已废弃的「桥本有菜」预设（若仍在主题库中）
  $legacyRoseDirectory = Join-Path $paths.Saved 'preset-romantic-rose'
  Assert-DreamSkinNoReparseComponents -Path $legacyRoseDirectory
  if (Test-Path -LiteralPath $legacyRoseDirectory) {
    Remove-Item -LiteralPath $legacyRoseDirectory -Recurse -Force -ErrorAction Stop
  }

  $popDirectory = Join-Path $paths.Saved 'preset-pop-art'
  $popThemePath = Join-Path $popDirectory 'theme.json'
  $popAssetTheme = Join-Path $assetRoot 'theme-pop-art.json'
  $popAssetImage = Join-Path $assetRoot 'pop-art-wallpaper.jpg'
  if ((Test-Path -LiteralPath $popAssetTheme -PathType Leaf) -and
    (Test-Path -LiteralPath $popAssetImage -PathType Leaf) -and
    (Test-Path -LiteralPath $popCss -PathType Leaf) -and
    -not (Test-Path -LiteralPath $popThemePath -PathType Leaf)) {
    Ensure-DreamSkinManagedDirectory -Path $popDirectory -Root $paths.Root
    Copy-Item -LiteralPath $popAssetImage -Destination (Join-Path $popDirectory 'pop-art-wallpaper.jpg') -Force
    Copy-Item -LiteralPath $popAssetTheme -Destination $popThemePath -Force
    Sync-DreamSkinThemeCss -DestinationDirectory $popDirectory -FallbackCss $popCss
  } elseif (Test-Path -LiteralPath $popThemePath -PathType Leaf) {
    if (Test-Path -LiteralPath $popCss -PathType Leaf) {
      Sync-DreamSkinThemeCss -DestinationDirectory $popDirectory -FallbackCss $popCss
    }
  }

  $appleDirectory = Join-Path $paths.Saved 'preset-apple-liquid'
  $appleThemePath = Join-Path $appleDirectory 'theme.json'
  if ((Test-Path -LiteralPath $appleAssetTheme -PathType Leaf) -and
    (Test-Path -LiteralPath $appleAssetImage -PathType Leaf) -and
    (Test-Path -LiteralPath $appleCss -PathType Leaf) -and
    -not (Test-Path -LiteralPath $appleThemePath -PathType Leaf)) {
    Ensure-DreamSkinManagedDirectory -Path $appleDirectory -Root $paths.Root
    Copy-Item -LiteralPath $appleAssetImage -Destination (Join-Path $appleDirectory 'apple-liquid-wallpaper.jpg') -Force
    Copy-Item -LiteralPath $appleAssetTheme -Destination $appleThemePath -Force
    Sync-DreamSkinThemeCss -DestinationDirectory $appleDirectory -FallbackCss $appleCss
  } elseif (Test-Path -LiteralPath $appleThemePath -PathType Leaf) {
    if (Test-Path -LiteralPath $appleCss -PathType Leaf) {
      Sync-DreamSkinThemeCss -DestinationDirectory $appleDirectory -FallbackCss $appleCss
    }
  }

  $clayCss = Join-Path $assetRoot 'skins\claymorphism.css'
  $clayDirectory = Join-Path $paths.Saved 'preset-claymorphism'
  $clayThemePath = Join-Path $clayDirectory 'theme.json'
  $clayAssetTheme = Join-Path $assetRoot 'theme-claymorphism.json'
  $clayAssetImage = Join-Path $assetRoot 'claymorphism-wallpaper.jpg'
  if ((Test-Path -LiteralPath $clayAssetTheme -PathType Leaf) -and
    (Test-Path -LiteralPath $clayAssetImage -PathType Leaf) -and
    (Test-Path -LiteralPath $clayCss -PathType Leaf) -and
    -not (Test-Path -LiteralPath $clayThemePath -PathType Leaf)) {
    Ensure-DreamSkinManagedDirectory -Path $clayDirectory -Root $paths.Root
    Copy-Item -LiteralPath $clayAssetImage -Destination (Join-Path $clayDirectory 'claymorphism-wallpaper.jpg') -Force
    Copy-Item -LiteralPath $clayAssetTheme -Destination $clayThemePath -Force
    Sync-DreamSkinThemeCss -DestinationDirectory $clayDirectory -FallbackCss $clayCss
  } elseif (Test-Path -LiteralPath $clayThemePath -PathType Leaf) {
    if (Test-Path -LiteralPath $clayCss -PathType Leaf) {
      Sync-DreamSkinThemeCss -DestinationDirectory $clayDirectory -FallbackCss $clayCss
    }
  }

  $yierCss = Join-Path $assetRoot 'skins\yier-bubu.css'
  $yierDirectory = Join-Path $paths.Saved 'preset-yier-bubu'
  $yierThemePath = Join-Path $yierDirectory 'theme.json'
  $yierAssetTheme = Join-Path $assetRoot 'theme-yier-bubu.json'
  $yierAssetImage = Join-Path $assetRoot 'yier-bubu-wallpaper.jpg'
  if ((Test-Path -LiteralPath $yierAssetTheme -PathType Leaf) -and
    (Test-Path -LiteralPath $yierAssetImage -PathType Leaf) -and
    (Test-Path -LiteralPath $yierCss -PathType Leaf) -and
    -not (Test-Path -LiteralPath $yierThemePath -PathType Leaf)) {
    Ensure-DreamSkinManagedDirectory -Path $yierDirectory -Root $paths.Root
    Copy-Item -LiteralPath $yierAssetImage -Destination (Join-Path $yierDirectory 'yier-bubu-wallpaper.jpg') -Force
    Copy-Item -LiteralPath $yierAssetTheme -Destination $yierThemePath -Force
    Sync-DreamSkinThemeCss -DestinationDirectory $yierDirectory -FallbackCss $yierCss
  } elseif (Test-Path -LiteralPath $yierThemePath -PathType Leaf) {
    if (Test-Path -LiteralPath $yierCss -PathType Leaf) {
      Sync-DreamSkinThemeCss -DestinationDirectory $yierDirectory -FallbackCss $yierCss
    }
  }

  $luluCss = Join-Path $assetRoot 'skins\lulu.css'
  $luluDirectory = Join-Path $paths.Saved 'preset-lulu'
  $luluThemePath = Join-Path $luluDirectory 'theme.json'
  $luluAssetTheme = Join-Path $assetRoot 'theme-lulu.json'
  $luluAssetImage = Join-Path $assetRoot 'lulu-wallpaper.jpg'
  $luluAssetMascot = Join-Path $assetRoot 'lulu-mascot.gif'
  if ((Test-Path -LiteralPath $luluAssetTheme -PathType Leaf) -and
    (Test-Path -LiteralPath $luluAssetImage -PathType Leaf) -and
    (Test-Path -LiteralPath $luluCss -PathType Leaf) -and
    -not (Test-Path -LiteralPath $luluThemePath -PathType Leaf)) {
    Ensure-DreamSkinManagedDirectory -Path $luluDirectory -Root $paths.Root
    Copy-Item -LiteralPath $luluAssetImage -Destination (Join-Path $luluDirectory 'lulu-wallpaper.jpg') -Force
    if (Test-Path -LiteralPath $luluAssetMascot -PathType Leaf) {
      Copy-Item -LiteralPath $luluAssetMascot -Destination (Join-Path $luluDirectory 'lulu-mascot.gif') -Force
    }
    Copy-Item -LiteralPath $luluAssetTheme -Destination $luluThemePath -Force
    Sync-DreamSkinThemeCss -DestinationDirectory $luluDirectory -FallbackCss $luluCss
  } elseif (Test-Path -LiteralPath $luluThemePath -PathType Leaf) {
    if (Test-Path -LiteralPath $luluCss -PathType Leaf) {
      Sync-DreamSkinThemeCss -DestinationDirectory $luluDirectory -FallbackCss $luluCss
    }
  }

  $active = Read-DreamSkinTheme -ThemeDirectory $paths.Active
  if ([string]$active.Theme.id -ceq 'preset-qq-retro') {
    $appleTheme = (Read-DreamSkinUtf8File -Path $appleAssetTheme) | ConvertFrom-Json -ErrorAction Stop
    $null = Set-DreamSkinActiveTheme -ImagePath $appleAssetImage -Theme $appleTheme -StateRoot $StateRoot
    $active = Read-DreamSkinTheme -ThemeDirectory $paths.Active
  }

  $retiredQqPreset = Join-Path $paths.Saved 'preset-qq-retro'
  Assert-DreamSkinNoReparseComponents -Path $retiredQqPreset
  if (Test-Path -LiteralPath $retiredQqPreset) {
    Remove-Item -LiteralPath $retiredQqPreset -Recurse -Force -ErrorAction Stop
  }

  # 预设切换后，active-theme 保存的是独立副本。安装新运行时必须同步该副本，
  # 否则注入器会加载旧 CSS，形成脚本与活动主题版本不一致的混合界面。
  $activePresetCss = switch ([string]$active.Theme.id) {
    'preset-apple-liquid' { $appleCss; break }
    'preset-claymorphism' { $clayCss; break }
    'preset-lulu' { $luluCss; break }
    'preset-pop-art' { $popCss; break }
    'preset-yier-bubu' { $yierCss; break }
    default { $null }
  }
  if ($activePresetCss -and (Test-Path -LiteralPath $activePresetCss -PathType Leaf)) {
    Sync-DreamSkinThemeCss -DestinationDirectory $paths.Active -FallbackCss $activePresetCss
  }

  $null = Read-DreamSkinTheme -ThemeDirectory $paths.Active
  return $paths
}

function New-DreamSkinThemeImageName {
  param([Parameter(Mandatory = $true)][string]$Extension)
  return 'art-' + (Get-Date).ToString('yyyyMMdd-HHmmss-fff') + '-' +
    [guid]::NewGuid().ToString('N').Substring(0, 8) + $Extension.ToLowerInvariant()
}

function Set-DreamSkinActiveTheme {
  param(
    [Parameter(Mandatory = $true)][string]$ImagePath,
    [AllowNull()][object]$Theme,
    [string]$Name,
    [string]$StateRoot = (Join-Path $env:LOCALAPPDATA 'CodexDreamSkin')
  )
  $paths = Get-DreamSkinThemePaths -StateRoot $StateRoot
  Ensure-DreamSkinManagedDirectory -Path $paths.Root -Root $paths.Root
  Ensure-DreamSkinManagedDirectory -Path $paths.Active -Root $paths.Root
  Ensure-DreamSkinManagedDirectory -Path $paths.Images -Root $paths.Root
  $source = [System.IO.Path]::GetFullPath($ImagePath)
  Assert-DreamSkinImageFile -Path $source
  $extension = [System.IO.Path]::GetExtension($source).ToLowerInvariant()
  $oldImage = $null
  try { $oldImage = (Read-DreamSkinTheme -ThemeDirectory $paths.Active).ImagePath } catch {}
  if ($null -eq $Theme) {
    $Theme = [pscustomobject]@{
      id = 'custom'
      name = '自定义主题'
      appearance = 'auto'
      art = [pscustomobject]@{ focusX = $null; focusY = $null; safeArea = 'auto'; taskMode = 'auto' }
      palette = [pscustomobject]@{}
    }
  }
  $imageName = New-DreamSkinThemeImageName -Extension $extension
  $target = Join-Path $paths.Active $imageName
  $temporary = Join-Path $paths.Active ('.dream-tmp-' + [guid]::NewGuid().ToString('N') + $extension)
  try {
    Assert-DreamSkinNoReparseComponents -Path $target
    Assert-DreamSkinNoReparseComponents -Path $temporary
    Copy-Item -LiteralPath $source -Destination $temporary -Force
    Assert-DreamSkinNoReparseComponents -Path $temporary
    Assert-DreamSkinImageFile -Path $temporary
    Move-Item -LiteralPath $temporary -Destination $target -Force
    Assert-DreamSkinNoReparseComponents -Path $target
    Assert-DreamSkinImageFile -Path $target
    $Theme | Add-Member -NotePropertyName image -NotePropertyValue $imageName -Force
    if ($Name) { $Theme | Add-Member -NotePropertyName name -NotePropertyValue $Name -Force }
    if (-not $Theme.id) { $Theme | Add-Member -NotePropertyName id -NotePropertyValue 'custom' -Force }
    if (-not $Theme.appearance) { $Theme | Add-Member -NotePropertyName appearance -NotePropertyValue 'auto' -Force }
    if (-not $Theme.css) { $Theme | Add-Member -NotePropertyName css -NotePropertyValue 'skin.css' -Force }
    if (-not $Theme.art) {
      $Theme | Add-Member -NotePropertyName art -NotePropertyValue `
        ([pscustomobject]@{ focusX = $null; focusY = $null; safeArea = 'auto'; taskMode = 'auto' }) -Force
    }
    if (-not $Theme.palette) {
      $Theme | Add-Member -NotePropertyName palette -NotePropertyValue ([pscustomobject]@{}) -Force
    }
    Write-DreamSkinTheme -ThemeDirectory $paths.Active -Theme $Theme
  } finally {
    Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue
  }
  $sameImage = $oldImage -and ([System.IO.Path]::GetFullPath($oldImage) -ieq [System.IO.Path]::GetFullPath($target))
  if ($oldImage -and -not $sameImage -and
    (Test-DreamSkinThemePathWithin -Path $oldImage -Root $paths.Active)) {
    Remove-Item -LiteralPath $oldImage -Force -ErrorAction SilentlyContinue
  }
  $imageArchive = Join-Path $paths.Images $imageName
  Assert-DreamSkinNoReparseComponents -Path $imageArchive
  Copy-Item -LiteralPath $target -Destination $imageArchive -Force
  Assert-DreamSkinNoReparseComponents -Path $imageArchive
  Assert-DreamSkinImageFile -Path $imageArchive
  # 仅换图时保留当前 active skin.css；若没有则回落到引擎默认 CSS。
  $activeCss = Get-DreamSkinThemeCssPath -ThemeDirectory $paths.Active
  if (-not (Test-Path -LiteralPath $activeCss -PathType Leaf)) {
    $engineCss = Join-Path (Split-Path -Parent $PSScriptRoot) 'assets\dream-skin.css'
    if (-not (Test-Path -LiteralPath $engineCss)) {
      $engineCss = Join-Path $env:LOCALAPPDATA 'CodexDreamSkin\engine\assets\dream-skin.css'
    }
    Sync-DreamSkinThemeCss -DestinationDirectory $paths.Active -FallbackCss $engineCss
  }
  return Read-DreamSkinTheme -ThemeDirectory $paths.Active
}

function Save-DreamSkinCurrentTheme {
  param(
    [Parameter(Mandatory = $true)][string]$Name,
    [string]$StateRoot = (Join-Path $env:LOCALAPPDATA 'CodexDreamSkin')
  )
  $trimmed = $Name.Trim()
  if (-not $trimmed -or $trimmed.Length -gt 80 -or $trimmed -match '[\u0000-\u001f]') {
    throw 'Theme name must be between 1 and 80 visible characters.'
  }
  $paths = Get-DreamSkinThemePaths -StateRoot $StateRoot
  Ensure-DreamSkinManagedDirectory -Path $paths.Root -Root $paths.Root
  Ensure-DreamSkinManagedDirectory -Path $paths.Saved -Root $paths.Root
  $active = Read-DreamSkinTheme -ThemeDirectory $paths.Active
  $id = (Get-Date).ToString('yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
  $destination = Join-Path $paths.Saved $id
  Ensure-DreamSkinManagedDirectory -Path $destination -Root $paths.Root
  $extension = [System.IO.Path]::GetExtension($active.ImagePath).ToLowerInvariant()
  $imageName = 'art' + $extension
  $destinationImage = Join-Path $destination $imageName
  Assert-DreamSkinNoReparseComponents -Path $destinationImage
  Copy-Item -LiteralPath $active.ImagePath -Destination $destinationImage -Force
  Assert-DreamSkinNoReparseComponents -Path $destinationImage
  Assert-DreamSkinImageFile -Path $destinationImage
  $theme = $active.Theme | ConvertTo-Json -Depth 8 | ConvertFrom-Json
  $theme.id = $id
  $theme.name = $trimmed
  $theme.image = $imageName
  if (-not $theme.css) { $theme | Add-Member -NotePropertyName css -NotePropertyValue 'skin.css' -Force }
  Write-DreamSkinTheme -ThemeDirectory $destination -Theme $theme
  Sync-DreamSkinThemeCss -DestinationDirectory $destination -SourceDirectory $paths.Active
  return Read-DreamSkinTheme -ThemeDirectory $destination
}

function Get-DreamSkinSavedThemes {
  param(
    [string]$StateRoot = (Join-Path $env:LOCALAPPDATA 'CodexDreamSkin'),
    [switch]$SkipImageMetadata
  )
  $paths = Get-DreamSkinThemePaths -StateRoot $StateRoot
  Ensure-DreamSkinManagedDirectory -Path $paths.Root -Root $paths.Root
  Ensure-DreamSkinManagedDirectory -Path $paths.Saved -Root $paths.Root
  if (-not (Test-Path -LiteralPath $paths.Saved -PathType Container)) { return @() }
  $themes = @()
  foreach ($directory in Get-ChildItem -LiteralPath $paths.Saved -Directory -ErrorAction SilentlyContinue) {
    try {
      $loaded = Read-DreamSkinTheme -ThemeDirectory $directory.FullName -SkipImageMetadata:$SkipImageMetadata
      $themes += [pscustomobject]@{
        Id = "$($loaded.Theme.id)"
        Name = if ($loaded.Theme.name) { "$($loaded.Theme.name)" } else { $directory.Name }
        Path = $directory.FullName
      }
    } catch {}
  }
  return @($themes | Sort-Object Name)
}

function Use-DreamSkinSavedTheme {
  param(
    [Parameter(Mandatory = $true)][string]$ThemeDirectory,
    [string]$StateRoot = (Join-Path $env:LOCALAPPDATA 'CodexDreamSkin')
  )
  $paths = Get-DreamSkinThemePaths -StateRoot $StateRoot
  Ensure-DreamSkinManagedDirectory -Path $paths.Root -Root $paths.Root
  Ensure-DreamSkinManagedDirectory -Path $paths.Saved -Root $paths.Root
  $directory = [System.IO.Path]::GetFullPath($ThemeDirectory)
  if (-not (Test-DreamSkinThemePathWithin -Path $directory -Root $paths.Saved)) {
    throw 'Saved theme must remain inside the Dream Skin themes folder.'
  }
  $saved = Read-DreamSkinTheme -ThemeDirectory $directory
  $theme = $saved.Theme | ConvertTo-Json -Depth 8 | ConvertFrom-Json
  if (-not $theme.css) { $theme | Add-Member -NotePropertyName css -NotePropertyValue 'skin.css' -Force }
  $result = Set-DreamSkinActiveTheme -ImagePath $saved.ImagePath -Theme $theme -StateRoot $StateRoot
  $engineCss = Join-Path (Split-Path -Parent $PSScriptRoot) 'assets\dream-skin.css'
  if (-not (Test-Path -LiteralPath $engineCss)) {
    $engineCss = Join-Path $env:LOCALAPPDATA 'CodexDreamSkin\engine\assets\dream-skin.css'
  }
  Sync-DreamSkinThemeCss -DestinationDirectory $paths.Active -SourceDirectory $directory -FallbackCss $engineCss
  # 可选 mascot（如动图）一并拷入 active，供 injector 加载
  if ($theme.mascot) {
    $mascotName = [string]$theme.mascot
    $sourceMascot = Join-Path $directory $mascotName
    Assert-DreamSkinNoReparseComponents -Path $sourceMascot
    if (Test-Path -LiteralPath $sourceMascot -PathType Leaf) {
      $destinationMascot = Join-Path $paths.Active $mascotName
      Assert-DreamSkinNoReparseComponents -Path $destinationMascot
      Copy-Item -LiteralPath $sourceMascot -Destination $destinationMascot -Force
    }
  }
  return $result
}

function Set-DreamSkinPaused {
  param(
    [Parameter(Mandatory = $true)][bool]$Paused,
    [string]$StateRoot = (Join-Path $env:LOCALAPPDATA 'CodexDreamSkin')
  )
  $paths = Get-DreamSkinThemePaths -StateRoot $StateRoot
  Ensure-DreamSkinManagedDirectory -Path $paths.Root -Root $paths.Root
  if ($Paused) {
    Assert-DreamSkinNoReparseComponents -Path $paths.PauseFile
    Write-DreamSkinUtf8FileAtomically -Path $paths.PauseFile -Content "paused`r`n"
  } else {
    if (Test-Path -LiteralPath $paths.PauseFile) { Assert-DreamSkinNoReparseComponents -Path $paths.PauseFile }
    Remove-Item -LiteralPath $paths.PauseFile -Force -ErrorAction SilentlyContinue
  }
  return $Paused
}

function Test-DreamSkinPaused {
  param([string]$StateRoot = (Join-Path $env:LOCALAPPDATA 'CodexDreamSkin'))
  return (Test-Path -LiteralPath (Get-DreamSkinThemePaths -StateRoot $StateRoot).PauseFile -PathType Leaf)
}
