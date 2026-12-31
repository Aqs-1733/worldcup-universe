# 文件作用：Windows 下载并校验服务器的加密备份（由 fetch-backup.bat 调用）。
# 作者：蒋林瀞_2413507
<#
WorldCup Universe - 下载并解密生产环境的异地备份（由 fetch-backup.bat 调用）。

  fetch-backup.bat                                   取最新一份
  fetch-backup.bat -Snapshot 20261118-042355         取指定的一份
  fetch-backup.bat -Repo OWNER/worldcup-universe-backups -SecretKey D:\keys\backup-secret.key

需要：Git for Windows（用你自己的 GitHub 账号访问私有备份仓库）、备份私钥、运行过一次 deploy-local.bat（用于找到 PHP）。
结果放在项目的 backups\<时间>\ 目录：db-*.sql.gz（数据库）、files-*.tar.gz（上传文件、课程作业、.env）、summary.json。
backups\ 含有生产数据和密钥，已被 .gitignore 排除，请勿提交、勿外传。下一步：restore-local.bat 验证或恢复。
#>
[CmdletBinding()]
param(
  [string]$Repo = '',
  [string]$Snapshot = '',
  [string]$SecretKey = '',
  [string]$OutDir = ''
)
$ErrorActionPreference = 'Stop'
$Root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$Home2 = Join-Path $env:USERPROFILE '.worldcup-universe'
function Fail([string]$m, [string]$hint = '') { Write-Host ''; Write-Host "[失败] $m" -ForegroundColor Red; if ($hint) { Write-Host $hint -ForegroundColor Yellow }; exit 1 }
function Ok([string]$m) { Write-Host "    [OK] $m" -ForegroundColor Green }

$cfgFile = Join-Path $Home2 'offsite.json'
$cfg = if (Test-Path -LiteralPath $cfgFile) { Get-Content -LiteralPath $cfgFile -Raw -Encoding UTF8 | ConvertFrom-Json } else { $null }
if (-not $Repo -and $cfg) { $Repo = $cfg.repo }
if (-not $Repo) { Fail '不知道备份仓库是哪个。' "请运行：fetch-backup.bat -Repo OWNER/worldcup-universe-backups（或在 $cfgFile 中写 {""repo"":""OWNER/NAME""}）" }
if (-not $SecretKey) { $SecretKey = Join-Path $Home2 'backup-secret.key' }
if (-not (Test-Path -LiteralPath $SecretKey)) { Fail "找不到备份私钥：$SecretKey" '私钥由团队保管（生成时只保存在负责人的电脑上）。没有私钥就无法解密备份。' }
if (-not $OutDir) { $OutDir = Join-Path $Root 'backups' }
$git = Get-Command git -ErrorAction SilentlyContinue
if (-not $git) { Fail '没有找到 git。' '请安装 Git for Windows：https://git-scm.com/download/win' }
$phpRec = Join-Path $Root 'storage\runtime\local-php.json'
if (-not (Test-Path -LiteralPath $phpRec)) { Fail '还不知道使用哪个 PHP。' '请先运行一次 deploy-local.bat（它会检查并记录 PHP），再运行本脚本。' }
$php = Get-Content -LiteralPath $phpRec -Raw -Encoding UTF8 | ConvertFrom-Json
$PhpExe = $php.exe; $PhpArgs = [string[]]@($php.args)
$hasSodium = (& $PhpExe @PhpArgs -r "echo extension_loaded('sodium') ? 'yes' : 'no';")
if ($hasSodium -ne 'yes') { Fail "PHP（$PhpExe）没有 sodium 扩展，无法解密。" '请在 php.ini 中启用 extension=sodium（XAMPP / 官方 PHP 都自带 php_sodium.dll）。' }

Write-Host "==> 同步私有备份仓库 $Repo"
# Partial clone: only the newest listing is fetched, and further down only the files of the requested snapshot (the
# repository's history is many GB). A full clone made by older versions in 'backup-repo' is not used any more.
$clone = Join-Path $Home2 'backup-cache'
$script:GitNet = [string[]]@()   # extra options (proxy) of the connection that worked
New-Item -ItemType Directory -Force -Path $Home2 | Out-Null
# Uses your own git settings first; if a configured proxy is not running, retries once without it for this command only.
function Git-Sync([string[]]$noProxy) {
  if (-not (Test-Path -LiteralPath (Join-Path $clone '.git'))) { & git @noProxy clone -q --depth 1 --filter=blob:none --no-checkout "https://github.com/$Repo.git" $clone | Out-Null }
  else { & git @noProxy -C $clone fetch -q --depth 1 origin | Out-Null }
  if ($LASTEXITCODE -eq 0) { $script:GitNet = $noProxy }
  return $LASTEXITCODE
}
if ((Git-Sync @()) -ne 0) {
  # Fallbacks, for this command only (your git config is never changed): WCU_GIT_PROXY, local proxy ports that are
  # actually listening (7900 / 7897, the usual Clash ports on this team's machines), then a direct connection.
  $tries = New-Object System.Collections.Generic.List[string]
  if ($env:WCU_GIT_PROXY) { $tries.Add($env:WCU_GIT_PROXY) }
  foreach ($port in 7900, 7897) {
    $c = New-Object Net.Sockets.TcpClient; try { $c.Connect('127.0.0.1', $port); if ($c.Connected) { $tries.Add("http://127.0.0.1:$port") } } catch { } finally { $c.Close() }
  }
  $tries.Add('')
  $rc = 1
  foreach ($px in ($tries | Select-Object -Unique)) {
    Write-Host ("    连接失败，改用{0}重试（不修改 git 配置）……" -f $(if ($px) { "代理 $px " } else { '直连' })) -ForegroundColor Yellow
    if ((Test-Path -LiteralPath $clone) -and -not (Test-Path -LiteralPath (Join-Path $clone '.git\HEAD'))) { Remove-Item -LiteralPath $clone -Recurse -Force }
    $rc = Git-Sync @('-c', "http.proxy=$px", '-c', "https.proxy=$px")
    if ($rc -eq 0) { break }
  }
  if ($rc -ne 0) { Fail '无法从 GitHub 同步备份仓库。' '请检查网络/代理（可设置环境变量 WCU_GIT_PROXY=http://127.0.0.1:端口），并确认已用有权限的 GitHub 账号登录（例如 gh auth login），且仓库名正确。' }
}
function List-Sets([string]$folder) {   # names of the entries in snapshots/ or files/, oldest first
  return @(& git -C $clone ls-tree --name-only origin/HEAD "$folder/" | ForEach-Object { ($_ -split '/')[-1] } | Where-Object { $_ -match '^\d{8}-\d{6}$' } | Sort-Object)
}
function Get-FromRepo([string]$path) {   # downloads just this path of the newest commit
  $net = $script:GitNet
  # Download first, check out afterwards: Git for Windows 2.53 cannot read objects fetched during the same checkout.
  $missing = @{}; & git -C $clone rev-list --objects --missing=print origin/HEAD | Where-Object { $_.StartsWith('?') } | ForEach-Object { $missing[$_.Substring(1)] = 1 }
  $want = @(& git -C $clone ls-tree -r origin/HEAD "$path/" | ForEach-Object { ($_ -split '\s+')[2] } | Where-Object { $missing.ContainsKey($_) })
  if ($want.Count) { & git @net -C $clone -c fetch.negotiationAlgorithm=noop fetch -q --no-tags --filter=blob:none origin @want }
  & git @net -C $clone checkout -q origin/HEAD -- $path
  if ($LASTEXITCODE -ne 0) { Fail "无法从备份仓库下载 $path。" '请检查网络后重试。' }
}
$snaps = @(List-Sets 'snapshots')
if (-not $Snapshot) { $Snapshot = $snaps | Select-Object -Last 1 }
if (-not $Snapshot -or $snaps -notcontains $Snapshot) {
  $list = ($snaps | Sort-Object -Descending | Select-Object -First 14) -join ', '
  Fail "仓库中没有快照 '$Snapshot'。" "可用的快照：$list"
}
Get-FromRepo "snapshots/$Snapshot"
$snapDir = Join-Path $clone "snapshots\$Snapshot"
$summary = Get-Content -LiteralPath (Join-Path $snapDir 'summary.json') -Raw -Encoding UTF8 | ConvertFrom-Json
Ok "快照 $Snapshot（$($summary.created)，应用版本 $($summary.app_commit)，$($summary.parts.Count) 个分卷）"

# Snapshots hold the database only; the uploaded files are in the files set they name. Older ones contain everything.
$bundles = @(@{ name = '数据库'; dir = $snapDir; summary = $summary })
if ($summary.files_set) {
  Write-Host "==> 下载对应的文件包 $($summary.files_set)（约 390 MB，已下载过的不会重复下载）"
  if (@(List-Sets 'files') -notcontains $summary.files_set) { Fail "仓库中缺少文件包 $($summary.files_set)。" }
  Get-FromRepo "files/$($summary.files_set)"
  $filesDir = Join-Path $clone "files\$($summary.files_set)"
  $bundles += @{ name = '文件'; dir = $filesDir; summary = (Get-Content -LiteralPath (Join-Path $filesDir 'summary.json') -Raw -Encoding UTF8 | ConvertFrom-Json) }
}

Write-Host '==> 解密（同时校验每一块数据都未被修改）'
$dest = Join-Path $OutDir $Snapshot
New-Item -ItemType Directory -Force -Path $dest | Out-Null
$tar = Join-Path $dest 'snapshot.tar'
foreach ($bundle in $bundles) {
  $parts = @($bundle.summary.parts | ForEach-Object { Join-Path $bundle.dir $_ })
  & $PhpExe @PhpArgs (Join-Path $Root 'scripts\backup-crypt.php') decrypt $SecretKey $tar @parts
  if ($LASTEXITCODE -ne 0) { Fail '解密失败（见上方原因）。' }
  $fs = [IO.File]::OpenRead($tar); try { $sha = ([BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($fs))).Replace('-', '').ToLowerInvariant() } finally { $fs.Dispose() }
  if ($sha -ne $bundle.summary.plain_sha256) { Remove-Item -LiteralPath $tar; Fail '解密结果的 SHA-256 与 summary.json 不一致。' }
  Ok "$($bundle.name)解密完成，SHA-256 一致（$([math]::Round((Get-Item -LiteralPath $tar).Length / 1MB, 1)) MB）"
  & "$env:SystemRoot\System32\tar.exe" -xf $tar -C $dest
  if ($LASTEXITCODE -ne 0) { Fail 'tar 解包失败。' }
  Remove-Item -LiteralPath $tar
}
Copy-Item -LiteralPath (Join-Path $snapDir 'summary.json') -Destination $dest -Force
Ok "已解包到 $dest"
Get-ChildItem -LiteralPath $dest | ForEach-Object { Write-Host ("      {0,-36} {1,10:N0} KB" -f $_.Name, ($_.Length / 1KB)) }
Write-Host ''
Write-Host '下一步：' -ForegroundColor Cyan
Write-Host "  验证这份备份能否恢复（导入独立的数据库，不影响本地网站）：restore-local.bat -Snapshot $Snapshot"
Write-Host "  用它替换本地网站的数据（会先备份本地现有数据）：      restore-local.bat -Snapshot $Snapshot -IntoLocalSite"
Write-Host '注意：该目录包含生产数据库、用户信息和 .env 密钥，请妥善保管，用完可删除。' -ForegroundColor Yellow
exit 0
