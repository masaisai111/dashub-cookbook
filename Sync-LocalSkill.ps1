[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Message,
    [string]$Source = (Join-Path $env:USERPROFILE '.codex/skills/dashub-cookbook'),
    [switch]$Push
)
$ErrorActionPreference = 'Stop'
function Assert-NoReparsePath([string]$Path) {
    $itemPath = [IO.Path]::GetFullPath($Path)
    while ($itemPath) {
        if ((Test-Path -LiteralPath $itemPath) -and ((Get-Item -LiteralPath $itemPath -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw '同步路径包含符号链接或目录联接，已停止。'
        }
        $parent = [IO.Directory]::GetParent($itemPath)
        if (-not $parent) { break }
        $itemPath = $parent.FullName
    }
}
Assert-NoReparsePath $PSScriptRoot
Assert-NoReparsePath $Source
$repo = [IO.Path]::GetFullPath($PSScriptRoot)
$sourceRoot = (Resolve-Path -LiteralPath $Source).ProviderPath.TrimEnd('\', '/')
if ($sourceRoot -eq $repo -or $repo.StartsWith($sourceRoot + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -or
    $sourceRoot.StartsWith($repo + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
    throw '源 Skill 和 Git 工作副本必须位于互不包含的目录。'
}
if (-not (Test-Path -LiteralPath (Join-Path $repo '.git'))) { throw '请在本仓库的 Git 工作副本中运行。' }
$topLevel = & git -C $repo rev-parse --show-toplevel
if ($LASTEXITCODE -ne 0 -or [IO.Path]::GetFullPath($topLevel.Trim()) -ne $repo) { throw 'Git 工作目录不匹配。' }
$branch = & git -C $repo branch --show-current
if ($LASTEXITCODE -ne 0 -or $branch.Trim() -cne 'main') { throw '请先切换到 main 分支。' }
if ($Push) {
    $origin = & git -C $repo remote get-url origin
    if ($LASTEXITCODE -ne 0 -or $origin.Trim() -notin @('https://github.com/masaisai111/dashub-cookbook.git','https://github.com/masaisai111/dashub-cookbook','git@github.com:masaisai111/dashub-cookbook.git')) {
        throw 'origin 不是预期的 GitHub 仓库，已停止推送。'
    }
}
$dirty = & git -C $repo status --porcelain
if ($LASTEXITCODE -ne 0 -or $dirty) { throw '仓库中已有未提交修改，请先处理后再同步。' }

function Get-TokenAssignment([string]$Text) {
    $parseTokens = $null
    $parseErrors = $null
    $ast = [Management.Automation.Language.Parser]::ParseInput($Text, [ref]$parseTokens, [ref]$parseErrors)
    if ($parseErrors.Count) { throw '个人模块语法无效，已停止同步。' }
    $matches = @($ast.FindAll({
        param($node)
        $node -is [Management.Automation.Language.AssignmentStatementAst] -and
        $node.Left -is [Management.Automation.Language.VariableExpressionAst] -and
        $node.Left.VariablePath.UserPath -ieq 'script:DefaultDashubPersonalToken'
    }, $true))
    if ($matches.Count -ne 1) { throw '未能唯一识别个人令牌配置，已停止同步。' }
    $literals = @($matches[0].Right.FindAll({ param($node) $node -is [Management.Automation.Language.StringConstantExpressionAst] }, $true))
    if ($literals.Count -ne 1 -or $matches[0].Right.Extent.Text -cne $literals[0].Extent.Text) {
        throw '令牌配置格式已变化，需先检查发布脱敏规则。'
    }
    [pscustomobject]@{ Assignment=$matches[0]; Value=$literals[0].Value }
}

$personalPath = Join-Path $sourceRoot 'scripts/DashubPersonal.psm1'
$personalText = [IO.File]::ReadAllText($personalPath, [Text.UTF8Encoding]::new($false, $true))
$tokenSetting = Get-TokenAssignment $personalText
$scrubbedText = $personalText.Substring(0, $tokenSetting.Assignment.Right.Extent.StartOffset) + "''" +
    $personalText.Substring($tokenSetting.Assignment.Right.Extent.EndOffset)
if ((Get-TokenAssignment $scrubbedText).Value -cne '') { throw '未能清空发布副本的个人令牌。' }

$files = @((Get-Item -LiteralPath (Join-Path $sourceRoot 'SKILL.md')))
foreach ($folder in 'scripts','references','assets','agents') {
    $path = Join-Path $sourceRoot $folder
    if (Test-Path -LiteralPath $path -PathType Container) { $files += @(Get-ChildItem -LiteralPath $path -File -Recurse) }
}
$snapshot = @{}
$hashes = @{}
foreach ($file in $files) {
    Assert-NoReparsePath $file.FullName
    $relative = $file.FullName.Substring($sourceRoot.Length + 1).Replace('\', '/')
    if ($relative -match '(^|/)(\.git|__pycache__)(/|$)|(^|/)\.env($|\.)|\.local\.|\.credentials\.|(^|/)submit-token\.txt$|\.dashub\.json$|(^|/)DASHub-Upload\.ps1$|\.(key|pem)$') { continue }
    $hashes[$file.FullName] = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash
    $bytes = [IO.File]::ReadAllBytes($file.FullName)
    if ($relative -ceq 'scripts/DashubPersonal.psm1') { $bytes = [Text.UTF8Encoding]::new($false).GetBytes($scrubbedText) }
    if ($tokenSetting.Value) {
        foreach ($encoding in @([Text.Encoding]::UTF8, [Text.Encoding]::Unicode, [Text.Encoding]::BigEndianUnicode)) {
            if ($encoding.GetString($bytes).Contains($tokenSetting.Value)) { throw ('发布文件仍含本地令牌，已停止：' + $relative) }
        }
    }
    $snapshot[$relative] = $bytes
}
if (-not $snapshot.ContainsKey('scripts/DashubPersonal.psm1')) { throw '发布文件缺少个人模块。' }

function Get-RepositoryPath([string]$Relative) {
    $target = [IO.Path]::GetFullPath((Join-Path $repo $Relative))
    if (-not $target.StartsWith($repo + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
        throw '目标路径超出仓库。'
    }
    Assert-NoReparsePath $target
    $target
}
$tracked = @(& git -C $repo ls-files -- SKILL.md scripts references assets agents)
if ($LASTEXITCODE -ne 0) { throw '无法读取 Git 文件清单。' }
foreach ($relative in $snapshot.Keys) {
    $target = Get-RepositoryPath $relative
    [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($target)) | Out-Null
    [IO.File]::WriteAllBytes($target, $snapshot[$relative])
}
foreach ($relative in $tracked) {
    if (-not $snapshot.ContainsKey($relative)) { [IO.File]::Delete((Get-RepositoryPath $relative)) }
}
foreach ($path in $hashes.Keys) {
    if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ne $hashes[$path]) { throw '源 Skill 在同步期间变化，未提交。' }
}
$scopes = @('SKILL.md','scripts','references','assets','agents' | Where-Object { Test-Path -LiteralPath (Join-Path $repo $_) })
& git -C $repo add -- $scopes
if ($LASTEXITCODE -ne 0) { throw 'Git 暂存失败。' }
& git -C $repo diff --cached --quiet
if ($LASTEXITCODE -eq 1) {
    & git -C $repo commit -m $Message
    if ($LASTEXITCODE -ne 0) { throw 'Git 提交失败。' }
} elseif ($LASTEXITCODE -eq 0) {
    Write-Host 'Skill 内容没有变化，无需新建提交。'
} else { throw '无法检查 Git 暂存内容。' }
if ($Push) {
    & git -C $repo push origin main
    if ($LASTEXITCODE -ne 0) { throw '推送失败；本地提交已保留，请核对后重试。' }
}
