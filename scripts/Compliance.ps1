function Test-DashubExtraCompliance {
    param(
        [string]$Body,
        [string]$Model,
        [string]$ProductLine,
        [string]$DeploymentMethod,
        [string]$Quantization,
        [bool]$Strict,
        [bool]$LocalPageExport
    )

    $issues = [Collections.Generic.List[string]]::new()
    $ncclSettings = [Collections.Generic.List[string]]::new()
    if ([string]::IsNullOrWhiteSpace($Quantization) -or $Quantization.Trim() -in '待确认', '待核对', '暂无') {
        $issues.Add('量化方式尚未确认。')
    }
    $launchHeading = [regex]::Match($Body, '(?m)^##[ \t]+启动命令[ \t]*\r?$')
    if (-not $launchHeading.Success) { $issues.Add('缺少「启动命令」章节。') }
    $launchText = if ($launchHeading.Success) { $Body.Substring($launchHeading.Index + $launchHeading.Length) } else { $Body }
    $prepHeading = [regex]::Match($Body, '(?m)^##[ \t]+配置文件准备[ \t]*\r?$')
    $prepText = if ($prepHeading.Success -and $launchHeading.Success -and $prepHeading.Index -lt $launchHeading.Index) {
        $Body.Substring($prepHeading.Index, $launchHeading.Index - $prepHeading.Index)
    } else { '' }
    $scenarios = [regex]::Matches($launchText, '(?ms)^###[ \t]+(?<name>[^\r\n]+)\r?\n(?<section>.*?)(?=^###[ \t]+|\z)')
    if (-not $scenarios.Count) { $issues.Add('缺少独立的部署方案与启动命令。') }

    $shellBlockPattern = '(?ms)^[ \t]*(?<fence>`{3,}|~{3,})(?:bash|sh|shell|zsh)?[ \t]*\r?\n(?<code>.*?)^[ \t]*\k<fence>[ \t]*\r?$'
    $launchPrefix = '(?m)^[ \t]*(?:(?:exec|env|nohup|[A-Za-z_]\w*=\S+)[ \t]+)*(?:[^\s]*/)?(?<entry>(?:sglang|vllm)[ \t]+serve|python(?:3(?:\.\d+)?)?[ \t]+-m[ \t]+(?:(?:hcu_)?sglang\.launch_server|vllm\.entrypoints\.openai\.api_server))'
    $shellArgument = '[ \t]+(?<arg>(?!#)(?:[^\s;&|\x22\x27\\]|\\[^\r\n]|\x27[^\x27]*\x27|\x22(?:\\.|[^\x22\\])*\x22)+)'
    $assignmentValue = '(?:[^\s;&|#\x22\x27]|\x27[^\x27]*\x27|\x22(?:\\.|[^\x22\\])*\x22)*'
    $assignmentPrefix = "(?m)^[ \t]*(?:(?:(?:export|env|exec|nohup)[ \t]+)*(?<assignment>[A-Za-z_]\w*=$assignmentValue)(?:[ \t]+|(?=[;&|]|\r?$)))+"
    # Match complete shell statements so quoted text and comments cannot supply false separators.
    $statementPattern = '(?m)(?:^|(?<=[;&|]))[ \t]*(?<statement>(?:[^;&|\r\n#\x22\x27\\]|\\[^\r\n]|\x27[^\x27]*\x27|\x22(?:\\.|[^\x22\\])*\x22)*)(?:#[^\r\n]*)?'
    $quoteChars = [char[]]@('"', "'")
    foreach ($scenario in $scenarios) {
        $name = $scenario.Groups['name'].Value.Trim()
        $scenarioDeploymentMethod = $DeploymentMethod
        if ($LocalPageExport -and $name -match '_(IFB|PD)_') {
            $scenarioDeploymentMethod = $Matches[1]
        }
        $section = $scenario.Groups['section'].Value
        $serverCount = 0
        $hasPrefill = $false
        $hasDecode = $false
        $router = [regex]::Match($section, '(?ms)^####[ \t]+(?:Router|Proxy|内置 Proxy)[ \t]*\r?\n(?<content>.*?)(?=^####[ \t]+|\z)')
        foreach ($block in [regex]::Matches($section, $shellBlockPattern)) {
            $roleHeading = [regex]::Matches($section.Substring(0, $block.Index), '(?m)^####[ \t]+(?<role>[^\r\n]+)\r?$') | Select-Object -Last 1
            $role = if ($roleHeading) { $roleHeading.Groups['role'].Value.Trim() } else { '' }
            $label = if ($role) { "$name / $role" } else { $name }
            $code = $block.Groups['code'].Value -replace '\\\r?\n', ' '
            foreach ($statement in [regex]::Matches($code, $statementPattern)) {
                $assignmentGroup = [regex]::Match($statement.Groups['statement'].Value, $assignmentPrefix)
                foreach ($assignment in $assignmentGroup.Groups['assignment'].Captures) {
                    if ($assignment.Value -cmatch '^NCCL_(?:MIN|MAX)_NCHANNELS=') { $ncclSettings.Add("$label : $($assignment.Value)") }
                    if ($assignment.Value -cmatch '^(?:ROCBLAS_TENSILE_LIBPATH|HCU_CONFIG)=[''\x22]?/') {
                        Write-Warning "$label : 本地依赖路径请按用途替换为目录占位符（$($assignment.Value)）。"
                    }
                }
            }
            foreach ($launch in [regex]::Matches($code, "$launchPrefix(?:$shellArgument)+")) {
                $serverCount++
                if ($role -eq 'Prefill') { $hasPrefill = $true }
                if ($role -eq 'Decode') { $hasDecode = $true }
                $entry = $launch.Groups['entry'].Value
                $framework = if ($entry -match 'sglang') { 'sglang' } else { 'vllm' }
                if ($ProductLine -in 'sglang', 'vllm' -and $framework -ne $ProductLine) {
                    Write-Warning "$label : 实际启动框架 $framework 与提交框架 $ProductLine 不一致，请确认。"
                }
                if ($framework -eq 'sglang' -and $entry -notmatch '^sglang[ \t]+serve$') {
                    Write-Warning "$label : SGLang 启动入口应规范为 sglang serve。"
                }
                $args = @($launch.Groups['arg'].Captures | ForEach-Object { $_.Value.Trim($quoteChars) })
                $weight = if ($framework -eq 'vllm' -and $entry -match '^vllm[ \t]+serve$' -and $args.Count -and $args[0] -notmatch '^--') { $args[0] } else { '' }
                for ($i = 0; $i -lt $args.Count; $i++) {
                    $arg = $args[$i]
                    if ($arg -cmatch '^(?<flag>--[\w-]+)(?:=(?<value>.*))?$') {
                        $flag = $Matches['flag']
                        $value = $Matches['value']
                        if ($null -eq $value -and $i + 1 -lt $args.Count) { $value = $args[$i + 1] }
                        if ($null -ne $value) { $value = $value.Trim($quoteChars) }
                        if ($flag -in '--model-path', '--model' -and $value) { $weight = $value }
                        if ($scenarioDeploymentMethod -eq 'IFB' -and $flag -in '--host', '--port') {
                            Write-Warning "$label : IFB 命令需省略 $flag。"
                        } elseif (($flag -in '--port', '--master-port', '--disaggregation-bootstrap-port' -and $value -match '^\d+$') -or
                            ($flag -eq '--dist-init-addr' -and $value -match ':\d+$')) {
                            Write-Warning "$label : $flag $value 的实际端口需使用尖括号占位符。"
                        }
                        if ($flag -in '--deepep-config', '--config', '--config-file', '--router-config' -and $value -match '^/') {
                            Write-Warning "$label : $flag $value 引用了附加本地路径，请核对路径占位符和文件内容。"
                        }
                    }
                }
                if ($weight -match '^[^/\s<>$]+/[^/\s<>$]+$' -and $weight.Split('/')[-1] -cne $Model) {
                    Write-Warning "$label : 启动模型权重 $weight 与提交模型 $Model 不一致，请核对实际模型卡。"
                } elseif ($weight -match '^/') {
                    Write-Warning "$label : 模型权重 $weight 仍为本地路径，请核对已确认的 ModelScope 仓库 ID。"
                }
            }
            if ($role -in 'Router', 'Proxy', '内置 Proxy' -and $code -match '(?:--port[ \t=]+\d+|https?://[^\s]+:\d+(?=\s|$))') {
                Write-Warning "$label : Router 或 Proxy 命令中的实际端口需使用尖括号占位符。"
            }
            foreach ($match in [regex]::Matches($code, '<[A-Z][A-Z0-9_]*_DIR>/[A-Za-z0-9_.-]+\.(?:json|ya?ml|toml|conf)\b')) {
                if (-not $prepText.Contains($match.Value)) {
                    Write-Warning "$label : 配置文件依赖 $($match.Value) 未在配置文件准备章节出现，请核对完整内容或运行时内置依赖。"
                }
            }
        }
        if (-not $serverCount) { $issues.Add("$name 缺少实际模型服务启动命令。") }
        if ($scenarioDeploymentMethod -eq 'PD') {
            if (-not $hasPrefill) { $issues.Add("$name 缺少 Prefill 模型服务启动命令。") }
            if (-not $hasDecode) { $issues.Add("$name 缺少 Decode 模型服务启动命令。") }
            if (-not $router.Success -or [string]::IsNullOrWhiteSpace($router.Groups['content'].Value)) { $issues.Add("$name 缺少 Router 或内置 Proxy 配置。") }
        }
    }
    foreach ($setting in $ncclSettings) { Write-Warning "NCCL channel 设置：$setting。上传已拦截。" }
    if ($ncclSettings.Count) {
        $issues.Add('上传已拦截。启动命令包含 NCCL_MIN_NCHANNELS 或 NCCL_MAX_NCHANNELS 设置，请提供符合要求的更新命令。')
    }
    if ($issues.Count) {
        foreach ($issue in $issues) { Write-Warning $issue }
        if ($Strict) { throw ($issues -join ' ') }
    }
}
