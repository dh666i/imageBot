param(
    [string]$ConfigPath = ""
)

$ErrorActionPreference = "Stop"

try {
    [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
} catch {}

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    $ConfigPath = Join-Path $ScriptDir "config.ini"
}

function Read-ConfigFile([string]$path) {
    $map = @{}
    if (-not (Test-Path -LiteralPath $path)) {
        return $map
    }

    foreach ($line in Get-Content -LiteralPath $path -Encoding UTF8) {
        $text = ($line + "").Trim()
        if ($text.Length -eq 0) { continue }
        if ($text.StartsWith("#") -or $text.StartsWith(";")) { continue }

        $idx = $text.IndexOf("=")
        if ($idx -le 0) { continue }

        $key = $text.Substring(0, $idx).Trim()
        $value = $text.Substring($idx + 1).Trim()

        if (($value.StartsWith('"') -and $value.EndsWith('"')) -or ($value.StartsWith("'") -and $value.EndsWith("'"))) {
            if ($value.Length -ge 2) {
                $value = $value.Substring(1, $value.Length - 2)
            }
        }

        if ($key.Length -gt 0) {
            $map[$key] = $value
        }
    }

    return $map
}

$Config = Read-ConfigFile $ConfigPath
$AppVersion = "v1.9.1"
$UpdateRepo = "dh666i/imageBot"
$script:ShutdownRequested = $false

function ConfigValue([string]$key, [string]$default) {
    if ($Config.ContainsKey($key)) {
        $value = [string]$Config[$key]
        if (-not [string]::IsNullOrWhiteSpace($value)) {
            return $value
        }
    }

    $envValue = [Environment]::GetEnvironmentVariable($key)
    if (-not [string]::IsNullOrWhiteSpace($envValue)) {
        return $envValue
    }

    return $default
}

function ConfigInt([string]$key, [int]$default, [int]$min, [int]$max) {
    $raw = ConfigValue $key ([string]$default)
    $parsed = 0
    if (-not [int]::TryParse($raw, [ref]$parsed)) {
        return $default
    }
    if ($parsed -lt $min) { return $min }
    if ($parsed -gt $max) { return $max }
    return $parsed
}

function ConfigBool([string]$key, [bool]$default) {
    $raw = (ConfigValue $key ($(if ($default) { "1" } else { "0" })) + "").Trim().ToLowerInvariant()
    return ($raw -in @("1", "true", "yes", "on", "y"))
}

function Resolve-AppPath([string]$value, [string]$fallback) {
    $raw = ($value + "").Trim()
    if ([string]::IsNullOrWhiteSpace($raw)) {
        $raw = $fallback
    }
    if ([System.IO.Path]::IsPathRooted($raw)) {
        return [System.IO.Path]::GetFullPath($raw)
    }
    return [System.IO.Path]::GetFullPath((Join-Path $ScriptDir $raw))
}

function Normalize-BaseUrl([string]$url) {
    $value = ($url + "").Trim()
    while ($value.EndsWith("/")) {
        $value = $value.Substring(0, $value.Length - 1)
    }
    if ($value.ToLowerInvariant().EndsWith("/v1")) {
        $value = $value.Substring(0, $value.Length - 3)
    }
    return $value
}

function Get-InitialImageModel([string]$base) {
    if ($base -eq "https://www.chichiapi.cn") { return "gpt-image-2.6-super" }
    return "gpt-image-2.6-flare"
}

function Resolve-RequestApiKey($payload, [string]$base) {
    $explicitKey = ([string](Get-Prop $payload "api_key" "")).Trim()
    if ($explicitKey.Length -gt 0) { return $explicitKey }
    if (-not [string]::IsNullOrWhiteSpace($ApiKey) -and -not [string]::Equals($base, $BaseUrl, [StringComparison]::Ordinal)) {
        throw (New-HttpException 400 "接口地址已更换，请填写新地址的密钥。不会向其他地址发送原来保存的密钥。")
    }
    return $ApiKey
}

function Apply-RuntimeConfigFromFile {
    $script:Config = Read-ConfigFile $ConfigPath
    $script:BaseUrlRaw = ConfigValue "OPENAI_BASE_URL" "https://www.chichiapi.cn/"
    $script:BaseUrl = Normalize-BaseUrl $script:BaseUrlRaw
    $script:ApiKey = ConfigValue "OPENAI_API_KEY" ""
    $script:DefaultModel = ConfigValue "OPENAI_IMAGE_MODEL" (Get-InitialImageModel $script:BaseUrl)
    $script:RequestMode = (ConfigValue "IMAGEBOT_REQUEST_MODE" "auto").Trim().ToLowerInvariant()
    if ($script:RequestMode -notin @("auto", "basic", "full")) { $script:RequestMode = "auto" }
    $script:HostName = ConfigValue "IMAGE_WEBUI_HOST" "127.0.0.1"
    $script:Port = ConfigInt "IMAGE_WEBUI_PORT" 7861 1 65535
    $script:TimeoutSec = ConfigInt "IMAGE_WEBUI_TIMEOUT" 240 10 1800
    $script:NoBrowser = (ConfigBool "IMAGE_WEBUI_NO_BROWSER" $false) -or ($env:IMAGEBOT_LAUNCHER -eq "1")
    $script:SaveOutputs = ConfigBool "IMAGE_WEBUI_SAVE_OUTPUTS" $true
    $script:MockMode = ConfigBool "IMAGE_WEBUI_MOCK" $false
    $script:ForceResponseFormat = ConfigBool "IMAGE_WEBUI_FORCE_RESPONSE_FORMAT" $false
    $script:IncludeStreamFlag = ConfigBool "IMAGE_WEBUI_INCLUDE_STREAM_FLAG" $false
    $script:OutputDir = Resolve-AppPath (ConfigValue "IMAGE_WEBUI_OUTPUT_DIR" "outputs") "outputs"
    $script:LogDir = Resolve-AppPath (ConfigValue "IMAGE_WEBUI_LOG_DIR" "logs") "logs"
    $script:MaxUploadMB = ConfigInt "IMAGE_WEBUI_MAX_UPLOAD_MB" 50 1 200
    $script:MaxBodyMB = ConfigInt "IMAGE_WEBUI_MAX_BODY_MB" 80 1 500
    $script:MaxUploadBytes = [int64]$script:MaxUploadMB * 1MB
    $script:MaxBodyBytes = [int64]$script:MaxBodyMB * 1MB
    $script:HistoryFile = Join-Path $script:OutputDir "history.jsonl"
    $script:LogFile = Join-Path $script:LogDir ("webui-" + (Get-Date -Format "yyyyMMdd") + ".log")
    Ensure-Directory $script:LogDir
    if ($script:SaveOutputs) { Ensure-Directory $script:OutputDir }
}

function Save-ConfigValues($values) {
    $dir = Split-Path -Parent $ConfigPath
    if (-not [string]::IsNullOrWhiteSpace($dir)) { Ensure-Directory $dir }

    $lines = @()
    if (Test-Path -LiteralPath $ConfigPath) {
        $lines = @(Get-Content -LiteralPath $ConfigPath -Encoding UTF8)
    }

    $seen = @{}
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = [string]$lines[$i]
        $trim = $line.Trim()
        if ($trim.StartsWith("#") -or $trim.StartsWith(";") -or -not $trim.Contains("=")) { continue }
        $idx = $trim.IndexOf("=")
        if ($idx -le 0) { continue }
        $key = $trim.Substring(0, $idx).Trim()
        if ($values.Contains($key)) {
            $lines[$i] = "$key=$($values[$key])"
            $seen[$key] = $true
        }
    }

    foreach ($key in $values.Keys) {
        if (-not $seen.ContainsKey($key)) {
            $lines += "$key=$($values[$key])"
        }
    }

    Set-Content -LiteralPath $ConfigPath -Value $lines -Encoding UTF8
    Apply-RuntimeConfigFromFile
    if (-not [string]::IsNullOrWhiteSpace($script:IndexHtmlTemplate)) {
        $script:IndexHtml = $script:IndexHtmlTemplate.
            Replace("%%BASE_URL%%", (HtmlAttr $script:BaseUrl)).
            Replace("%%MODEL%%", (HtmlAttr $script:DefaultModel)).
            Replace("%%APP_VERSION%%", (HtmlAttr $script:AppVersion))
    }
}

function Mask-Secret([string]$value) {
    $text = ($value + "").Trim()
    if ($text.Length -eq 0) { return "" }
    if ($text.Length -le 8) { return "****" }
    return $text.Substring(0, 4) + "..." + $text.Substring($text.Length - 4)
}

function HtmlAttr([string]$value) {
    if ($null -eq $value) { return "" }
    return $value.Replace("&", "&amp;").Replace('"', "&quot;").Replace("<", "&lt;").Replace(">", "&gt;")
}

function To-JsonText($obj, [int]$depth = 30) {
    return (ConvertTo-Json -InputObject $obj -Depth $depth -Compress)
}

function Get-PayloadKeys($obj) {
    if ($null -eq $obj) { return "" }
    if ($obj -is [System.Collections.IDictionary]) {
        return (($obj.Keys | Sort-Object) -join ",")
    }
    return (($obj.PSObject.Properties.Name | Sort-Object) -join ",")
}

function Parse-JsonBody([string]$body) {
    if ([string]::IsNullOrWhiteSpace($body)) {
        throw (New-HttpException 400 "请求体为空。")
    }
    try {
        return $body | ConvertFrom-Json
    } catch {
        throw (New-HttpException 400 "JSON 格式不正确：$($_.Exception.Message)")
    }
}

function Get-Prop($obj, [string]$name, $default = $null) {
    if ($null -eq $obj) { return $default }
    if ($obj -is [System.Collections.IDictionary]) {
        if ($obj.Contains($name)) {
            if ($null -eq $obj[$name]) { return $default }
            return $obj[$name]
        }
        return $default
    }
    $prop = $obj.PSObject.Properties[$name]
    if ($null -eq $prop) { return $default }
    if ($null -eq $prop.Value) { return $default }
    return $prop.Value
}

function Required-String($obj, [string]$name, [string]$label) {
    $value = ([string](Get-Prop $obj $name "")).Trim()
    if ([string]::IsNullOrWhiteSpace($value)) {
        throw (New-HttpException 400 "$label 不能为空。")
    }
    return $value
}

function Get-RequestInt($obj, [string]$name, [int]$default, [int]$min, [int]$max, [string]$label) {
    $raw = Get-Prop $obj $name $null
    if ($null -eq $raw -or [string]::IsNullOrWhiteSpace([string]$raw)) {
        return $default
    }
    $parsed = 0
    if (-not [int]::TryParse([string]$raw, [ref]$parsed)) {
        throw (New-HttpException 400 "$label 必须是数字。")
    }
    if ($parsed -lt $min -or $parsed -gt $max) {
        throw (New-HttpException 400 "$label 必须在 $min 到 $max 之间。")
    }
    return $parsed
}

function New-CompactHashtable($pairs) {
    $hash = @{}
    foreach ($key in $pairs.Keys) {
        $value = $pairs[$key]
        if ($null -eq $value) { continue }
        if ($value -is [string] -and [string]::IsNullOrWhiteSpace($value)) { continue }
        $hash[$key] = $value
    }
    return $hash
}

function Add-OptionalImageFields($apiPayload, $payload) {
    if ($ForceResponseFormat) {
        $apiPayload["response_format"] = (Get-Prop $payload "response_format" "b64_json")
    }
    if ($IncludeStreamFlag) {
        $apiPayload["stream"] = $false
    }
}

function New-HttpException([int]$status, [string]$message) {
    $exception = New-Object System.Exception($message)
    $exception.Data["Status"] = $status
    return $exception
}

function Get-HttpExceptionStatus($exception) {
    try {
        $value = $exception.Data["Status"]
        if ($null -ne $value) { return [int]$value }
    } catch {}
    return 500
}

function Image-MimeType([string]$format) {
    $value = ($format + "").Trim().ToLowerInvariant()
    if ($value.StartsWith("image/")) { return $value }
    if ($value -eq "jpg" -or $value -eq "jpeg") { return "image/jpeg" }
    if ($value -eq "webp") { return "image/webp" }
    if ($value -eq "svg" -or $value -eq "svg+xml") { return "image/svg+xml" }
    return "image/png"
}

function Image-Ext([string]$mime) {
    $value = ($mime + "").Trim().ToLowerInvariant()
    if ($value -eq "image/jpeg") { return "jpg" }
    if ($value -eq "image/webp") { return "webp" }
    if ($value -eq "image/svg+xml") { return "svg" }
    return "png"
}

function Guess-MimeFromFile([string]$path) {
    $ext = ([System.IO.Path]::GetExtension($path) + "").ToLowerInvariant()
    if ($ext -eq ".jpg" -or $ext -eq ".jpeg") { return "image/jpeg" }
    if ($ext -eq ".webp") { return "image/webp" }
    if ($ext -eq ".svg") { return "image/svg+xml" }
    if ($ext -eq ".json") { return "application/json; charset=utf-8" }
    return "image/png"
}

function Get-DataUrlBytes([string]$image) {
    $text = ($image + "").Trim()
    if ($text.StartsWith("data:")) {
        $comma = $text.IndexOf(",")
        if ($comma -gt 0) {
            $text = $text.Substring($comma + 1)
        }
    }
    $text = ($text -replace "\s", "")
    return [System.Convert]::FromBase64String($text)
}

function Assert-DataImageWithinLimit([string]$image, [string]$label) {
    $text = ($image + "").Trim()
    if ($text.StartsWith("http://") -or $text.StartsWith("https://")) {
        return
    }
    if (-not $text.StartsWith("data:image/")) {
        throw (New-HttpException 400 "$label 必须是图片 data URL 或 http(s) 图片地址。")
    }
    try {
        $bytes = Get-DataUrlBytes $text
        if ($bytes.Length -gt $MaxUploadBytes) {
            $mb = [Math]::Round($bytes.Length / 1MB, 2)
            throw (New-HttpException 413 "$label 大小为 $mb MB，超过配置限制 $MaxUploadMB MB。")
        }
    } catch {
        if ($_.Exception.Data["Status"]) { throw }
        throw (New-HttpException 400 "$label 不是有效的 base64 图片。")
    }
}

function Ensure-Directory([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) {
        [void](New-Item -ItemType Directory -Path $path -Force)
    }
}

function New-OutputFileName([string]$prefix, [int]$index, [string]$mime) {
    $stamp = Get-Date -Format "yyyyMMdd-HHmmss"
    $id = [Guid]::NewGuid().ToString("N").Substring(0, 8)
    $ext = Image-Ext $mime
    return "$stamp-$prefix-$index-$id.$ext"
}

function Save-ImageFromBase64([string]$base64, [string]$mime, [string]$prefix, [int]$index) {
    if (-not $SaveOutputs) { return $null }
    Ensure-Directory $OutputDir
    $fileName = New-OutputFileName $prefix $index $mime
    $path = Join-Path $OutputDir $fileName
    $bytes = Get-DataUrlBytes $base64
    [System.IO.File]::WriteAllBytes($path, $bytes)
    return [ordered]@{
        filename = $fileName
        path = $path
        local_url = "/outputs/$fileName"
        bytes = $bytes.Length
    }
}

function Test-PublicImageAddress([Net.IPAddress]$address) {
    if ($address.IsIPv4MappedToIPv6) { $address = $address.MapToIPv4() }
    $b = $address.GetAddressBytes()
    if ($b.Length -eq 16) {
        if (($b[0] -band 0xe0) -ne 0x20 -or ($b[0] -eq 0x20 -and $b[1] -eq 2)) { return $false }
        return -not ($b[0] -eq 0x20 -and $b[1] -eq 1 -and ($b[2] -lt 2 -or ($b[2] -eq 13 -and $b[3] -eq 184)))
    }
    if ($b[0] -in @(0,10,127) -or $b[0] -ge 224) { return $false }
    if ($b[0] -eq 100 -and $b[1] -ge 64 -and $b[1] -lt 128) { return $false }
    if ($b[0] -eq 169 -and $b[1] -eq 254) { return $false }
    if ($b[0] -eq 172 -and $b[1] -ge 16 -and $b[1] -lt 32) { return $false }
    if ($b[0] -eq 192 -and ($b[1] -eq 168 -or ($b[1] -eq 0 -and $b[2] -in @(0,2)) -or ($b[1] -eq 88 -and $b[2] -eq 99))) { return $false }
    if ($b[0] -eq 198 -and ($b[1] -in @(18,19) -or ($b[1] -eq 51 -and $b[2] -eq 100))) { return $false }
    return -not ($b[0] -eq 203 -and $b[1] -eq 0 -and $b[2] -eq 113)
}

function Resolve-ImageDownloadAddress([Uri]$uri, [int]$timeoutMs) {
    if ($uri.Scheme -notin @('http','https') -or -not $uri.IsDefaultPort -or $uri.UserInfo -or $uri.HostNameType -notin @('Dns','IPv4','IPv6')) {
        throw (New-HttpException 400 "此链接不支持自动取回，请打开原链接查看。")
    }
    $hostname = $uri.IdnHost
    $literal = $null
    if ([Net.IPAddress]::TryParse($hostname, [ref]$literal)) {
        $addresses = @($literal)
    } else {
        if ($hostname -notmatch '\.' -or $hostname -match '(?i)\.(localhost|local|internal|home\.arpa)\.?$') { throw (New-HttpException 400 "只支持从公网图片地址取回原图。") }
        $lookup = [Net.Dns]::GetHostAddressesAsync($hostname)
        if (-not $lookup.Wait($timeoutMs)) { throw (New-HttpException 504 "图片服务器响应超时，可以稍后再试。") }
        $addresses = @($lookup.GetAwaiter().GetResult())
    }
    if (-not $addresses.Count) { throw (New-HttpException 502 "未找到图片服务器。") }
    foreach ($address in $addresses) {
        if (-not (Test-PublicImageAddress $address)) { throw (New-HttpException 400 "只支持从公网图片地址取回原图。") }
    }
    return @($addresses | Sort-Object { $_.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork })[0]
}

function Invoke-ImageDownloadHop([Uri]$uri, [Net.IPAddress]$address, [string]$part, [int]$timeoutMs) {
    # Pin the checked address while preserving the host for TLS. Recheck every redirect.
    $curl = Join-Path ([Environment]::SystemDirectory) 'curl.exe'
    if (-not [IO.File]::Exists($curl)) { throw (New-HttpException 502 "系统缺少 curl.exe，请打开原链接下载图片。") }
    $timeout = ([Math]::Max(1, $timeoutMs) / 1000).ToString('0.000', [Globalization.CultureInfo]::InvariantCulture)
    $urlText = $uri.AbsoluteUri
    if ($urlText -match '["\\\x00-\x1f]') { throw (New-HttpException 400 "图片链接格式异常。") }
    $config = @('url = "' + $urlText + '"')
    $config += 'header = "Accept: image/png,image/jpeg,image/webp"'
    $config += 'user-agent = "ImageBot"'
    $proxy = [Net.WebRequest]::GetSystemWebProxy().GetProxy($uri)
    $useProxy = $null -ne $proxy -and $proxy -ne $uri -and $proxy.Scheme -in @('http','https')
    if ($useProxy) {
        $config += 'proxy = "' + $proxy.GetComponents([UriComponents]::SchemeAndServer, [UriFormat]::UriEscaped) + '"'
        $config += 'noproxy = ""'
        $config += 'proxytunnel'
    } else {
        $config += 'noproxy = "*"'
    }
    if ($uri.HostNameType -eq 'Dns') {
        $ipText = $address.IPAddressToString
        if ($address.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetworkV6) { $ipText = "[$ipText]" }
        $config += 'connect-to = "' + $uri.IdnHost + ':' + $uri.Port + ':' + $ipText + ':' + $uri.Port + '"'
    }
    $config += 'output = "' + $part.Replace('\','/') + '"'
    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = $curl
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    # Windows PowerShell can prepend a BOM to redirected stdin. Use an explicit UTF-8 file.
    $configPath = [IO.Path]::GetTempFileName()
    $process = $null
    try {
        [IO.File]::WriteAllLines($configPath, [string[]]$config, [Text.UTF8Encoding]::new($false))
        $start.Arguments = '--disable --silent --globoff --proto =http,https --max-filesize 33554432 --max-time ' + $timeout + ' --write-out "%{http_code}\n%{redirect_url}" --config "' + $configPath + '"'
        $process = [Diagnostics.Process]::Start($start)
        $report = $process.StandardOutput.ReadToEndAsync()
        $deadline = [Diagnostics.Stopwatch]::StartNew()
        while (-not $process.WaitForExit(200)) {
            if ($deadline.ElapsedMilliseconds -gt ($timeoutMs + 500)) { throw (New-HttpException 504 "下载原图超时，可以稍后再试。") }
            # Older Windows curl builds only enforce --max-filesize for known content lengths.
            $partial = [IO.FileInfo]::new($part)
            if ($partial.Exists -and $partial.Length -gt 32MB) { throw (New-HttpException 413 "原图超过 32 MB，请打开原链接下载。") }
        }
        if ($process.ExitCode -eq 63) { throw (New-HttpException 413 "原图超过 32 MB，请打开原链接下载。") }
        if ($process.ExitCode -eq 28) { throw (New-HttpException 504 "下载原图超时，可以稍后再试。") }
        if ($process.ExitCode -ne 0) { throw (New-HttpException 502 "无法下载原图，请检查网络和输出目录后再试（curl $($process.ExitCode)）。") }
        $parts = $report.GetAwaiter().GetResult().TrimEnd() -split '\n', 2
        return @{ status = [int]$parts[0]; location = [string]$parts[1] }
    } finally {
        if ($null -ne $process) {
            if (-not $process.HasExited) { $process.Kill(); $process.WaitForExit() }
            $process.Dispose()
        }
        [IO.File]::Delete($configPath)
    }
}

function Save-ProviderImage([string]$url, [string]$prefix, [int]$index, [int]$timeoutMs) {
    $uri = $null
    if (-not [Uri]::TryCreate($url, [UriKind]::Absolute, [ref]$uri)) { throw (New-HttpException 400 "历史记录中的图片链接不完整。") }
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $part = Join-Path $OutputDir ('.image-' + [Guid]::NewGuid().ToString('N') + '.part')
    try {
        Ensure-Directory $OutputDir
        for ($hop = 0; $hop -le 3; $hop++) {
            $remaining = $timeoutMs - [int]$timer.ElapsedMilliseconds
            if ($remaining -lt 100) { throw (New-HttpException 504 "图片下载等待超时，可以稍后再试。") }
            $address = Resolve-ImageDownloadAddress $uri $remaining
            $remaining = $timeoutMs - [int]$timer.ElapsedMilliseconds
            if ($remaining -lt 100) { throw (New-HttpException 504 "图片下载等待超时，可以稍后再试。") }
            $reply = Invoke-ImageDownloadHop $uri $address $part $remaining
            if ($reply.status -eq 200) { break }
            if ($reply.status -in @(301,302,303,307,308) -and $hop -lt 3 -and $reply.location) {
                $nextUri = $null
                if ([Uri]::TryCreate($uri, $reply.location, [ref]$nextUri) -and ($uri.Scheme -eq 'http' -or $nextUri.Scheme -eq 'https')) {
                    $uri = $nextUri
                    continue
                }
            }
            if ($reply.status -in @(401,403,404,410)) { throw (New-HttpException 410 "图片服务器拒绝访问或原链接已过期（HTTP $($reply.status)）。") }
            throw (New-HttpException 502 "图片服务器未返回原图（HTTP $($reply.status)）。")
        }
        $file = [IO.File]::OpenRead($part)
        try {
            $length = $file.Length
            $header = [byte[]]::new(12)
            if ($length -gt 32MB -or $file.Read($header,0,12) -ne 12) { throw (New-HttpException 502 "图片文件不完整或超过大小限制。") }
            $signature = [BitConverter]::ToString($header)
        } finally { $file.Dispose() }
        $mime = if ($signature.StartsWith('89-50-4E-47-0D-0A-1A-0A')) { 'image/png' }
            elseif ($signature.StartsWith('FF-D8-FF')) { 'image/jpeg' }
            elseif ($signature -match '^52-49-46-46-.{11}-57-45-42-50$') { 'image/webp' }
            else { throw (New-HttpException 502 "链接返回的内容不是 PNG、JPEG 或 WebP 图片。") }
        $name = New-OutputFileName $prefix $index $mime
        [IO.File]::Move($part, (Join-Path $OutputDir $name))
        return [ordered]@{ filename = $name; local_url = "/outputs/$name"; mime_type = $mime; bytes = $length }
    } catch {
        if ($_.Exception.Data['Status']) { throw }
        throw (New-HttpException 502 "取回原图失败，请检查网络连接和输出目录的写入权限。")
    } finally { if ([IO.File]::Exists($part)) { [IO.File]::Delete($part) } }
}

function Write-AppLog([string]$level, [string]$message) {
    try {
        Ensure-Directory $LogDir
        $line = "[{0}] [{1}] {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $level.ToUpperInvariant(), $message
        Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8
    } catch {}
}

function Redact-Raw($parsed) {
    try {
        $copy = $parsed | ConvertTo-Json -Depth 80 | ConvertFrom-Json
        $data = Get-Prop $copy "data" $null
        if ($null -ne $data) {
            foreach ($item in $data) {
                if ($null -ne $item.PSObject.Properties["b64_json"]) {
                    $item.b64_json = "<base64 omitted>"
                }
                if ([string]$item.url -match '^data:image/') { $item.url = "<base64 omitted>" }
            }
        }
        return $copy
    } catch {
        return "<raw response omitted>"
    }
}

function Normalize-Images($parsed, $apiPayload, [string]$prefix, [string]$base = "") {
    $images = New-Object System.Collections.ArrayList
    $data = Get-Prop $parsed "data" $null
    if ($null -eq $data) { return @() }

    $preferredFormat = [string](Get-Prop $apiPayload "output_format" "png")
    $downloadTimer = [Diagnostics.Stopwatch]::StartNew()
    $index = 1
    foreach ($item in $data) {
        $b64 = ([string](Get-Prop $item "b64_json" "")).Trim()
        $url = ([string](Get-Prop $item "url" "")).Trim()
        $fmt = [string](Get-Prop $item "output_format" $preferredFormat)
        $mime = Image-MimeType $fmt
        $encoded = if ($b64) { $b64 } else { $url }
        if ($encoded -match '^data:(image/(?:png|jpe?g|webp));base64,') {
            $mime = if ($Matches[1] -eq 'image/jpg') { 'image/jpeg' } else { $Matches[1].ToLowerInvariant() }
            $b64 = $encoded.Substring($Matches[0].Length)
        }
        $src = ""
        $saved = $null

        if ($b64.Length -gt 0) {
            $src = "data:{0};base64,{1}" -f $mime, $b64
            try {
                $saved = Save-ImageFromBase64 $b64 $mime $prefix $index
            } catch {
                Write-AppLog "warn" "保存图片失败：$($_.Exception.Message)"
            }
        } elseif ($url.Length -gt 0) {
            $uri = $null
            $resolved = if ($base) { [Uri]::TryCreate(([Uri]($base.TrimEnd('/') + '/')), $url, [ref]$uri) }
                else { [Uri]::TryCreate($url, [UriKind]::Absolute, [ref]$uri) }
            if (-not $resolved -or $uri.Scheme -notin @('http','https') -or $uri.UserInfo) { continue }
            $src = $uri.AbsoluteUri
            if ($SaveOutputs) {
                try {
                    $saved = Save-ProviderImage $src $prefix $index (15000 - [int]$downloadTimer.ElapsedMilliseconds)
                } catch {
                    Write-AppLog "warn" "第 $index 张图片未能保存（$($_.Exception.Message)）。已保留原图链接。"
                }
                if ($null -ne $saved) { $src = $saved.local_url; $mime = $saved.mime_type }
            }
        }

        if ($src.Length -gt 0) {
            $filename = "image-$index.$(Image-Ext $mime)"
            if ($null -ne $saved) { $filename = $saved.filename }
            [void]$images.Add([ordered]@{
                src = $src
                filename = $filename
                mime_type = $mime
                is_data_url = $src.StartsWith("data:")
                saved = ($null -ne $saved)
                local_url = $(if ($null -ne $saved) { $saved.local_url } else { "" })
                bytes = $(if ($null -ne $saved) { $saved.bytes } else { 0 })
            })
        }
        $index++
    }
    return @($images.ToArray())
}

function Compact-HistoryImages($images) {
    $result = New-Object System.Collections.ArrayList
    foreach ($image in $images) {
        [void]$result.Add([ordered]@{
            filename = [string](Get-Prop $image "filename" "")
            local_url = [string](Get-Prop $image "local_url" "")
            src = $(if (-not [string]::IsNullOrWhiteSpace([string](Get-Prop $image "local_url" ""))) { [string](Get-Prop $image "local_url" "") } elseif (-not [string]::IsNullOrWhiteSpace([string](Get-Prop $image "src" "")) -and -not ([string](Get-Prop $image "src" "")).StartsWith("data:")) { [string](Get-Prop $image "src" "") } else { "" })
            mime_type = [string](Get-Prop $image "mime_type" "")
            bytes = [int](Get-Prop $image "bytes" 0)
        })
    }
    return @($result.ToArray())
}

function Get-HistoryRecordByRequestId([string]$requestId) {
    $target = ($requestId + "").Trim()
    $found = $null
    if ([string]::IsNullOrWhiteSpace($target) -or -not (Test-Path -LiteralPath $HistoryFile)) { return $null }
    foreach ($line in (Get-Content -LiteralPath $HistoryFile -Encoding UTF8 -ErrorAction SilentlyContinue)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try {
            $item = $line | ConvertFrom-Json
            if ([string](Get-Prop $item "request_id" "") -eq $target) { $found = $item }
        } catch {}
    }
    return $found
}

function Write-HistoryLinesAtomic($lines, [string]$historyPath = $HistoryFile) {
    Ensure-Directory $OutputDir
    $tempPath = "$historyPath.tmp-$([Guid]::NewGuid().ToString('N'))"
    $backupPath = "$historyPath.old-$([Guid]::NewGuid().ToString('N'))"
    $content = @($lines) -join [Environment]::NewLine
    if (-not [string]::IsNullOrEmpty($content)) { $content += [Environment]::NewLine }
    try {
        [System.IO.File]::WriteAllText($tempPath, $content, [System.Text.UTF8Encoding]::new($false))
        if (Test-Path -LiteralPath $historyPath) {
            [System.IO.File]::Replace($tempPath, $historyPath, $backupPath, $true)
        } else {
            [System.IO.File]::Move($tempPath, $historyPath)
        }
    } finally {
        Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $backupPath -Force -ErrorAction SilentlyContinue
    }
}

function Restore-HistoryImage([string]$recordId, [int]$index) {
    if (-not (Test-Path -LiteralPath $HistoryFile)) { throw (New-HttpException 404 "这条生成记录已不存在。") }
    $lines = @(Get-Content -LiteralPath $HistoryFile -Encoding UTF8)
    for ($lineIndex = $lines.Count - 1; $lineIndex -ge 0; $lineIndex--) {
        try { $record = ConvertFrom-Json -InputObject $lines[$lineIndex] -ErrorAction Stop } catch { continue }
        if ($recordId -cne $record.request_id -and $recordId -cne $record.id) { continue }
        if ($record.status -ne 'success' -or $index -lt 0 -or $index -ge @($record.images).Count) { throw (New-HttpException 404 "这条记录中没有所选图片。") }
        $item = @($record.images)[$index]
        if ($item.local_url -match '^/outputs/([\w.-]+\.(?:png|webp|jpe?g))$' -and [IO.File]::Exists((Join-Path $OutputDir $Matches[1]))) {
            return [ordered]@{ ok = $true; image = $item }
        }
        if ([string]$item.src -notmatch '^https?://') { throw (New-HttpException 410 "原图文件已丢失，历史记录中也没有可取回的链接。") }
        # Only the stored URL is used. Recovery never starts another generation.
        $saved = Save-ProviderImage ([string]$item.src) 'restore' ($index + 1) 45000
        $image = [ordered]@{ src = $saved.local_url; local_url = $saved.local_url; filename = $saved.filename; bytes = $saved.bytes; mime_type = $saved.mime_type }
        $record.images = @($record.images)
        $record.images[$index] = $image
        try {
            $lines[$lineIndex] = To-JsonText $record 80
            Write-HistoryLinesAtomic $lines
        } catch {
            [IO.File]::Delete((Join-Path $OutputDir $saved.filename))
            throw (New-HttpException 500 "更新本地历史失败，请检查输出目录的写入权限。")
        }
        return [ordered]@{ ok = $true; image = $image }
    }
    throw (New-HttpException 404 "没有找到这条生成记录。")
}

function Save-HistoryInputImages($payload) {
    if (-not $SaveOutputs) { return @() }
    $sources = New-Object System.Collections.ArrayList
    $images = Get-Prop $payload "images" $null
    if ($null -ne $images) {
        foreach ($image in $images) {
            $value = ([string]$image).Trim()
            if ($value.StartsWith("data:image/")) { [void]$sources.Add($value) }
        }
    }
    $single = ([string](Get-Prop $payload "image" "")).Trim()
    if ($single.StartsWith("data:image/")) { [void]$sources.Add($single) }

    $savedImages = New-Object System.Collections.ArrayList
    $index = 1
    foreach ($source in $sources) {
        try {
            Assert-DataImageWithinLimit $source "历史参考图"
            $mime = "image/png"
            if ($source -match '^data:(image/[^;,]+)') { $mime = $Matches[1] }
            $saved = Save-ImageFromBase64 $source $mime "input" $index
            if ($null -ne $saved) {
                [void]$savedImages.Add([ordered]@{
                    filename = $saved.filename
                    local_url = $saved.local_url
                    src = $saved.local_url
                    mime_type = $mime
                    bytes = $saved.bytes
                })
            }
        } catch {
            Write-AppLog "warn" "保存历史参考图失败：$($_.Exception.Message)"
        }
        $index++
    }
    return @($savedImages.ToArray())
}

function Set-HistoryInputImages($payload, $images) {
    if ($payload -is [System.Collections.IDictionary]) {
        $payload["history_input_images"] = @($images)
    } elseif ($null -ne $payload.PSObject.Properties["history_input_images"]) {
        $payload.history_input_images = @($images)
    } else {
        $payload | Add-Member -NotePropertyName "history_input_images" -NotePropertyValue @($images) -Force
    }
}

function Write-HistoryRecord([string]$action, [string]$status, $payload, $result) {
    Ensure-Directory $OutputDir
    $requestId = [string](Get-Prop $payload "request_id" "")
    $previous = Get-HistoryRecordByRequestId $requestId
    $parentId = [string](Get-Prop $payload "parent_request_id" "")
    if ($null -ne $previous) {
        if ([string]::IsNullOrWhiteSpace($parentId)) { $parentId = [string](Get-Prop $previous "parent_request_id" "") }
        $revision = [int](Get-Prop $previous "revision" 1)
        $rootId = [string](Get-Prop $previous "root_request_id" $requestId)
    }
    $parent = Get-HistoryRecordByRequestId $parentId
    if ($null -eq $previous) {
        $revision = 1
        $rootId = $requestId
    }
    if ($null -eq $previous -and $null -ne $parent) {
        $revision = [int](Get-Prop $parent "revision" 1) + 1
        $rootId = [string](Get-Prop $parent "root_request_id" $parentId)
    }

    $images = @()
    $errorMessage = ""
    $elapsedMs = 0
    $sentOptions = $payload
    $httpStatus = 0
    $retrySafe = $false
    if ($null -ne $result) {
        $sentOptions = Get-Prop $result "request" $payload
        $images = Compact-HistoryImages (Get-Prop $result "images" @())
        $err = Get-Prop $result "error" $null
        if ($null -ne $err) {
            $errorMessage = [string](Get-Prop $err "message" "")
            $httpStatus = [int](Get-Prop $err "status" 0)
            $retrySafe = [bool](Get-Prop $result "retry_safe" $false)
        }
        $elapsedMs = [int](Get-Prop $result "elapsed_ms" 0)
    }
    $now = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    $record = [ordered]@{
        id = [string](Get-Prop $previous "id" ([Guid]::NewGuid().ToString("N")))
        request_id = $requestId
        root_request_id = $rootId
        parent_request_id = $parentId
        revision = $revision
        time = [string](Get-Prop $previous "time" $now)
        updated_at = $now
        action = $action
        status = $status
        prompt = [string](Get-Prop $payload "prompt" "")
        model = [string](Get-Prop $payload "model" $DefaultModel)
        size = [string](Get-Prop $payload "size" "")
        requested_count = [int](Get-Prop $payload "n" 1)
        quality = [string](Get-Prop $sentOptions "quality" "")
        complexity = ([string](Get-Prop $sentOptions "complexity" "")).Trim().ToLowerInvariant()
        background = [string](Get-Prop $sentOptions "background" "")
        output_format = [string](Get-Prop $sentOptions "output_format" "")
        request_mode = [string](Get-Prop $payload "request_mode" $RequestMode)
        image_count = @($images).Count
        images = @($images)
        input_images = @(Get-Prop $payload "history_input_images" @())
        error = $errorMessage
        http_status = $httpStatus
        retry_safe = $retrySafe
        outcome_unknown = ($status -eq "unknown")
        elapsed_ms = $elapsedMs
    }

    $lines = New-Object System.Collections.ArrayList
    $replaced = $false
    if (Test-Path -LiteralPath $HistoryFile) {
        foreach ($line in (Get-Content -LiteralPath $HistoryFile -Encoding UTF8)) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            $matches = $false
            try { $matches = ([string](Get-Prop ($line | ConvertFrom-Json) "request_id" "") -eq $requestId) } catch {}
            if ($matches) {
                if (-not $replaced) { [void]$lines.Add((To-JsonText $record 30)); $replaced = $true }
            } else {
                [void]$lines.Add($line)
            }
        }
    }
    if (-not $replaced) { [void]$lines.Add((To-JsonText $record 30)) }
    Write-HistoryLinesAtomic @($lines.ToArray())
    return $record
}

function Recover-InterruptedHistoryRecords([string]$historyPath = $HistoryFile) {
    if (-not (Test-Path -LiteralPath $historyPath)) { return }
    $lines = New-Object System.Collections.ArrayList
    $changed = $false
    foreach ($line in (Get-Content -LiteralPath $historyPath -Encoding UTF8)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try {
            $item = $line | ConvertFrom-Json
            $statusProperty = $item.PSObject.Properties["status"]
            $statusText = if ($null -ne $statusProperty) { [string]$statusProperty.Value } else { "" }
            if ($statusText -eq "processing") {
                $item.status = "unknown"
                $item | Add-Member -NotePropertyName "error" -NotePropertyValue "程序在上游请求结束前关闭，结果状态未知。为避免重复计费，ImageBot 不会自动重发。" -Force
                $item | Add-Member -NotePropertyName "retry_safe" -NotePropertyValue $false -Force
                $item | Add-Member -NotePropertyName "updated_at" -NotePropertyValue (Get-Date).ToString("yyyy-MM-dd HH:mm:ss") -Force
                $changed = $true
                [void]$lines.Add((To-JsonText $item 30))
            } else {
                [void]$lines.Add($line)
            }
        } catch { [void]$lines.Add($line) }
    }
    if ($changed) { Write-HistoryLinesAtomic @($lines.ToArray()) $historyPath }
    return $changed
}

function Set-HistoryInputContext($payload) {
    $requestId = ([string](Get-Prop $payload "request_id" "")).Trim()
    $previous = Get-HistoryRecordByRequestId $requestId
    $savedInputs = @(Get-Prop $previous "input_images" @())
    if ($savedInputs.Count -eq 0) { $savedInputs = @(Save-HistoryInputImages $payload) }
    Set-HistoryInputImages $payload $savedInputs
}

function Set-PayloadRequestId($payload) {
    $requestId = ([string](Get-Prop $payload "request_id" "")).Trim()
    if ($requestId.Length -lt 8 -or $requestId.Length -gt 100) { $requestId = [Guid]::NewGuid().ToString("N") }
    if ($payload -is [System.Collections.IDictionary]) {
        $payload["request_id"] = $requestId
    } elseif ($null -ne $payload.PSObject.Properties["request_id"]) {
        $payload.request_id = $requestId
    } else {
        $payload | Add-Member -NotePropertyName "request_id" -NotePropertyValue $requestId -Force
    }
    return $requestId
}

function Get-LocalRequestError($_error, [string]$requestId) {
    $status = Get-HttpExceptionStatus $_error.Exception
    $message = [string]$_error.Exception.Message
    $retrySafe = Test-RetrySafeUpstreamError $status $message
    return [ordered]@{
            error = [ordered]@{ message = $message; status = $status; request_id = $requestId; retry_safe = $retrySafe; outcome_unknown = ($status -eq 408 -or $status -ge 500) }
        elapsed_ms = 0
        retry_safe = $retrySafe
        outcome_unknown = ($status -eq 408 -or $status -ge 500)
        images = @()
    }
}

function Test-RetrySafeUpstreamError([int]$status, [string]$message) {
    if ($status -notin @(400, 422)) { return $false }
    $optionalField = '\b(quality|complexity|background|output_format|output_compression)\b'
    $rejection = '\b(unsupported|unknown|unrecognized|invalid|not supported|not allowed)\b'
    return ($message -match "(?i)$rejection.{0,60}$optionalField|$optionalField.{0,60}$rejection")
}

function Invoke-TrackedImageRequest($payload, [string]$endpoint, $apiPayload, [string]$action) {
    $requestId = Set-PayloadRequestId $payload
    $previous = Get-HistoryRecordByRequestId $requestId
    if ($null -ne $previous) {
        $previousStatus = [string](Get-Prop $previous "status" "")
        $safeRetry = [bool](Get-Prop $previous "retry_safe" $false)
        if ($previousStatus -eq "error" -and -not $safeRetry) {
            return [ordered]@{
                request_id = $requestId
                replayed = $true
                error = [ordered]@{ message = [string](Get-Prop $previous "error" "该请求之前失败。"); status = [int](Get-Prop $previous "http_status" 400); request_id = $requestId }
                retry_safe = $false
                images = @()
            }
        }
        if ($previousStatus -in @("success", "processing", "unknown")) {
            $existing = Invoke-Upstream $payload $endpoint $apiPayload $action
            if (-not [bool](Get-Prop $existing "pending" $false)) { return $existing }
            if ($previousStatus -ne "error") { return $existing }
        }
    }

    Set-HistoryInputContext $payload
    [void](Write-HistoryRecord $action "processing" $payload $null)
    if ($null -eq $script:ActiveRequestIds) { $script:ActiveRequestIds = @{} }
    $ownerToken = [Guid]::NewGuid().ToString("N")
    $script:ActiveRequestIds[$requestId] = $ownerToken
    if ($payload -is [System.Collections.IDictionary]) { $payload["request_owner"] = $ownerToken }
    else { $payload | Add-Member -NotePropertyName "request_owner" -NotePropertyValue $ownerToken -Force }
    $result = $null
    try {
        $result = Invoke-Upstream $payload $endpoint $apiPayload $action
    } catch {
        $result = Get-LocalRequestError $_ $requestId
    } finally {
        if ($script:ActiveRequestIds.ContainsKey($requestId) -and [string]$script:ActiveRequestIds[$requestId] -eq $ownerToken) {
            [void]$script:ActiveRequestIds.Remove($requestId)
        }
    }

    if ([bool](Get-Prop $result "pending" $false) -or [bool](Get-Prop $result "replayed" $false)) { return $result }
    $status = if ($null -ne (Get-Prop $result "error" $null)) {
        if ([bool](Get-Prop $result "outcome_unknown" $false)) { "unknown" } else { "error" }
    } else { "success" }
    if ($status -eq "success" -and @(Get-Prop $result "images" @()).Count -eq 0) {
        $status = "unknown"
        $result.outcome_unknown = $true
        $result.error = [ordered]@{ message = "上游已返回，但没有可识别的图片；结果状态未知。为避免重复计费，ImageBot 不会自动重发。"; status = 200; request_id = $requestId }
    }
    $record = Write-HistoryRecord $action $status $payload $result
    $result.root_request_id = $record.root_request_id
    $result.parent_request_id = $record.parent_request_id
    $result.revision = $record.revision
    return $result
}

function Get-HistoryRecords([int]$limit) {
    if (-not (Test-Path -LiteralPath $HistoryFile)) {
        return @()
    }
    $lines = @(Get-Content -LiteralPath $HistoryFile -Encoding UTF8)
    if ($lines.Count -gt $limit) {
        $lines = $lines[($lines.Count - $limit)..($lines.Count - 1)]
    }
    $items = New-Object System.Collections.ArrayList
    foreach ($line in $lines) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try {
            [void]$items.Add(($line | ConvertFrom-Json))
        } catch {}
    }
    $array = @($items.ToArray())
    [array]::Reverse($array)
    return @($array)
}

function Get-HistoryPage([string]$requestPath) {
    Add-Type -AssemblyName System.Web
    $uri = [Uri]("http://localhost" + $requestPath)
    $query = [System.Web.HttpUtility]::ParseQueryString($uri.Query)
    $limit = 50
    if ($null -ne $query["limit"]) {
        if (-not [int]::TryParse($query["limit"], [ref]$limit) -or $limit -lt 1) {
            throw (New-HttpException 400 "历史记录数量必须是正整数。")
        }
        $limit = [Math]::Min($limit, 1000)
    }
    $records = @(Get-HistoryRecords ([int]::MaxValue))
    return [ordered]@{
        items = @($records | Select-Object -First $limit)
        total = $records.Count
        has_more = ($records.Count -gt $limit)
    }
}

function Remove-HistoryRecord([string]$id) {
    $target = ($id + "").Trim()
    if ([string]::IsNullOrWhiteSpace($target)) {
        throw (New-HttpException 400 "历史记录 id 不能为空。")
    }
    if (-not (Test-Path -LiteralPath $HistoryFile)) {
        return [ordered]@{ ok = $true; removed = $false; remaining = 0 }
    }

    $remaining = New-Object System.Collections.ArrayList
    $removed = $false
    foreach ($line in (Get-Content -LiteralPath $HistoryFile -Encoding UTF8)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try {
            $item = $line | ConvertFrom-Json
            if ([string](Get-Prop $item "id" "") -eq $target) {
                $removed = $true
                continue
            }
        } catch {}
        [void]$remaining.Add($line)
    }

    Ensure-Directory $OutputDir
    Set-Content -LiteralPath $HistoryFile -Value @($remaining.ToArray()) -Encoding UTF8
    return [ordered]@{ ok = $true; removed = $removed; remaining = $remaining.Count }
}

function Clear-HistoryRecords {
    Ensure-Directory $OutputDir
    Set-Content -LiteralPath $HistoryFile -Value @() -Encoding UTF8
    return [ordered]@{ ok = $true; remaining = 0 }
}

function Get-AppImageFiles {
    if (-not (Test-Path -LiteralPath $OutputDir)) { return @() }
    return @(
        Get-ChildItem -LiteralPath $OutputDir -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '^\d{8}-\d{6}-(generate|edit|mock|input)-\d+-[a-f0-9]{8}\.(png|jpe?g|webp|gif|svg)$' }
    )
}

function Get-AppLogFiles {
    if (-not (Test-Path -LiteralPath $LogDir)) { return @() }
    return @(
        Get-ChildItem -LiteralPath $LogDir -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '^webui-\d{8}\.log$' }
    )
}

function Get-SpecificFileStats($files) {
    $items = @($files | Where-Object { $null -ne $_ })
    [long]$bytes = 0
    foreach ($file in $items) { $bytes += [long]$file.Length }
    return [ordered]@{ files = $items.Count; bytes = $bytes }
}

function Get-StorageSnapshot {
    $images = Get-SpecificFileStats (Get-AppImageFiles)
    $logs = Get-SpecificFileStats (Get-AppLogFiles)
    $historyCount = 0
    if (Test-Path -LiteralPath $HistoryFile) {
        $historyCount = @(
            Get-Content -LiteralPath $HistoryFile -Encoding UTF8 -ErrorAction SilentlyContinue |
                Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
        ).Count
    }
    return [ordered]@{
        ok = $true
        images = $images
        logs = $logs
        history_records = $historyCount
        total_bytes = ([long]$images.bytes + [long]$logs.bytes)
        history_file = $HistoryFile
    }
}

function Export-HistoryData {
    $records = @(Get-HistoryRecords 10000)
    return [ordered]@{
        ok = $true
        exported_at = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
        version = $AppVersion
        settings = [ordered]@{
            base_url = $BaseUrl
            model = $DefaultModel
            timeout_sec = $TimeoutSec
            request_mode = $RequestMode
            mock = $MockMode
            api_key_included = $false
        }
        records = $records
    }
}

function Clear-Storage([string]$target) {
    $name = ($target + "").Trim().ToLowerInvariant()
    if ($name -eq "history") {
        [void](Clear-HistoryRecords)
    } elseif ($name -eq "images") {
        foreach ($file in @(Get-AppImageFiles)) {
            Remove-Item -LiteralPath $file.FullName -Force -ErrorAction Stop
        }
        [void](Clear-HistoryRecords)
    } elseif ($name -eq "logs") {
        foreach ($file in @(Get-AppLogFiles)) {
            Remove-Item -LiteralPath $file.FullName -Force -ErrorAction Stop
        }
    } elseif ($name -eq "all") {
        foreach ($file in @(Get-AppImageFiles)) { Remove-Item -LiteralPath $file.FullName -Force -ErrorAction Stop }
        foreach ($file in @(Get-AppLogFiles)) { Remove-Item -LiteralPath $file.FullName -Force -ErrorAction Stop }
        [void](Clear-HistoryRecords)
    } else {
        throw (New-HttpException 400 "不支持的清理类型。")
    }
    return [ordered]@{
        ok = $true
        cleared = $name
        storage = (Get-StorageSnapshot)
    }
}

function Get-RecentLogLines([int]$limit) {
    if (-not (Test-Path -LiteralPath $LogFile)) { return @() }
    $lines = @(Get-Content -LiteralPath $LogFile -Encoding UTF8 -Tail $limit)
    return @($lines)
}

function Handle-ConfigSave($payload) {
    $base = Normalize-BaseUrl ([string](Get-Prop $payload "base_url" $BaseUrl))
    $key = Resolve-RequestApiKey $payload $base
    $model = ([string](Get-Prop $payload "model" $DefaultModel)).Trim()
    $timeout = Get-RequestInt $payload "timeout_sec" $TimeoutSec 10 1800 "超时"
    $mock = Get-Prop $payload "mock" $MockMode
    $requestMode = ([string](Get-Prop $payload "request_mode" $RequestMode)).Trim().ToLowerInvariant()

    if ([string]::IsNullOrWhiteSpace($base)) {
        throw (New-HttpException 400 "Base URL 不能为空。")
    }
    if (-not ($base.StartsWith("http://") -or $base.StartsWith("https://"))) {
        throw (New-HttpException 400 "Base URL 必须以 http:// 或 https:// 开头。")
    }
    if ([string]::IsNullOrWhiteSpace($model)) {
        throw (New-HttpException 400 "模型不能为空。")
    }
    if ($requestMode -notin @("auto", "basic", "full")) { $requestMode = "auto" }

    $mockText = if (($mock -eq $true) -or ([string]$mock).Trim().ToLowerInvariant() -in @("1", "true", "yes", "on")) { "1" } else { "0" }
    $values = [ordered]@{
        OPENAI_BASE_URL = $base
        OPENAI_API_KEY = $key
        OPENAI_IMAGE_MODEL = $model
        IMAGE_WEBUI_TIMEOUT = [string]$timeout
        IMAGE_WEBUI_MOCK = $mockText
        IMAGEBOT_REQUEST_MODE = $requestMode
    }
    Save-ConfigValues $values
    Write-AppLog "info" "config saved base=$BaseUrl model=$DefaultModel timeout=$TimeoutSec mock=$MockMode key_present=$(-not [string]::IsNullOrWhiteSpace($ApiKey))"
    return [ordered]@{ ok = $true; message = "配置已保存。"; config = (Get-ConfigSnapshot) }
}

function Handle-Diagnostics($payload) {
    $base = Normalize-BaseUrl ([string](Get-Prop $payload "base_url" $BaseUrl))
    $key = Resolve-RequestApiKey $payload $base
    $model = ([string](Get-Prop $payload "model" $DefaultModel)).Trim()
    if ([string]::IsNullOrWhiteSpace($model)) { $model = $DefaultModel }

    $checks = New-Object System.Collections.ArrayList
    [void]$checks.Add([ordered]@{ name = "Base URL"; ok = (-not [string]::IsNullOrWhiteSpace($base)); value = $base })
    [void]$checks.Add([ordered]@{ name = "API Key"; ok = ((-not [string]::IsNullOrWhiteSpace($key)) -or $MockMode); value = $(if (-not [string]::IsNullOrWhiteSpace($key)) { Mask-Secret $key } elseif ($MockMode) { "Mock 模式" } else { "未配置" }) })
    [void]$checks.Add([ordered]@{ name = "模型"; ok = (-not [string]::IsNullOrWhiteSpace($model)); value = $model })
    [void]$checks.Add([ordered]@{ name = "服务端超时"; ok = ($TimeoutSec -ge 120); value = "$TimeoutSec 秒" })
    [void]$checks.Add([ordered]@{ name = "输出目录"; ok = (Test-Path -LiteralPath $OutputDir); value = $OutputDir })
    [void]$checks.Add([ordered]@{ name = "/v1/models"; ok = $true; value = "未执行网络连接测试；需要时点击测试连接。" })

    return [ordered]@{
        ok = $true
        generated_at = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
        config = [ordered]@{
            base_url = $BaseUrl
            model = $DefaultModel
            timeout_sec = $TimeoutSec
            mock = $MockMode
            has_api_key = (-not [string]::IsNullOrWhiteSpace($ApiKey))
            output_dir = $OutputDir
            log_dir = $LogDir
        }
        effective_request = [ordered]@{
            base_url = $base
            api_key = (Mask-Secret $key)
            model = $model
        }
        checks = @($checks.ToArray())
        recent_logs = @()
    }
}

function Get-ConfigWarnings {
    $warnings = New-Object System.Collections.ArrayList
    if (($BaseUrlRaw + "").Trim().ToLowerInvariant().EndsWith("/v1")) {
        [void]$warnings.Add("OPENAI_BASE_URL 已自动去掉末尾 /v1。配置里建议填写根地址。")
    }
    if ([string]::IsNullOrWhiteSpace($ApiKey) -and -not $MockMode) {
        [void]$warnings.Add("OPENAI_API_KEY 为空。真实请求会失败；可先设置 IMAGE_WEBUI_MOCK=1 测试界面。")
    }
    if ($SaveOutputs -and -not (Test-Path -LiteralPath $OutputDir)) {
        [void]$warnings.Add("输出目录将在首次保存时自动创建。")
    }
    if ($ForceResponseFormat -or $IncludeStreamFlag) {
        [void]$warnings.Add("已启用图片接口兼容字段开关；如果生成卡住，建议先关闭 IMAGE_WEBUI_FORCE_RESPONSE_FORMAT 和 IMAGE_WEBUI_INCLUDE_STREAM_FLAG。")
    }
    return @($warnings.ToArray())
}

function Get-ConfigSnapshot {
    $presets = @(Get-ModelPresets)
    $capabilities = [ordered]@{}
    foreach ($modelName in @($presets) + @($DefaultModel)) {
        if (-not [string]::IsNullOrWhiteSpace($modelName)) {
            $capabilities[$modelName] = Get-ImageModelCapabilities $modelName
        }
    }
    return [ordered]@{
        app = "GPT Image Web UI"
        version = $AppVersion
        pid = $PID
        base_url = $BaseUrl
        base_url_raw = $BaseUrlRaw
        model = $DefaultModel
        host = $HostName
        port = $Port
        timeout_sec = $TimeoutSec
        no_browser = $NoBrowser
        has_api_key = (-not [string]::IsNullOrWhiteSpace($ApiKey))
        api_key_masked = (Mask-Secret $ApiKey)
        output_dir = $OutputDir
        save_outputs = $SaveOutputs
        log_dir = $LogDir
        max_upload_mb = $MaxUploadMB
        max_body_mb = $MaxBodyMB
        mock = $MockMode
        force_response_format = $ForceResponseFormat
        include_stream_flag = $IncludeStreamFlag
        request_mode = $RequestMode
        model_presets = $presets
        model_capabilities = $capabilities
        warnings = @(Get-ConfigWarnings)
    }
}

function Get-ModelPresets {
    $raw = ConfigValue "IMAGEBOT_MODEL_PRESETS" ""
    $presets = New-Object System.Collections.ArrayList
    foreach ($name in @("gpt-image-2.6-super", "gpt-image-2-super", "gpt-image-2.6-flare", "gpt-image-2.6-sunburst", "gpt-image-2.5-flare", "gpt-image-2.5-flare-2026-09-08", "gpt-image-2.5-sunburst", "gpt-image-2.5-sunburst-2026-09-08", "gpt-image-2")) {
        [void]$presets.Add($name)
    }
    foreach ($name in @($raw -split "," | ForEach-Object { $_.Trim() } | Where-Object { $_.Length -gt 0 })) {
        if ($name -eq "gpt-image-2.5") { continue }
        if (-not $presets.Contains($name)) { [void]$presets.Add($name) }
    }
    return @($presets.ToArray())
}

function Get-ImageModelCapabilities([string]$model) {
    $name = ($model + "").Trim().ToLowerInvariant()
    $super = $name -in @("gpt-image-2.6-super", "gpt-image-2-super")
    $image26 = $name -match '^gpt-image-2\.6-(flare|sunburst)$'
    $image25 = $name -match '^gpt-image-2\.5-(flare|sunburst)(-\d{4}-\d{2}-\d{2})?$'
    $image2 = $name -match '^gpt-image-2(-\d{4}-\d{2}-\d{2})?$'
    $image1 = $name -match '^gpt-image-1(\.5|-mini)?(-\d{4}-\d{2}-\d{2})?$'
    $qualities = @("auto", "low", "medium", "high")
    if ($image26 -or $image25) { $qualities += @("xhigh", "max") }
    $sizes = $null
    if ($image26 -or $image25 -or $image2) {
        $sizes = [ordered]@{ multiple_of = 16; max_side = 3840; max_ratio = 3; min_pixels = 655360; max_pixels = 8294400 }
    }
    return [ordered]@{
        known = ($super -or $image26 -or $image25 -or $image2 -or $image1)
        prefer_basic = $super
        qualities = $qualities
        supports_complexity = $image26
        complexities = @(if ($image26) { "low"; "medium"; "high" })
        default_complexity = $(if ($image26) { "high" } else { "" })
        output_formats = @("png", "jpeg", "webp")
        size_constraints = $sizes
    }
}

function Test-GptImageModel([string]$model) {
    return $null -ne (Get-ImageModelCapabilities $model).size_constraints
}

function Assert-ImageSize([string]$model, [string]$size) {
    $value = ($size + "").Trim().ToLowerInvariant()
    $limits = (Get-ImageModelCapabilities $model).size_constraints
    if ([string]::IsNullOrWhiteSpace($value) -or $value -eq "auto" -or $null -eq $limits) { return }
    if ($value -notmatch '^(\d{2,4})x(\d{2,4})$') {
        throw (New-HttpException 400 "图片尺寸应填写“宽x高”，例如 1536x864。")
    }
    $width = [int]$Matches[1]
    $height = [int]$Matches[2]
    if ($width -eq 0 -or $height -eq 0) { throw (New-HttpException 400 "图片宽高必须大于零。") }
    $pixels = [long]$width * [long]$height
    $ratio = [double][Math]::Max($width, $height) / [double][Math]::Min($width, $height)
    if (($width % $limits.multiple_of) -ne 0 -or ($height % $limits.multiple_of) -ne 0 -or [Math]::Max($width, $height) -gt $limits.max_side -or $ratio -gt $limits.max_ratio -or $pixels -lt $limits.min_pixels -or $pixels -gt $limits.max_pixels) {
        throw (New-HttpException 400 "GPT Image 尺寸需满足：宽高为 16 的倍数、最长边不超过 3840、比例不超过 3:1、总像素为 655360 至 8294400。")
    }
}

function Assert-ImageQuality([string]$model, [string]$quality) {
    $value = ($quality + "").Trim().ToLowerInvariant()
    $capabilities = Get-ImageModelCapabilities $model
    if ($value.Length -gt 0 -and $capabilities.known -and $value -notin $capabilities.qualities) {
        throw (New-HttpException 400 "当前模型不支持此清晰度，可选值：$($capabilities.qualities -join ', ')。")
    }
}

function Assert-ImageComplexity([string]$model, [string]$complexity) {
    $value = ($complexity + "").Trim().ToLowerInvariant()
    if ($value.Length -eq 0) { return }
    if ($value -notin @("low", "medium", "high")) {
        throw (New-HttpException 400 "复杂度可选值为 low、medium、high，留空使用模型默认值。")
    }
    $capabilities = Get-ImageModelCapabilities $model
    if ($capabilities.known -and -not $capabilities.supports_complexity) {
        throw (New-HttpException 400 "当前模型不支持复杂度设置，请选择 GPT Image 2.6 Flare/Sunburst，或清空复杂度。")
    }
}

function Apply-RequestCompatibility($apiPayload, [string]$mode = "") {
    $effectiveMode = ([string]$mode).Trim().ToLowerInvariant()
    if ([string]::IsNullOrWhiteSpace($effectiveMode)) { $effectiveMode = $RequestMode }
    if ($effectiveMode -eq "basic" -or ($effectiveMode -eq "auto" -and (Get-ImageModelCapabilities $apiPayload.model).prefer_basic)) {
        foreach ($name in @("quality", "complexity", "background", "output_format", "output_compression")) {
            [void]$apiPayload.Remove($name)
        }
    } else {
        Assert-ImageQuality $apiPayload.model $apiPayload.quality
        Assert-ImageComplexity $apiPayload.model $apiPayload.complexity
    }
}

function Get-ImageRequestOptions($payload, [string]$model) {
    $options = New-CompactHashtable @{
        model = $model
        quality = ([string](Get-Prop $payload "quality" "")).Trim().ToLowerInvariant()
        complexity = ([string](Get-Prop $payload "complexity" "")).Trim().ToLowerInvariant()
        background = (Get-Prop $payload "background" $null)
        output_format = (Get-Prop $payload "output_format" $null)
        output_compression = (Get-Prop $payload "output_compression" $null)
    }
    Apply-RequestCompatibility $options ([string](Get-Prop $payload "request_mode" $RequestMode))
    if ($options.ContainsKey("output_compression")) { $options.output_compression = Get-RequestInt $options "output_compression" 100 0 100 "Output Compression" }
    Add-OptionalImageFields $options $payload
    return $options
}

function Compare-VersionText([string]$left, [string]$right) {
    $a = (($left + "").Trim().TrimStart([char[]]@("v", "V")) -split "[\.-]")
    $b = (($right + "").Trim().TrimStart([char[]]@("v", "V")) -split "[\.-]")
    $max = [Math]::Max($a.Count, $b.Count)
    for ($i = 0; $i -lt $max; $i++) {
        $ai = 0
        $bi = 0
        if ($i -lt $a.Count) { [void][int]::TryParse(([string]$a[$i]), [ref]$ai) }
        if ($i -lt $b.Count) { [void][int]::TryParse(([string]$b[$i]), [ref]$bi) }
        if ($ai -gt $bi) { return 1 }
        if ($ai -lt $bi) { return -1 }
    }
    return 0
}

function Invoke-HttpGetText([string]$url, [int]$timeoutSec = 20) {
    $request = [System.Net.HttpWebRequest]::Create($url)
    $request.Method = "GET"
    $request.Accept = "application/vnd.github+json, application/json, text/plain, */*"
    $request.UserAgent = "ImageBot/$AppVersion"
    $request.Timeout = $timeoutSec * 1000
    $request.ReadWriteTimeout = $timeoutSec * 1000
    $request.KeepAlive = $false
    $response = $null
    $reader = $null
    try {
        $response = [System.Net.HttpWebResponse]$request.GetResponse()
        $reader = New-Object System.IO.StreamReader($response.GetResponseStream(), [System.Text.Encoding]::UTF8)
        return $reader.ReadToEnd()
    } finally {
        if ($null -ne $reader) { $reader.Close() }
        if ($null -ne $response) { $response.Close() }
    }
}

function Invoke-HttpDownloadFile([string]$url, [string]$destination, [int]$timeoutSec = 180) {
    $request = [System.Net.HttpWebRequest]::Create($url)
    $request.Method = "GET"
    $request.Accept = "application/zip, application/octet-stream, */*"
    $request.UserAgent = "ImageBot/$AppVersion"
    $request.Timeout = $timeoutSec * 1000
    $request.ReadWriteTimeout = $timeoutSec * 1000
    $request.KeepAlive = $false
    $response = $null
    $inputStream = $null
    $fileStream = $null
    try {
        $response = [System.Net.HttpWebResponse]$request.GetResponse()
        $inputStream = $response.GetResponseStream()
        $fileStream = [System.IO.File]::Create($destination)
        $buffer = New-Object byte[] 65536
        while ($true) {
            $read = $inputStream.Read($buffer, 0, $buffer.Length)
            if ($read -le 0) { break }
            $fileStream.Write($buffer, 0, $read)
        }
    } finally {
        if ($null -ne $fileStream) { $fileStream.Close() }
        if ($null -ne $inputStream) { $inputStream.Close() }
        if ($null -ne $response) { $response.Close() }
    }
}

function Get-LatestReleaseTagFromRedirect {
    $url = "https://github.com/$UpdateRepo/releases/latest"
    $request = [System.Net.HttpWebRequest]::Create($url)
    $request.Method = "GET"
    $request.UserAgent = "ImageBot/$AppVersion"
    $request.Accept = "text/html, */*"
    $request.AllowAutoRedirect = $false
    $request.Timeout = 20000
    $request.ReadWriteTimeout = 20000
    $response = $null
    try {
        $response = [System.Net.HttpWebResponse]$request.GetResponse()
        $location = [string]$response.Headers["Location"]
        if ([string]::IsNullOrWhiteSpace($location)) { return "" }
        $idx = $location.LastIndexOf("/tag/")
        if ($idx -lt 0) { return "" }
        return $location.Substring($idx + 5).Trim("/")
    } finally {
        if ($null -ne $response) { $response.Close() }
    }
}

function Get-UpdateInfo {
    $apiUrl = "https://api.github.com/repos/$UpdateRepo/releases/latest"
    $release = $null
    try {
        $text = Invoke-HttpGetText $apiUrl 20
        $release = $text | ConvertFrom-Json
    } catch {
        $release = $null
    }

    $latest = ""
    if ($null -ne $release) {
        $latest = ([string](Get-Prop $release "tag_name" "")).Trim()
    }
    if ([string]::IsNullOrWhiteSpace($latest)) {
        $latest = Get-LatestReleaseTagFromRedirect
    }
    if ([string]::IsNullOrWhiteSpace($latest)) {
        throw (New-HttpException 502 "没有读取到最新版本号。")
    }

    $asset = $null
    if ($null -ne $release) {
        foreach ($item in (Get-Prop $release "assets" @())) {
            $name = [string](Get-Prop $item "name" "")
            if ($name.ToLowerInvariant().EndsWith(".zip") -and $name.ToLowerInvariant().Contains("imagebot")) {
                $asset = $item
                break
            }
        }
        foreach ($item in (Get-Prop $release "assets" @())) {
            if ($null -ne $asset) { break }
            $name = [string](Get-Prop $item "name" "")
            if ($name.ToLowerInvariant().EndsWith(".zip")) {
                $asset = $item
                break
            }
        }
    }

    $assetName = ""
    $assetUrl = ""
    $assetSize = 0
    $assetDigest = ""
    $checksumUrl = ""
    if ($null -ne $asset) {
        $assetName = [string](Get-Prop $asset "name" "")
        $assetUrl = [string](Get-Prop $asset "browser_download_url" "")
        $assetSize = [int](Get-Prop $asset "size" 0)
        $assetDigest = [string](Get-Prop $asset "digest" "")
        foreach ($item in (Get-Prop $release "assets" @())) {
            $name = [string](Get-Prop $item "name" "")
            if ($name -eq "$assetName.sha256") {
                $checksumUrl = [string](Get-Prop $item "browser_download_url" "")
                break
            }
        }
    } else {
        $assetName = "ImageBot-$latest.zip"
        $assetUrl = "https://github.com/$UpdateRepo/releases/download/$latest/$assetName"
        $checksumUrl = "$assetUrl.sha256"
    }

    $cmp = Compare-VersionText $latest $AppVersion
    return [ordered]@{
        ok = $true
        current_version = $AppVersion
        latest_version = $latest
        update_available = ($cmp -gt 0)
        release_name = $(if ($null -ne $release) { [string](Get-Prop $release "name" "") } else { "ImageBot $latest" })
        release_url = $(if ($null -ne $release) { [string](Get-Prop $release "html_url" "") } else { "https://github.com/$UpdateRepo/releases/tag/$latest" })
        published_at = $(if ($null -ne $release) { [string](Get-Prop $release "published_at" "") } else { "" })
        body = $(if ($null -ne $release) { [string](Get-Prop $release "body" "") } else { "" })
        asset_name = $assetName
        asset_url = $assetUrl
        asset_size = $assetSize
        asset_digest = $assetDigest
        checksum_url = $checksumUrl
    }
}

function Read-ZipEntryBytes([string]$zipPath, [string]$entryName) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [System.IO.Compression.ZipFile]::OpenRead($zipPath)
    try {
        $entry = $zip.Entries | Where-Object { (($_.FullName -replace "\\", "/") -eq $entryName) } | Select-Object -First 1
        if ($null -eq $entry) { return $null }
        $stream = $entry.Open()
        $memory = New-Object System.IO.MemoryStream
        try {
            $stream.CopyTo($memory)
            return $memory.ToArray()
        } finally {
            $memory.Close()
            $stream.Close()
        }
    } finally {
        $zip.Dispose()
    }
}

function Handle-UpdateCheck {
    return Get-UpdateInfo
}

function Get-UpdateFileNames {
    return @(
        "openai_images_webui_no_python_config.ps1",
        "webui_index.html",
        "README.md",
        "LICENSE",
        "config.example.ini",
        "启动图片WebUI-独立Config版.bat",
        "发布说明.txt",
        "ImageBot.exe"
    )
}

function Get-RequiredUpdateFileNames {
    return @(
        "openai_images_webui_no_python_config.ps1",
        "webui_index.html",
        "README.md",
        "LICENSE",
        "config.example.ini",
        "启动图片WebUI-独立Config版.bat",
        "发布说明.txt"
    )
}

function Set-ProgramFileAtomically([string]$source, [string]$target) {
    $suffix = [Guid]::NewGuid().ToString("N")
    $temp = "$target.imagebot-new-$suffix"
    $replaceBackup = "$target.imagebot-old-$suffix"
    try {
        [System.IO.File]::Copy($source, $temp, $true)
        if (Test-Path -LiteralPath $target) {
            [System.IO.File]::Replace($temp, $target, $replaceBackup, $true)
        } else {
            [System.IO.File]::Move($temp, $target)
        }
    } finally {
        Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $replaceBackup -Force -ErrorAction SilentlyContinue
    }
}

function Get-ExpectedUpdateHash($info) {
    $digest = ([string](Get-Prop $info "asset_digest" "")).Trim().ToLowerInvariant()
    if ($digest -match '^sha256:([a-f0-9]{64})$') {
        return $Matches[1]
    }

    $checksumUrl = ([string](Get-Prop $info "checksum_url" "")).Trim()
    if ([string]::IsNullOrWhiteSpace($checksumUrl)) {
        throw (New-HttpException 502 "更新包缺少 SHA-256 校验文件，已停止更新。")
    }
    if (-not $checksumUrl.StartsWith("https://github.com/$UpdateRepo/releases/download/")) {
        throw (New-HttpException 502 "更新校验地址不在预期仓库内，已停止更新。")
    }
    try {
        $checksumText = Invoke-HttpGetText $checksumUrl 30
    } catch {
        throw (New-HttpException 502 "无法下载更新校验文件：$($_.Exception.Message)")
    }
    if ($checksumText -notmatch '(?i)([a-f0-9]{64})') {
        throw (New-HttpException 502 "更新校验文件格式不正确，已停止更新。")
    }
    return $Matches[1].ToLowerInvariant()
}

function Get-LatestCompletedUpdateBackup {
    $updateRoot = Join-Path $ScriptDir ".updates"
    if (-not (Test-Path -LiteralPath $updateRoot)) { return $null }
    $allowedNames = @{}
    foreach ($name in (Get-UpdateFileNames)) { $allowedNames[[string]$name] = $true }
    foreach ($dir in @(Get-ChildItem -LiteralPath $updateRoot -Directory -Filter "backup-*" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)) {
        $manifestPath = Join-Path $dir.FullName "update-manifest.json"
        if (-not (Test-Path -LiteralPath $manifestPath)) { continue }
        try {
            $manifest = Get-Content -Raw -LiteralPath $manifestPath -Encoding UTF8 | ConvertFrom-Json
            if ([string](Get-Prop $manifest "status" "") -ne "completed") { continue }
            if ([string]::IsNullOrWhiteSpace([string](Get-Prop $manifest "previous_version" ""))) { continue }
            $files = @($manifest.files)
            if ($files.Count -eq 0) { continue }
            $createdNames = @{}
            $valid = $true
            foreach ($name in @($manifest.created_files)) {
                $text = [string]$name
                if (-not $allowedNames.ContainsKey($text)) { $valid = $false; break }
                $createdNames[$text] = $true
            }
            if (-not $valid) { continue }
            foreach ($name in $files) {
                $text = [string]$name
                if (-not $allowedNames.ContainsKey($text)) { $valid = $false; break }
                if (-not $createdNames.ContainsKey($text) -and -not (Test-Path -LiteralPath (Join-Path $dir.FullName $text))) {
                    $valid = $false
                    break
                }
            }
            if ($valid) {
                return [pscustomobject]@{ directory = $dir.FullName; manifest_path = $manifestPath; manifest = $manifest }
            }
        } catch {}
    }
    return $null
}

function Handle-UpdateStatus {
    $backup = Get-LatestCompletedUpdateBackup
    $pendingLauncher = Test-Path -LiteralPath (Join-Path (Join-Path $ScriptDir ".updates") "pending-launcher\ImageBot.exe")
    if ($null -eq $backup) {
        return [ordered]@{ ok = $true; rollback_available = $false; launcher_update_pending = $pendingLauncher }
    }
    return [ordered]@{
        ok = $true
        rollback_available = $true
        previous_version = [string](Get-Prop $backup.manifest "previous_version" "")
        installed_version = [string](Get-Prop $backup.manifest "installed_version" "")
        created_at = [string](Get-Prop $backup.manifest "created_at" "")
        launcher_update_pending = $pendingLauncher
    }
}

function Handle-UpdateApply($payload) {
    $info = Get-UpdateInfo
    if (-not $info.update_available) {
        return [ordered]@{ ok = $true; updated = $false; message = "当前已经是最新版。"; update = $info }
    }
    if ([string]::IsNullOrWhiteSpace([string]$info.asset_url)) {
        throw (New-HttpException 502 "最新版本没有可下载的 zip 发布包。")
    }
    if (-not ([string]$info.asset_url).StartsWith("https://github.com/$UpdateRepo/releases/download/")) {
        throw (New-HttpException 502 "更新包地址不在预期仓库内，已停止更新。")
    }

    $updateRoot = Join-Path $ScriptDir ".updates"
    Ensure-Directory $updateRoot
    $stamp = "{0}-{1}" -f (Get-Date -Format "yyyyMMdd-HHmmss"), ([Guid]::NewGuid().ToString("N").Substring(0, 8))
    $downloadPath = Join-Path $updateRoot ("ImageBot-update-$stamp.zip")
    $stageDir = Join-Path $updateRoot ("stage-$stamp")
    $backupDir = Join-Path $updateRoot ("backup-$stamp")
    Ensure-Directory $stageDir
    Ensure-Directory $backupDir

    $keepBackup = $false
    try {
    Invoke-HttpDownloadFile ([string]$info.asset_url) $downloadPath 240
    $expectedHash = Get-ExpectedUpdateHash $info
    $actualHash = (Get-FileHash -LiteralPath $downloadPath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actualHash -ne $expectedHash) {
        throw (New-HttpException 502 "更新包完整性校验失败，已停止更新。")
    }

    $keyBytes = Read-ZipEntryBytes $downloadPath "config.ini"
    if ($null -eq $keyBytes) {
        throw (New-HttpException 502 "更新包缺少 config.ini，已停止更新。")
    }
    $configText = [System.Text.Encoding]::UTF8.GetString($keyBytes)
    if ($configText -notmatch '(?m)^\uFEFF?\s*OPENAI_API_KEY\s*=\s*$' -or $configText -match "sk-[A-Za-z0-9_-]{12,}") {
        throw (New-HttpException 502 "更新包内的接口密钥配置不安全，已停止更新。")
    }

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [System.IO.Compression.ZipFile]::OpenRead($downloadPath)
    try {
        foreach ($name in (Get-UpdateFileNames)) {
            $entry = $zip.Entries | Where-Object { (($_.FullName -replace "\\", "/") -eq $name) } | Select-Object -First 1
            if ($null -eq $entry) { continue }
            $stagePath = Join-Path $stageDir $name
            $input = $entry.Open()
            $output = $null
            try {
                $output = [System.IO.File]::Create($stagePath)
                $input.CopyTo($output)
            } finally {
                if ($null -ne $output) { $output.Close() }
                $input.Close()
            }
        }
    } finally {
        $zip.Dispose()
    }

    foreach ($name in (Get-RequiredUpdateFileNames)) {
        if (-not (Test-Path -LiteralPath (Join-Path $stageDir $name))) {
            throw (New-HttpException 502 "更新包缺少程序文件：$name")
        }
    }
    $stagedScript = Get-Content -Raw -LiteralPath (Join-Path $stageDir "openai_images_webui_no_python_config.ps1") -Encoding UTF8
    $expectedVersionPattern = '\$AppVersion\s*=\s*"' + [regex]::Escape([string]$info.latest_version) + '"'
    if ($stagedScript -notmatch $expectedVersionPattern) {
        throw (New-HttpException 502 "更新包版本与发布版本不一致，已停止更新。")
    }

    $updatedFiles = New-Object System.Collections.ArrayList
    $createdFiles = New-Object System.Collections.ArrayList
    $skippedFiles = New-Object System.Collections.ArrayList
    $pendingFiles = New-Object System.Collections.ArrayList
    $pendingLauncherDir = Join-Path $updateRoot "pending-launcher"
    try {
        foreach ($name in (Get-UpdateFileNames)) {
            $source = Join-Path $stageDir $name
            if (-not (Test-Path -LiteralPath $source)) { continue }
            $target = [System.IO.Path]::GetFullPath((Join-Path $ScriptDir $name))
            $scriptRoot = [System.IO.Path]::GetFullPath($ScriptDir).TrimEnd([char[]]@([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar)) + [System.IO.Path]::DirectorySeparatorChar
            if (-not $target.StartsWith($scriptRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
                throw (New-HttpException 500 "更新目标路径异常：$name")
            }

            if ($name -eq "ImageBot.exe" -and (Test-Path -LiteralPath $target)) {
                if ($env:IMAGEBOT_LAUNCHER -eq "1") {
                    Ensure-Directory $pendingLauncherDir
                    Set-ProgramFileAtomically $source (Join-Path $pendingLauncherDir $name)
                    [void]$pendingFiles.Add($name)
                } else {
                    Copy-Item -LiteralPath $target -Destination (Join-Path $backupDir $name) -Force
                    Set-ProgramFileAtomically $source $target
                    [void]$updatedFiles.Add($name)
                }
                continue
            }
            if (Test-Path -LiteralPath $target) {
                Copy-Item -LiteralPath $target -Destination (Join-Path $backupDir $name) -Force
            } else {
                [void]$createdFiles.Add($name)
            }
            Set-ProgramFileAtomically $source $target
            [void]$updatedFiles.Add($name)
        }
    } catch {
        $replaceError = $_.Exception.Message
        $restoreNames = @($updatedFiles.ToArray())
        [array]::Reverse($restoreNames)
        foreach ($name in $restoreNames) {
            $target = Join-Path $ScriptDir $name
            $backup = Join-Path $backupDir $name
            try {
                if (Test-Path -LiteralPath $backup) {
                    Set-ProgramFileAtomically $backup $target
                } elseif (Test-Path -LiteralPath $target) {
                    Remove-Item -LiteralPath $target -Force
                }
            } catch {}
        }
        throw (New-HttpException 500 "更新文件替换失败，已自动恢复原版本：$replaceError")
    }

    if ($updatedFiles.Count -eq 0) {
        throw (New-HttpException 502 "更新包没有可更新的程序文件。")
    }
    $keepBackup = $true

    $manifest = [ordered]@{
        status = "completed"
        created_at = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
        previous_version = $AppVersion
        installed_version = [string]$info.latest_version
        package_sha256 = $actualHash
        files = @($updatedFiles.ToArray())
        created_files = @($createdFiles.ToArray())
        skipped_files = @($skippedFiles.ToArray())
        pending_files = @($pendingFiles.ToArray())
    }
    Set-Content -LiteralPath (Join-Path $backupDir "update-manifest.json") -Value (To-JsonText $manifest 20) -Encoding UTF8

    try {
        $script:IndexHtmlTemplate = Get-Content -Raw -LiteralPath (Join-Path $ScriptDir "webui_index.html") -Encoding UTF8
        $script:IndexHtml = $script:IndexHtmlTemplate.
            Replace("%%BASE_URL%%", (HtmlAttr $script:BaseUrl)).
            Replace("%%MODEL%%", (HtmlAttr $script:DefaultModel)).
            Replace("%%APP_VERSION%%", (HtmlAttr ([string]$info.latest_version)))
    } catch {}

    Write-AppLog "info" "updated app current=$AppVersion latest=$($info.latest_version) hash=$actualHash files=$($updatedFiles -join ',') backup=$backupDir"
    return [ordered]@{
        ok = $true
        updated = $true
        message = "更新完成并已创建恢复备份。请重新启动 ImageBot 使新版本完全生效。"
        current_version = $AppVersion
        latest_version = $info.latest_version
        backup_dir = $backupDir
        package_sha256 = $actualHash
        rollback_available = $true
        updated_files = @($updatedFiles.ToArray())
        skipped_files = @($skippedFiles.ToArray())
        pending_files = @($pendingFiles.ToArray())
    }
    } finally {
        Remove-Item -LiteralPath $downloadPath -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
        if (-not $keepBackup) {
            Remove-Item -LiteralPath $backupDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

function Handle-UpdateRollback($payload) {
    $backup = Get-LatestCompletedUpdateBackup
    if ($null -eq $backup) {
        return [ordered]@{ ok = $true; rolled_back = $false; message = "没有可恢复的上一版本。" }
    }

    $manifest = $backup.manifest
    $pendingLauncherDir = Join-Path (Join-Path $ScriptDir ".updates") "pending-launcher"
    $allowedNames = @{}
    foreach ($name in (Get-UpdateFileNames)) { $allowedNames[[string]$name] = $true }
    $createdNames = @{}
    foreach ($name in @($manifest.created_files)) {
        $text = [string]$name
        if (-not $allowedNames.ContainsKey($text)) {
            throw (New-HttpException 500 "恢复清单包含无效文件：$text")
        }
        $createdNames[$text] = $true
    }
    foreach ($name in @($manifest.files)) {
        $text = [string]$name
        if (-not $allowedNames.ContainsKey($text)) {
            throw (New-HttpException 500 "恢复清单包含无效文件：$text")
        }
        if (-not $createdNames.ContainsKey($text) -and -not (Test-Path -LiteralPath (Join-Path $backup.directory $text))) {
            throw (New-HttpException 500 "恢复备份不完整，缺少文件：$text")
        }
    }

    $safetyName = "rollback-safety-{0}-{1}" -f (Get-Date -Format "yyyyMMdd-HHmmss"), ([Guid]::NewGuid().ToString("N").Substring(0, 8))
    $safetyDir = Join-Path (Join-Path $ScriptDir ".updates") $safetyName
    Ensure-Directory $safetyDir
    $changed = New-Object System.Collections.ArrayList
    $originallyMissing = New-Object System.Collections.ArrayList
    try {
        foreach ($name in @($manifest.files)) {
            $name = [string]$name
            if ($createdNames.ContainsKey($name)) { continue }
            $source = Join-Path $backup.directory $name
            $target = Join-Path $ScriptDir $name
            if (Test-Path -LiteralPath $target) {
                Copy-Item -LiteralPath $target -Destination (Join-Path $safetyDir $name) -Force
            } else {
                [void]$originallyMissing.Add($name)
            }
            Set-ProgramFileAtomically $source $target
            [void]$changed.Add($name)
        }
        foreach ($name in @($manifest.created_files)) {
            $name = [string]$name
            $target = Join-Path $ScriptDir $name
            if (Test-Path -LiteralPath $target) {
                Copy-Item -LiteralPath $target -Destination (Join-Path $safetyDir $name) -Force
                Remove-Item -LiteralPath $target -Force
                [void]$changed.Add($name)
            }
        }
    } catch {
        $rollbackError = $_.Exception.Message
        $restoreNames = @($changed.ToArray())
        [array]::Reverse($restoreNames)
        foreach ($name in $restoreNames) {
            $safety = Join-Path $safetyDir ([string]$name)
            $target = Join-Path $ScriptDir ([string]$name)
            try {
                if (Test-Path -LiteralPath $safety) {
                    Set-ProgramFileAtomically $safety $target
                } elseif ($originallyMissing -contains [string]$name) {
                    Remove-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue
                }
            } catch {}
        }
        throw (New-HttpException 500 "恢复上一版本失败，当前版本已尽量保持不变：$rollbackError")
    }

    $manifest.status = "rolled_back"
    $manifest | Add-Member -NotePropertyName "rolled_back_at" -NotePropertyValue (Get-Date).ToString("yyyy-MM-dd HH:mm:ss") -Force
    Set-Content -LiteralPath $backup.manifest_path -Value (To-JsonText $manifest 20) -Encoding UTF8
    Remove-Item -LiteralPath $safetyDir -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $pendingLauncherDir -Recurse -Force -ErrorAction SilentlyContinue

    try {
        $script:IndexHtmlTemplate = Get-Content -Raw -LiteralPath (Join-Path $ScriptDir "webui_index.html") -Encoding UTF8
        $script:IndexHtml = $script:IndexHtmlTemplate.
            Replace("%%BASE_URL%%", (HtmlAttr $script:BaseUrl)).
            Replace("%%MODEL%%", (HtmlAttr $script:DefaultModel)).
            Replace("%%APP_VERSION%%", (HtmlAttr ([string](Get-Prop $manifest "previous_version" $AppVersion))))
    } catch {}

    return [ordered]@{
        ok = $true
        rolled_back = $true
        previous_version = [string](Get-Prop $manifest "previous_version" "")
        message = "已恢复上一版本。请重新启动 ImageBot。"
        restored_files = @($changed.ToArray())
    }
}

function New-MockResult($uiPayload, [string]$endpoint, $apiPayload, [datetime]$started, [string]$requestId) {
    $mockError = ([string](Get-Prop $uiPayload "mock_error" "")).Trim()
    if (-not [string]::IsNullOrWhiteSpace($mockError)) {
        return [ordered]@{
            endpoint = $endpoint
            request_id = $requestId
            mock = $true
            elapsed_ms = 0
            error = [ordered]@{ message = $mockError; status = 400; request_id = $requestId; retry_safe = (Test-RetrySafeUpstreamError 400 $mockError); outcome_unknown = $false }
            retry_safe = (Test-RetrySafeUpstreamError 400 $mockError)
            outcome_unknown = $false
            images = @()
        }
    }
    if ([bool](Get-Prop $uiPayload "mock_empty_images" $false)) {
        return [ordered]@{
            endpoint = $endpoint
            request_id = $requestId
            mock = $true
            elapsed_ms = 0
            request = $apiPayload
            raw = [ordered]@{ mock = $true; message = "Mock 响应没有返回图片，用于验证未知结果处理。" }
            images = @()
        }
    }
    $count = [int](Get-Prop $apiPayload "n" 1)
    $count = [Math]::Max(1, [Math]::Min(10, $count))
    Add-Type -AssemblyName System.Drawing

    $images = New-Object System.Collections.ArrayList
    $prompt = [string](Get-Prop $apiPayload "prompt" "演示图片")
    $size = [string](Get-Prop $apiPayload "size" "1024x1024")
    $width = 1024
    $height = 1024
    if ($size -match '^(\d{2,4})x(\d{2,4})$') {
        $candidateWidth = [int]$Matches[1]
        $candidateHeight = [int]$Matches[2]
        if ($candidateWidth -gt 0 -and $candidateHeight -gt 0 -and [Math]::Max($candidateWidth, $candidateHeight) -le 3840 -and ([long]$candidateWidth * $candidateHeight) -le 8294400) {
            $width = $candidateWidth
            $height = $candidateHeight
        }
    }
    for ($index = 1; $index -le $count; $index++) {
        $bitmap = $graphics = $titleFont = $bodyFont = $metaFont = $textBrush = $mutedBrush = $stream = $null
        try {
            $bitmap = [Drawing.Bitmap]::new($width, $height)
            $graphics = [Drawing.Graphics]::FromImage($bitmap)
            $graphics.Clear([Drawing.Color]::White)
            $graphics.TextRenderingHint = [Drawing.Text.TextRenderingHint]::AntiAliasGridFit
            $unit = [single]([Math]::Min($width, $height) / 1024.0)
            $margin = [single](64 * $unit)
            $titleFont = [Drawing.Font]::new("Microsoft YaHei", [single](48 * $unit), [Drawing.FontStyle]::Bold, [Drawing.GraphicsUnit]::Pixel)
            $bodyFont = [Drawing.Font]::new("Microsoft YaHei", [single](30 * $unit), [Drawing.FontStyle]::Regular, [Drawing.GraphicsUnit]::Pixel)
            $metaFont = [Drawing.Font]::new("Microsoft YaHei", [single](22 * $unit), [Drawing.FontStyle]::Regular, [Drawing.GraphicsUnit]::Pixel)
            $textBrush = [Drawing.SolidBrush]::new([Drawing.Color]::FromArgb(28, 28, 28))
            $mutedBrush = [Drawing.SolidBrush]::new([Drawing.Color]::FromArgb(100, 100, 100))
            $graphics.DrawString("演示图片 $index", $titleFont, $textBrush, $margin, $margin)
            $graphics.DrawString("本次未调用模型，不消耗额度", $metaFont, $mutedBrush, $margin, [single](142 * $unit))
            $promptRect = [Drawing.RectangleF]::new($margin, [single](238 * $unit), [single]($width - 2 * $margin), [single]($height - 400 * $unit))
            $graphics.DrawString($prompt, $bodyFont, $textBrush, $promptRect)
            $graphics.DrawString("ImageBot  |  ${width} x ${height}", $metaFont, $mutedBrush, $margin, [single]($height - 100 * $unit))
            $stream = [IO.MemoryStream]::new()
            $bitmap.Save($stream, [Drawing.Imaging.ImageFormat]::Png)
            $bytes = $stream.ToArray()
            $b64 = [Convert]::ToBase64String($bytes)
        } finally {
            foreach ($resource in @($stream, $textBrush, $mutedBrush, $titleFont, $bodyFont, $metaFont, $graphics, $bitmap)) {
                if ($null -ne $resource) { $resource.Dispose() }
            }
        }
        $saved = $null
        try { $saved = Save-ImageFromBase64 $b64 "image/png" "mock" $index } catch {}
        [void]$images.Add([ordered]@{
            src = "data:image/png;base64,$b64"
            filename = $(if ($null -ne $saved) { $saved.filename } else { "mock-$index.png" })
            mime_type = "image/png"
            is_data_url = $true
            saved = ($null -ne $saved)
            local_url = $(if ($null -ne $saved) { $saved.local_url } else { "" })
            bytes = $bytes.Length
        })
    }

    $elapsed = [int]((Get-Date) - $started).TotalMilliseconds
    return [ordered]@{
        endpoint = $endpoint
        upstream_url = (Normalize-BaseUrl ([string](Get-Prop $uiPayload "base_url" $BaseUrl))) + $endpoint
        request_id = $requestId
        mock = $true
        elapsed_ms = $elapsed
        request = $apiPayload
        raw = [ordered]@{ mock = $true; message = "IMAGE_WEBUI_MOCK=1，本次未请求上游。" }
        images = @($images.ToArray())
    }
}

function Invoke-JsonPost($url, $headers, [string]$body, [int]$timeoutSec) {
    $request = [System.Net.HttpWebRequest]::Create($url)
    $request.Method = "POST"
    $request.AllowAutoRedirect = $false
    $request.ContentType = "application/json; charset=utf-8"
    $request.Accept = "application/json"
    $request.Timeout = $timeoutSec * 1000
    $request.ReadWriteTimeout = $timeoutSec * 1000
    $request.KeepAlive = $false
    $request.ProtocolVersion = [Version]"1.1"

    foreach ($key in $headers.Keys) {
        if ($key -eq "Accept") { continue }
        if ($key -eq "Content-Type") { continue }
        $request.Headers[$key] = [string]$headers[$key]
    }

    $bytes = [System.Text.Encoding]::UTF8.GetBytes($body)
    $request.ContentLength = $bytes.Length

    $requestStream = $null
    try {
        $requestStream = $request.GetRequestStream()
        $requestStream.Write($bytes, 0, $bytes.Length)
    } finally {
        if ($null -ne $requestStream) { $requestStream.Close() }
    }

    $response = $null
    $reader = $null
    try {
        $response = [System.Net.HttpWebResponse]$request.GetResponse()
        $reader = New-Object System.IO.StreamReader($response.GetResponseStream(), [System.Text.Encoding]::UTF8)
        return [ordered]@{
            StatusCode = [int]$response.StatusCode
            Content = $reader.ReadToEnd()
            Headers = $response.Headers
        }
    } finally {
        if ($null -ne $reader) { $reader.Close() }
        if ($null -ne $response) { $response.Close() }
    }
}

function Invoke-Upstream($uiPayload, [string]$endpoint, $apiPayload, [string]$historyPrefix) {
    $started = Get-Date
    $requestId = Set-PayloadRequestId $uiPayload
    $previous = Get-HistoryRecordByRequestId $requestId
    if ($null -ne $previous -and [string](Get-Prop $previous "status" "") -eq "success") {
        return [ordered]@{
            endpoint = $endpoint
            upstream_url = ""
            request_id = $requestId
            root_request_id = [string](Get-Prop $previous "root_request_id" $requestId)
            parent_request_id = [string](Get-Prop $previous "parent_request_id" "")
            revision = [int](Get-Prop $previous "revision" 1)
            replayed = $true
            elapsed_ms = 0
            request = $apiPayload
            raw = [ordered]@{ replayed = $true; message = "已恢复之前完成的请求，未重复调用上游。" }
            images = @(Get-Prop $previous "images" @())
        }
    }
    if ($null -ne $previous -and [string](Get-Prop $previous "status" "") -in @("processing", "unknown")) {
        $activeOwner = ""
        if ($null -ne $script:ActiveRequestIds -and $script:ActiveRequestIds.ContainsKey($requestId)) {
            $activeOwner = [string]$script:ActiveRequestIds[$requestId]
        }
        $payloadOwner = [string](Get-Prop $uiPayload "request_owner" "")
        if ([string]$previous.status -eq "unknown" -or [string]::IsNullOrWhiteSpace($activeOwner) -or $activeOwner -ne $payloadOwner) {
            return [ordered]@{
                request_id = $requestId
                pending = $true
                state = [string]$previous.status
                message = $(if ($previous.status -eq "unknown") { "上次请求结果未确认。为避免重复计费，尚未重新提交。" } else { "相同请求仍在处理中，没有重复提交。" })
                images = @()
            }
        }
    }
    if ($null -ne $previous -and [string](Get-Prop $previous "status" "") -eq "error" -and -not [bool](Get-Prop $previous "retry_safe" $false)) {
        return [ordered]@{
            request_id = $requestId
            replayed = $true
            error = [ordered]@{ message = [string](Get-Prop $previous "error" "该请求之前失败。"); status = [int](Get-Prop $previous "http_status" 400); request_id = $requestId }
            retry_safe = $false
            images = @()
        }
    }
    $base = Normalize-BaseUrl ([string](Get-Prop $uiPayload "base_url" $BaseUrl))

    if ([string]::IsNullOrWhiteSpace($base)) {
        throw (New-HttpException 400 "Base URL 不能为空。")
    }

    $requestMock = Get-Prop $uiPayload "mock" $MockMode
    if (($requestMock -eq $true) -or ([string]$requestMock).Trim().ToLowerInvariant() -in @("1", "true", "yes", "on")) {
        return New-MockResult $uiPayload $endpoint $apiPayload $started $requestId
    }

    $key = Resolve-RequestApiKey $uiPayload $base
    if ([string]::IsNullOrWhiteSpace($key)) {
        throw (New-HttpException 400 "API Key 为空：请在 config.ini 填写 OPENAI_API_KEY，或在页面右上角临时输入。")
    }

    $upstreamUrl = $base + $endpoint
    $body = To-JsonText $apiPayload 80
    $headers = @{
        "Authorization" = "Bearer $key"
        "Accept" = "application/json"
        "X-Client-Request-Id" = $requestId
    }

    $logModel = [string](Get-Prop $apiPayload "model" "")
    $payloadBytes = [System.Text.Encoding]::UTF8.GetByteCount($body)
    Write-AppLog "info" "POST $endpoint request_id=$requestId model=$logModel base=$base timeout=$TimeoutSec payload_bytes=$payloadBytes keys=$(Get-PayloadKeys $apiPayload)"

    try {
        $response = Invoke-JsonPost $upstreamUrl $headers $body $TimeoutSec
        $text = [string]$response.Content
        try {
            $parsed = $text | ConvertFrom-Json
        } catch {
            throw (New-HttpException 502 "上游返回的不是 JSON：$($text.Substring(0, [Math]::Min(300, $text.Length)))")
        }

        $elapsed = [int]((Get-Date) - $started).TotalMilliseconds
        $upstreamRequestId = ""
        try { $upstreamRequestId = [string]$response.Headers["x-request-id"] } catch {}
        $images = Normalize-Images $parsed $apiPayload $historyPrefix $base
        Write-AppLog "info" "POST $endpoint completed request_id=$requestId status=$([int]$response.StatusCode) elapsed_ms=$elapsed images=$(@($images).Count)"

        $result = [ordered]@{
            endpoint = $endpoint
            upstream_url = $upstreamUrl
            request_id = $requestId
            upstream_request_id = $upstreamRequestId
            elapsed_ms = $elapsed
            request = $apiPayload
            raw = (Redact-Raw $parsed)
            images = @($images)
        }
        return $result
    } catch {
        $status = 504
        $rawText = ""
        $message = $_.Exception.Message
        $upstreamRequestId = ""
        $hasWebResponse = $false
        $statusDescription = ""

        try {
            $webResponse = $_.Exception.Response
            if ($null -ne $webResponse) {
                $hasWebResponse = $true
                try { $status = [int]$webResponse.StatusCode } catch {}
                try { $statusDescription = [string]$webResponse.StatusDescription } catch {}
                try { $upstreamRequestId = [string]$webResponse.Headers["x-request-id"] } catch {}
                $stream = $webResponse.GetResponseStream()
                if ($null -ne $stream) {
                    $reader = New-Object System.IO.StreamReader($stream)
                    $rawText = $reader.ReadToEnd()
                    $reader.Close()
                }
            }
        } catch {}

        if ($rawText.Length -gt 0) {
            try {
                $errJson = $rawText | ConvertFrom-Json
                $errObj = Get-Prop $errJson "error" $null
                $errMessage = [string](Get-Prop $errObj "message" "")
                if ([string]::IsNullOrWhiteSpace($errMessage)) {
                    $errMessage = [string](Get-Prop $errJson "message" "")
                }
                if (-not [string]::IsNullOrWhiteSpace($errMessage)) {
                    $message = $errMessage
                } else {
                    $message = $rawText
                }
            } catch {
                $message = $rawText
            }
        } elseif ($hasWebResponse -and -not [string]::IsNullOrWhiteSpace($statusDescription)) {
            $message = $statusDescription
        }

        $message = $message.Replace($key, "[密钥已隐藏]")
        $elapsed = [int]((Get-Date) - $started).TotalMilliseconds
        $elapsedSec = [Math]::Round(($elapsed / 1000), 1)
        if ($status -eq 504 -and $elapsed -lt (($TimeoutSec * 1000) - 1000)) {
            $errorMessage = "上游网关返回 504 Gateway Timeout（约 $elapsedSec 秒）。本地超时为 $TimeoutSec 秒，但中转网关可能有更短的等待上限：$message"
        } elseif ($elapsed -ge (($TimeoutSec * 1000) - 1000)) {
            $errorMessage = "上游 API 请求超过 $TimeoutSec 秒未返回：$message"
        } else {
            $errorMessage = "上游 API 请求失败（HTTP $status，约 $elapsedSec 秒）：$message"
        }
        Write-AppLog "error" "POST $endpoint failed request_id=$requestId status=$status message=$message"

        $retrySafe = Test-RetrySafeUpstreamError $status $message
        $outcomeUnknown = ($status -eq 408 -or $status -ge 500)
        $result = [ordered]@{
            error = [ordered]@{
                message = $errorMessage
                status = $status
                upstream_url = $upstreamUrl
                request_id = $requestId
                upstream_request_id = $upstreamRequestId
                retry_safe = $retrySafe
                outcome_unknown = $outcomeUnknown
            }
            elapsed_ms = $elapsed
            retry_safe = $retrySafe
            outcome_unknown = $outcomeUnknown
            images = @()
        }
        return $result
    }
}

function Handle-ApiGenerate($payload) {
    $prompt = Required-String $payload "prompt" "Prompt"
    $model = ([string](Get-Prop $payload "model" $DefaultModel)).Trim()
    if ([string]::IsNullOrWhiteSpace($model)) { $model = $DefaultModel }
    Assert-ImageSize $model ([string](Get-Prop $payload "size" ""))
    $pairs = @{
        prompt = $prompt
        size = (Get-Prop $payload "size" $null)
        n = (Get-RequestInt $payload "n" 1 1 10 "N")
    }
    $apiPayload = New-CompactHashtable ($pairs + (Get-ImageRequestOptions $payload $model))
    return Invoke-TrackedImageRequest $payload "/v1/images/generations" $apiPayload "generate"
}

function Handle-ApiEdit($payload) {
    $prompt = Required-String $payload "prompt" "Prompt"
    $model = ([string](Get-Prop $payload "model" $DefaultModel)).Trim()
    if ([string]::IsNullOrWhiteSpace($model)) { $model = $DefaultModel }
    Assert-ImageSize $model ([string](Get-Prop $payload "size" ""))
    $options = Get-ImageRequestOptions $payload $model
    $inputImages = New-Object System.Collections.ArrayList
    $imagesValue = Get-Prop $payload "images" $null
    if ($null -ne $imagesValue) {
        foreach ($image in $imagesValue) {
            $text = ([string]$image).Trim()
            if ($text.Length -gt 0) { [void]$inputImages.Add($text) }
        }
    }
    $legacyImage = ([string](Get-Prop $payload "image" "")).Trim()
    if ($legacyImage.Length -gt 0) {
        [void]$inputImages.Add($legacyImage)
    }
    if ($inputImages.Count -eq 0) {
        throw (New-HttpException 400 "图生图至少需要上传 1 张参考图。")
    }
    if ($inputImages.Count -gt 16) {
        throw (New-HttpException 400 "图生图最多支持 16 张参考图。")
    }

    $apiImages = New-Object System.Collections.ArrayList
    $imageIndex = 1
    foreach ($image in $inputImages) {
        Assert-DataImageWithinLimit $image "参考图 $imageIndex"
        [void]$apiImages.Add(@{ image_url = $image })
        $imageIndex++
    }

    $pairs = @{
        prompt = $prompt
        images = @($apiImages)
        size = (Get-Prop $payload "size" $null)
        n = $(if (-not [string]::IsNullOrWhiteSpace([string](Get-Prop $payload "n" ""))) { Get-RequestInt $payload "n" 1 1 10 "N" } else { $null })
    }
    $apiPayload = New-CompactHashtable ($pairs + $options)

    $mask = ([string](Get-Prop $payload "mask" "")).Trim()
    if ($mask.Length -gt 0) {
        Assert-DataImageWithinLimit $mask "Mask"
        $apiPayload["mask"] = @{ image_url = $mask }
    }

    return Invoke-TrackedImageRequest $payload "/v1/images/edits" $apiPayload "edit"
}

function Read-ImageModelCatalog([string]$json, [string]$currentModel) {
    try { $catalog = ConvertFrom-Json -InputObject $json -ErrorAction Stop } catch { $catalog = $null }
    if ($null -eq $catalog -or $catalog.data -isnot [array] -or $null -ne $catalog.error) {
        throw (New-HttpException 502 "接口返回了内容，但不是有效的模型列表。请确认接口地址，而不是网站登录页。")
    }
    $models = [System.Collections.Generic.List[string]]::new()
    $listed = $false
    foreach ($row in $catalog.data) {
        $id = $row.id
        if ($id -isnot [string] -or $id -cnotmatch '^[A-Za-z0-9][A-Za-z0-9._:/-]{0,159}$' -or $id -match 'sk-[A-Za-z0-9_-]{10,}') { continue }
        if ($id -ceq $currentModel) { $listed = $true }
        $isImage = $row.type -in @("image", "image_generation", "image-generation", "text-to-image") -or $id -match '(^|/)(gpt-image-|dall-e-)'
        if ($isImage -and $models.Count -lt 200 -and -not $models.Contains($id)) { $models.Add($id) }
    }
    return [ordered]@{ image_models = $models.ToArray(); current_model_listed = $listed }
}

function Handle-ApiTest($payload) {
    $base = Normalize-BaseUrl ([string](Get-Prop $payload "base_url" $BaseUrl))
    $requestMock = Get-Prop $payload "mock" $MockMode
    if (($requestMock -eq $true) -or ([string]$requestMock).Trim().ToLowerInvariant() -in @("1", "true", "yes", "on")) {
        return [ordered]@{ ok = $true; mock = $true; message = "Mock 模式已开启，跳过上游连接测试。"; config = (Get-ConfigSnapshot) }
    }
    $key = Resolve-RequestApiKey $payload $base
    if ([string]::IsNullOrWhiteSpace($key)) {
        throw (New-HttpException 400 "API Key 为空，无法测试真实中转。")
    }
    if ([string]::IsNullOrWhiteSpace($base)) {
        throw (New-HttpException 400 "Base URL 为空。")
    }
    $url = $base + "/v1/models"
    $requestId = [Guid]::NewGuid().ToString()
    try {
        $response = Invoke-WebRequest -Uri $url -Method Get -Headers @{
            "Authorization" = "Bearer $key"
            "Accept" = "application/json"
            "X-Client-Request-Id" = $requestId
        } -TimeoutSec ([Math]::Min(30, $TimeoutSec)) -UseBasicParsing -MaximumRedirection 0 -ErrorAction Stop
        if ([int]$response.StatusCode -ne 200) { throw (New-HttpException 502 "接口未直接返回模型列表，请检查接口地址。") }
        $currentModel = ([string](Get-Prop $payload "model" $DefaultModel)).Trim()
        $catalog = Read-ImageModelCatalog ([string]$response.Content) $currentModel
        $message = if ($catalog.image_models.Count) { "连接成功，接口列出了 $($catalog.image_models.Count) 个图片模型。" } else { "连接成功，列表中没有识别到图片模型。仍可手动填写服务商提供的模型名称。" }
        return [ordered]@{
            ok = $true
            status = [int]$response.StatusCode
            message = $message
            image_models = $catalog.image_models
            current_model_listed = $catalog.current_model_listed
            request_id = $requestId
            url = $url
        }
    } catch {
        $message = "无法读取接口的模型列表，请检查网络和接口地址。"
        $status = 502
        try {
            if ($null -ne $_.Exception.Response) {
                $status = [int]$_.Exception.Response.StatusCode
                $message = switch ($status) {
                    401 { "密钥未通过验证，请检查后重新填写。" }
                    403 { "服务商拒绝访问模型列表，请检查密钥权限。" }
                    404 { "此接口未开放模型列表，仍可手动填写模型名称。" }
                    429 { "查询过于频繁，请稍后再试。" }
                    default { "无法读取模型列表（HTTP $status），请确认接口地址或稍后再试。" }
                }
            } elseif ($_.Exception.Data["Status"]) { $message = $_.Exception.Message }
        } catch {}
        return [ordered]@{
            ok = $false
            status = $status
            message = $message
            request_id = $requestId
            url = $url
        }
    }
}

$BaseUrlRaw = ConfigValue "OPENAI_BASE_URL" "https://www.chichiapi.cn/"
$BaseUrl = Normalize-BaseUrl $BaseUrlRaw
$ApiKey = ConfigValue "OPENAI_API_KEY" ""
$DefaultModel = ConfigValue "OPENAI_IMAGE_MODEL" (Get-InitialImageModel $BaseUrl)
$RequestMode = (ConfigValue "IMAGEBOT_REQUEST_MODE" "auto").Trim().ToLowerInvariant()
if ($RequestMode -notin @("auto", "basic", "full")) { $RequestMode = "auto" }
$HostName = ConfigValue "IMAGE_WEBUI_HOST" "127.0.0.1"
$Port = ConfigInt "IMAGE_WEBUI_PORT" 7861 1 65535
$TimeoutSec = ConfigInt "IMAGE_WEBUI_TIMEOUT" 240 10 1800
$NoBrowser = (ConfigBool "IMAGE_WEBUI_NO_BROWSER" $false) -or ($env:IMAGEBOT_LAUNCHER -eq "1")
$SaveOutputs = ConfigBool "IMAGE_WEBUI_SAVE_OUTPUTS" $true
$MockMode = ConfigBool "IMAGE_WEBUI_MOCK" $false
$ForceResponseFormat = ConfigBool "IMAGE_WEBUI_FORCE_RESPONSE_FORMAT" $false
$IncludeStreamFlag = ConfigBool "IMAGE_WEBUI_INCLUDE_STREAM_FLAG" $false
$OutputDir = Resolve-AppPath (ConfigValue "IMAGE_WEBUI_OUTPUT_DIR" "outputs") "outputs"
$LogDir = Resolve-AppPath (ConfigValue "IMAGE_WEBUI_LOG_DIR" "logs") "logs"
$MaxUploadMB = ConfigInt "IMAGE_WEBUI_MAX_UPLOAD_MB" 50 1 200
$MaxBodyMB = ConfigInt "IMAGE_WEBUI_MAX_BODY_MB" 80 1 500
$MaxUploadBytes = [int64]$MaxUploadMB * 1MB
$MaxBodyBytes = [int64]$MaxBodyMB * 1MB
$HistoryFile = Join-Path $OutputDir "history.jsonl"
$LogFile = Join-Path $LogDir ("webui-" + (Get-Date -Format "yyyyMMdd") + ".log")
$script:ActiveRequestIds = @{}

Ensure-Directory $LogDir
Ensure-Directory $OutputDir
[void](Recover-InterruptedHistoryRecords)

$IndexHtmlTemplate = @'
<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>ImageBot - 文件不完整</title>
<style>
:root{color-scheme:light dark}*{box-sizing:border-box}body{margin:0;font:17px/1.8 system-ui,"Microsoft YaHei",sans-serif;background:light-dark(#fafafa,#171717);color:light-dark(#222,#eee)}main{max-width:640px;margin:12vh auto;padding:24px}h1{font-size:24px;margin:0 0 16px}p{margin:12px 0}
</style>
</head>
<body><main><h1>ImageBot 的网页文件不完整</h1><p>请把完整安装包重新解压到同一个文件夹，再重新打开 ImageBot。</p><p>请保留原来的 config.ini、outputs 和 logs 文件夹，这样可以保留设置和图片。</p><p>当前版本：%%APP_VERSION%%</p></main></body>
</html>
'@

$ExternalIndexPath = Join-Path $ScriptDir "webui_index.html"
if (Test-Path -LiteralPath $ExternalIndexPath) {
    $IndexHtmlTemplate = Get-Content -Raw -LiteralPath $ExternalIndexPath -Encoding UTF8
}

$IndexHtml = $IndexHtmlTemplate.
    Replace("%%BASE_URL%%", (HtmlAttr $BaseUrl)).
    Replace("%%MODEL%%", (HtmlAttr $DefaultModel)).
    Replace("%%APP_VERSION%%", (HtmlAttr $AppVersion))

function Send-HttpResponse($client, [int]$statusCode, [string]$contentType, [string]$body) {
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($body)
    $reasonMap = @{
        200 = "OK"; 202 = "Accepted"; 400 = "Bad Request"; 404 = "Not Found"; 405 = "Method Not Allowed"; 413 = "Payload Too Large"; 500 = "Internal Server Error"; 502 = "Bad Gateway"; 504 = "Gateway Timeout"
    }
    $reason = "OK"
    if ($reasonMap.ContainsKey($statusCode)) { $reason = $reasonMap[$statusCode] }
    $header = "HTTP/1.1 $statusCode $reason`r`nContent-Type: $contentType`r`nContent-Length: $($bytes.Length)`r`nCache-Control: no-store`r`nX-Content-Type-Options: nosniff`r`nConnection: close`r`n`r`n"
    $headerBytes = [System.Text.Encoding]::ASCII.GetBytes($header)
    $stream = $client.GetStream()
    $stream.Write($headerBytes, 0, $headerBytes.Length)
    $stream.Write($bytes, 0, $bytes.Length)
    $stream.Flush()
}

function Send-Json($client, [int]$statusCode, $obj) {
    Send-HttpResponse $client $statusCode "application/json; charset=utf-8" (To-JsonText $obj 100)
}

function Send-BinaryResponse($client, [int]$statusCode, [string]$contentType, [byte[]]$bytes) {
    $reason = if ($statusCode -eq 200) { "OK" } else { "Not Found" }
    $header = "HTTP/1.1 $statusCode $reason`r`nContent-Type: $contentType`r`nContent-Length: $($bytes.Length)`r`nCache-Control: no-store`r`nX-Content-Type-Options: nosniff`r`nConnection: close`r`n`r`n"
    $headerBytes = [System.Text.Encoding]::ASCII.GetBytes($header)
    $stream = $client.GetStream()
    $stream.Write($headerBytes, 0, $headerBytes.Length)
    $stream.Write($bytes, 0, $bytes.Length)
    $stream.Flush()
}

function Read-HttpRequest($client, [int64]$maxBodyBytes) {
    $stream = $client.GetStream()
    $buffer = New-Object byte[] 8192
    $memory = New-Object System.IO.MemoryStream
    $headerEnd = -1
    while ($headerEnd -lt 0) {
        $read = $stream.Read($buffer, 0, $buffer.Length)
        if ($read -le 0) { break }
        $memory.Write($buffer, 0, $read)
        if ($memory.Length -gt 1048576) {
            throw (New-HttpException 413 "HTTP 请求头过大。")
        }
        $text = [System.Text.Encoding]::ASCII.GetString($memory.ToArray())
        $headerEnd = $text.IndexOf("`r`n`r`n")
    }

    $all = $memory.ToArray()
    $headerText = [System.Text.Encoding]::ASCII.GetString($all)
    $headerEnd = $headerText.IndexOf("`r`n`r`n")
    if ($headerEnd -lt 0) {
        throw (New-HttpException 400 "不是有效的 HTTP 请求。")
    }

    $headersPart = $headerText.Substring(0, $headerEnd)
    $lines = $headersPart -split "`r`n"
    if ($lines.Count -eq 0) {
        throw (New-HttpException 400 "HTTP 请求行缺失。")
    }
    $requestLine = $lines[0] -split " "
    if ($requestLine.Count -lt 2) {
        throw (New-HttpException 400 "HTTP 请求行格式不正确。")
    }
    $method = $requestLine[0].ToUpperInvariant()
    $path = $requestLine[1]

    $headers = @{}
    for ($i = 1; $i -lt $lines.Length; $i++) {
        $idx = $lines[$i].IndexOf(":")
        if ($idx -gt 0) {
            $key = $lines[$i].Substring(0, $idx).Trim().ToLowerInvariant()
            $value = $lines[$i].Substring($idx + 1).Trim()
            $headers[$key] = $value
        }
    }

    if ($headers.ContainsKey("expect") -and ([string]$headers["expect"]).ToLowerInvariant().Contains("100-continue")) {
        $continueBytes = [System.Text.Encoding]::ASCII.GetBytes("HTTP/1.1 100 Continue`r`n`r`n")
        $stream.Write($continueBytes, 0, $continueBytes.Length)
        $stream.Flush()
    }

    $contentLength = 0
    if ($headers.ContainsKey("content-length")) {
        if (-not [int]::TryParse($headers["content-length"], [ref]$contentLength)) {
            throw (New-HttpException 400 "Content-Length 不正确。")
        }
    }
    if ($contentLength -gt $maxBodyBytes) {
        throw (New-HttpException 413 "请求体超过 $MaxBodyMB MB，请调小上传图片或提高 IMAGE_WEBUI_MAX_BODY_MB。")
    }

    $bodyStart = $headerEnd + 4
    $bodyMemory = New-Object System.IO.MemoryStream
    if ($all.Length -gt $bodyStart) {
        $current = $all[$bodyStart..($all.Length - 1)]
        $bodyMemory.Write($current, 0, $current.Count)
    }
    while ($bodyMemory.Length -lt $contentLength) {
        $need = [Math]::Min($buffer.Length, $contentLength - [int]$bodyMemory.Length)
        $read = $stream.Read($buffer, 0, $need)
        if ($read -le 0) { break }
        $bodyMemory.Write($buffer, 0, $read)
    }

    return @{
        method = $method
        path = $path
        headers = $headers
        body = [System.Text.Encoding]::UTF8.GetString($bodyMemory.ToArray())
    }
}

function Get-ListenAddress([string]$hostName) {
    $hostText = ($hostName + "").Trim()
    if ([string]::IsNullOrWhiteSpace($hostText) -or $hostText -eq "localhost") {
        return [System.Net.IPAddress]::Loopback
    }
    if ($hostText -eq "0.0.0.0" -or $hostText -eq "*") {
        return [System.Net.IPAddress]::Any
    }
    $ip = $null
    if ([System.Net.IPAddress]::TryParse($hostText, [ref]$ip)) {
        return $ip
    }
    $addresses = [System.Net.Dns]::GetHostAddresses($hostText)
    foreach ($address in $addresses) {
        if ($address.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {
            return $address
        }
    }
    return [System.Net.IPAddress]::Loopback
}

function Handle-OutputFile($client, [string]$path) {
    $fileName = [System.IO.Path]::GetFileName([Uri]::UnescapeDataString($path.Substring("/outputs/".Length)))
    if ([string]::IsNullOrWhiteSpace($fileName)) {
        Send-Json $client 404 @{ error = @{ message = "not found" } }
        return
    }
    $filePath = Join-Path $OutputDir $fileName
    if (-not (Test-Path -LiteralPath $filePath)) {
        Send-Json $client 404 @{ error = @{ message = "output file not found" } }
        return
    }
    $bytes = [System.IO.File]::ReadAllBytes($filePath)
    Send-BinaryResponse $client 200 (Guess-MimeFromFile $filePath) $bytes
}

function Route-Request($client, $req) {
    $method = $req.method
    $path = ([string]$req.path -split "\?")[0]
    Write-Host "$method $path"

    if ($method -eq "GET" -and ($path -eq "/" -or $path -eq "/index.html")) {
        Send-HttpResponse $client 200 "text/html; charset=utf-8" $IndexHtml
        return
    }
    if ($method -eq "GET" -and $path -eq "/api/health") {
        Send-Json $client 200 ([ordered]@{ ok = $true; time = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss"); config = (Get-ConfigSnapshot) })
        return
    }
    if ($method -eq "GET" -and $path -eq "/api/config") {
        Send-Json $client 200 (Get-ConfigSnapshot)
        return
    }
    if ($method -eq "GET" -and $path -eq "/api/update/check") {
        Send-Json $client 200 (Handle-UpdateCheck)
        return
    }
    if ($method -eq "GET" -and $path -eq "/api/update/status") {
        Send-Json $client 200 (Handle-UpdateStatus)
        return
    }
    if ($method -eq "GET" -and $path -eq "/api/history") {
        Send-Json $client 200 (Get-HistoryPage ([string]$req.path))
        return
    }
    if ($method -eq "POST" -and $path -match '^/api/history/([A-Za-z0-9._-]{1,100})/images/([0-9]{1,3})/restore$') {
        $recordId = $Matches[1]
        $imageIndex = [int]$Matches[2]
        Send-Json $client 200 (Restore-HistoryImage $recordId $imageIndex)
        return
    }
    if ($method -eq "GET" -and $path -match '^/api/requests/([A-Za-z0-9._-]{8,100})$') {
        $record = Get-HistoryRecordByRequestId ([Uri]::UnescapeDataString($Matches[1]))
        if ($null -eq $record) { Send-Json $client 404 ([ordered]@{ error = [ordered]@{ message = "没有找到这次请求。" } }) }
        else { Send-Json $client 200 ([ordered]@{ ok = $true; request = $record }) }
        return
    }
    if ($method -eq "GET" -and $path -eq "/api/history/export") {
        Send-Json $client 200 (Export-HistoryData)
        return
    }
    if ($method -eq "GET" -and $path -eq "/api/storage") {
        Send-Json $client 200 (Get-StorageSnapshot)
        return
    }
    if ($method -eq "GET" -and $path.StartsWith("/outputs/")) {
        Handle-OutputFile $client $path
        return
    }
    if ($method -eq "POST" -and $path -eq "/api/test") {
        $payload = Parse-JsonBody $req.body
        $result = Handle-ApiTest $payload
        $status = if ($result.ok) { 200 } else { 502 }
        Send-Json $client $status $result
        return
    }
    if ($method -eq "POST" -and $path -eq "/api/config/save") {
        $payload = Parse-JsonBody $req.body
        Send-Json $client 200 (Handle-ConfigSave $payload)
        return
    }
    if ($method -eq "POST" -and $path -eq "/api/diagnostics") {
        $payload = Parse-JsonBody $req.body
        Send-Json $client 200 (Handle-Diagnostics $payload)
        return
    }
    if ($method -eq "POST" -and $path -eq "/api/update/apply") {
        $payload = Parse-JsonBody $req.body
        Send-Json $client 200 (Handle-UpdateApply $payload)
        return
    }
    if ($method -eq "POST" -and $path -eq "/api/update/rollback") {
        $payload = Parse-JsonBody $req.body
        Send-Json $client 200 (Handle-UpdateRollback $payload)
        return
    }
    if ($method -eq "POST" -and $path -eq "/api/history/delete") {
        $payload = Parse-JsonBody $req.body
        Send-Json $client 200 (Remove-HistoryRecord ([string](Get-Prop $payload "id" "")))
        return
    }
    if ($method -eq "POST" -and $path -eq "/api/history/clear") {
        [void](Parse-JsonBody $req.body)
        Send-Json $client 200 (Clear-HistoryRecords)
        return
    }
    if ($method -eq "POST" -and $path -eq "/api/storage/clear") {
        $payload = Parse-JsonBody $req.body
        Send-Json $client 200 (Clear-Storage ([string](Get-Prop $payload "target" "")))
        return
    }
    if ($method -eq "POST" -and $path -eq "/api/shutdown") {
        [void](Parse-JsonBody $req.body)
        Send-Json $client 200 ([ordered]@{ ok = $true; message = "ImageBot 正在退出。" })
        $script:ShutdownRequested = $true
        return
    }
    if ($method -eq "POST" -and $path -eq "/api/generate") {
        $payload = Parse-JsonBody $req.body
        $result = Handle-ApiGenerate $payload
        $status = if ($null -ne $result.error -and -not [bool](Get-Prop $result.error "retry_safe" $false)) { [int]$result.error.status } else { 200 }
        if ($status -lt 100 -or $status -gt 599) { $status = 502 }
        if ([bool](Get-Prop $result "pending" $false)) { $status = 202 }
        Send-Json $client $status $result
        return
    }
    if ($method -eq "POST" -and $path -eq "/api/edit") {
        $payload = Parse-JsonBody $req.body
        $result = Handle-ApiEdit $payload
        $status = if ($null -ne $result.error -and -not [bool](Get-Prop $result.error "retry_safe" $false)) { [int]$result.error.status } else { 200 }
        if ($status -lt 100 -or $status -gt 599) { $status = 502 }
        if ([bool](Get-Prop $result "pending" $false)) { $status = 202 }
        Send-Json $client $status $result
        return
    }

    Send-Json $client 404 @{ error = @{ message = "not found" } }
}

$listenAddress = Get-ListenAddress $HostName
$listener = [System.Net.Sockets.TcpListener]::new($listenAddress, $Port)
$LocalUrl = "http://$HostName`:$Port"
$BrowserHost = if ($HostName -eq "0.0.0.0" -or $HostName -eq "*") { "127.0.0.1" } else { $HostName }
$BrowserUrl = "http://$BrowserHost`:$Port"

try {
    $listener.Start()
} catch {
    Write-Host ""
    Write-Host "[启动失败] 端口或监听地址不可用：$HostName`:$Port" -ForegroundColor Red
    Write-Host "可能原因：端口已被占用、Host 写错，或防火墙/权限拦截。"
    Write-Host "建议：修改 config.ini 的 IMAGE_WEBUI_PORT，例如 7862。"
    Write-Host "原始错误：$($_.Exception.Message)"
    Write-AppLog "error" "listener start failed: $($_.Exception.Message)"
    exit 1
}

Write-Host ""
Write-Host "生图 Bat Studio 已启动：$LocalUrl" -ForegroundColor Green
Write-Host "配置文件：$ConfigPath"
Write-Host "上游地址：$BaseUrl"
Write-Host "模型：$DefaultModel"
Write-Host "超时：$TimeoutSec 秒"
Write-Host "输出目录：$OutputDir"
Write-Host "日志目录：$LogDir"
Write-Host "Mock 模式：$MockMode"
foreach ($warning in (Get-ConfigWarnings)) {
    Write-Host "[提示] $warning" -ForegroundColor Yellow
}
Write-Host "关闭此窗口或按 Ctrl+C 可停止服务。"
Write-AppLog "info" "server started url=$LocalUrl base=$BaseUrl model=$DefaultModel mock=$MockMode"

if (-not $NoBrowser) {
    try { Start-Process $BrowserUrl | Out-Null } catch {}
}

try {
    while (-not $script:ShutdownRequested) {
        $client = $listener.AcceptTcpClient()
        try {
            $req = Read-HttpRequest $client $MaxBodyBytes
            Route-Request $client $req
        } catch {
            $status = Get-HttpExceptionStatus $_.Exception
            $message = $_.Exception.Message
            Write-AppLog "error" "request failed status=$status message=$message"
            try {
                Send-Json $client $status ([ordered]@{ error = [ordered]@{ message = $message; status = $status } })
            } catch {}
        } finally {
            try { $client.Close() } catch {}
        }
    }
} finally {
    Write-AppLog "info" "server stopped"
    $listener.Stop()
}


