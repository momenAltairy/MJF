# -----------------------------
# CONFIGURATION
# -----------------------------
$env:INFLUX_TOKEN = "<your_token_here>"  # Or load from ENV securely
$InfluxURL = "http://localhost:8086"
$Org = "your_org"
$Bucket = "your_bucket"
$RunWindow = "-30m"

# -----------------------------
# LOAD PROPERTIES
# -----------------------------
$props = Get-Content "run.properties" | Where-Object { $_ -match "=" } | ForEach-Object {
    $pair = $_ -split "=", 2
    @{ ($pair[0].Trim()) = $pair[1].Trim() }
}
$merged = @{}
foreach ($item in $props) { $item.GetEnumerator() | ForEach-Object { $merged[$_.Key] = $_.Value } }

$testTitle      = $merged["testTitle"]
$application    = $merged["application"]
$test_schedule  = $merged["test_schedule"]
$envTag         = $merged["env"]
$run_id         = $merged["run_id"]

$executed_by    = $env:USERNAME
$exec_host      = $env:COMPUTERNAME
$os_type        = (Get-CimInstance Win32_OperatingSystem).Caption
$test_location  = "local"

# -----------------------------
# FUNCTION: RUN INFLUX QUERY
# -----------------------------
function Run-FluxQuery {
    param ([string]$query, [string]$label)
    Write-Host "`n[Query: $label]"
    $output = influx query `
        --org $Org `
        --token $env:INFLUX_TOKEN `
        --language flux `
        --format csv `
        --execute $query
    if ($LASTEXITCODE -ne 0 -or $output -eq $null -or $output -notmatch "\d{4}-\d{2}-\d{2}") {
        Write-Error "❌ Query failed [$label]:`n$output"
        exit 1
    }
    return $output
}

# -----------------------------
# QUERY TEMPLATE STRINGS
# -----------------------------
$filterBase = @'
from(bucket: "REPLACE_BUCKET")
  |> range(start: REPLACE_RANGE)
  |> filter(fn: (r) => r["transaction"] == "all" and r["testTitle"] == "REPLACE_TEST" and r["run_id"] == "REPLACE_RUN")
'@

$filterBase = $filterBase -replace "REPLACE_BUCKET", $Bucket `
                          -replace "REPLACE_RANGE", $RunWindow `
                          -replace "REPLACE_TEST", $testTitle `
                          -replace "REPLACE_RUN", $run_id

$startQuery = "$filterBase
  |> first()
  |> keep(columns: [""_time""])"

$endQuery = "$filterBase
  |> last()
  |> keep(columns: [""_time""])"

# -----------------------------
# START / END TIME
# -----------------------------
$startTime = [datetime]::Parse((Run-FluxQuery $startQuery "StartTime" -split "`n")[1].Split(",")[0])
$endTime   = [datetime]::Parse((Run-FluxQuery $endQuery "EndTime" -split "`n")[1].Split(",")[0])
$duration  = [int]($endTime - $startTime).TotalSeconds
$timestampNs = [long]($endTime.ToUniversalTime() - [datetime]'1970-01-01').TotalSeconds * 1e9

# -----------------------------
# METRIC STATS
# -----------------------------
function QueryStat($stat) {
    $query = @'
from(bucket: "' + $Bucket + @'")
  |> range(start: ' + $RunWindow + @')
  |> filter(fn: (r) => r["transaction"] == "all" and r["testTitle"] == "' + $testTitle + '" and r["run_id"] == "' + $run_id + '")
  |> filter(fn: (r) => r["_field"] == "value" and r["stat"] == "' + $stat + @'")
  |> mean()
  |> keep(columns: ["_value"])
'@

    return [float]((Run-FluxQuery $query $stat -split "`n")[1].Split(",")[-1])
}

$p90     = QueryStat "pct90.0"
$avg     = QueryStat "mean"
$max     = QueryStat "max"
$threads = QueryStat "activeThreads"

# -----------------------------
# COUNTS
# -----------------------------
function QueryCount($metric) {
    $query = @"
from(bucket: "$Bucket")
  |> range(start: $RunWindow)
  |> filter(fn: (r) => r._measurement == "jmeter.all.$metric" and r["testTitle"] == "$testTitle" and r["run_id"] == "$run_id")
  |> sum()
  |> keep(columns: ["_value"])
"@
    return [int]((Run-FluxQuery $query $metric -split "`n")[1].Split(",")[-1])
}

$success = QueryCount "ok.count"
$error   = QueryCount "ko.count"
$status  = if ($error -eq 0) { "pass" } else { "fail" }

# -----------------------------
# BUILD INFLUX LINE
# -----------------------------
$line = "jmeter_run_summary"
$line += ",testTitle=$testTitle"
$line += ",env=$envTag"
$line += ",application=$application"
$line += ",test_schedule=$test_schedule"
$line += ",run_id=$run_id"
$line += ",executed_by=$executed_by"
$line += ",exec_host=$exec_host"
$line += ",os_type=$os_type"
$line += ",test_location=$test_location"
$line += " duration_sec=$duration"
$line += ",avg_response_time=$avg"
$line += ",p90_response_time=$p90"
$line += ",max_response_time=$max"
$line += ",threads=$threads"
$line += ",success_count=$success"
$line += ",error_count=$error"
$line += ",test_status=""$status"" $timestampNs"

Write-Host "`n📤 Influx Line Protocol:"
Write-Host $line -ForegroundColor Yellow

# -----------------------------
# POST TO INFLUXDB
# -----------------------------
try {
    $url = "$InfluxURL/api/v2/write?bucket=$Bucket`&org=$Org`&precision=ns"
    Invoke-RestMethod -Uri $url -Method POST `
        -Headers @{ "Authorization" = "Token $env:INFLUX_TOKEN" } `
        -Body $line
    Write-Host "`n✅ Summary written to InfluxDB." -ForegroundColor Green
}
catch {
    $errMsg = $_.Exception.Message
	Write-Error ("Failed to POST: " + $errMsg)
    exit 1
}
