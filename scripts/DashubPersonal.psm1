$script:DefaultDashubOrigin = 'http://42.228.13.241:10092'
$script:DefaultDashubPersonalToken = ''  # Fill in your own PAT for the origin above. Leave blank when sharing.

. (Join-Path $PSScriptRoot 'Portable.ps1')

function Get-DashubPersonalOrigin {
    [uri]$script:DefaultDashubOrigin
}

function Get-DashubPersonalUri([string]$EndpointPath) {
    Resolve-DashubEndpoint $script:DefaultDashubOrigin $EndpointPath
}

function Get-DashubPersonalHeaders {
    $personalToken = $script:DefaultDashubPersonalToken.Trim()
    if (-not $personalToken -or $personalToken -match '\s') { throw 'Missing or invalid personal token.' }
    @{Authorization = "Bearer $personalToken"}
}

Export-ModuleMember -Function Get-DashubPersonalOrigin,Get-DashubPersonalUri,Get-DashubPersonalHeaders
