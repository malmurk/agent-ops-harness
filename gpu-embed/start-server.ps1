# Starts the bge-m3 GPU embedding server (llama-server.exe, Vulkan) if one
# isn't already healthy. Single-instance guard: PID/lock file + /health probe,
# so re-running this never spawns a second server.
#
# Usage: powershell -NoProfile -ExecutionPolicy Bypass -File start-server.ps1 [-SleepIdleSeconds N]
#
# Paths and port come from environment variables (see harness.env.example);
# defaults assume the llama.cpp build and the model sit next to this script:
#   llama-vulkan\llama-server.exe   (a llama.cpp Windows Vulkan build)
#   models\bge-m3-FP16.gguf          (bge-m3 converted to GGUF, FP16)
param(
    [int]$SleepIdleSeconds = 900  # idle -> llama-server frees GPU compute, keeps listening
)
$ErrorActionPreference = "Stop"

function Get-Setting([string]$name, [string]$default) {
    $v = [Environment]::GetEnvironmentVariable($name)
    if ([string]::IsNullOrWhiteSpace($v)) { return $default } else { return $v }
}

$dir = Get-Setting "HARNESS_GPU_EMBED_DIR" $PSScriptRoot
$port = [int](Get-Setting "HARNESS_EMBED_PORT" "8981")
$hostName = Get-Setting "HARNESS_EMBED_HOST" "localhost"
# "localhost" tries IPv6 first; on Windows a refused ::1 connect costs seconds,
# longer than the health-probe timeout, while llama-server listens on IPv4
# loopback only. Resolve to the IPv4 address up front.
if ($hostName -eq "localhost") { $hostName = [System.Net.IPAddress]::Loopback.IPAddressToString }
$serverExe = Get-Setting "HARNESS_LLAMA_SERVER" (Join-Path $dir "llama-vulkan\llama-server.exe")
$modelPath = Get-Setting "HARNESS_EMBED_GGUF" (Join-Path $dir "models\bge-m3-FP16.gguf")
$pidFile = Join-Path $dir "server.pid"
$healthUrl = "http://${hostName}:$port/health"

function Test-Healthy {
    try {
        $r = Invoke-WebRequest -Uri $healthUrl -TimeoutSec 2 -UseBasicParsing
        return $r.StatusCode -eq 200
    } catch {
        return $false
    }
}

if (Test-Healthy) {
    Write-Output "Already running and healthy on port $port. Not starting a second instance."
    exit 0
}

foreach ($required in @($serverExe, $modelPath)) {
    if (-not (Test-Path $required)) {
        Write-Output "Missing: $required (see gpu-embed/README.md)"
        exit 1
    }
}

# Stale lock file (process died without cleanup) - clear it before starting fresh.
if (Test-Path $pidFile) {
    Write-Output "Found stale server.pid (server not responding to /health) - clearing it."
    Remove-Item $pidFile -Force
}

$proc = Start-Process -FilePath $serverExe `
  -ArgumentList "-m", "`"$modelPath`"", "--embedding", "-ngl", "999", `
                "--port", "$port", "-c", "8192", "-b", "8192", "-ub", "8192", `
                "-a", "bge-m3", "--sleep-idle-seconds", "$SleepIdleSeconds" `
  -RedirectStandardOutput (Join-Path $dir "server-out.log") `
  -RedirectStandardError (Join-Path $dir "server-err.log") `
  -PassThru -WindowStyle Hidden
$proc.Id | Out-File $pidFile -Encoding ascii

# Wait for the cold model load before declaring success.
$deadline = (Get-Date).AddSeconds(30)
while ((Get-Date) -lt $deadline) {
    if (Test-Healthy) {
        Write-Output "Started PID $($proc.Id), healthy on port $port."
        exit 0
    }
    Start-Sleep -Milliseconds 300
}
Write-Output "Started PID $($proc.Id) but it did not become healthy within 30s - check $(Join-Path $dir 'server-err.log')"
exit 1
