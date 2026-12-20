[CmdletBinding(DefaultParameterSetName='Model')]
param(
    [Parameter(Mandatory,ParameterSetName='Series')][string]$Series,
    [Parameter(Mandatory,ParameterSetName='Model')][string]$Model,
    [Parameter(ParameterSetName='Model')][Parameter(ParameterSetName='Series')][string]$ProductLine,
    [Parameter(ParameterSetName='Model')][Parameter(ParameterSetName='Series')][string]$Version,
    [Parameter(ParameterSetName='Model')][string]$Name,
    [Parameter(Mandatory,ParameterSetName='Options')][switch]$Options,
    [Parameter(Mandatory,ParameterSetName='Capabilities')][switch]$Capabilities,
    [Parameter(Mandatory,ParameterSetName='CheckToken')][switch]$CheckToken,
    [Parameter(Mandatory,ParameterSetName='CheckAccess')][switch]$CheckAccess,
    [Parameter(ParameterSetName='Model')][Parameter(ParameterSetName='Series')]
    [Parameter(ParameterSetName='Options')][string]$EndpointPath
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'DashubPersonal.psm1') -Force -ErrorAction Stop
if ($CheckToken) {
    $null = Get-DashubPersonalUri -EndpointPath '/api/v1/integrations/internal/capabilities'
    try {
        $null = Get-DashubPersonalHeaders
    } catch {
        $modulePath = Join-Path $PSScriptRoot 'DashubPersonal.psm1'
        throw "请在本机 $modulePath 第 2 行填写个人令牌。"
    }
    Write-Output 'Personal token configured.'
    return
}
if (($Version -and -not $ProductLine) -or ($Name -and -not ($ProductLine -and $Version))) {
    throw 'Use -ProductLine with -Version, and both with -Name.'
}
$filters = [ordered]@{
    series = $Series
    model_name = $Model
    product_line_name = $ProductLine
    version = $Version
    cookbook_name = $Name
}
$query = foreach ($key in $filters.Keys) {
    if ($filters[$key]) { "$key=$([uri]::EscapeDataString($filters[$key]))" }
}
$discovery = $PSCmdlet.ParameterSetName -eq 'Capabilities'
. (Join-Path $PSScriptRoot 'Portable.ps1')
if ($discovery -or $CheckAccess) {
    $service = (Get-DashubPersonalOrigin).OriginalString
    Test-DashubConnection $service
    Write-DashubTransportWarning ([uri]$service)
    $headers = Get-DashubPersonalHeaders
    try {
        $result = Get-DashubCapabilities $service $headers
        if ($CheckAccess) {
            $post = Get-DashubV2ReportEndpoint $result
            [ordered]@{
                version = $result.version
                report_path = $result.conventions.base_url + $post.path
                query_path = Get-DashubV2QueryPath $result
                dictionary_paths = Get-DashubV2DictionaryPaths $result
                needs_email = ('operator_email' -cin $post.request_body.required -or 'operator_email' -cin $post.required)
            } | ConvertTo-Json -Depth 5
        } else { ConvertTo-Json -InputObject $result -Depth 30 }
    } finally { $headers.Clear() }
    return
} elseif ([string]::IsNullOrWhiteSpace($EndpointPath)) {
    $service = (Get-DashubPersonalOrigin).OriginalString
    Test-DashubConnection $service
    $headers = Get-DashubPersonalHeaders
    try {
        Write-DashubTransportWarning $service
        $manifest = Get-DashubCapabilities $service $headers
        if ($Options) {
            $paths = Get-DashubV2DictionaryPaths $manifest
            $data = [ordered]@{}
            foreach ($item in (Get-DashubDictionaryMap).GetEnumerator()) {
                $url = (Resolve-DashubEndpoint $service $paths[$item.Key]).AbsoluteUri
                try { $dict = Invoke-RestMethod -Method Get -Uri $url -Headers $headers -TimeoutSec 15 -MaximumRedirection 0 }
                catch { throw (Get-DashubFailureMessage $_ '读取字典') }
                if ($dict -isnot [array]) { $dict = $dict.items }
                if ($dict -isnot [array] -or -not $dict.Count) { throw "无效的 $($item.Key) 字典。" }
                $data[$item.Value] = @{items = $dict}
            }
            ConvertTo-Json -InputObject $data -Depth 12
            return
        }
        $EndpointPath = Get-DashubV2QueryPath $manifest
    } finally { $headers.Clear() }
}
$uri = (Get-DashubPersonalUri -EndpointPath $EndpointPath).AbsoluteUri
if ($query) { $uri += '?' + ($query -join '&') }
if ($PSBoundParameters.ContainsKey('EndpointPath')) { Write-DashubTransportWarning $uri }
$headers = Get-DashubPersonalHeaders

$params = @{
    Uri = $uri
    Method = 'Get'
    Headers = $headers
    TimeoutSec = 15
    MaximumRedirection = 0
}
try {
    $result = Invoke-RestMethod @params
} catch {
    throw (Get-DashubFailureMessage $_ '查询')
} finally { $headers.Clear() }
ConvertTo-Json -InputObject $result -Depth 30
