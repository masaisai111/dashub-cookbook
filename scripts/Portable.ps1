function Get-DashubDictionaryMap {
    [ordered]@{
        accelerator = 'accelerators'
        nic_type = 'nics'
        quantization = 'quantization_methods'
        deployment_method = 'deployment_methods'
    }
}

function Resolve-DashubEndpoint([string]$Origin, [string]$Path) {
    $base = [uri]$Origin
    # Only this exact, explicitly configured DASHub origin supports plaintext.
    $teamHttp = $Origin -cmatch '\Ahttp://42\.228\.13\.241:10092/?\z'
    if (-not $base.IsAbsoluteUri -or ($base.Scheme -ne 'https' -and -not $teamHttp) -or $base.UserInfo -or
        $base.AbsolutePath -ne '/' -or $base.Query -or $base.Fragment) {
        throw '仅允许 HTTPS 或团队指定的 http://42.228.13.241:10092。'
    }
    if ($Path -notmatch '\A/[a-zA-Z0-9_./~-]+\z' -or $Path.Contains('//') -or $Path -match '/\.{1,2}(/|$)') {
        throw 'Invalid DASHub API path.'
    }
    [uri]::new($base, $Path)
}

function Write-DashubTransportWarning([uri]$Uri) {
    if ($Uri.Scheme -eq 'http') {
        Write-Warning 'DASHub 当前使用 HTTP，个人令牌和提交内容将以明文传输。'
    }
}

function Get-DashubFailureMessage($Failure, [string]$Operation) {
    # Keep server-provided text and credentials out of diagnostics.
    $status = [int]$Failure.Exception.Response.StatusCode
    switch ($status) {
        401 { return 'DASHub 401：此环境未接受个人令牌。请在本机核对令牌是否有效、已撤销或属于其他环境。' }
        403 { return 'DASHub 403：当前账号无权执行此操作，请核对账号权限。' }
        404 { return "DASHub 404：$Operation 目标不存在，请核对接口路径和记录范围。" }
        409 { return "DASHub 409：$Operation 冲突，请查询现有记录后核对。" }
        422 { return "DASHub 422：$Operation 参数未通过校验，请核对字段及登录邮箱要求。" }
        0 { return "DASHub $Operation 连接失败，请核对服务协议、网络和证书。" }
        default { return "DASHub $Operation 失败（HTTP $status）。" }
    }
}

function Get-DashubCapabilities($Service, $Headers) {
    $discovery = Resolve-DashubEndpoint $Service '/api/v1/integrations/internal/capabilities'
    try {
        $caps = Invoke-RestMethod -Uri $discovery.AbsoluteUri -Method Get -Headers $Headers -MaximumRedirection 0 -TimeoutSec 15 -ErrorAction Stop
    } catch { throw (Get-DashubFailureMessage $_ '读取能力清单') }
    if (-not $caps.endpoints -and $caps.version -cne 'v2') { throw '无法识别 DASHub 能力清单，已停止。' }
    return $caps
}

function Get-DashubV2Endpoint($Capabilities, $Method, $Path, [switch]$Dictionary) {
    # V2 paths are relative to the advertised API prefix, never a new origin.
    if ($Capabilities.version -cne 'v2' -or $Capabilities.conventions.base_url -cne '/api/v1') {
        throw '无法确认 DASHub V2 的 API 前缀，请核对能力清单。'
    }
    $entries = $Capabilities.supporting
    if (-not $Dictionary) {
        $entries = ($Capabilities.resources | Where-Object { $_.entity -ceq 'cookbook' }).endpoints
    }
    $matchesFound = @($entries | Where-Object { $_.method -ceq $Method -and $_.path -ceq $Path })
    if ($matchesFound.Count -ne 1) { throw "当前账号未公布唯一的 $Method $Path 接口。" }
    $entry = $matchesFound[0]
    $permissions = $Capabilities.permissions
    if (($null -ne $entry.allowed -and $entry.allowed -ne $true) -or
        ($null -ne $entry.enabled -and $entry.enabled -ne $true) -or
        ($entry.permission -and $entry.permission -cnotin $permissions) -or
        ($entry.permissions_any -and -not ($entry.permissions_any | Where-Object { $_ -cin $permissions })) -or
        (-not $entry.permission -and -not $entry.permissions_any)) {
        throw "DASHub 权限不足，无法使用 $Method $Path。"
    }
    return $entry
}

function Get-DashubV2DictionaryPaths($Capabilities) {
    $paths = @{}
    foreach ($item in (Get-DashubDictionaryMap).GetEnumerator()) {
        $relative = '/' + $item.Value.Replace('_','-')
        $entry = Get-DashubV2Endpoint $Capabilities 'GET' $relative -Dictionary
        $paths[$item.Key] = $Capabilities.conventions.base_url + $entry.path
    }
    return $paths
}

function Get-DashubV2QueryPath($Capabilities) {
    $entry = Get-DashubV2Endpoint $Capabilities 'GET' '/integrations/internal/cookbooks/query'
    foreach ($key in 'model_name','product_line_name','version','cookbook_name','accelerator','nic_type','deployment_method','quantization') {
        if ($key -cnotin $entry.params) { throw "DASHub 查询接口缺少字段 $key。" }
    }
    if (-not $entry.response.fields.items) { throw 'DASHub 查询接口未声明 items。' }
    return $Capabilities.conventions.base_url + $entry.path
}

function Get-DashubV2ReportEndpoint($Capabilities) {
    $entry = Get-DashubV2Endpoint $Capabilities 'POST' '/integrations/internal/cookbooks/report'
    $schema = $entry.request_body
    if ($schema.content_type -cne 'application/json' -or 'body_markdown' -cnotin $schema.cookbook.optional -or
        -not $entry.response.fields.cookbook.id -or -not $entry.response.fields.cookbook.action) {
        throw 'DASHub 上报契约不匹配，请核对请求正文和返回字段。'
    }
    foreach ($key in @($entry.required) + @($schema.required)) {
        if ($key -cnotin 'operator_email','model','release','cookbook') { throw '上报接口存在未支持的必填项。' }
    }
    return $entry
}

function Get-DashubV2UploadRoutes($Capabilities, $Service, $Payload) {
    $entry = Get-DashubV2ReportEndpoint $Capabilities
    $schema = $entry.request_body
    $needsEmail = 'operator_email' -cin $schema.required -or 'operator_email' -cin $entry.required
    if ($needsEmail -ne [bool]$Payload.operator_email) { throw '请按当前接口的 operator_email 要求核对登录邮箱。' }
    foreach ($section in 'model','release','cookbook') {
        if ($section -cnotin $schema.required -or -not $schema.$section.required) { throw "未确认 $section 的必填字段。" }
        foreach ($key in $schema.$section.required) {
            if ([string]::IsNullOrWhiteSpace($Payload.$section.$key)) { throw "缺少 $section 的必填字段 $key。" }
        }
        $keys = if ($Payload.$section -is [Collections.IDictionary]) { $Payload.$section.Keys } else { $Payload.$section.psobject.Properties.Name }
        foreach ($key in $keys) {
            if ($key -cnotin $schema.$section.required -and $key -cnotin $schema.$section.optional) {
                throw "上报接口不支持 $section 字段 $key。"
            }
        }
    }
    $paths = Get-DashubV2DictionaryPaths $Capabilities
    $urls = @{}
    foreach ($key in $paths.Keys) { $urls[$key] = (Resolve-DashubEndpoint $Service $paths[$key]).AbsoluteUri }
    $report = $Capabilities.conventions.base_url + $entry.path
    $query = Get-DashubV2QueryPath $Capabilities
    return @{
        reportUrl = (Resolve-DashubEndpoint $Service $report).AbsoluteUri
        queryUrl = (Resolve-DashubEndpoint $Service $query).AbsoluteUri
        dictionaryUrls = $urls
    }
}

function Invoke-DashubUpload($Capabilities, $Service, $Payload, $Headers, $ReportPath, $OptionsPath, $DictionaryPaths) {
    if ($Capabilities.version -ceq 'v2') {
        $routes = Get-DashubV2UploadRoutes $Capabilities $Service $Payload
        if ($OptionsPath -or ($ReportPath -and $ReportPath -cne ([uri]$routes.reportUrl).AbsolutePath)) {
            throw '原上传路径与当前 V2 能力清单不一致，请重新核对。'
        }
        if ($DictionaryPaths) {
            foreach ($key in $routes.dictionaryUrls.Keys) {
                if ($DictionaryPaths.$key -cne ([uri]$routes.dictionaryUrls[$key]).AbsolutePath) {
                    throw '字典路径与当前 V2 能力清单不一致，请重新核对。'
                }
            }
        }
        Submit-DashubPayload -payload $Payload -headers $Headers @routes
        return
    }
    if (-not $ReportPath) { throw '旧版能力清单需明确提供已核对的上报及字典路径。' }
    Assert-DashubAccess $Capabilities 'POST' $ReportPath
    $reportUrl = (Resolve-DashubEndpoint $Service $ReportPath).AbsoluteUri
    $optionsUrl = $null
    $urls = @{}
    if ($OptionsPath) {
        Assert-DashubAccess $Capabilities 'GET' $OptionsPath
        $optionsUrl = (Resolve-DashubEndpoint $Service $OptionsPath).AbsoluteUri
    } else {
        foreach ($key in (Get-DashubDictionaryMap).Keys) {
            Assert-DashubAccess $Capabilities 'GET' $DictionaryPaths.$key
            $urls[$key] = (Resolve-DashubEndpoint $Service $DictionaryPaths.$key).AbsoluteUri
        }
    }
    Submit-DashubPayload $Payload $Headers $reportUrl $optionsUrl $urls
}

function Assert-DashubAccess($Capabilities, $Method, $Path) {
    foreach ($endpoint in $Capabilities.endpoints) {
        if ($endpoint.path -ceq $Path -and $endpoint.method -eq $Method -and
            ($null -eq $endpoint.allowed -or $endpoint.allowed -eq $true) -and
            ($null -eq $endpoint.enabled -or $endpoint.enabled -eq $true)) { return }
    }
    throw "DASHub 未确认当前账号可调用 $Method $Path，请核对接口清单。"
}

function Invoke-DashubJob($Job, [switch]$Preview) {
    $ErrorActionPreference = 'Stop'
    $service = $Job.origin
    $discovery = Resolve-DashubEndpoint $service '/api/v1/integrations/internal/capabilities'
    $report = Resolve-DashubEndpoint $service $Job.report
    $options = $null
    $paths = @{}
    if ($Job.options) {
        $options = Resolve-DashubEndpoint $service $Job.options
    } else {
        foreach ($field in (Get-DashubDictionaryMap).Keys) {
            $paths[$field] = (Resolve-DashubEndpoint $service $Job.dictionaries.$field).AbsoluteUri
        }
    }
    if ($Preview) { return ($Job | ConvertTo-Json -Depth 12) }
    $payload = $Job.payload
    Write-Host "DASHub $service  $($payload.model.name)  $($payload.release.product_line_name) $($payload.release.version)"
    Test-DashubConnection $service
    Write-DashubTransportWarning $discovery
    $secret = Read-Host '输入自己的 DASHub 个人令牌，回车后上传' -AsSecureString
    try {
        if (-not $secret.Length) { throw '令牌为空，上传已取消。' }
        $token = [Net.NetworkCredential]::new('', $secret).Password.Trim()
        if (-not $token -or $token -match '\s') { throw '请核对令牌格式。' }
        $headers = @{ Authorization = "Bearer $token" }
        $capabilities = Get-DashubCapabilities $service $headers
        if ($Job.needsEmail) {
            $email = (Read-Host '此接口要求填写本人的 DASHub 登录邮箱').Trim()
            if (([Net.Mail.MailAddress]$email).Address -ne $email) { throw '邮箱格式错误。' }
            $payload | Add-Member -NotePropertyName operator_email -NotePropertyValue $email
        }
        Invoke-DashubUpload $capabilities $service $payload $headers $Job.report $Job.options $Job.dictionaries
    } finally {
        if ($headers) { $headers.Clear() }
        $token = $null
        if ($secret) { $secret.Dispose() }
    }
}

function Get-DashubTarget($Payload, $Headers, $QueryUrl, [switch]$ReadBack) {
    $filters = [ordered]@{
        model_name = $Payload.model.name
        product_line_name = $Payload.release.product_line_name
        version = $Payload.release.version
    }
    # Check all quantizations sharing the display name before writing.
    foreach ($key in 'accelerator','nic_type','deployment_method') { $filters[$key] = $Payload.cookbook.$key }
    if ($ReadBack) { $filters.quantization = $Payload.cookbook.quantization }
    $parts = foreach ($key in $filters.Keys) { "$key=$([uri]::EscapeDataString($filters[$key]))" }
    $uri = $QueryUrl + '?' + ($parts -join '&')
    try { $found = Invoke-RestMethod -Uri $uri -Headers $Headers -Method Get -TimeoutSec 15 -MaximumRedirection 0 -ErrorAction Stop }
    catch { throw (Get-DashubFailureMessage $_ '查询目标 Cookbook') }
    if ($found.items -isnot [array] -or $found.count -ne $found.items.Count) {
        throw '查询结果不唯一或格式异常，请先核对目标记录。'
    }
    if ($found.items.Count) {
        $exact = @($found.items | Where-Object { $_.quantization -ceq $Payload.cookbook.quantization })
        if ($exact.Count -ne 1) { throw '同名 Cookbook 的量化方式不同或记录不唯一，请核对并选择目标。' }
        $record = $exact[0]
        if (-not $record.id) { throw '目标记录缺少 ID。' }
        foreach ($key in $filters.Keys) {
            if ($record.$key -and $record.$key -cne $filters[$key]) { throw "目标记录 $key 不一致，已停止。" }
        }
        if ($record.release_plan_version -and $record.release_plan_version -cne $filters.version) { throw '目标记录主版本不一致。' }
        return $record
    }
}

function Submit-DashubPayload($payload, $headers, $reportUrl, $optionsUrl, $dictionaryUrls, $queryUrl) {
    $ErrorActionPreference = 'Stop'
    $cookbook = $payload.cookbook
    $dictionaries = Get-DashubDictionaryMap
    if ($optionsUrl) {
        try { $options = Invoke-RestMethod -Uri $optionsUrl -Headers $headers -TimeoutSec 15 -MaximumRedirection 0 }
        catch { throw (Get-DashubFailureMessage $_ '读取字典') }
    }
    foreach ($field in $dictionaries.Keys) {
        if ($optionsUrl) {
            $dictionary = $options.($dictionaries[$field])
        } else {
            try { $dictionary = Invoke-RestMethod -Uri $dictionaryUrls[$field] -Headers $headers -TimeoutSec 15 -MaximumRedirection 0 }
            catch { throw (Get-DashubFailureMessage $_ "读取 $field 字典") }
        }
        $items = $dictionary
        if ($dictionary -isnot [array]) { $items = $dictionary.items }
        if ($items -isnot [array] -or $items.Count -eq 0) {
            throw "Expected a nonempty array or items array in the DASHub dictionary for ${field}."
        }
        $names = foreach ($item in $items) {
            if ($item.name -isnot [string] -or [string]::IsNullOrWhiteSpace($item.name)) {
                throw "Invalid name in the DASHub dictionary for ${field}."
            }
            $item.name
        }
        if ($cookbook.$field -cnotin $names) {
            throw "Invalid DASHub option for ${field}. Available values: $($names -join ', ')"
        }
    }
    if ($queryUrl) {
        $before = Get-DashubTarget $payload $headers $queryUrl
        if ($before) {
            foreach ($key in 'summary','verification_status','sort_order') {
                if ($null -ne $before.$key -and $null -eq $cookbook.$key) {
                    if ($cookbook -is [Collections.IDictionary]) { $cookbook[$key] = $before.$key }
                    else { $cookbook | Add-Member -NotePropertyName $key -NotePropertyValue $before.$key -Force }
                }
            }
        }
    }
    $json = ConvertTo-Json -InputObject $payload -Depth 6 -Compress
    $request = @{
        Uri = $reportUrl
        Headers = $headers
        Method = 'Post'
        ContentType = 'application/json; charset=utf-8'
        Body = [Text.Encoding]::UTF8.GetBytes($json)
        TimeoutSec = 30
        MaximumRedirection = 0
        ErrorAction = 'Stop'
    }
    $uncertain = $null
    try { $result = Invoke-RestMethod @request }
    catch {
        $uncertain = Get-DashubFailureMessage $_ '上报'
        $status = [int]$_.Exception.Response.StatusCode
        if ($status -ge 400 -and $status -lt 500 -and $status -ne 408) { throw $uncertain }
    }
    if (-not $uncertain -and ($result.cookbook.action -notin 'created','updated' -or -not $result.cookbook.id)) {
        $uncertain = 'DASHub 上报响应格式异常。'
    }
    if ($queryUrl) {
        try { $after = Get-DashubTarget $payload $headers $queryUrl -ReadBack }
        catch { throw "已尝试上报，但回读失败。$($_.Exception.Message) 请先核对记录，勿直接重试。" }
        if (-not $after -or $after.body_markdown -cne $cookbook.body_markdown -or
            ($before -and $before.id -ne $after.id) -or (-not $uncertain -and $result.cookbook.id -ne $after.id)) {
            throw '上报后未能确认同一条记录和正文，请先核对，勿直接重试。'
        }
        if ($uncertain) {
            throw "$uncertain 回读确认 ID $($after.id) 的正文已一致，无法确定本次操作结果，请勿重复提交。"
        }
    } elseif ($uncertain) {
        throw "$uncertain 请先回读目标记录，避免重复上报。"
    }
    $answer = [ordered]@{
        name = $result.cookbook_detail.name
        id = $result.cookbook.id
        action = $result.cookbook.action
    }
    if ($queryUrl) {
        $answer.verified = $true
        if (-not $answer.name) { $answer.name = $after.name }
    }
    $answer | ConvertTo-Json
}

function Test-DashubConnection($service) {
    $discovery = Resolve-DashubEndpoint $service '/api/v1/integrations/internal/capabilities'
    $parameters = @{ Uri = $discovery.AbsoluteUri; Method = 'Get'; MaximumRedirection = 0; TimeoutSec = 10; ErrorAction = 'Stop' }
    try {
        $probe = Invoke-WebRequest @parameters -UseBasicParsing
        if ($probe.StatusCode -ne 200) { throw 'Unexpected response' }
    } catch {
        if ([int]$_.Exception.Response.StatusCode -notin 401,403) {
            throw (Get-DashubFailureMessage $_ '连接检查')
        }
    }
}
