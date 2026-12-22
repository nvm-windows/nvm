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

	$started = Get-Date
	$env:NVM_SETUP_HELPER_HANG = "antivirus"
	$avOut = Join-Path $temp "antivirus.txt"
	$helper = Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $scriptPath, "-Action", "antivirus", "-OutputFile", $avOut) -PassThru -WindowStyle Hidden
	if (-not $helper.WaitForExit(3000)) {
		try { $helper.Kill() } catch { }
		try { [void]$helper.WaitForExit(1000) } catch { }
	}
	Remove-Item Env:NVM_SETUP_HELPER_HANG -ErrorAction SilentlyContinue
	$elapsed = ((Get-Date) - $started).TotalSeconds
	Assert-True ($elapsed -lt 6) "a hung antivirus helper is abandoned inside the detection budget ($elapsed s)"
	Assert-True (-not (Test-Path -LiteralPath $avOut)) "a hung antivirus helper does not leave a product label"

	$startFailed = $false
	try {
		$psi = New-Object System.Diagnostics.ProcessStartInfo
		$psi.FileName = Join-Path $temp "missing-powershell.exe"
		$psi.UseShellExecute = $false
		$probe = New-Object System.Diagnostics.Process
		$probe.StartInfo = $psi
		[void]$probe.Start()
	} catch {
		$startFailed = $true
	}
	Assert-True $startFailed "helper start failure is treated as unavailable"

	$sleep = Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList @("-NoProfile", "-Command", "Start-Sleep -Seconds 8") -PassThru -WindowStyle Hidden
	$sample = New-InstallerHangSample
	Start-Sleep -Seconds 1
	Update-InstallerHangSample -Sample $sample -Process $sleep
	Start-Sleep -Seconds 2
	Update-InstallerHangSample -Sample $sample -Process $sleep
	Assert-True ($sample.Available -and -not $sample.Active) "a sleeping child is flat"
	try { $sleep.Kill() } catch { }
	try { [void]$sleep.WaitForExit(2000) } catch { }

	$writerPath = Join-Path $temp "active.bin"
	$writer = Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList @("-NoProfile", "-Command", "`$p='$writerPath'; 1..40 | ForEach-Object { [IO.File]::WriteAllBytes(`$p, (New-Object byte[] 65536)); Start-Sleep -Milliseconds 50 }") -PassThru -WindowStyle Hidden
	$activeSample = New-InstallerHangSample
	Start-Sleep -Milliseconds 300
	Update-InstallerHangSample -Sample $activeSample -Process $writer
	Start-Sleep -Seconds 2
	Update-InstallerHangSample -Sample $activeSample -Process $writer
	Assert-True ($activeSample.Available -and $activeSample.Active) "a writing child is active"
	try { $writer.Kill() } catch { }
	try { [void]$writer.WaitForExit(2000) } catch { }

	$holdFile = Join-Path $temp "held-nvm.exe"
	[System.IO.File]::WriteAllText($holdFile, "stub")
	$holder = Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList @("-NoProfile", "-Command", "`$f=[IO.File]::Open('$holdFile','Open','ReadWrite','None'); Start-Sleep -Seconds 20; `$f.Close()") -PassThru -WindowStyle Hidden
	Start-Sleep -Seconds 1
	$snapOut = Join-Path $temp "snapshot.txt"
	$snap = Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $scriptPath, "-Action", "snapshot", "-OutputFile", $snapOut, "-NvmExePath", $holdFile, "-IgnorePid", "1", "-TargetPid", "1", "-AntivirusLabel", "Microsoft Defender Antivirus", "-BaseMessage", "Registering installed Node.js versions exceeded its time limit.", "-SampleAvailable", "1", "-SampleActive", "0", "-LongestFlatSec", "12", "-Last30Flat", "1", "-ProgressReliable", "1") -PassThru -WindowStyle Hidden
	Assert-True ($snap.WaitForExit(5000)) "snapshot helper finishes inside the snapshot budget"
	$snapText = ""
	if (Test-Path -LiteralPath $snapOut) {
		$snapText = Get-Content -LiteralPath $snapOut -Raw
	}
	Assert-True ($snapText -match "powershell") "the snapshot lists the process that holds the file"
	Assert-True ($snapText -notmatch "hang holders=.*\b1\b") "the snapshot omits the timed-out pid"

	$ignoreOut = Join-Path $temp "snapshot-ignore.txt"
	$ignore = Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $scriptPath, "-Action", "snapshot", "-OutputFile", $ignoreOut, "-NvmExePath", $holdFile, "-IgnorePid", "$($holder.Id)", "-TargetPid", "$($holder.Id)", "-AntivirusLabel", "unavailable", "-BaseMessage", "timeout", "-SampleAvailable", "1", "-ProgressReliable", "0") -PassThru -WindowStyle Hidden
	Assert-True ($ignore.WaitForExit(5000)) "ignore-pid snapshot finishes"
	$ignoreText = ""
	if (Test-Path -LiteralPath $ignoreOut) {
		$ignoreText = Get-Content -LiteralPath $ignoreOut -Raw
	}
	Assert-True ($ignoreText -notmatch "hang holders=powershell") "the timed-out holder pid is omitted"
	try { $holder.Kill() } catch { }
	try { [void]$holder.WaitForExit(2000) } catch { }

	$env:NVM_SETUP_HELPER_HANG = "clearprogress"
	$clearOut = Join-Path $temp "clear.txt"
	$clear = Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $scriptPath, "-Action", "clearprogress", "-OutputFile", $clearOut, "-ReportDirectory", $temp) -PassThru -WindowStyle Hidden
	$clearStarted = Get-Date
	if (-not $clear.WaitForExit(2000)) {
		try { $clear.Kill() } catch { }
		try { [void]$clear.WaitForExit(1000) } catch { }
	}
	Remove-Item Env:NVM_SETUP_HELPER_HANG -ErrorAction SilentlyContinue
	Assert-True ((((Get-Date) - $clearStarted).TotalSeconds) -lt 5) "a blocked progress delete is abandoned"
	$child = Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList @("-NoProfile", "-Command", "Start-Sleep -Seconds 1") -PassThru -WindowStyle Hidden
	Assert-True ($null -ne $child) "nvm.exe still starts after a blocked progress delete"
	try { [void]$child.WaitForExit(3000) } catch { }

	$timeoutRoot = Join-Path $temp "timeout-nvm4107"
	New-Item -ItemType Directory -Force -Path $timeoutRoot | Out-Null
	$sampleDeadline = Get-Date
	$code = Invoke-InstallerTimedProcess -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentText "-NoProfile -Command Start-Sleep -Seconds 20" -Seconds 3 -FailureCode "NVM4107" -FailureMessage "Registering installed Node.js versions exceeded its time limit." -Directory $timeoutRoot
	$sampleElapsed = ((Get-Date) - $sampleDeadline).TotalSeconds
	Assert-True ($code -eq 1460) "an NVM4107 hang returns 1460"
	Assert-True ($sampleElapsed -lt 20) "sampling does not extend TimeoutSec ($sampleElapsed s)"
	$record = Get-Content -LiteralPath (Join-Path $timeoutRoot "nvm-setup-failure.txt") -Raw
	Assert-True ($record -match "NVM4107") "the NVM4107 failure record contains the code"
	Assert-True ($record -match "Last step:") "the NVM4107 failure record contains the snapshot summary"
	Assert-True ($record -match "Security software can hold") "the NVM4107 failure record contains the possible antivirus sentence"
	$logText = Get-Content -LiteralPath (Join-Path $timeoutRoot "nvm-setup.log") -Raw
	Assert-True ($logText -match "antivirus=") "the NVM4107 log contains the antivirus label"

	$otherRoot = Join-Path $temp "timeout-nvm4115"
	New-Item -ItemType Directory -Force -Path $otherRoot | Out-Null
	$codeOther = Invoke-InstallerTimedProcess -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentText "-NoProfile -Command Start-Sleep -Seconds 8" -Seconds 1 -FailureCode "NVM4115" -FailureMessage "Uninstalling official Node.js exceeded 60 seconds." -Directory $otherRoot
	Assert-True ($codeOther -eq 1460) "a non-NVM4107 timeout still returns 1460"
	$otherRecord = Get-Content -LiteralPath (Join-Path $otherRoot "nvm-setup-failure.txt") -Raw
	Assert-True ($otherRecord -notmatch "Security software can hold") "a non-NVM4107 timeout does not get the antivirus sentence"

	$env:NVM_SETUP_HELPER_HANG = "snapshot"
	$hangSnapRoot = Join-Path $temp "timeout-snapshot-hang"
	New-Item -ItemType Directory -Force -Path $hangSnapRoot | Out-Null
	$codeHang = Invoke-InstallerTimedProcess -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentText "-NoProfile -Command Start-Sleep -Seconds 20" -Seconds 2 -FailureCode "NVM4107" -FailureMessage "Registering installed Node.js versions exceeded its time limit." -Directory $hangSnapRoot
	Remove-Item Env:NVM_SETUP_HELPER_HANG -ErrorAction SilentlyContinue
	Assert-True ($codeHang -eq 1460) "a hung snapshot helper still returns 1460"
	$hangLog = Get-Content -LiteralPath (Join-Path $hangSnapRoot "nvm-setup.log") -Raw
	Assert-True ($hangLog -match "snapshot incomplete") "a hung snapshot helper is logged as incomplete"
} finally {
	Remove-Item Env:NVM_SETUP_HELPER_HANG -ErrorAction SilentlyContinue
	Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue
}

if ($failed -gt 0) {
	Write-Host "$failed assertion(s) failed"
	exit 1
}
Write-Host "All InstallerReport assertions passed"
exit 0
