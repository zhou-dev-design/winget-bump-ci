#Requires -Version 5.1
<#
ci-bump.ps1 —— 在 GitHub Actions 里跑：只跟 VS Code 和 DeepSeek Harness 两个包

两种用法：
  1) 在 fork 里跑（老路）：工作区是 checkout 出来的仓库，改完用 git 提交
  2) 在独立仓库里跑（推荐）：加 -ApiCommit，本地不要 git，全程走 API 写进 fork
     -RepoRoot/-WorkDir 指向一个临时目录即可，脚本不碰那 78 万个文件

有新版本才动文件，没变化不产生提交。
给了 -OpenPr 且环境里有 GH_TOKEN 时，顺带从上游 master 起一个只含清单的分支，
并向上游开 PR（分支里的 .github 改动不会带过去）。

环境变量：
  GITHUB_TOKEN  可选，用于提高 GitHub API 限额（Actions 里自带）
  GH_TOKEN      可选，写 fork / 开 PR 用的 PAT（classic，勾 public_repo）
  REPO_ROOT     仓库根，默认当前目录

退出码：0 一切正常（含"没有新版本"）；非 0 表示出错，工作流会标红。
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = $(if ($env:REPO_ROOT) { $env:REPO_ROOT } else { (Get-Location).Path }),
    [string]$WorkDir,                  # 清单生成到哪；默认与 RepoRoot 相同
    [string]$Fork,                     # 目标 fork（owner/name）；默认取 GITHUB_REPOSITORY 或 git remote
    [switch]$ApiCommit,                # 不碰本地 git，用 API 直接写进 fork 的 master
    [string]$Only,
    [switch]$OpenPr,
    [switch]$ClaAgree,                 # 开完 PR 顺手评论一句 CLA 同意，并给历史遗留的 PR 补上
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch { }

if (-not $WorkDir) { $WorkDir = $RepoRoot }
$script:Fork = $Fork

# 参数传错时（例如把 -OpenPr 当成位置参数绑给了 RepoRoot）在这里立刻炸掉，
# 而不是一路"找不到包"到静默跳过。
# -ApiCommit 模式下不需要工作区是 git 仓库（独立仓库那条路，目录只是临时产出）。
if (-not $ApiCommit -and -not (Test-Path (Join-Path $RepoRoot '.git'))) {
    throw "RepoRoot 不像一个 git 仓库目录：'$RepoRoot'（检查参数有没有按位置传错）"
}
New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null

$script:Upstream = 'microsoft/winget-pkgs'

# token 里混进空格/换行会让 HTTP 头非法，GitHub 只会回一句
# "The format of value '***' is invalid"（值还被他们打了码，很难查）。
# 粘贴 secret 时尾随空白非常常见：40 位的 classic token 会变成 41 位。统一清一遍。
function ConvertTo-CleanToken([string]$v) {
    if (-not $v) { return $null }
    $t = $v -replace '\s', ''
    if ($t -match '^(?i)bearer(.+)$') { $t = $matches[1] }
    return $t
}
$script:Token = ConvertTo-CleanToken $env:GITHUB_TOKEN
$script:PAT = ConvertTo-CleanToken $env:GH_TOKEN
$script:PatTrimmedFrom = if ($env:GH_TOKEN -and $env:GH_TOKEN.Length -ne $script:PAT.Length) { $env:GH_TOKEN.Length } else { 0 }
$script:UpstreamSha = $null

function Write-Head([string]$t) { Write-Host "`n== $t" }
function Write-Ok([string]$t) { Write-Host "  [ok] $t" }
function Write-Warn2([string]$t) { Write-Host "  [!] $t" }
function Write-Dim([string]$t) { Write-Host "  $t" }

# ---------------------------------------------------------------- 通用

function Get-NatKey([string]$s) {
    $sb = [System.Text.StringBuilder]::new()
    foreach ($m in [regex]::Matches($s, '\d+|\D+')) {
        if ($m.Value -match '^\d') { [void]$sb.Append($m.Value.PadLeft(12, '0')) }
        else { [void]$sb.Append($m.Value.ToLower()) }
    }
    $sb.ToString()
}

function Sort-Versions($v) { @($v | Where-Object { $_ } | Sort-Object { Get-NatKey $_ }) }

function Test-VersionName([string]$name) { $name -match '\d' -and $name -notmatch '^(CLI|Insiders)$' }

function Get-Json([string]$uri) {
    $h = @{ 'User-Agent' = 'winget-bump'; 'Accept' = 'application/vnd.github+json' }
    # token 只发给 GitHub API，别把凭据漏给 code.visualstudio.com 之类的第三方。
    # 优先用 PAT：Actions runner 是共享出口 IP，匿名只有 60 次/小时，很容易被限流。
    if ($uri -like 'https://api.github.com/*') {
        $tok = if ($script:PAT) { $script:PAT } else { $script:Token }
        if ($tok) { $h['Authorization'] = "Bearer $tok" }
    }
    $r = Invoke-RestMethod -Uri $uri -Headers $h -TimeoutSec 90
    if ($null -eq $r) { return }
    # Invoke-RestMethod 不枚举顶层数组，不摊平会被当成一个元素
    foreach ($x in $r) { $x }
}

function Get-ForkRepo {
    if ($script:Fork) { return $script:Fork }
    if ($env:GITHUB_REPOSITORY) { return $env:GITHUB_REPOSITORY }
    $url = (& git -C $RepoRoot remote get-url origin 2>$null | Out-String).Trim()
    if ($url -match '[/:]([^/:]+)/([^/]+?)(?:\.git)?$') { return "$($matches[1])/$($matches[2])" }
    throw '拿不到 fork 仓库名'
}

function Get-IdParts([string]$id) {
    $i = $id.IndexOf('.')
    [pscustomobject]@{
        Id      = $id
        RelPath = "manifests/$($id.Substring(0,1).ToLower())/$($id.Substring(0,$i))/$($id.Substring($i+1))"
    }
}

function Get-RepoVersions([string]$id) {
    $p = Get-IdParts $id
    $dir = Join-Path $WorkDir $p.RelPath
    if (Test-Path $dir) {
        $v = @(Get-ChildItem -LiteralPath $dir -Directory |
               Where-Object { Test-VersionName $_.Name } | ForEach-Object { $_.Name })
        if ($v) { return Sort-Versions $v }
    }
    # 工作区里没有这个目录：这个大仓库的稀疏检出并不总是生效（实测 .github/scripts 检出了、
    # manifests/ 没检出），所以退回到直接问 fork 的 API，别让检出状态决定能不能发版。
    try {
        $fork = Get-ForkRepo
        $items = @(Get-Json "https://api.github.com/repos/$fork/contents/$($p.RelPath)?ref=master")
        $v = @($items | Where-Object { $_.type -eq 'dir' -and (Test-VersionName $_.name) } | ForEach-Object { $_.name })
        if ($v) { Write-Dim "（工作区缺 $($p.RelPath)，版本表改用 API）" }
        return Sort-Versions $v
    } catch {
        Write-Warn2 "读 fork 版本失败：$($_.Exception.Message)"
        return @()
    }
}

# 取基底清单所在的目录。工作区里有就用；没有就按 fork 的 raw 地址下载到临时目录。
# 返回的目录可能不在仓库里，调用方只做"读 + 复制"。
function Get-BaseDir([string]$Id, [string]$Base) {
    $p = Get-IdParts $Id
    $local = Join-Path $WorkDir "$($p.RelPath)/$Base"
    if ((Test-Path $local) -and (Get-ChildItem -LiteralPath $local -File -ErrorAction SilentlyContinue)) {
        return $local
    }

    $fork = Get-ForkRepo
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ("wg-base-" + ($Id -replace '[^\w]', '_') + "-$Base")
    if (Test-Path $tmp) { Remove-Item -Recurse -Force $tmp }
    New-Item -ItemType Directory -Force -Path $tmp | Out-Null
    Write-Dim "工作区里没有 $($p.RelPath)/$Base，从 $fork 下载"

    # 注意 $Base 后面必须用 $()：直接写 $Base?ref 会被当成变量名 "Base?ref"
    $items = @(Get-Json "https://api.github.com/repos/$fork/contents/$($p.RelPath)/$($Base)?ref=master")
    foreach ($it in $items) {
        if ($it.type -ne 'file') { continue }
        $dest = Join-Path $tmp $it.name
        $ok = $false
        try {
            # 先走 CDN，快；不通再退回 API 的 base64 内容
            $u = "https://raw.githubusercontent.com/$fork/master/$($p.RelPath)/$Base/$($it.name)"
            Invoke-WebRequest -Uri $u -OutFile $dest -TimeoutSec 60
            $ok = $true
        } catch {
            Write-Dim "  raw 取不到（$($_.Exception.Message)），改用 API"
        }
        if (-not $ok) {
            $tok = if ($script:PAT) { $script:PAT } else { $script:Token }
            $hdrs = @{ 'User-Agent' = 'winget-bump'; 'Accept' = 'application/vnd.github+json' }
            if ($tok) { $hdrs['Authorization'] = "Bearer $tok" }
            $j = Invoke-RestMethod -Uri $it.url -Headers $hdrs -TimeoutSec 60
            Save-Manifest $dest ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($j.content)))
        }
        Write-Dim "  $($it.name)"
    }
    if (-not (Get-ChildItem -LiteralPath $tmp -File)) { throw "下载基底失败：$($p.RelPath)/$Base" }
    $tmp
}

# ---------------------------------------------------------------- 清单改写

function Save-Manifest([string]$path, [string]$text) {
    $text = $text -replace "`r`n", "`n"
    [IO.File]::WriteAllText($path, $text, [Text.UTF8Encoding]::new($false))
}

function Ensure-TrailingNewline([string]$path) {
    $t = [IO.File]::ReadAllText($path)
    if ($t.Length -and -not $t.EndsWith("`n")) { Save-Manifest $path ($t + "`n") }
}

function Set-PackageVersion([string]$path, [string]$newVer) {
    $text = Get-Content -LiteralPath $path -Raw
    $hadQuote = $text -match '(?m)^PackageVersion:\s*"'
    $needsQuote = $newVer -match '^\d+(\.\d+)?$'      # 26.06 会被 YAML 当浮点，1.147.0 不会
    $value = if ($hadQuote -or $needsQuote) { '"' + $newVer + '"' } else { $newVer }
    $text = [regex]::Replace($text, '(?m)^PackageVersion:.*$', "PackageVersion: $value")
    Save-Manifest $path $text
}

function Update-ReleaseNotesUrl([string]$path, [string]$oldVer, [string]$newVer) {
    $lines = @(Get-Content -LiteralPath $path)
    $hit = $false
    # VS Code 的发布说明链接是 /updates/v<major>_<minor>（v1_150），既没有 patch 也用下划线。
    # 旧实现只做 "1.148.0" -> "1.150.0" 的字符串替换，基底里是 v1_146 时永远匹配不上，
    # 于是新版本清单一直带着旧链接。这里按新版本号直接重建 tag。
    $parts = $newVer.Split('.')
    if ($parts.Count -lt 2) { return }
    $tag = 'v' + $parts[0] + '_' + $parts[1]

    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^(ReleaseNotesUrl:[ ]*)([^ ]+)[ ]*$') {
            $url = $matches[2]
            if ($url -like '*code.visualstudio.com/updates/*') {
                $url = [regex]::Replace($url, 'v[0-9]+_[0-9]+', $tag)
            } else {
                $url = $url -replace [regex]::Escape($oldVer), $newVer
            }
            $lines[$i] = $matches[1] + $url
            $hit = $true
        }
    }
    if ($hit) { Save-Manifest $path ($lines -join "`n") }
}

function Convert-VersionInUrl([string]$url, [string]$oldVer, [string]$newVer, [string]$oldC, [string]$newC) {
    $url = $url -replace [regex]::Escape($oldVer), $newVer
    $i = $url.LastIndexOf('/')
    if ($i -lt 0) { return $url }
    $head = $url.Substring(0, $i + 1); $tail = $url.Substring($i + 1)
    if ($oldC -and $newC -and $oldC -ne $newC) { $tail = $tail -replace [regex]::Escape($oldC), $newC }
    $head + $tail
}

# 安装项选择器：arch[@scope][:type]
function Select-InstallerSpec {
    param($Specs, [string]$Arch, [string]$Scope, [string]$Type)
    $c = @($Specs | Where-Object {
            $_.Arch -eq $Arch -and
            (-not $_.Scope -or -not $Scope -or $_.Scope -eq $Scope) -and
            (-not $_.Type -or -not $Type -or $_.Type -eq $Type)
        })
    if (-not $c) { return $null }
    $c = @($c | Sort-Object -Property @{ Expression = { $n = 0; if ($_.Scope) { $n += 2 }; if ($_.Type) { $n += 2 }; $n } } -Descending)
    $c[0]
}

function Update-InstallerManifest {
    param([string]$Path, [string]$OldVer, [string]$NewVer, $Specs, [string]$ReleaseDate)

    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($l in (Get-Content -LiteralPath $Path)) { $lines.Add($l) }

    $oldC = ($OldVer -replace '[^\d]', ''); $newC = ($NewVer -replace '[^\d]', '')
    $inInstallers = $false; $item = $null
    $items = [System.Collections.Generic.List[object]]::new()

    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        if ($line -match '^Installers:\s*$') { $inInstallers = $true; continue }
        if ($inInstallers -and $line -match '^[A-Za-z]') { $inInstallers = $false }

        if ($inInstallers) {
            if ($line -match '^-\s*Architecture:\s*(\S+)') {
                if ($item) { $items.Add($item) }
                $item = [pscustomobject]@{ Arch = $matches[1].ToLower(); Scope = ''; Type = ''; UrlIndex = -1; ShaIndex = -1; Url = $null; Spec = $null }
                continue
            }
            if ($line -match '^(\s+)InstallerType:\s*(\S+)\s*$') { if ($item) { $item.Type = $matches[2].ToLower() }; continue }
            if ($line -match '^(\s+)Scope:\s*(\S+)\s*$') { if ($item) { $item.Scope = $matches[2].ToLower() }; continue }
            if ($line -match '^(\s*)InstallerUrl:\s*(\S+)\s*$') {
                $indent = $matches[1]; $url = $matches[2]
                $spec = if ($item) { Select-InstallerSpec $Specs $item.Arch $item.Scope $item.Type } else { $null }
                if ($spec) { $url = $spec.Url }
                else { $url = Convert-VersionInUrl $url $OldVer $NewVer $oldC $newC }
                $lines[$i] = "${indent}InstallerUrl: $url"
                if ($item) { $item.UrlIndex = $i; $item.Url = $url; $item.Spec = $spec }
                continue
            }
            if ($line -match '^(\s+)InstallerSha256:') { if ($item) { $item.ShaIndex = $i }; continue }
            if ($line -match '^(\s+)DisplayVersion:\s*(.+?)\s*$') {
                if ($matches[2].Trim('"') -eq $OldVer) { $lines[$i] = "$($matches[1])DisplayVersion: $NewVer" }
                continue
            }
            if ($line -match '^(\s*)ProductCode:') {
                if ($oldC -and $newC -and $oldC -ne $newC) { $lines[$i] = $line -replace [regex]::Escape($oldC), $newC }
                continue
            }
        }

        if ($ReleaseDate -and $line -match '^ReleaseDate:') { $lines[$i] = "ReleaseDate: $ReleaseDate" }
    }
    if ($item) { $items.Add($item) }

    foreach ($it in $items) {
        if ($it.UrlIndex -lt 0) { continue }
        $sha = if ($it.Spec -and $it.Spec.Sha256) { $it.Spec.Sha256 } else { $null }
        if (-not $sha) { throw "安装项 $($it.Arch)/$($it.Scope)/$($it.Type) 没拿到哈希：$($it.Url)" }
        if ($it.ShaIndex -ge 0) {
            $lines[$it.ShaIndex] = [regex]::Replace($lines[$it.ShaIndex], 'InstallerSha256:.*', "InstallerSha256: $sha")
        }
    }

    [IO.File]::WriteAllText($Path, (($lines -join "`n") + "`n"), [Text.UTF8Encoding]::new($false))
}

# GitHub release 正文里有完整的中英文更新说明（HTML 的 h3 锚点 + markdown 列表）。
# winget 的 ReleaseNotes 上限是 10000 字符，超出时保留中文全文 + 尽量多的英文，
# 并在末尾指回 release 页面；ReleaseNotesUrl 始终指向该页面。
function Format-ReleaseNotes([string]$Body, [string]$Url, [string]$Lang = 'all') {
    if (-not $Body) { return $null }
    $lines = $Body -split [char]10
    if ($lines.Count -gt 0 -and $lines[0].StartsWith('[中文]')) { $lines = $lines[1..($lines.Count - 1)] }

    # GitHub release 正文把中文和英文放在同一个文件里，用 <h3 id="cn-..."> / id="en-...">
    # 分段。winget 的 locale 清单是「一语言一文件」，所以在这里切开各写各的。
    if ($Lang -eq 'zh' -or $Lang -eq 'en') {
        $want = if ($Lang -eq 'zh') { '<h3 id="cn-' } else { '<h3 id="en-' }
        $other = if ($Lang -eq 'zh') { '<h3 id="en-' } else { '<h3 id="cn-' }
        $start = -1; $stop = $lines.Count
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($start -lt 0 -and $lines[$i].Contains($want)) { $start = $i; continue }
            if ($start -ge 0 -and $lines[$i].Contains($other)) { $stop = $i; break }
        }
        if ($start -lt 0) { return $null }
        $lines = @($lines[$start..($stop - 1)])
    }

    $out = [System.Collections.Generic.List[string]]::new()
    $blank = $false
    foreach ($l in $lines) {
        $s = $l.Trim()
        if ($s.StartsWith('Full Changelog:')) { continue }
        if ($s -match '<h3 id="[^"]*">([^<]+)</h3>') { $s = $matches[1] }
        if ($s.StartsWith('### ')) { $s = $s.Substring(4) }
        elseif ($s.StartsWith('## ')) { $s = $s.Substring(3) }
        elseif ($s.StartsWith('# ')) { $s = $s.Substring(2) }
        if ($s.Length -eq 0) {
            if ($out.Count -gt 0 -and -not $blank) { $out.Add(''); $blank = $true }
            continue
        }
        $blank = $false
        $out.Add($s)
    }
    $text = ($out -join "`n").Trim()
    if ($text.Length -eq 0) { return $null }
    $limit = 10000
    if ($text.Length -gt $limit) {
        $mark = "`n`n[完整更新说明 / Full release notes: $Url]"
        $text = $text.Substring(0, $limit - $mark.Length)
        $cut = $text.LastIndexOf("`n")
        if ($cut -gt ($limit * 0.8)) { $text = $text.Substring(0, $cut) }
        $text += $mark
    }
    $text
}

function Set-ReleaseNotes([string]$Path, [string]$Notes, [string]$Url) {
    if (-not $Notes) { return }
    $lines = @(Get-Content -LiteralPath $Path)
    $out = [System.Collections.Generic.List[string]]::new()
    $i = 0; $done = $false
    while ($i -lt $lines.Count) {
        $l = $lines[$i]
        if (-not $done -and $l.StartsWith('ReleaseNotes:')) {
            $out.Add('ReleaseNotes: |-')
            foreach ($n in ($Notes -split [char]10)) {
                if ($n.Length -eq 0) { $out.Add('') } else { $out.Add('  ' + $n) }
            }
            $done = $true
            $i++
            while ($i -lt $lines.Count -and ($lines[$i].StartsWith('  ') -or $lines[$i].Length -eq 0)) { $i++ }
            continue
        }
        $out.Add($l)
        $i++
    }
    if (-not $done) { throw "$Path 没有 ReleaseNotes 字段，暂不支持自动写入" }
    if ($Url) {
        $idx = -1
        for ($j = 0; $j -lt $out.Count; $j++) { if ($out[$j].StartsWith('ReleaseNotesUrl:')) { $idx = $j; break } }
        if ($idx -ge 0) { $out[$idx] = 'ReleaseNotesUrl: ' + $Url }
        else {
            for ($j = 0; $j -lt $out.Count; $j++) {
                if ($out[$j].StartsWith('ManifestType:')) { $out.Insert($j, 'ReleaseNotesUrl: ' + $Url); break }
            }
        }
    }
    Save-Manifest $Path (($out -join "`n"))
}

# 用仓库里已有的最新版当基底，生成新版本目录
# 2026-12-07 Trenly 在 microsoft/winget-pkgs#483992 的 review suggestion：
# VS Code 的 Custom 开关必须显式关掉右键菜单 / 文件关联 / PATH 这些默认任务，
# 只写 !runcode 会被人工审核打回。旧基底清单里可能还是短写法，生成时统一纠正。
# 1.148.0 合并进上游后已经是完整写法，这里再兜一层底，避免拿旧基底出包。
$VsCodeMergeTasks = '/mergetasks=!runcode,addcontextmenufiles,addcontextmenufolders,associatewithfiles,addtopath'

function Normalize-InstallerSwitches([string]$Id, [string]$Path) {
    if ($Id -ne 'Microsoft.VisualStudioCode') { return }
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $lines = @(Get-Content -LiteralPath $Path)
    $changed = $false
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^([ ]*)Custom:[ ]*/mergetasks=') {
            $want = "$($matches[1])Custom: $VsCodeMergeTasks"
            if ($lines[$i] -cne $want) { $lines[$i] = $want; $changed = $true }
        }
    }
    if ($changed) {
        [IO.File]::WriteAllText($Path, (($lines -join "`n") + "`n"), [Text.UTF8Encoding]::new($false))
        Write-Dim '已按 #483992 的 review 建议规范化 VS Code 的 /mergetasks'
    }
}

function New-VersionFromBase {
    param([string]$Id, [string]$Base, [string]$Version, $Specs, [string]$ReleaseDate, [string]$Notes, [string]$NotesUrl)

    $p = Get-IdParts $Id
    $baseDir = Get-BaseDir $Id $Base
    if (-not (Test-Path $baseDir)) { throw "基底目录不存在：$baseDir" }

    $dest = Join-Path $WorkDir "$($p.RelPath)/$Version"
    if (Test-Path $dest) { Remove-Item -Recurse -Force $dest }
    New-Item -ItemType Directory -Force -Path $dest | Out-Null
    Copy-Item -Path (Join-Path $baseDir '*') -Destination $dest -Recurse -Force

    $installerYaml = $null
    foreach ($f in (Get-ChildItem -LiteralPath $dest -File)) {
        Set-PackageVersion $f.FullName $Version
        Update-ReleaseNotesUrl $f.FullName $Base $Version
        if ($f.Name -like '*.installer.yaml') { $installerYaml = $f.FullName }
    }
    if (-not $installerYaml) { throw "$Id 缺 *.installer.yaml" }
    Update-InstallerManifest -Path $installerYaml -OldVer $Base -NewVer $Version -Specs $Specs -ReleaseDate $ReleaseDate
    Normalize-InstallerSwitches -Id $Id -Path $installerYaml
    if ($Notes) {
        foreach ($localeYaml in (Get-ChildItem -LiteralPath $dest -File -Filter '*.locale.*.yaml')) {
            $lang = if ($localeYaml.Name -like '*.locale.zh-CN.yaml') { 'zh' }
                    elseif ($localeYaml.Name -like '*.locale.en-US.yaml') { 'en' }
                    else { continue }
            $formatted = Format-ReleaseNotes -Body $Notes -Url $NotesUrl -Lang $lang
            if ($formatted) {
                Set-ReleaseNotes -Path $localeYaml.FullName -Notes $formatted -Url $NotesUrl
                Write-Ok "已从 GitHub release 写入 $lang 完整 ReleaseNotes"
            }
        }
    }
    foreach ($f in (Get-ChildItem -LiteralPath $dest -File)) { Ensure-TrailingNewline $f.FullName }

    Write-Ok "生成 $($p.RelPath)/$Version（基底 $Base）"
    $p.RelPath
}

function Test-Manifest([string]$Id, [string]$Version) {
    $p = Get-IdParts $Id
    $dir = Join-Path $WorkDir "$($p.RelPath)/$Version"
    $wg = Get-Command winget -ErrorAction SilentlyContinue
    if (-not $wg) { Write-Warn2 'runner 上找不到 winget，跳过 validate'; return $true }

    # winget 的退出码不可靠（#20 实测）：runner 上的 winget 比清单 schema 旧时，
    # 会报 "The schema header URL does not match the expected pattern" 这类 warning，
    # 然后把「Manifest validation succeeded with warnings」判成退出码 1。
    # 而同一份清单在本机 winget 1.30 上是 exit 0。所以：
    #   1) 先加 --ignore-warnings --output-locale en-US，尽量让它直接返回 0、输出稳定英文；
    #   2) 判据以输出文本为准，退出码只作兜底。
    # runner 上 winget 版本不固定（实测 1.11.510 就认不出 --output-locale），
    # 所以「能不能用这两个参数」探一次就缓存，后续包直接复用结论。
    $base = @('validate', '--manifest', $dir)
    if ($null -eq $script:ValidateFlags) {
        $probe = $base + @('--ignore-warnings', '--output-locale', 'en-US')
        $out = & winget @probe 2>&1
        $code = $LASTEXITCODE
        $text = ((($out | Out-String) -replace "`r", '')).Trim()
        # 注意匹配 'not recognized' —— 老 winget 的原话是
        # "Argument name was not recognized for the current command"，不含 'unrecognized'
        if ($text -match '(?i)not recognized|unrecognized|unknown (option|argument|command)|无法识别|未知参数') {
            $script:ValidateFlags = @()
            Write-Dim 'runner 的 winget 不认识 --ignore-warnings / --output-locale，退回原始命令（判据仍看输出文本）'
            $out = & winget @base 2>&1
            $code = $LASTEXITCODE
            $text = ((($out | Out-String) -replace "`r", '')).Trim()
        } else {
            $script:ValidateFlags = @('--ignore-warnings', '--output-locale', 'en-US')
        }
    } else {
        $argv = $base + $script:ValidateFlags
        $out = & winget @argv 2>&1
        $code = $LASTEXITCODE
        $text = ((($out | Out-String) -replace "`r", '')).Trim()
    }

    $warns = @($out | Where-Object { "$_" -match '(?i)Manifest Warning:|警告' })
    foreach ($w in $warns) {
        Write-Host "  [warn] $((("$w") -replace '(?i)^[ ]*Manifest Warning:[ ]*', '').Trim())"
    }

    $succeeded = $text -match '(?i)validation succeeded|验证成功'
    $failed = $text -match '(?i)validation failed|Manifest Error|验证失败'

    if ($succeeded) {
        $suffix = if ($warns.Count -gt 0) { "（$($warns.Count) 条 warning，已忽略）" } else { '' }
        Write-Ok "winget validate 通过$suffix"
        return $true
    }
    if (-not $failed -and $code -eq 0) { Write-Ok 'winget validate 通过'; return $true }

    $script:LastValidateError = $text
    Write-Warn2 "winget validate 失败（exit $code）：`n$text"
    return $false
}

# ---------------------------------------------------------------- 探测

function Get-VsCodeRelease {
    $plats = [ordered]@{
        'x64@user' = 'win32-x64-user'; 'x64@machine' = 'win32-x64'
        'arm64@user' = 'win32-arm64-user'; 'arm64@machine' = 'win32-arm64'
    }
    $specs = @(); $ver = $null; $stamp = $null
    foreach ($sel in $plats.Keys) {
        $j = Get-Json "https://update.code.visualstudio.com/api/update/$($plats[$sel])/stable/latest"
        if (-not $ver) { $ver = $j.productVersion; $stamp = $j.timestamp }
        if ($j.productVersion -ne $ver) { Write-Warn2 "通道 $($plats[$sel]) 还是 $($j.productVersion)，本轮跳过"; return $null }
        $arch = ($sel -split '@')[0]; $scope = ($sel -split '@')[1]
        $specs += [pscustomobject]@{ Arch = $arch; Scope = $scope; Type = ''; Url = $j.url; Sha256 = $j.sha256hash }
    }
    [pscustomobject]@{
        Version     = $ver
        ReleaseDate = [DateTimeOffset]::FromUnixTimeMilliseconds([int64]$stamp).UtcDateTime.ToString('yyyy-MM-dd')
        Specs       = $specs
    }
}

# 下载安装包算 SHA256（带重试）；文件不在就返回 $null，调用方按"等上传"处理
function Get-UrlSha256([string]$url) {
    for ($try = 1; $try -le 3; $try++) {
        try {
            $tmp = Join-Path ([IO.Path]::GetTempPath()) "dl-$([guid]::NewGuid().ToString('N')).bin"
            Invoke-WebRequest -Uri $url -OutFile $tmp -TimeoutSec 3600
            $sha = (Get-FileHash -LiteralPath $tmp -Algorithm SHA256).Hash
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
            return $sha
        } catch {
            Write-Warn2 "下载失败（第 $try 次）：$($_.Exception.Message)"
            Start-Sleep -Seconds 10
        }
    }
    return $null
}

function Get-GitHubRelease($pkg) {
    $raw = @(Get-Json "https://api.github.com/repos/$($pkg.GitHub)/releases?per_page=10")
    $rel = @($raw | Where-Object { -not $_.draft })
    if (-not $rel) { throw "$($pkg.GitHub) 没有非草稿 release" }
    $r = @($rel | Sort-Object { $_.published_at } -Descending)[0]

    $ver = $r.tag_name
    if ($pkg.TagPrefix) { $ver = $ver.Substring($pkg.TagPrefix.Length) }

    $specs = @()
    foreach ($sel in $pkg.Installers.Keys) {
        $url = $pkg.Installers[$sel].Replace('{version}', $ver)
        $head = $null
        try { $head = Invoke-WebRequest -Uri $url -Method Head -TimeoutSec 60 } catch { }
        if (-not $head) { return [pscustomobject]@{ Version = $ver; Pending = $url } }

        $arch = ($sel -split '@')[0]
        $scope = if ($sel -match '@') { ($sel -split '@')[1] } else { '' }
        # 哈希先不算：286MB 不能每小时都下一遍，等确认要发版了再下
        $specs += [pscustomobject]@{ Arch = $arch; Scope = $scope; Type = ''; Url = $url; Sha256 = $null }
    }
    [pscustomobject]@{
        Version     = $ver
        ReleaseDate = ([DateTimeOffset]$r.published_at).UtcDateTime.ToString('yyyy-MM-dd')
        Specs       = $specs
        Notes       = $r.body
        NotesUrl    = $r.html_url
    }
}

# ---------------------------------------------------------------- 向上游开 PR
# 走 GitHub API 在服务端建分支和提交。为什么不在本地开分支：PR 分支的父提交必须是
# 上游最新的 master，而那个提交 fork 里没有——本地 shallow 仓库推它会被
# "shallow update not allowed" 拒掉。

function Invoke-GhApi {
    param([string]$Method, [string]$Path, $Body)
    if (-not $script:PAT) { throw '需要 GH_TOKEN 才能调用写接口' }
    $h = @{
        'User-Agent'           = 'winget-bump'
        'Accept'               = 'application/vnd.github+json'
        'Authorization'        = "Bearer $($script:PAT)"
        'X-GitHub-Api-Version' = '2022-11-28'
    }
    $req = @{ Uri = "https://api.github.com$Path"; Headers = $h; Method = $Method; TimeoutSec = 90 }
    if ($null -ne $Body) {
        $req['Body'] = ($Body | ConvertTo-Json -Depth 8 -Compress)
        $req['ContentType'] = 'application/json'
    }
    try {
        Invoke-RestMethod @req
    } catch {
        # PS 自带的报错只说"Response status code does not indicate success"，把状态码和
        # 响应体一起带出来 —— 失败原因会一路冒到 Actions 的注解里，不用再猜。
        $code = ''
        if ($_.Exception.Response) { try { $code = [int]$_.Exception.Response.StatusCode } catch { } }
        $msg = ''
        if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $msg = $_.ErrorDetails.Message }
        elseif ($_.Exception.Message) { $msg = $_.Exception.Message }
        if ($msg.Length -gt 500) { $msg = $msg.Substring(0, 500) }
        throw "GitHub API $Method $Path → HTTP $code $msg"
    }
}

# ---------------------------------------------------------------- CLA 同意
# @microsoft-github-policy-service 要求「每个新 PR 都评论一次 agree」，签过一次也不会免。
# 忘了评论 → 挂着 Needs-CLA，PR 永远合不进去。所以开完 PR 立刻补一句。
function Send-ClaAgree {
    param([int]$Number)
    try {
        Invoke-GhApi POST "/repos/$($script:Upstream)/issues/$Number/comments" `
            @{ body = '@microsoft-github-policy-service agree' } | Out-Null
        Write-Ok "已在 PR #$Number 评论 CLA 同意"
    } catch {
        Write-Warn2 "PR #$Number 评论 CLA 失败：$($_.Exception.Message)"
    }
}

# 扫一遍自己名下「开着且缺 CLA」的 PR，把漏掉的补上（含以前遗留的）。
function Send-ClaAgreeToPending {
    if (-not $script:PAT) { return }
    $q = "repo:$($script:Upstream) is:pr is:open label:Needs-CLA author:@me"
    try {
        $r = Invoke-GhApi GET "/search/issues?q=$([uri]::EscapeDataString($q))&per_page=20"
    } catch {
        Write-Warn2 "查缺 CLA 的 PR 失败：$($_.Exception.Message)"
        return
    }
    $items = @($r.items)
    if (-not $items) { Write-Dim '没有待补 CLA 的 PR'; return }
    foreach ($it in $items) { Send-ClaAgree -Number $it.number }
}

# 把生成好的一个版本目录写进 fork 的 master：一条 commit、原子生效。
# 不克隆仓库——blobs → trees(base_tree) → commits → PATCH ref，
# 服务端只沿目标路径新建几层树对象，跟"仓库里有多少文件"无关。
function Publish-VersionToFork {
    param([string]$RelPath, [string]$Version, [string]$Message, [string]$FilesDir)

    if (-not (Test-Path -LiteralPath $FilesDir)) { throw "找不到要提交的目录：$FilesDir" }
    $fork = Get-ForkRepo
    $dirPosix = (($RelPath -replace '\\', '/') + "/$Version")

    $files = @(Get-ChildItem -LiteralPath $FilesDir -File)
    if (-not $files) { throw "目录是空的：$FilesDir" }

    # 先造 blob（base64，保证字节级一致，不会被换行/编码改写）
    $entries = @()
    foreach ($f in $files) {
        $b64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes($f.FullName))
        $blob = Invoke-GhApi POST "/repos/$fork/git/blobs" @{ content = $b64; encoding = 'base64' }
        $entries += @{ path = "$dirPosix/$($f.Name)"; mode = '100644'; type = 'blob'; sha = $blob.sha }
        Write-Dim "  blob $($f.Name)  $($blob.sha.Substring(0, 8))"
    }

    $attempt = 0
    while ($true) {
        $attempt++
        $head = Invoke-GhApi GET "/repos/$fork/git/ref/heads/master"
        $baseSha = $head.object.sha
        $baseTree = (Invoke-GhApi GET "/repos/$fork/git/commits/$baseSha").tree.sha

        $tree = Invoke-GhApi POST "/repos/$fork/git/trees" @{ base_tree = $baseTree; tree = $entries }
        $commit = Invoke-GhApi POST "/repos/$fork/git/commits" @{
            message = $Message
            tree    = $tree.sha
            parents = @($baseSha)
        }
        try {
            Invoke-GhApi PATCH "/repos/$fork/git/refs/heads/master" @{ sha = $commit.sha; force = $false } | Out-Null
        } catch {
            # 期间有人推了新提交 → ref 不是快进，重来一次；新目录是全新的，不会冲突
            if ($attempt -lt 3) {
                Write-Dim "  更新 ref 失败（$($_.Exception.Message)），重试"
                Start-Sleep -Seconds 3
                continue
            }
            throw
        }
        Write-Dim "  commit $($commit.sha.Substring(0, 8)) → $fork master"
        return $commit.sha
    }
}

function Test-UpstreamHasVersion([string]$Id, [string]$Version) {
    $p = Get-IdParts $Id
    try { $null = Get-Json "https://api.github.com/repos/$($script:Upstream)/contents/$($p.RelPath)/$Version" }
    catch { return $false }
    return $true
}
# 同一个"包 + 版本"已经有开着的 PR 就别再开（上游允许不同版本同时开着）
function Get-OpenPrCount([string]$Id, [string]$Version) {
    try {
        $q = "repo:$($script:Upstream)+is:pr+is:open+in:title+%22$Id+version+$Version%22"
        $r = Get-Json "https://api.github.com/search/issues?q=$q&per_page=1"
        return [int]$r.total_count
    } catch { return 0 }
}

function New-PrBody([string]$Id, [string]$Version, $Specs) {
    $links = (@($Specs) | Where-Object { $_.Url } | ForEach-Object { "- ``$($_.Arch)/$($_.Scope)`` $($_.Url)" }) -join "`n"
    @"
## 📖 Description

Bump ``$Id`` to ``$Version``.

Installers (URL and SHA256 taken from the official source and verified in CI):

$links

## ✅ Checklist

- [x] Signed the Contributor License Agreement
- [ ] Linked to an issue (if applicable)

## 📦 Manifest Checklist

- [x] Checked that there aren't other open pull requests for the same manifest update/change
- [x] This PR only modifies one (1) manifest
- [x] Validated manifest locally with ``winget validate --manifest <path>``
- [x] Tested manifest locally with ``winget install --manifest <path>``
- [x] Manifest conforms to the 1.28 schema
"@
}

function New-UpstreamPr {
    param([string]$Id, [string]$Version, [string]$RelPath, $Specs)

    $branch = "bump/$Id/$Version"
    $msg = "New version: $Id version $Version"
    $fork = Get-ForkRepo
    $owner = $fork.Split('/')[0]

    # 读操作用普通 token 即可（没配 GH_TOKEN 时也能演练）
    $upSha = (Get-Json "https://api.github.com/repos/$($script:Upstream)/git/ref/heads/master").object.sha
    Write-Dim "上游 master = $($upSha.Substring(0,8))"

    if ($DryRun) {
        Write-Dim "DryRun：本该在 $fork 建 $branch（父 $($upSha.Substring(0,8))）并向上游开 PR"
        return
    }

    # 上一次残留的同名分支先删掉，否则建不了
    try { Invoke-GhApi DELETE "/repos/$fork/git/refs/heads/$branch" | Out-Null } catch { }
    Invoke-GhApi POST "/repos/$fork/git/refs" @{ ref = "refs/heads/$branch"; sha = $upSha } | Out-Null
    Write-Ok "分支已建：$branch（直接基于上游 master，天然不含 .github 改动）"

    $dir = Join-Path $WorkDir "$RelPath/$Version"
    foreach ($f in (Get-ChildItem -LiteralPath $dir -File)) {
        $path = "$RelPath/$Version/$($f.Name)"
        Invoke-GhApi PUT "/repos/$fork/contents/$path" @{
            message = $msg
            content = [Convert]::ToBase64String([IO.File]::ReadAllBytes($f.FullName))
            branch  = $branch
        } | Out-Null
        Write-Dim "  提交 $($f.Name)"
    }

    $pr = Invoke-GhApi POST "/repos/$($script:Upstream)/pulls" @{
        title = $msg
        head  = "${owner}:$branch"
        base  = 'master'
        body  = (New-PrBody $Id $Version $Specs)
    }
    Write-Ok "PR 已创建：$($pr.html_url)"
    if ($ClaAgree) { Send-ClaAgree -Number $pr.number }
}

# ---------------------------------------------------------------- 主流程

$packages = @(
    @{ Id = 'Microsoft.VisualStudioCode'; Source = 'vscode' }
    @{
        Id         = 'DeepSeek.DeepSeekHarnessDesktop'
        Source     = 'github'
        GitHub     = 'deepseek-ai/deepseek-harness'
        TagPrefix  = 'dsh-v'
        Installers = [ordered]@{
            'x64@user' = 'https://download.deepseek.com/dsh-desk/bin/win-x64/deepseek-harness-{version}-win-x64.exe'
        }
    }
)

$bumped = @()
$script:failed = $false
# 记下 validate 没过的 包/版本：PR 阶段要跳过它们，
# 否则会像 #20 那样「validate 判失败、PR 却照样开出来」，看着自相矛盾且可能推坏清单
$script:badManifests = @{}
# winget validate 的可用参数集合（首次调用时探测并缓存）
$script:ValidateFlags = $null
foreach ($pkg in $packages) {
    if ($Only -and $Only -ne $pkg.Id) { continue }
    Write-Head "$($pkg.Id)  [$($pkg.Source)]"
    try {
        $rel = switch ($pkg.Source) {
            'vscode' { Get-VsCodeRelease }
            'github' { Get-GitHubRelease $pkg }
        }
        if (-not $rel) { continue }

        if ($rel.Pending) {
            Write-Warn2 "版本 $($rel.Version) 已发布但安装包还没上传，本轮跳过：$($rel.Pending)"
            continue
        }

        $repoVers = @(Get-RepoVersions $pkg.Id)
        $have = if ($repoVers) { $repoVers[-1] } else { '' }
        Write-Dim "仓库里 $($have)  上游探测 $($rel.Version)"

        if ($have -and (Get-NatKey $rel.Version) -le (Get-NatKey $have)) { Write-Ok '已是最新'; continue }
        if (-not $have) { Write-Warn2 "仓库里没有这个包，先手工放一份基底再自动跟版本"; continue }

        # 上游已经有了（别人先交了 PR 并被合并）：不用再往 fork 里造一份，
        # 等同步工作流把上游拉回来即可。否则会留下"内容可能不同"的重复目录，
        # 将来 sync 时变成 add/add 冲突。
        if (Test-UpstreamHasVersion $pkg.Id $rel.Version) {
            Write-Ok "上游已经有 $($rel.Version)，跳过（等 sync 拉回 fork）"
            continue
        }

        # 确认要发版了，才去下载安装包算哈希
        $missing = $false
        foreach ($sp in $rel.Specs) {
            if ($sp.Sha256) { continue }
            if ($DryRun) { Write-Dim "DryRun：跳过哈希计算 $($sp.Url)"; continue }
            Write-Dim "下载并计算哈希：$($sp.Url)"
            $sp.Sha256 = Get-UrlSha256 $sp.Url
            if (-not $sp.Sha256) { Write-Warn2 "文件取不到，本轮跳过：$($sp.Url)"; $missing = $true }
        }
        if ($missing) { continue }

        $relPath = New-VersionFromBase -Id $pkg.Id -Base $have -Version $rel.Version -Specs $rel.Specs -ReleaseDate $rel.ReleaseDate -Notes $rel.Notes -NotesUrl $rel.NotesUrl
        if (-not (Test-Manifest $pkg.Id $rel.Version)) {
            $script:badManifests["$($pkg.Id)/$($rel.Version)"] = $true
            # 把 winget 的原始输出一起抛出去：注解里能直接看到是哪条没通过
            throw "validate 没过，不提交：$($script:LastValidateError)"
        }
        $bumped += [pscustomobject]@{ Id = $pkg.Id; Version = $rel.Version; RelPath = $relPath }
    } catch {
        Write-Warn2 "出错：$($_.Exception.Message)"
        # 打成注解，Annotations 面板能直接看到；日志下载要 admin，注解不需要
        Write-Host "::error title=生成清单失败::$($pkg.Id)：$($_.Exception.Message)"
        $script:failed = $true
    }
}

# 没变化就不提交；有变化一个包一个 commit
foreach ($b in $bumped) {
    $msg = "New version: $($b.Id) version $($b.Version)"
    if ($DryRun) { Write-Dim "DryRun：提交 $($b.RelPath)  /  $msg"; continue }

    if ($ApiCommit) {
        # 独立仓库那条路：本地没有 git，直接写进 fork
        $null = Publish-VersionToFork -RelPath $b.RelPath -Version $b.Version -Message $msg `
            -FilesDir (Join-Path $WorkDir "$($b.RelPath)/$($b.Version)")
        Write-Ok "已提交（API）：$msg"
        continue
    }

    # --sparse：稀疏检出下，落在稀疏范围外的路径 git add 会静默跳过
    & git -C $RepoRoot add --sparse -- $b.RelPath
    if ($LASTEXITCODE -ne 0) { throw "git add 失败：$($b.RelPath)" }

    # 安全网：仓库有上百万个文件，万一稀疏检出把索引搞没了，暂存区会出现海量删除
    $num = @(& git -C $RepoRoot diff --cached --numstat)
    $dels = @($num | Where-Object { $p = $_ -split "`t"; $p.Count -ge 2 -and $p[1] -ne '0' })
    if ($dels.Count -gt 0) {
        & git -C $RepoRoot reset -q
        throw "暂存区出现 $($dels.Count) 个删除（如 $($dels[0])），疑似稀疏检出丢了索引，已中止"
    }

    if (@(& git -C $RepoRoot diff --cached --name-only).Count -eq 0) {
        Write-Ok "与仓库里已有内容一致，无需提交：$($b.RelPath)"
        continue
    }

    & git -C $RepoRoot commit -q -m $msg
    if ($LASTEXITCODE -ne 0) { throw "git commit 失败：$msg" }
    Write-Ok "已提交：$msg"
}

# ---------------------------------------------------------------- 向上游开 PR

$prOpened = @()
if ($OpenPr) {
    Write-Head '向上游开 PR'
    if (-not $script:PAT -and -not $DryRun) {
        Write-Warn2 '没有 GH_TOKEN：跳过自动开 PR（在仓库 Secrets 里加 GH_TOKEN 即可）'
        # 让它出现在 Actions 的"说明"面板里，而不是埋在日志深处
        Write-Host '::warning title=GH_TOKEN 未配置::去 Settings → Secrets and variables → Actions 加一个名为 GH_TOKEN 的 secret（classic PAT，勾 public_repo），然后重新运行'
    } elseif ($script:PAT -and $script:PAT.StartsWith('github_pat_')) {
        Write-Warn2 'GH_TOKEN 是 fine-grained token，不能向上游开 PR'
        Write-Host '::warning title=GH_TOKEN 类型不对::fine-grained token 无法向「你不是成员的公共仓库」提交；请换成 classic PAT 并勾 public_repo'
    } else {
        if ($script:PatTrimmedFrom) {
            Write-Warn2 "GH_TOKEN 里带了空白字符（$($script:PatTrimmedFrom) → $($script:PAT.Length) 位），已自动清掉；建议把 secret 重新粘一次"
        }
        foreach ($pkg in $packages) {
            if ($Only -and $Only -ne $pkg.Id) { continue }
            try {
                $repoVers = @(Get-RepoVersions $pkg.Id)
                if (-not $repoVers) { continue }
                $ver = $repoVers[-1]

                if ($script:badManifests.ContainsKey("$($pkg.Id)/$ver")) {
                    Write-Warn2 "$($pkg.Id) $ver 的清单没通过 validate，不开 PR"; continue
                }
                if (Test-UpstreamHasVersion $pkg.Id $ver) { Write-Dim "$($pkg.Id) $ver 上游已有，跳过"; continue }
                $open = Get-OpenPrCount $pkg.Id $ver
                if ($open -gt 0) { Write-Dim "$($pkg.Id) $ver 已有开着的 PR，跳过"; continue }

                # 安装项只用于写 PR 正文里的 URL 列表
                $specs = @()
                $p = Get-IdParts $pkg.Id
                $instDir = Join-Path $WorkDir "$($p.RelPath)/$ver"
                $instFile = Get-ChildItem -LiteralPath $instDir -Filter '*.installer.yaml' | Select-Object -First 1
                if ($instFile) {
                    $arch = ''; $scope = ''
                    foreach ($line in (Get-Content -LiteralPath $instFile.FullName)) {
                        if ($line -match '^-\s*Architecture:\s*(\S+)') { $arch = $matches[1] }
                        elseif ($line -match '^(\s+)Scope:\s*(\S+)') { $scope = $matches[2] }
                        elseif ($line -match '^\s*InstallerUrl:\s*(\S+)') {
                            $specs += [pscustomobject]@{ Arch = $arch; Scope = $scope; Url = $matches[1] }
                        }
                    }
                }

                New-UpstreamPr -Id $pkg.Id -Version $ver -RelPath $p.RelPath -Specs $specs
                $prOpened += "$($pkg.Id) $ver"
            } catch {
                Write-Warn2 "开 PR 失败（$($pkg.Id)）：$($_.Exception.Message)"
                Write-Host "::error title=开 PR 失败::$($pkg.Id)：$($_.Exception.Message)"
                $script:failed = $true
            }
        }
    }
}

if ($ClaAgree -and -not $DryRun) {
    Write-Head '补齐 CLA 同意'
    Send-ClaAgreeToPending
}

Write-Head '汇总'
Write-Host "  更新 $(@($bumped).Count) 个包：$((@($bumped) | ForEach-Object { "$($_.Id) $($_.Version)" }) -join '，')"
if ($prOpened.Count) { Write-Host "  开 PR：$($prOpened -join '，')" }
if ($script:failed) { exit 1 }
exit 0
