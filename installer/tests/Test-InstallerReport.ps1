#Requires -Version 5.1
$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

$scriptPath = Join-Path $PSScriptRoot "..\InstallerReport.ps1"
. $scriptPath

$failed = 0
function Assert-True([bool]$Condition, [string]$Message) {
	if (-not $Condition) {
		Write-Host "FAIL: $Message"
		$script:failed++
	} else {
		Write-Host "ok: $Message"
	}
}

$temp = Join-Path ([System.IO.Path]::GetTempPath()) ("nvm-report-test-" + [guid]::NewGuid().ToString("n"))
New-Item -ItemType Directory -Force -Path $temp | Out-Null
try {
	$logPath = Join-Path $temp "nvm-setup.log"
	$lines = 1..200 | ForEach-Object { "2026-12-01 12:00:00 line $_ C:\Users\$env:USERNAME\AppData\Local\Author Software\nvm" }
	[System.IO.File]::WriteAllText($logPath, ($lines -join "`n") + "`n")

	$report = Get-InstallerIssueReport -FailureCode "NVM4107" -FailureMessage "Registering installed Node.js versions exceeded its time limit." -LogPath $logPath
	Assert-True ($report.UrlBody -match "NVM4107") "UrlBody includes failure code"
	Assert-True ($report.UrlBody -match "autosubmission") "UrlBody includes autosubmission marker"
	Assert-True ($report.UrlBody -match "line 200") "UrlBody includes log tail"
	Assert-True ($report.UrlBody -notmatch [regex]::Escape($env:USERNAME) -or $report.UrlBody -match "<user>") "UrlBody redacts username path"
	Assert-True ($report.UrlBody -notmatch "(?i)Paste it below this line") "UrlBody does not ask users to paste"
	Assert-True ($report.Clipboard -match "clipboard") "Clipboard note remains for full log"

	$url = New-InstallerIssueCreateUrl -FailureCode "NVM4107" -FailureMessage "Registering installed Node.js versions exceeded its time limit." -Excerpt $report.Excerpt
	Assert-True ($url.StartsWith("https://github.com/nvm-windows/nvm/issues/new?")) "create URL targets nvm issues/new"
	Assert-True ($url.Length -le 7800) "create URL stays within length budget ($($url.Length))"
	Assert-True ($url -match "body=") "create URL includes body"

	$huge = ("x" * 20000)
	$urlHuge = New-InstallerIssueCreateUrl -FailureCode "NVM4107" -FailureMessage "boom" -Excerpt $huge
	Assert-True ($urlHuge.Length -le 7800) "huge excerpt still fits URL budget ($($urlHuge.Length))"
} finally {
	Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue
}

if ($failed -gt 0) {
	Write-Host "$failed assertion(s) failed"
	exit 1
}
Write-Host "All InstallerReport assertions passed"
exit 0
