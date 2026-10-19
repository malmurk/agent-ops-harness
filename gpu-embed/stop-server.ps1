# Stops the bge-m3 GPU embedding server and sweeps any orphaned llama-server.exe
# instances bound to our model file. Orphans are a real failure mode: leaked
# llama-server sidecars once pegged the GPU in another project on this machine.
#
# Usage: powershell -NoProfile -ExecutionPolicy Bypass -File stop-server.ps1
$ErrorActionPreference = "Continue"

function Get-Setting([string]$name, [string]$default) {
    $v = [Environment]::GetEnvironmentVariable($name)
    if ([string]::IsNullOrWhiteSpace($v)) { return $default } else { return $v }
}

$dir = Get-Setting "HARNESS_GPU_EMBED_DIR" $PSScriptRoot
$pidFile = Join-Path $dir "server.pid"
$modelPathMarker = Split-Path -Leaf (Get-Setting "HARNESS_EMBED_GGUF" (Join-Path $dir "models\bge-m3-FP16.gguf"))
$stopped = 0

if (Test-Path $pidFile) {
    $procId = (Get-Content $pidFile -Raw).Trim()
    if ($procId) {
        $p = Get-Process -Id $procId -ErrorAction SilentlyContinue
        if ($p -and $p.ProcessName -eq "llama-server") {
            Stop-Process -Id $procId -Force
            Write-Output "Stopped PID $procId (from server.pid)."
            $stopped++
        }
    }
    Remove-Item $pidFile -Force -ErrorAction SilentlyContinue
}

# Sweep: any other llama-server.exe running our model that the lock file
# didn't know about (crash before lock cleanup, manual launch, etc).
$orphans = Get-CimInstance Win32_Process -Filter "Name = 'llama-server.exe'" |
    Where-Object { $_.CommandLine -and $_.CommandLine.Contains($modelPathMarker) }
foreach ($o in $orphans) {
    Stop-Process -Id $o.ProcessId -Force -ErrorAction SilentlyContinue
    Write-Output "Swept orphan PID $($o.ProcessId): $($o.CommandLine)"
    $stopped++
}

if ($stopped -eq 0) {
    Write-Output "No embedding server or orphans found running."
} else {
    Write-Output "Total stopped: $stopped"
}
