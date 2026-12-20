[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][string]$Model,
    [Parameter(Mandatory)][string]$Category,
    [Parameter(Mandatory)][string]$Series,
    [Parameter(Mandatory)][string]$ProductLine,
    [Parameter(Mandatory)][string]$Version,
    [Parameter(Mandatory)][string]$Accelerator,
    [Parameter(Mandatory)][string]$NicType,
    [string]$OperatorEmail,
    [string]$Summary,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Quantization,
    [int]$SortOrder,
    [string]$Granularity,
    [string]$Precision,
    [string]$BitWidth,
    [ValidateLength(0,64)][string]$CustomAttributes,
    [string]$ModelDescription,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$DeploymentMethod,
    [ValidateSet('draft','developing','pending_verify','verify_failed','verify_passed')]
    [string]$Status,
    [switch]$ConfirmIfbWarnings,
    # Legacy parameter retained for callers; NCCL channel settings always block submission.
    [switch]$ConfirmNcclChannels,
    [switch]$Check,
    [switch]$Send,
    [string]$ExportUploader,
    [string]$ExportPage,
    [string]$ServiceOrigin = 'http://42.228.13.241:10092',
    [ValidateNotNullOrEmpty()][string]$ReportPath,
    [ValidateNotNullOrEmpty()][string]$OptionsPath,
    [ValidateNotNull()][hashtable]$DictionaryPaths
)
$ErrorActionPreference = 'Stop'
$file = Get-Item -LiteralPath $Path
if ($file.PSIsContainer) { throw 'Provide a UTF-8 text file.' }
$body = [IO.File]::ReadAllText($file.FullName, [Text.UTF8Encoding]::new($false, $true))
if ([string]::IsNullOrWhiteSpace($body) -or $body.Contains([char]0)) {
    throw 'Provide a nonempty text file.'
}
if ($file.Extension -notin '.md', '.markdown') {
    $language = @{
        '.sh' = 'bash'; '.ps1' = 'powershell'; '.py' = 'python'
        '.yml' = 'yaml'; '.yaml' = 'yaml'; '.json' = 'json'
    }[$file.Extension.ToLowerInvariant()]
    $longest = 2
    foreach ($match in [regex]::Matches($body, '`+')) {
        $longest = [Math]::Max($longest, $match.Length)
    }
    $fence = '`' * ($longest + 1)
    $body = "$fence$language`n$body`n$fence"
}
$cookbook = [ordered]@{
    quantization = $Quantization
    accelerator = $Accelerator
    nic_type = $NicType
    deployment_method = $DeploymentMethod
    verification_status = 'pending_verify'
}
$optionalCookbookFields = @{
    Summary = 'summary'
    SortOrder = 'sort_order'
    Status = 'verification_status'
}
foreach ($parameter in $optionalCookbookFields.Keys) {
    if ($PSBoundParameters.ContainsKey($parameter)) {
        $cookbook[$optionalCookbookFields[$parameter]] = $PSBoundParameters[$parameter]
    }
}

$modelInfo = @{ name = $Model; category = $Category; series = $Series }
$optionalModelFields = @{
    Granularity = 'granularity'
    Precision = 'precision'
    BitWidth = 'bit_width'
    CustomAttributes = 'custom_attributes'
    ModelDescription = 'description'
}
foreach ($parameter in $optionalModelFields.Keys) {
    if ($PSBoundParameters.ContainsKey($parameter)) {
        $modelInfo[$optionalModelFields[$parameter]] = $PSBoundParameters[$parameter]
    }
}
$payload = [ordered]@{
    model = $modelInfo
    release = @{ product_line_name = $ProductLine; version = $Version }
    cookbook = $cookbook
}
if ($ExportUploader -and $Send) { throw 'Choose either export or upload.' }
if ($ExportPage -and ($Send -or $ExportUploader)) { throw 'Choose one output mode.' }
if ($Check -and ($Send -or $ExportUploader -or $ExportPage)) { throw 'Choose either a compliance check or an output mode.' }
$validateSubmission = $Check -or $Send -or $ExportUploader -or $ExportPage
if (-not [string]::IsNullOrWhiteSpace($OperatorEmail)) {
    $OperatorEmail = $OperatorEmail.Trim()
    $address = [System.Net.Mail.MailAddress]::new($OperatorEmail)
    if ($address.Address -ne $OperatorEmail) { throw 'Enter a DASHub login email address.' }
    $payload.operator_email = $OperatorEmail
}
$isIfb = $DeploymentMethod.Trim() -eq 'IFB'
if ($isIfb -or $DeploymentMethod.Trim() -eq 'PD') {
    $shellBlocks = [regex]::Matches($body, '(?ms)^[ \t]*(?<fence>`{3,}|~{3,})(?:bash|sh|shell|zsh)?[ \t]*\r?\n(?<code>.*?)^[ \t]*\k<fence>[ \t]*\r?$')
    $hasCacheDisabled = $false
    $hasDecodeGraphDisabled = $false
    $launchHeading = [regex]::Match($body, '(?m)^##[ \t]+启动命令[ \t]*\r?$')
    # Match whole shell words in a model server command, retaining quoted argument boundaries.
    $launchPrefix = '(?m)^[ \t]*(?:(?:exec|env|nohup|[A-Za-z_]\w*=\S+)[ \t]+)*(?:[^\s]*/)?(?:(?:sglang|vllm)[ \t]+serve|python(?:3(?:\.\d+)?)?[ \t]+-m[ \t]+(?:(?:hcu_)?sglang\.launch_server|vllm\.entrypoints\.openai\.api_server))'
    $shellArgument = '[ \t]+(?<arg>(?!#)(?:[^\s;&|\x22\x27\\]|\\[^\r\n]|\x27[^\x27]*\x27|\x22(?:\\.|[^\x22\\])*\x22)+)'
    $quoteChars = [char[]]@('"', "'")
    foreach ($shellBlock in $shellBlocks) {
        if ($launchHeading.Success -and $shellBlock.Index -lt $launchHeading.Index) { continue }
        $blockIsIfb = $isIfb
        if ($ExportPage) {
            # Local page exports may contain both IFB and PD scenarios.
            $scenarioHeading = [regex]::Matches($body.Substring(0, $shellBlock.Index), '(?m)^###[ \t]+(?<name>[^\r\n]+)\r?$') | Select-Object -Last 1
            if ($scenarioHeading -and $scenarioHeading.Groups['name'].Value -match '_(IFB|PD)_') {
                $blockIsIfb = $Matches[1] -eq 'IFB'
            }
        }
        $nodeLabel = if ($blockIsIfb) { 'IFB' } else {
            # The closest heading at level four or above identifies a PD role, even with nested Node headings.
            $roleHeading = [regex]::Matches($body.Substring(0, $shellBlock.Index), '(?m)^#{1,4}[ \t]+(?<role>[^\r\n]+)\r?$') | Select-Object -Last 1
            if ($roleHeading -and $roleHeading.Groups['role'].Value.Trim() -in 'Prefill', 'Decode') {
                "PD $($roleHeading.Groups['role'].Value.Trim()) 节点"
            } else { 'PD' }
        }
        $joinedCode = $shellBlock.Groups['code'].Value -replace '\\\r?\n', ' '
        foreach ($launch in [regex]::Matches($joinedCode, "$launchPrefix(?:$shellArgument)+")) {
            $arguments = @($launch.Groups['arg'].Captures | ForEach-Object { $_.Value.Trim($quoteChars) })
            $isDecodeNode = $blockIsIfb -or $nodeLabel -eq 'PD Decode 节点'
            if (-not $blockIsIfb) {
                $modeIndex = [array]::IndexOf($arguments, '--disaggregation-mode')
                if (($arguments -ccontains '--disaggregation-mode=decode') -or
                    ($modeIndex -ge 0 -and $modeIndex + 1 -lt $arguments.Count -and $arguments[$modeIndex + 1] -ceq 'decode')) {
                    $isDecodeNode = $true
                }
            }
            for ($index = 0; $index -lt $arguments.Count; $index++) {
                $argument = $arguments[$index]
                if ($blockIsIfb -and $argument -cin '--disable-radix-cache', '--no-enable-prefix-caching') {
                    $hasCacheDisabled = $true
                    Write-Warning "$nodeLabel 的 Prefix/Radix Cache 已关闭：$argument。"
                }
                if ($argument -cin '--enforce-eager', '--disable-cuda-graph', '--disable-decode-cuda-graph') {
                    $parameter = $argument
                    $setting = $argument
                } elseif ($argument -cmatch '^(?<parameter>--cuda-graph-backend(?:-prefill|-decode)?)(?:=(?<value>.*))?$') {
                    $parameter = $Matches['parameter']
                    $value = $Matches['value']
                    if ($null -eq $value -and $index + 1 -lt $arguments.Count) { $value = $arguments[$index + 1] }
                    if ($null -eq $value -or $value.Trim($quoteChars) -cne 'disabled') { continue }
                    $setting = "$parameter disabled"
                } else { continue }
                if ($parameter -cin '--disable-decode-cuda-graph', '--cuda-graph-backend-decode' -or
                    ($isDecodeNode -and $parameter -cin '--enforce-eager', '--disable-cuda-graph', '--cuda-graph-backend')) {
                    if ($blockIsIfb) {
                        $hasDecodeGraphDisabled = $true
                        Write-Warning "$nodeLabel 的 Decode CUDA Graph 已关闭：$setting。"
                    }
                } else {
                    Write-Warning "$nodeLabel Prefill CUDA Graph 已关闭或部分关闭：$setting。请核对实测命令是否确实带有该参数。"
                }
            }
        }
    }
    if ($validateSubmission -and $hasCacheDisabled) {
        throw '上传已拦截。请提供开启 Prefix/Radix Cache 后重新实测的启动命令。'
    }
    if ($validateSubmission -and $hasDecodeGraphDisabled) {
        throw '上传已拦截。请提供开启 Decode CUDA Graph 后重新实测的启动命令。'
    }
}
if ($validateSubmission -and $body -match '(?i)DCU') {
    throw 'Upload blocked: Cookbook content contains DCU.'
}
if ($validateSubmission) {
    $table = [regex]::Match($body, '(?m)^##[ \t]+部署配置[ \t]*\r?\n(?:[ \t]*\r?\n)*(?<table>(?:^[ \t]*\|[^\r\n]+(?:\r?\n|$))+)')
    $rows = $table.Groups['table'].Value.Trim() -split '\r?\n'
    if ($rows.Count -lt 3 -or $rows[0] -notmatch '^\s*\|\s*部署方式\s*\|\s*量化方式\s*\|' -or
        $rows[1] -notmatch '^\s*\|\s*:?-+:?\s*\|\s*:?-+:?\s*\|') {
        throw 'The Markdown must include a deployment configuration table with a quantization column and at least one row.'
    }
    for ($index = 2; $index -lt $rows.Count; $index++) {
        $columns = $rows[$index].Split('|')
        if ($columns.Count -lt 4 -or $columns[2].Trim() -cne $Quantization) {
            throw "Quantization in deployment row $($index - 1) must match -Quantization exactly."
        }
        if (($Check -or $Send -or $ExportUploader) -and $columns[1].Trim() -cne $DeploymentMethod) {
            throw "Deployment method in row $($index - 1) must match -DeploymentMethod exactly."
        }
    }
}

. (Join-Path $PSScriptRoot 'Compliance.ps1')
Test-DashubExtraCompliance -Body $body -Model $Model -ProductLine $ProductLine `
    -DeploymentMethod $DeploymentMethod -Quantization $Quantization -Strict:$validateSubmission `
    -LocalPageExport:([bool]$ExportPage)

if ($Check) {
    [ordered]@{
        compliant = $true
        file = $file.FullName
        deployment_method = $DeploymentMethod
    } | ConvertTo-Json
    return
}

$portableScript = Join-Path $PSScriptRoot 'Portable.ps1'
. $portableScript
if ($ExportUploader) {
    function Get-DashubPersonalUri([string]$EndpointPath) {
        Resolve-DashubEndpoint $ServiceOrigin $EndpointPath
    }
} else {
    Import-Module (Join-Path $PSScriptRoot 'DashubPersonal.psm1') -Force -ErrorAction Stop
}
$reportUrl = if ($ReportPath) { (Get-DashubPersonalUri -EndpointPath $ReportPath).AbsoluteUri }
if ($Send -and $PSBoundParameters.ContainsKey('ServiceOrigin')) {
    throw '本机上报只使用个人配置中的服务地址。-ServiceOrigin 仅用于导出独立上传文件。'
}
if ($ExportUploader -or ($Send -and ($ReportPath -or $OptionsPath -or $PSBoundParameters.ContainsKey('DictionaryPaths')))) {
    if (-not $ReportPath -or ([bool]$OptionsPath -eq $PSBoundParameters.ContainsKey('DictionaryPaths'))) {
        throw 'Supply the advertised POST -ReportPath and either GET -OptionsPath or per-category GET -DictionaryPaths.'
    }
    $dictionaries = Get-DashubDictionaryMap
    $optionsUrl = $null
    $dictionaryUrls = @{}
    if ($OptionsPath) {
        $optionsUrl = (Get-DashubPersonalUri -EndpointPath $OptionsPath).AbsoluteUri
    } else {
        if ($DictionaryPaths.Count -ne $dictionaries.Count) {
            throw "DictionaryPaths must contain exactly: $($dictionaries.Keys -join ', ')."
        }
        $dictionaryUrls = @{}
        foreach ($field in $dictionaries.Keys) {
            $endpoint = $DictionaryPaths[$field]
            if ($endpoint -isnot [string] -or [string]::IsNullOrWhiteSpace($endpoint)) {
                throw "Missing or invalid dictionary GET path for ${field}."
            }
            $dictionaryUrls[$field] = (Get-DashubPersonalUri -EndpointPath $endpoint).AbsoluteUri
        }
    }
}
if ($ExportPage) {
    if ([IO.Path]::GetExtension($ExportPage) -ine '.html') { throw 'Choose an .html filename.' }
    $fields = [ordered]@{
        '名称' = "${Accelerator}_${NicType}_${DeploymentMethod}"
        '模型' = $Model
        '分类' = $Category
        '系列' = $Series
        '框架' = $ProductLine
        '版本' = $Version
        '加速卡' = $Accelerator
        '网卡' = $NicType
        '部署方式' = $DeploymentMethod
        '量化方式' = $Quantization
    }
    if ($Summary) { $fields['摘要'] = $Summary }
    $rows = foreach ($field in $fields.GetEnumerator()) {
        $value = [Net.WebUtility]::HtmlEncode($field.Value)
        "<div><label>$($field.Key)<input readonly value='$value'></label><button>复制</button></div>"
    }
    $markdown = [Net.WebUtility]::HtmlEncode($body)
    $html = @"
<!doctype html><html lang="zh-CN"><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'">
<title>DASHub Cookbook 离线草稿</title>
<style>
body{max-width:820px;margin:4vh auto;padding:0 18px;color:#183144;font:16px system-ui}
div,label{display:flex;align-items:center;gap:12px;margin:5px 0}label{flex:1;min-width:0}
input,textarea{font:inherit;background:#f2f6fa;border:1px solid #d5dfe7;border-radius:6px;padding:8px}
input{flex:1;min-width:0}textarea{width:100%;box-sizing:border-box;height:42vh;font:14px/1.6 monospace}
button{background:#135c64;color:white;border:0;border-radius:6px;padding:10px 16px;cursor:pointer}
</style><h1>DASHub Cookbook</h1><p>离线草稿 · 尚未提交。请在发布前核对部署选项。</p>
$($rows -join "`n")
<div><h2>Markdown 正文</h2><button>复制全文</button></div><textarea readonly>$markdown</textarea>
<script>
for (const button of document.querySelectorAll('button')) {
  const label = button.textContent;
  button.onclick = async () => {
    const field = button.parentElement.querySelector('input') || document.querySelector('textarea');
    field.select();
    try {
      await navigator.clipboard.writeText(field.value);
      button.textContent = '已复制';
    } catch {
      button.textContent = '请按 Ctrl+C';
    }
    setTimeout(() => button.textContent = label, 2000);
  };
}
</script></html>
"@
    $target = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ExportPage)
    $stream = [IO.File]::Open($target, 'CreateNew', 'Write', 'None')
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($html)
        $stream.Write($bytes, 0, $bytes.Length)
    } finally { $stream.Dispose() }
    return $target
}

if (-not $validateSubmission) {
    [ordered]@{
        method = 'POST'
        url = $reportUrl
        expected_name = '{0}_{1}_{2}' -f $Accelerator, $NicType, $DeploymentMethod
        file = $file.FullName
        body_markdown_chars = $body.Length
        metadata = $payload
    } | ConvertTo-Json -Depth 6
    return
}

$cookbook.body_markdown = $body
if ($ExportUploader) {
    if ([IO.Path]::GetExtension($ExportUploader) -ine '.ps1') { throw 'Choose a .ps1 filename.' }
    # The recipient supplies their own identity if required by the service.
    $payload.Remove('operator_email')
    $job = [ordered]@{
        origin = $ServiceOrigin
        report = $ReportPath
        options = $OptionsPath
        dictionaries = $DictionaryPaths
        needsEmail = [bool]$OperatorEmail
        payload = $payload
    }
    $content = Get-Content -LiteralPath $portableScript -Raw -Encoding UTF8
    $data = ConvertTo-Json -InputObject $job -Depth 12 -Compress
    if ($data -match '[\r\n\u0085\u2028\u2029]') { throw 'Invalid line break in job JSON.' }
    $script = "#Requires -Version 5.1`r`nparam([switch]`$Preview)`r`n" + $content +
        "`r`n`$job = @'`r`n" + $data + "`r`n'@ | ConvertFrom-Json`r`nInvoke-DashubJob `$job -Preview:`$Preview`r`n"
    $target = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ExportUploader)
    $stream = [IO.File]::Open($target, 'CreateNew', 'Write', 'None')
    try {
        $writer = [IO.StreamWriter]::new($stream, [Text.UTF8Encoding]::new($true))
        try { $writer.Write($script) } finally { $writer.Dispose() }
    } finally { $stream.Dispose() }
    return $target
}
$service = (Get-DashubPersonalOrigin).OriginalString
Test-DashubConnection $service
Write-DashubTransportWarning $service
$headers = Get-DashubPersonalHeaders
try {
    $capabilities = Get-DashubCapabilities $service $headers
    Invoke-DashubUpload $capabilities $service $payload $headers $ReportPath $OptionsPath $DictionaryPaths
} finally { $headers.Clear() }
