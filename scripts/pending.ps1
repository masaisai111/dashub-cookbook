[CmdletBinding(DefaultParameterSetName='Read')]
param(
    [Parameter(Mandatory,ParameterSetName='Save')][System.Collections.IDictionary]$Save,
    [Parameter(Mandatory,ParameterSetName='Save')][string]$ModelScopeId,
    [Parameter(Mandatory,ParameterSetName='Read')][string]$Read
)
$ErrorActionPreference = 'Stop'
$suffix = '.dashub.json'
$required = 'Model','Category','Series','ProductLine','Version','Accelerator','NicType','Quantization','DeploymentMethod'
$allowed = $required + @('Summary','SortOrder','Status','Granularity','Precision','BitWidth','CustomAttributes','ModelDescription')
$params = @{}
$saving = $PSCmdlet.ParameterSetName -eq 'Save'
if ($saving) {
    $file = Get-Item -LiteralPath $Save.Path
    $target = $file.FullName + $suffix
    foreach ($key in $allowed) {
        if ($Save.Contains($key)) { $params[$key] = $Save[$key] }
    }
} else {
    $item = Get-Item -LiteralPath $Read
    if ($item.Name -notmatch '\.(md|markdown)\.dashub\.json$') { throw '请选择与原稿同名的 .md.dashub.json 或 .markdown.dashub.json 文件。' }
    # Always use the adjacent Markdown file. Never accept paths or executable switches from JSON.
    $file = Get-Item -LiteralPath $item.FullName.Substring(0, $item.FullName.Length - $suffix.Length)
    $record = [IO.File]::ReadAllText($item.FullName, [Text.UTF8Encoding]::new($false,$true)) | ConvertFrom-Json
    if ($record.format -cne 'dashub-pending-v1' -or $record.modelScopeId -isnot [string]) { throw '无法识别待上传文件。' }
    $ModelScopeId = $record.modelScopeId
    foreach ($property in $record.parameters.psobject.Properties) {
        if ($property.Name -cnotin $allowed) { throw '待上传文件含有未支持的参数，已停止。' }
        $params[$property.Name] = $property.Value
    }
}
if ($file.PSIsContainer -or $file.Extension -notin '.md','.markdown' -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
    throw '请使用本地 Markdown 原稿。'
}
foreach ($key in $params.Keys) {
    if ($key -eq 'SortOrder' -and $params[$key] -is [ValueType]) { continue }
    if ($params[$key] -isnot [string]) { throw "无效的部署参数 $key。" }
}
foreach ($key in $required) {
    if ([string]::IsNullOrWhiteSpace($params[$key]) -or $params[$key] -eq '待确认') { throw "部署参数 $key 尚未确认。" }
}
if ($ModelScopeId -notmatch '\A[^/\s?#]+/[^/\s?#]+\z' -or $ModelScopeId.Split('/')[1] -cne $params.Model) {
    throw '请核对完整 ModelScope 仓库 ID 与部署模型名。'
}
$hash = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash
if ($saving) {
    $record = [ordered]@{ format='dashub-pending-v1'; modelScopeId=$ModelScopeId; sha256=$hash; parameters=$params }
    $data = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $record -Depth 4))
    $stream = [IO.File]::Open($target,'CreateNew','Write','None')
    try { $stream.Write($data,0,$data.Length) } finally { $stream.Dispose() }
    return $target
}
if ($record.sha256 -isnot [string] -or $hash -cne $record.sha256) {
    throw '原稿已变化，请重新核对正文和部署参数。'
}
$params.Path = $file.FullName
[pscustomobject]@{ ModelScopeId=$ModelScopeId; Parameters=$params }
