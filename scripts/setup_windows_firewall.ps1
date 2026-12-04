# Narrowly scoped Windows Firewall setup for WirelessDisplayReceiver (Private Networks ONLY)
# Run in an elevated PowerShell prompt once during installation if prompted.

param(
    [Parameter(Mandatory=$true)]
    [string]$ReceiverExePath
)

$ErrorActionPreference = "Stop"

if (-not (Test-Path $ReceiverExePath)) {
    throw "Receiver executable not found at: $ReceiverExePath"
}

# Remove stale rules if upgrading
Get-NetFirewallRule -DisplayName "WirelessDisplay Receiver*" -ErrorAction SilentlyContinue | Remove-NetFirewallRule

# 1. Authenticated Signaling Listener (TCP 49820, Private Profile Only)
New-NetFirewallRule `
    -DisplayName "WirelessDisplay Receiver (Signaling TCP)" `
    -Direction Inbound `
    -Program $ReceiverExePath `
    -Protocol TCP `
    -LocalPort 49820 `
    -Profile Private `
    -Action Allow | Out-Null

# 2. WebRTC DTLS-SRTP Media & mDNS Discovery (UDP, Scoped to Receiver Executable & Private Subnet Only)
New-NetFirewallRule `
    -DisplayName "WirelessDisplay Receiver (WebRTC Media UDP)" `
    -Direction Inbound `
    -Program $ReceiverExePath `
    -Protocol UDP `
    -RemoteAddress LocalSubnet `
    -Profile Private `
    -Action Allow | Out-Null

Write-Host "Configured Private-network LocalSubnet firewall rules for $ReceiverExePath"
