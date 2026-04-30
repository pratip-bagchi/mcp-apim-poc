# Stops any local MCP server bound to TCP 5080.
$ErrorActionPreference = 'SilentlyContinue'

$conns = Get-NetTCPConnection -LocalPort 5080 -State Listen
if (-not $conns) {
    Write-Host "No process is listening on port 5080." -ForegroundColor DarkGray
    return
}

$conns | Select-Object -ExpandProperty OwningProcess -Unique | ForEach-Object {
    $proc = Get-Process -Id $_ -ErrorAction SilentlyContinue
    if ($proc) {
        Write-Host "Stopping PID $($proc.Id) ($($proc.ProcessName)) ..." -ForegroundColor Yellow
        Stop-Process -Id $proc.Id -Force
    }
}
Write-Host "MCP server stopped." -ForegroundColor Green
