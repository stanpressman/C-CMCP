# Get the directory where this controller script is located
$CurrentDir = Split-Path -Parent -Path $MyInvocation.MyCommand.Definition

# Window 1: Launch the monitor script with an automatic policy bypass
$MonitorArgs = "-NoExit -ExecutionPolicy Bypass -Command `"Set-Location '$CurrentDir'; .\monitor-claude-requests.ps1`""
Start-Process powershell.exe -ArgumentList $MonitorArgs

# Window 2: Open a fresh prompt with a policy bypass, ready for your manual commands
$InteractiveArgs = "-NoExit -ExecutionPolicy Bypass -Command `"Set-Location '$CurrentDir'`""
Start-Process powershell.exe -ArgumentList $InteractiveArgs