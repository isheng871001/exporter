# PowerShell exporter 草稿：之後另存為 exporter.ps1
# exporter_config.json 是獨立檔案；這裡只放 exporter 程式。
# 目前每次 Prometheus 呼叫 /metrics 時，最多每 60 秒收集一次 Redfish。

$ErrorActionPreference = "Stop"
$PollIntervalSeconds = 60
$RequestTimeoutSeconds = 15

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$configPath = Join-Path $scriptDir "exporter_config.json"
$config = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json

# YAML metric key -> Prometheus metric name
$MetricNameByKey = @{
    "liquid_cooling_valve_setting_celsius" = "liquid_cooling_valve_setting_celsius"
    "chassis_ambient_environment_celsius" = "chassis_ambient_environment_celsius"
    "mrack_power_meter_watts" = "mrack_power_meter_watts"
    "mrack_power_meter_volts" = "mrack_power_meter_volts"
    "mrack_power_meter_amps" = "mrack_power_meter_amps"
    "mrack_power_meter_factors" = "mrack_power_meter_factors"
    "mrack_pump_PWM_values" = "mrack_pump_PWM_values"
    "mrack_pump_RPM_values" = "mrack_pump_RPM_values"
    "mrack_power_status_HAC" = "mrack_power_status_HAC"
    "mrack_tank_level" = "mrack_tank_level"
    "mrack_leakage_sensor" = "mrack_leakage_sensor"
    "mrack_BMC_status" = "mrack_BMC_status"
    "tCDU_sensors_temperatures" = "tCDU_sensors_temperatures"
    "tCDU_sensors_pressures" = "tCDU_sensors_pressures"
    "tCDU_pump_metrics" = "tCDU_pump_metrics"
    "tCDU_leakage_metrics" = "tCDU_leakage_metrics"
    "tCDU_sensor_metrics" = "tCDU_sensor_metrics"
}

$MetricHelp = @{}
foreach ($metricName in $MetricNameByKey.Values) {
    $MetricHelp[$metricName] = "Redfish sensor reading"
}
$MetricHelp["mrack_pump_fail"] = "mRack pump failure status (1: fail, 0: ok)"
$MetricHelp["tCDU_pump_fail"] = "tCDU pump failure status (1: fail, 0: ok)"

# 目前有效的讀值快取；缺少 sensor 或整個 API 失敗時保留上一筆。
$script:MetricValues = @{}
$script:SensorMaps = @{}
$script:LastPollUtc = [DateTime]::MinValue

function Expand-SensorPattern {
    param([string]$Pattern)

    $match = [regex]::Match($Pattern, '\{([^{}]+)\}')
    if (-not $match.Success) {
        return ,$Pattern
    }

    $expression = $match.Groups[1].Value
    if ($expression -match '^(-?\d+)\s*~\s*(-?\d+)$') {
        $start = [int]$Matches[1]
        $end = [int]$Matches[2]
        if ($start -le $end) { $choices = @($start..$end) }
        else { $choices = @($start..$end) }
    }
    else {
        $choices = @($expression.Split(',') | ForEach-Object { $_.Trim() })
    }

    $expanded = @()
    foreach ($choice in $choices) {
        $replacement = $Pattern.Substring(0, $match.Index) + [string]$choice + $Pattern.Substring($match.Index + $match.Length)
        $expanded += @(Expand-SensorPattern $replacement)
    }
    return $expanded
}

function Build-SensorMetricMap {
    param($MetricConfigs)

    $map = @{}
    foreach ($metricProperty in $MetricConfigs.PSObject.Properties) {
        $metricKey = $metricProperty.Name
        if (-not $MetricNameByKey.ContainsKey($metricKey)) {
            throw "YAML/JSON metric 沒有對應 Prometheus metric: $metricKey"
        }

        foreach ($pattern in @($metricProperty.Value.sensors)) {
            foreach ($sensorName in @(Expand-SensorPattern ([string]$pattern))) {
                $map[$sensorName] = $MetricNameByKey[$metricKey]
            }
        }
    }
    return $map
}

foreach ($device in $config.devices) {
    $script:SensorMaps[$device.name] = Build-SensorMetricMap $device.metrics
}

function Set-MetricValue {
    param([string]$MetricName, [string]$SensorName, [string]$RackName, [double]$Value)

    $key = "$MetricName|$SensorName|$RackName"
    $script:MetricValues[$key] = [pscustomobject]@{
        MetricName = $MetricName
        SensorName = $SensorName
        RackName = $RackName
        Value = $Value
    }
}

function Update-DeviceMetrics {
    param($Device)

    $ip = [string]$Device.BMC_ip
    $sensorMap = $script:SensorMaps[$Device.name]
    if ($Device.name -eq "mRack") {
        $uri = "https://$ip/redfish/v1/Chassis/mRack/Sensors/getall"
    }
    elseif ($Device.name -eq "tCDU") {
        $uri = "https://$ip/redfish/v1/Chassis/CDU/Sensors/GetAll"
    }
    else {
        Write-Host "[ERROR] Unknown device name: $($Device.name)"
        return
    }

    try {
        $headers = @{ Accept = "application/json" }
        # 若 BMC 需要 Basic Auth，先在 Windows 設定這兩個環境變數。
        if ($env:REDFISH_USERNAME -or $env:REDFISH_PASSWORD) {
            $plain = "$($env:REDFISH_USERNAME):$($env:REDFISH_PASSWORD)"
            $encoded = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes($plain))
            $headers.Authorization = "Basic $encoded"
        }

        $data = Invoke-RestMethod -Uri $uri -Method Get -Headers $headers -TimeoutSec $RequestTimeoutSeconds
        if ($null -eq $data.Members -or $data.Members -isnot [System.Collections.IEnumerable]) {
            throw "response has no valid Members list"
        }
    }
    catch {
        Write-Host "[ERROR] $ip $($Device.name) /getall API error: $($_.Exception.Message)"
        return
    }

    $received = @{}
    $pumpRpm = @{}
    $pumpPwm = @{}
    $statusSensors = @("Peer_BMC_Status")
    if ($Device.name -eq "tCDU") {
        # Python 程式中的 Status_PSU1 重複項在此列為 Status_PSU2。
        $statusSensors += @("Status_VFD1", "Status_VFD2", "Status_PSU1", "Status_PSU2")
    }
    $statusValues = @{ "00h" = 0; "01h" = 1; "02h" = 2 }

    foreach ($member in @($data.Members)) {
        if ($null -eq $member -or $member -isnot [psobject]) { continue }
        $sensorName = [string]$member.Id
        if (-not $sensorMap.ContainsKey($sensorName)) {
            Write-Host "[SKIP] $ip $sensorName has no metric mapping"
            continue
        }

        $received[$sensorName] = $true
        $rawValue = $member.Reading
        $valid = $true

        if ($sensorName -in $statusSensors -and $rawValue -is [string]) {
            $code = $rawValue.Trim().ToLowerInvariant()
            if ($statusValues.ContainsKey($code)) { $rawValue = $statusValues[$code] }
            else { $valid = $false }
        }

        if ($null -eq $rawValue -or $rawValue -is [bool] -or $rawValue -isnot [ValueType]) {
            $valid = $false
        }

        if ($valid) {
            $value = [double]$rawValue
        }
        else {
            $value = 0
            Write-Host "[SKIP] $ip $sensorName invalid value; metric set to 0"
        }

        Set-MetricValue -MetricName $sensorMap[$sensorName] -SensorName $sensorName -RackName ([string]$Device.rack_name) -Value $value
        if ($valid) { Write-Host "[OK] $ip $sensorName = $value" }

        if ($valid -and $sensorName.StartsWith("RPM_P")) {
            $pumpRpm[$sensorName.Substring(5)] = $value
        }
        elseif ($valid -and $sensorName.StartsWith("PWM_P")) {
            $pumpPwm[$sensorName.Substring(5)] = $value
        }
    }

    foreach ($sensorName in $sensorMap.Keys) {
        if (-not $received.ContainsKey($sensorName)) {
            Write-Host "[KEEP] $ip $sensorName missing from /getall response; Gauge not updated"
        }
    }

    foreach ($idx in @($pumpRpm.Keys + $pumpPwm.Keys | Sort-Object -Unique)) {
        $rpm = $pumpRpm[$idx]
        $pwm = $pumpPwm[$idx]
        $fail = 0
        if ($null -ne $rpm -and $null -ne $pwm -and $rpm -lt 100 -and $pwm -ne 0) { $fail = 1 }

        if ($Device.name -eq "mRack") { $failMetric = "mrack_pump_fail" }
        else { $failMetric = "tCDU_pump_fail" }
        Set-MetricValue -MetricName $failMetric -SensorName "Pump_$idx" -RackName ([string]$Device.rack_name) -Value $fail
    }
}

function Escape-PrometheusLabel {
    param([string]$Value)
    return $Value.Replace('\', '\\').Replace("`n", '\n').Replace('"', '\"')
}

function Get-MetricsText {
    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($metricName in ($MetricHelp.Keys | Sort-Object)) {
        [void]$lines.Add("# HELP $metricName $($MetricHelp[$metricName])")
        [void]$lines.Add("# TYPE $metricName gauge")
    }

    foreach ($sample in $script:MetricValues.Values) {
        $sensor = Escape-PrometheusLabel $sample.SensorName
        $rack = Escape-PrometheusLabel $sample.RackName
        $number = [string]::Format([Globalization.CultureInfo]::InvariantCulture, "{0}", $sample.Value)
        [void]$lines.Add(('{0}{{sensor_name="{1}",rack_name="{2}"}} {3}' -f $sample.MetricName, $sensor, $rack, $number))
    }
    return (($lines -join "`n") + "`n")
}

# 這裡的 scrape 會觸發收集；同一分鐘內的 scrape 使用快取值。
$listener = [System.Net.HttpListener]::new()
$listener.Prefixes.Add("http://+:5000/")
$listener.Start()
Write-Host "[OK] PowerShell exporter listening on port 5000"
Write-Host "[INFO] Prometheus scrape path: /metrics"
$script:LastPollUtc = [DateTime]::MinValue

while ($listener.IsListening) {
    $context = $listener.GetContext()
    try {
        if ($context.Request.Url.AbsolutePath -eq "/metrics") {
            $now = [DateTime]::UtcNow
            if (($now - $script:LastPollUtc).TotalSeconds -ge $PollIntervalSeconds) {
                foreach ($device in $config.devices) { Update-DeviceMetrics $device }
                $script:LastPollUtc = [DateTime]::UtcNow
            }
            $context.Response.StatusCode = 200
            $context.Response.ContentType = "text/plain; version=0.0.4; charset=utf-8"
            $body = Get-MetricsText
        }
        else {
            $context.Response.StatusCode = 404
            $context.Response.ContentType = "text/plain; charset=utf-8"
            $body = "Not Found`n"
        }

        $bytes = [Text.Encoding]::UTF8.GetBytes($body)
        $context.Response.ContentLength64 = $bytes.Length
        $context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
    }
    catch {
        Write-Host "[ERROR] HTTP response error: $($_.Exception.Message)"
    }
    finally {
        $context.Response.Close()
    }
}

