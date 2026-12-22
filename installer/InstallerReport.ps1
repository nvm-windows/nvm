param(
	[ValidateSet("run", "dialog", "submit", "budget", "antivirus", "clearprogress", "snapshot")]
	[string]$Action = "run",

	[string]$Exe = "",

	[string]$Arguments = "",

	[string]$ArgumentsFile = "",

	[string]$Arg1 = "",

	[string]$Arg2 = "",

	[string]$Arg3 = "",

	[string]$Arg4 = "",

	[string]$Arg5 = "",

	[string]$Arg6 = "",

	[int]$TimeoutSec = 180,

	[string]$Code = "",

	[string]$Message = "",

	[switch]$SoftFail,

	[switch]$RunAs,

	[string]$RollbackProductCode = "",

	[string]$RollbackCommandLog = "",

	[string]$ReportDirectory = "",

	[ValidateSet("step", "copy", "adopt", "elevated", "uninstall", "walk")]
	[string]$BudgetKind = "step",

	[int]$VersionCount = 0,

	[string]$OutputFile = "",

	[string]$ProgressPath = "",

	[int]$TargetPid = 0,

	[string]$NvmExePath = "",

	[string]$NodeExePath = "",

	[int]$IgnorePid = 0,

	[string]$AntivirusLabel = "",

	[string]$BaseMessage = "",

	[int]$SampleAvailable = 0,

	[int]$SampleActive = 0,

	[int]$LongestFlatSec = 0,

	[int]$Last30Flat = 0,

	[int]$ProgressReliable = 1,

	[string]$PidFile = ""
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

function Get-InstallerStepBudgetSeconds {
	param(
		[ValidateSet("step", "copy", "adopt", "elevated", "uninstall", "walk")]
		[string]$Kind,
		[int]$Count = 0
	)
	# Budgets are hang limits. A slow machine should finish well under them.
	if ($Kind -eq "adopt") {
		return 900
	}
	if ($Kind -eq "uninstall") {
		return 600
	}
	if ($Kind -eq "elevated") {
		return 300
	}
	if ($Kind -eq "copy") {
		# Hang limit floor used by Pascal CopyHardTimeoutSec (300..900). Kept for budget queries only;
		# timed ExecStep no longer routes through this script for non-elevated steps.
		if ($Count -le 0) {
			return 0
		}
		return 300
	}
	if ($Kind -eq "walk") {
		if ($Count -lt 1) {
			$Count = 1
		}
		$budget = 120 * $Count
		if ($budget -lt 600) {
			return 600
		}
		if ($budget -gt 1800) {
			return 1800
		}
		return $budget
	}
	return 180
}

function Get-InstallerReportDirectory {
	param([string]$Override = "")
	if (-not [string]::IsNullOrWhiteSpace($Override)) {
		return $Override
	}
	$programData = [Environment]::GetFolderPath([Environment+SpecialFolder]::CommonApplicationData)
	if ([string]::IsNullOrWhiteSpace($programData)) {
		$programData = Join-Path $env:SystemDrive "ProgramData"
	}
	return Join-Path $programData "Author Software"
}

function ConvertTo-RedactedInstallerText {
	param(
		[string]$Text,
		[string]$UserName = "",
		[string]$ComputerName = "",
		[string]$DomainName = "",
		[string]$DnsDomain = ""
	)
	if ($null -eq $Text) {
		return ""
	}
	$redacted = $Text
	if ([string]::IsNullOrWhiteSpace($UserName)) {
		$UserName = [Environment]::UserName
	}
	if ([string]::IsNullOrWhiteSpace($ComputerName)) {
		$ComputerName = [Environment]::MachineName
	}
	if ([string]::IsNullOrWhiteSpace($DomainName)) {
		$DomainName = [Environment]::UserDomainName
	}
	if ([string]::IsNullOrWhiteSpace($DnsDomain)) {
		$DnsDomain = [Environment]::GetEnvironmentVariable("USERDNSDOMAIN")
		if ([string]::IsNullOrWhiteSpace($DnsDomain)) {
			try {
				$DnsDomain = [System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().DomainName
			} catch {
				$DnsDomain = ""
			}
		}
	}

	$redacted = [regex]::Replace($redacted, '(?i)([a-z][a-z0-9+.-]*://)[^/\s:@]+:[^/\s@]+@', '$1<credentials>@')
	$redacted = [regex]::Replace($redacted, '(?i)\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\b', '<email>')
	$redacted = [regex]::Replace($redacted, '(?i)\\\\[^\\\s]+\\[^\\\s]+', '\\<server>\<share>')
	$redacted = [regex]::Replace($redacted, '(?i)([A-Za-z]:\\Users\\)(?!(?:Public|Default User|Default|All Users)(?=\\|$))[^\\\r\n]+', '$1<user>')
	$redacted = [regex]::Replace($redacted, '(?i)OneDrive - [^\\\r\n]+', 'OneDrive - <organization>')

	foreach ($token in @($DnsDomain, $DomainName, $ComputerName, $UserName)) {
		if ([string]::IsNullOrWhiteSpace($token) -or $token.Length -lt 2) {
			continue
		}
		$marker = '<user>'
		if ($token -eq $ComputerName) {
			$marker = '<computer>'
		} elseif (($token -eq $DomainName) -or ($token -eq $DnsDomain)) {
			$marker = '<domain>'
		}
		$escaped = [regex]::Escape($token)
		$redacted = [regex]::Replace($redacted, "(?i)(?<![A-Za-z0-9])$escaped(?![A-Za-z0-9])", $marker)
	}
	$redacted = [regex]::Replace($redacted, "S-1-5-21-\d+(?:-\d+)+", '<sid>')
	return $redacted
}

function Get-InstallerReportExcerpt {
	param(
		[string]$Text,
		[int]$MaxChars = 32768
	)
	if ($null -eq $Text) {
		return ""
	}
	if ($MaxChars -lt 1) {
		return ""
	}
	if ($Text.Length -le $MaxChars) {
		return $Text
	}
	return $Text.Substring($Text.Length - $MaxChars)
}

# Raw excerpt budget for issues/new?body= before EscapeDataString.
# Encoding can expand ~2-3x; keep the full URL under common browser limits.
$script:InstallerIssueUrlExcerptMaxChars = 3500
$script:InstallerIssueUrlMaxChars = 7800

function New-InstallerIssueUrlBody {
	param(
		[string]$FailureCode,
		[string]$FailureMessage,
		[string]$Excerpt = "",
		[int]$MaxExcerptChars = 0
	)
	if ($MaxExcerptChars -le 0) {
		$MaxExcerptChars = $script:InstallerIssueUrlExcerptMaxChars
	}
	$urlExcerpt = Get-InstallerReportExcerpt -Text $Excerpt -MaxChars $MaxExcerptChars
	$fence = [string]::new([char]96, 3) # ```
	$parts = New-Object System.Collections.Generic.List[string]
	[void]$parts.Add("Install code: $FailureCode")
	[void]$parts.Add("")
	[void]$parts.Add("$FailureMessage")
	[void]$parts.Add("")
	[void]$parts.Add("autosubmission")
	if (-not [string]::IsNullOrWhiteSpace($urlExcerpt)) {
		[void]$parts.Add("")
		[void]$parts.Add($fence)
		[void]$parts.Add($urlExcerpt.TrimEnd())
		[void]$parts.Add($fence)
	}
	if (-not [string]::IsNullOrEmpty($Excerpt) -and ($Excerpt.Length -gt $urlExcerpt.Length)) {
		[void]$parts.Add("")
		[void]$parts.Add("(Log truncated to the last $MaxExcerptChars characters for the issue form. Full redacted log is on the clipboard if you need more.)")
	}
	return ($parts -join "`r`n").TrimEnd()
}

function Write-InstallerFailureRecord {
	param(
		[Parameter(Mandatory = $true)]
		[string]$FailureCode,
		[Parameter(Mandatory = $true)]
		[string]$FailureMessage,
		[string]$Directory = ""
	)
	$dir = Get-InstallerReportDirectory $Directory
	New-Item -ItemType Directory -Force -Path $dir | Out-Null
	$logPath = Join-Path $dir "nvm-setup.log"
	$oneLine = ($FailureMessage -replace "[\r\n]+", " ").Trim()
	$stamp = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
	$line = "$stamp $FailureCode $oneLine"
	[System.IO.File]::AppendAllText($logPath, $line + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))
	$recordPath = Join-Path $dir "nvm-setup-failure.txt"
	$body = $FailureCode + "`n" + $oneLine + "`n" + $logPath + "`n"
	[System.IO.File]::WriteAllText($recordPath, $body, [System.Text.UTF8Encoding]::new($false))
	if (-not [string]::IsNullOrWhiteSpace($PSCommandPath) -and (Test-Path -LiteralPath $PSCommandPath)) {
		Copy-Item -LiteralPath $PSCommandPath -Destination (Join-Path $dir "InstallerReport.ps1") -Force
	}
	return $logPath
}

function Invoke-InstallerProductRollback {
	param(
		[string]$ProductCode,
		[string]$CommandLog = ""
	)
	if ([string]::IsNullOrWhiteSpace($ProductCode)) {
		return
	}
	$rendered = "msiexec.exe /x $ProductCode /qn /norestart"
	if (-not [string]::IsNullOrWhiteSpace($CommandLog)) {
		[System.IO.File]::WriteAllText($CommandLog, $rendered)
		return
	}
	$delayed = "ping -n 8 127.0.0.1 >nul & $rendered"
	Start-Process -FilePath "$env:SystemRoot\System32\cmd.exe" -ArgumentList @("/c", $delayed) -WindowStyle Hidden | Out-Null
}

function Invoke-InstallerTimedProcess {
	param(
		[Parameter(Mandatory = $true)]
		[string]$FilePath,
		[string]$ArgumentText = "",
		[int]$Seconds = 60,
		[string]$FailureCode = "",
		[string]$FailureMessage = "",
		[switch]$AllowNonZero,
		[switch]$Elevate,
		[string]$ProductCode = "",
		[string]$ProductRollbackLog = "",
		[string]$Directory = ""
	)
	if ($Seconds -lt 1) {
		$msg = $FailureMessage
		if ([string]::IsNullOrWhiteSpace($msg)) {
			$msg = "The setup step exceeded its time limit."
		}
		Write-InstallerFailureRecord -FailureCode $FailureCode -FailureMessage $msg -Directory $Directory | Out-Null
		Invoke-InstallerProductRollback -ProductCode $ProductCode -CommandLog $ProductRollbackLog
		return 1460
	}

	$hangDiag = ($FailureCode -eq "NVM4107")
	$antivirus = ""
	$progressReliable = $true
	$progressPath = Get-InstallerSetupProgressPath -Directory $Directory
	if ($hangDiag) {
		$antivirus = Invoke-InstallerAntivirusQuery -Directory $Directory
		Write-InstallerSetupLog -Message ("antivirus=" + $antivirus) -Directory $Directory
		$progressReliable = Invoke-InstallerClearProgress -Directory $Directory
	}

	$psi = New-Object System.Diagnostics.ProcessStartInfo
	$psi.FileName = $FilePath
	$psi.Arguments = $ArgumentText
	if ($Elevate) {
		$psi.UseShellExecute = $true
		$psi.Verb = "RunAs"
		$psi.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Normal
	} else {
		$psi.UseShellExecute = $false
		$psi.CreateNoWindow = $true
		if ($hangDiag) {
			$psi.EnvironmentVariables["NVM_SETUP_PROGRESS"] = $progressPath
		}
	}
	$process = New-Object System.Diagnostics.Process
	$process.StartInfo = $psi
	try {
		[void]$process.Start()
	} catch {
		if ($hangDiag) {
			Clear-InstallerChildProgressEnv
		}
		if ($Elevate) {
			return 1223
		}
		throw
	}

	$sample = New-InstallerHangSample
	$deadline = [datetime]::UtcNow.AddSeconds($Seconds)
	$exited = $false
	while (-not $exited) {
		$remainMs = [int][Math]::Ceiling(($deadline - [datetime]::UtcNow).TotalMilliseconds)
		if ($remainMs -lt 1) {
			break
		}
		$sliceMs = 2000
		if ($remainMs -lt $sliceMs) {
			$sliceMs = $remainMs
		}
		$exited = $process.WaitForExit($sliceMs)
		if ((-not $exited) -and $hangDiag) {
			Update-InstallerHangSample -Sample $sample -Process $process
		}
	}

	if (-not $exited) {
		$failMessage = $FailureMessage
		if ([string]::IsNullOrWhiteSpace($failMessage)) {
			$failMessage = "The setup step exceeded its time limit."
		}
		if ($hangDiag) {
			$nodePath = Read-InstallerProgressNodePath -ProgressPath $progressPath
			$snapshot = Invoke-InstallerHangSnapshot -Directory $Directory -TargetPid $process.Id -NvmExePath $FilePath -NodeExePath $nodePath -ProgressPath $progressPath -AntivirusLabel $antivirus -BaseMessage $failMessage -Sample $sample -ProgressReliable $progressReliable
			if ($null -ne $snapshot) {
				$failMessage = [string]$snapshot.FailureMessage
				foreach ($line in @($snapshot.LogLines)) {
					Write-InstallerSetupLog -Message $line -Directory $Directory
				}
			} else {
				Write-InstallerSetupLog -Message "snapshot incomplete" -Directory $Directory
				$failMessage = Format-InstallerHangFailureMessage -BaseMessage $failMessage -AntivirusLabel $antivirus -SnapshotComplete $false -ProgressReliable $progressReliable -Sample $sample -ProgressStep "" -Holders @()
			}
		}
		try {
			$process.Kill()
		} catch {
		}
		try {
			[void]$process.WaitForExit(5000)
		} catch {
		}
		if ($hangDiag) {
			Clear-InstallerChildProgressEnv
		}
		Write-InstallerFailureRecord -FailureCode $FailureCode -FailureMessage $failMessage -Directory $Directory | Out-Null
		Invoke-InstallerProductRollback -ProductCode $ProductCode -CommandLog $ProductRollbackLog
		return 1460
	}
	if ($hangDiag) {
		Clear-InstallerChildProgressEnv
	}
	$code = $process.ExitCode
	if ((-not $AllowNonZero) -and $code -ne 0 -and $code -ge 8) {
		$msg = $FailureMessage
		if ([string]::IsNullOrWhiteSpace($msg)) {
			$msg = "The setup step failed with exit code $code."
		}
		Write-InstallerFailureRecord -FailureCode $FailureCode -FailureMessage $msg -Directory $Directory | Out-Null
		Invoke-InstallerProductRollback -ProductCode $ProductCode -CommandLog $ProductRollbackLog
	}
	return $code
}

function Read-InstallerFailureRecord {
	param([string]$Directory = "")
	$candidates = @()
	if (-not [string]::IsNullOrWhiteSpace($Directory)) {
		$candidates += (Join-Path $Directory "nvm-setup-failure.txt")
	}
	$candidates += (Join-Path (Get-InstallerReportDirectory "") "nvm-setup-failure.txt")
	$local = Join-Path $env:LOCALAPPDATA "Author Software\nvm-setup-failure.txt"
	$candidates += $local
	foreach ($path in $candidates) {
		if (Test-Path -LiteralPath $path) {
			$lines = [System.IO.File]::ReadAllLines($path)
			$code = if ($lines.Length -gt 0) { $lines[0] } else { "" }
			$msg = if ($lines.Length -gt 1) { $lines[1] } else { "" }
			$log = if ($lines.Length -gt 2) { $lines[2] } else { "" }
			return [pscustomobject]@{ Code = $code; Message = $msg; Log = $log }
		}
	}
	return $null
}

function Get-InstallerIssueReport {
	param(
		[string]$FailureCode,
		[string]$FailureMessage,
		[string]$LogPath
	)
	$logText = ""
	if (-not [string]::IsNullOrWhiteSpace($LogPath) -and (Test-Path -LiteralPath $LogPath)) {
		$logText = [System.IO.File]::ReadAllText($LogPath)
	}
	$redacted = ConvertTo-RedactedInstallerText -Text $logText
	$excerpt = Get-InstallerReportExcerpt -Text $redacted
	$urlBody = New-InstallerIssueUrlBody -FailureCode $FailureCode -FailureMessage $FailureMessage -Excerpt $excerpt
	$summary = @"
Install code: $FailureCode

$FailureMessage

autosubmission

Redacted log excerpt is included below. Full redacted log is also on the clipboard if needed.

"@
	return [pscustomobject]@{
		Summary = $summary.TrimEnd()
		Excerpt = $excerpt
		UrlBody = $urlBody
		Clipboard = ($summary + "`r`n" + $excerpt).TrimEnd()
	}
}

function New-InstallerIssueCreateUrl {
	param(
		[string]$FailureCode,
		[string]$FailureMessage,
		[string]$Excerpt = ""
	)
	$title = [uri]::EscapeDataString("$FailureCode installer failure")
	$labels = [uri]::EscapeDataString("autosubmission,$FailureCode")
	$maxExcerpt = $script:InstallerIssueUrlExcerptMaxChars
	$url = ""
	while ($true) {
		$bodyText = New-InstallerIssueUrlBody -FailureCode $FailureCode -FailureMessage $FailureMessage -Excerpt $Excerpt -MaxExcerptChars $maxExcerpt
		$body = [uri]::EscapeDataString($bodyText)
		$url = "https://github.com/nvm-windows/nvm/issues/new?title=$title&body=$body&labels=$labels"
		if ($url.Length -le $script:InstallerIssueUrlMaxChars) {
			break
		}
		if ($maxExcerpt -le 500) {
			$bodyText = New-InstallerIssueUrlBody -FailureCode $FailureCode -FailureMessage $FailureMessage -Excerpt "" -MaxExcerptChars 0
			$body = [uri]::EscapeDataString($bodyText)
			$url = "https://github.com/nvm-windows/nvm/issues/new?title=$title&body=$body&labels=$labels"
			break
		}
		$maxExcerpt = [Math]::Max(500, [int]([Math]::Floor($maxExcerpt * 0.7)))
	}
	return $url
}

function Open-InstallerIssue {
	param([string]$Directory = "")
	$record = Read-InstallerFailureRecord -Directory $Directory
	if ($null -eq $record) {
		throw "No installer failure record was found."
	}
	$report = Get-InstallerIssueReport -FailureCode $record.Code -FailureMessage $record.Message -LogPath $record.Log
	try {
		Set-Clipboard -Value $report.Clipboard
	} catch {
		# Clipboard is optional; issue body already carries a capped excerpt.
	}
	$existing = ""
	try {
		$query = [uri]::EscapeDataString("repo:nvm-windows/nvm is:issue is:open `"$($record.Code)`" in:body")
		$search = Invoke-RestMethod -Uri "https://api.github.com/search/issues?q=$query&per_page=1" -Headers @{ "User-Agent" = "nvm-windows-setup" }
		if ($search.total_count -gt 0 -and $search.items) {
			$existing = [string]$search.items[0].html_url
		}
	} catch {
		$existing = ""
	}
	if (-not [string]::IsNullOrWhiteSpace($existing)) {
		Start-Process $existing | Out-Null
		return $existing
	}
	$url = New-InstallerIssueCreateUrl -FailureCode $record.Code -FailureMessage $record.Message -Excerpt $report.Excerpt
	Start-Process $url | Out-Null
	return $url
}

function Show-InstallerFailureDialog {
	param([string]$Directory = "")
	$script:InstallerDialogDirectory = $Directory
	$record = Read-InstallerFailureRecord -Directory $Directory
	if ($null -eq $record) {
		return
	}
	Add-Type -AssemblyName System.Windows.Forms
	Add-Type -AssemblyName System.Drawing
	$form = New-Object System.Windows.Forms.Form
	$form.Text = "NVM for Windows Setup"
	$form.Width = 680
	$form.Height = 420
	$form.StartPosition = "CenterScreen"
	$form.FormBorderStyle = "FixedDialog"
	$form.MaximizeBox = $false
	$form.MinimizeBox = $false
	$label = New-Object System.Windows.Forms.Label
	$label.Left = 16
	$label.Top = 16
	$label.Width = 630
	$label.Height = 220
	$label.Text = "$($record.Code)`r`n$($record.Message)`r`n`r`nLog:"
	$path = New-Object System.Windows.Forms.TextBox
	$path.Left = 16
	$path.Top = 244
	$path.Width = 630
	$path.ReadOnly = $true
	$path.Text = $record.Log
	$close = New-Object System.Windows.Forms.Button
	$close.Text = "Close"
	$close.Left = 460
	$close.Top = 330
	$close.Width = 80
	$close.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
	$submit = New-Object System.Windows.Forms.Button
	$submit.Text = "Submit Issue"
	$submit.Left = 550
	$submit.Top = 330
	$submit.Width = 100
	$submit.Add_Click({
		try {
			Open-InstallerIssue -Directory $script:InstallerDialogDirectory | Out-Null
		} catch {
			[System.Windows.Forms.MessageBox]::Show($_.Exception.Message, "NVM for Windows Setup")
		}
		$form.Close()
	})
	$form.Controls.AddRange(@($label, $path, $close, $submit))
	$form.AcceptButton = $close
	$form.CancelButton = $close
	[void]$form.ShowDialog()
}

function Get-InstallerSetupProgressPath {
	param([string]$Directory = "")
	return Join-Path (Get-InstallerReportDirectory $Directory) "nvm-setup-progress.txt"
}

function Write-InstallerSetupLog {
	param(
		[string]$Message,
		[string]$Directory = ""
	)
	$dir = Get-InstallerReportDirectory $Directory
	New-Item -ItemType Directory -Force -Path $dir | Out-Null
	$logPath = Join-Path $dir "nvm-setup.log"
	$oneLine = ($Message -replace "[\r\n]+", " ").Trim()
	$stamp = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
	[System.IO.File]::AppendAllText($logPath, "$stamp $oneLine" + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))
}

function Clear-InstallerChildProgressEnv {
	try {
		[Environment]::SetEnvironmentVariable("NVM_SETUP_PROGRESS", $null, "Process")
	} catch {
	}
}

function Wait-InstallerHelperHang {
	param([string]$Name)
	$hang = [Environment]::GetEnvironmentVariable("NVM_SETUP_HELPER_HANG")
	if ($hang -eq $Name) {
		Start-Sleep -Seconds 120
	}
}

function Get-InstallerHelperScriptPath {
	$candidates = @()
	if (-not [string]::IsNullOrWhiteSpace($PSCommandPath)) {
		$candidates += $PSCommandPath
	}
	if (-not [string]::IsNullOrWhiteSpace($PSScriptRoot)) {
		$candidates += (Join-Path $PSScriptRoot "InstallerReport.ps1")
		$candidates += (Join-Path (Split-Path -Parent $PSScriptRoot) "InstallerReport.ps1")
	}
	foreach ($candidate in $candidates) {
		if ([string]::IsNullOrWhiteSpace($candidate)) {
			continue
		}
		if (((Split-Path -Leaf $candidate) -ieq "InstallerReport.ps1") -and (Test-Path -LiteralPath $candidate)) {
			return $candidate
		}
	}
	return $PSCommandPath
}

function Invoke-InstallerNestedHelper {
	param(
		[Parameter(Mandatory = $true)]
		[string]$Action,
		[int]$TimeoutSec = 3,
		[string]$OutputFile = "",
		[string[]]$ExtraArgs = @()
	)
	$scriptPath = Get-InstallerHelperScriptPath
	if ([string]::IsNullOrWhiteSpace($scriptPath) -or -not (Test-Path -LiteralPath $scriptPath)) {
		return $false
	}
	if (-not [string]::IsNullOrWhiteSpace($OutputFile) -and (Test-Path -LiteralPath $OutputFile)) {
		Remove-Item -LiteralPath $OutputFile -Force -ErrorAction SilentlyContinue
	}
	$argList = @(
		"-NoProfile",
		"-ExecutionPolicy", "Bypass",
		"-File", $scriptPath,
		"-Action", $Action
	)
	if (-not [string]::IsNullOrWhiteSpace($OutputFile)) {
		$argList += @("-OutputFile", $OutputFile)
	}
	if ($ExtraArgs) {
		$argList += $ExtraArgs
	}
	$psi = New-Object System.Diagnostics.ProcessStartInfo
	$psi.FileName = Join-Path $env:SystemRoot "System32\WindowsPowerShell\v1.0\powershell.exe"
	$psi.Arguments = ($argList | ForEach-Object {
		if ($_ -match '\s') { '"{0}"' -f ($_ -replace '"', '\"') } else { $_ }
	}) -join " "
	$psi.UseShellExecute = $false
	$psi.CreateNoWindow = $true
	$helper = New-Object System.Diagnostics.Process
	$helper.StartInfo = $psi
	try {
		if (-not $helper.Start()) {
			return $false
		}
	} catch {
		return $false
	}
	if (-not $helper.WaitForExit([Math]::Max(1, $TimeoutSec) * 1000)) {
		try { $helper.Kill() } catch { }
		try { [void]$helper.WaitForExit(1000) } catch { }
		return $false
	}
	return ($helper.ExitCode -eq 0)
}

function Compact-InstallerAntivirusNames {
	param([string[]]$Names)
	$out = New-Object System.Collections.Generic.List[string]
	$seen = New-Object System.Collections.Generic.List[string]
	foreach ($name in @($Names)) {
		$trim = ([string]$name).Trim()
		if ([string]::IsNullOrWhiteSpace($trim)) {
			continue
		}
		$key = $trim.ToLowerInvariant()
		$dup = $false
		foreach ($existing in $seen) {
			if ($existing -eq $key -or $existing.Contains($key) -or $key.Contains($existing)) {
				$dup = $true
				break
			}
		}
		if ($dup) {
			continue
		}
		[void]$seen.Add($key)
		[void]$out.Add($trim)
	}
	return @($out)
}

function Get-InstallerAntivirusLabel {
	Wait-InstallerHelperHang -Name "antivirus"
	$names = New-Object System.Collections.Generic.List[string]
	try {
		$products = @(Get-CimInstance -Namespace "root/SecurityCenter2" -ClassName "AntiVirusProduct" -ErrorAction Stop)
		foreach ($product in $products) {
			$display = [string]$product.displayName
			if (-not [string]::IsNullOrWhiteSpace($display)) {
				[void]$names.Add($display)
			}
		}
	} catch {
		return "unavailable"
	}
	$agents = @(
		@{ Service = "ArcticWolfAgent"; Label = "Arctic Wolf Agent" },
		@{ Service = "CSFalconService"; Label = "CrowdStrike Falcon" },
		@{ Service = "SentinelAgent"; Label = "SentinelOne" },
		@{ Service = "CylanceSvc"; Label = "Cylance" },
		@{ Service = "CarbonBlack"; Label = "Carbon Black" },
		@{ Service = "CBDefense"; Label = "Carbon Black" }
	)
	foreach ($agent in $agents) {
		try {
			$svc = Get-Service -Name $agent.Service -ErrorAction SilentlyContinue
			if ($null -ne $svc -and $svc.Status -eq "Running") {
				[void]$names.Add($agent.Label)
			}
		} catch {
		}
	}
	$compact = @(Compact-InstallerAntivirusNames -Names @($names))
	if ($compact.Count -eq 0) {
		return "Not Detected"
	}
	return ($compact -join ", ")
}

function Invoke-InstallerAntivirusQuery {
	param([string]$Directory = "")
	$dir = Get-InstallerReportDirectory $Directory
	New-Item -ItemType Directory -Force -Path $dir | Out-Null
	$output = Join-Path $dir "nvm-setup-antivirus.txt"
	$ok = Invoke-InstallerNestedHelper -Action "antivirus" -TimeoutSec 3 -OutputFile $output -ExtraArgs @("-ReportDirectory", $dir)
	if (-not $ok -or -not (Test-Path -LiteralPath $output)) {
		Write-InstallerSetupLog -Message "antivirus=unavailable" -Directory $Directory
		return "unavailable"
	}
	$label = ([System.IO.File]::ReadAllText($output)).Trim()
	if ([string]::IsNullOrWhiteSpace($label)) {
		return "unavailable"
	}
	return $label
}

function Clear-InstallerSetupProgressFile {
	param([string]$Directory = "")
	Wait-InstallerHelperHang -Name "clearprogress"
	$path = Get-InstallerSetupProgressPath -Directory $Directory
	if (Test-Path -LiteralPath $path) {
		Remove-Item -LiteralPath $path -Force -ErrorAction Stop
	}
}

function Invoke-InstallerClearProgress {
	param([string]$Directory = "")
	$dir = Get-InstallerReportDirectory $Directory
	New-Item -ItemType Directory -Force -Path $dir | Out-Null
	$output = Join-Path $dir "nvm-setup-clearprogress.txt"
	$ok = Invoke-InstallerNestedHelper -Action "clearprogress" -TimeoutSec 2 -OutputFile $output -ExtraArgs @("-ReportDirectory", $dir)
	if (-not $ok) {
		Write-InstallerSetupLog -Message "progress delete unavailable" -Directory $Directory
		return $false
	}
	return $true
}

function Read-InstallerProgressFile {
	param([string]$ProgressPath)
	$result = [ordered]@{
		Step = ""
		Version = ""
		Node = ""
		Readable = $false
	}
	if ([string]::IsNullOrWhiteSpace($ProgressPath) -or -not (Test-Path -LiteralPath $ProgressPath)) {
		return [pscustomobject]$result
	}
	try {
		$lines = [System.IO.File]::ReadAllLines($ProgressPath)
		$result.Readable = $true
		foreach ($line in $lines) {
			if ($line -match '^step=(.*)$') { $result.Step = $Matches[1].Trim() }
			elseif ($line -match '^version=(.*)$') { $result.Version = $Matches[1].Trim() }
			elseif ($line -match '^node=(.*)$') { $result.Node = $Matches[1].Trim() }
		}
	} catch {
		$result.Readable = $false
	}
	return [pscustomobject]$result
}

function Read-InstallerProgressNodePath {
	param([string]$ProgressPath)
	$progress = Read-InstallerProgressFile -ProgressPath $ProgressPath
	return [string]$progress.Node
}

function Initialize-InstallerNativeMethods {
	if ("NvmInstallerNative" -as [type]) {
		return
	}
	Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class NvmInstallerNative {
	[StructLayout(LayoutKind.Sequential)]
	public struct FILETIME {
		public uint dwLowDateTime;
		public uint dwHighDateTime;
	}
	[StructLayout(LayoutKind.Sequential)]
	public struct IO_COUNTERS {
		public ulong ReadOperationCount;
		public ulong WriteOperationCount;
		public ulong OtherOperationCount;
		public ulong ReadTransferCount;
		public ulong WriteTransferCount;
		public ulong OtherTransferCount;
	}
	[StructLayout(LayoutKind.Sequential)]
	public struct RM_UNIQUE_PROCESS {
		public uint dwProcessId;
		public FILETIME ProcessStartTime;
	}
	[StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
	public struct RM_PROCESS_INFO {
		public RM_UNIQUE_PROCESS Process;
		[MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)]
		public string strAppName;
		[MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)]
		public string strServiceShortName;
		public uint ApplicationType;
		public uint AppStatus;
		public uint TSSessionId;
		[MarshalAs(UnmanagedType.Bool)]
		public bool bRestartable;
	}

	[DllImport("kernel32.dll", SetLastError = true)]
	public static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);
	[DllImport("kernel32.dll", SetLastError = true)]
	public static extern bool CloseHandle(IntPtr handle);
	[DllImport("kernel32.dll", SetLastError = true)]
	public static extern bool GetProcessTimes(IntPtr handle, out FILETIME create, out FILETIME exit, out FILETIME kernel, out FILETIME user);
	[DllImport("kernel32.dll", SetLastError = true)]
	public static extern bool GetProcessIoCounters(IntPtr handle, out IO_COUNTERS counters);

	[DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)]
	public static extern int RmStartSession(out uint pSessionHandle, int dwSessionFlags, string strSessionKey);
	[DllImport("rstrtmgr.dll")]
	public static extern int RmEndSession(uint pSessionHandle);
	[DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)]
	public static extern int RmRegisterResources(uint pSessionHandle, uint nFiles, string[] rgsFilenames, uint nApplications, RM_UNIQUE_PROCESS[] rgApplications, uint nServices, string[] rgsServiceNames);
	[DllImport("rstrtmgr.dll")]
	public static extern int RmGetList(uint dwSessionHandle, out uint pnProcInfoNeeded, ref uint pnProcInfo, [In, Out] RM_PROCESS_INFO[] rgAffectedApps, ref uint lpdwRebootReasons);

	public static ulong FileTimeToUInt64(FILETIME value) {
		return ((ulong)value.dwHighDateTime << 32) | value.dwLowDateTime;
	}
}
"@
}

function Get-InstallerProcessCounters {
	param([int]$ProcessId)
	Initialize-InstallerNativeMethods
	$handle = [NvmInstallerNative]::OpenProcess(0x1400, $false, [uint32]$ProcessId)
	if ($handle -eq [IntPtr]::Zero) {
		return $null
	}
	try {
		$create = New-Object NvmInstallerNative+FILETIME
		$exit = New-Object NvmInstallerNative+FILETIME
		$kernel = New-Object NvmInstallerNative+FILETIME
		$user = New-Object NvmInstallerNative+FILETIME
		if (-not [NvmInstallerNative]::GetProcessTimes($handle, [ref]$create, [ref]$exit, [ref]$kernel, [ref]$user)) {
			return $null
		}
		$io = New-Object NvmInstallerNative+IO_COUNTERS
		$ioOk = [NvmInstallerNative]::GetProcessIoCounters($handle, [ref]$io)
		$cpu = [NvmInstallerNative]::FileTimeToUInt64($kernel) + [NvmInstallerNative]::FileTimeToUInt64($user)
		$bytes = [uint64]0
		if ($ioOk) {
			$bytes = $io.ReadTransferCount + $io.WriteTransferCount + $io.OtherTransferCount
		}
		return [pscustomobject]@{
			Cpu = $cpu
			Io = $bytes
			IoAvailable = [bool]$ioOk
		}
	} finally {
		[void][NvmInstallerNative]::CloseHandle($handle)
	}
}

function New-InstallerHangSample {
	return [pscustomobject]@{
		Available = $false
		Active = $false
		LastCpu = [uint64]0
		LastIo = [uint64]0
		HaveLast = $false
		FlatMs = 0
		LongestFlatMs = 0
		Recent = New-Object System.Collections.Generic.List[bool]
	}
}

function Update-InstallerHangSample {
	param(
		[Parameter(Mandatory = $true)]
		$Sample,
		[Parameter(Mandatory = $true)]
		$Process
	)
	$counters = $null
	try {
		$counters = Get-InstallerProcessCounters -ProcessId $Process.Id
	} catch {
		$counters = $null
	}
	if ($null -eq $counters) {
		$Sample.Available = $false
		return
	}
	$Sample.Available = $true
	$active = $true
	if ($Sample.HaveLast) {
		$cpuMoved = $counters.Cpu -gt $Sample.LastCpu
		$ioMoved = $counters.IoAvailable -and ($counters.Io -gt $Sample.LastIo)
		$active = $cpuMoved -or $ioMoved
	}
	$Sample.LastCpu = $counters.Cpu
	$Sample.LastIo = $counters.Io
	$Sample.HaveLast = $true
	$Sample.Active = $active
	if ($active) {
		$Sample.FlatMs = 0
	} else {
		$Sample.FlatMs = [int]$Sample.FlatMs + 2000
		if ($Sample.FlatMs -gt $Sample.LongestFlatMs) {
			$Sample.LongestFlatMs = $Sample.FlatMs
		}
	}
	[void]$Sample.Recent.Add([bool]$active)
	while ($Sample.Recent.Count -gt 15) {
		$Sample.Recent.RemoveAt(0)
	}
}

function Test-InstallerLast30Flat {
	param($Sample)
	if ($null -eq $Sample -or $Sample.Recent.Count -lt 1) {
		return $false
	}
	foreach ($active in $Sample.Recent) {
		if ($active) {
			return $false
		}
	}
	return $true
}

function Get-InstallerRestartManagerHolders {
	param(
		[string[]]$Paths,
		[int]$IgnorePid = 0
	)
	Initialize-InstallerNativeMethods
	$files = @($Paths | Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and (Test-Path -LiteralPath $_) })
	if (@($files).Count -eq 0) {
		return @()
	}
	$session = [uint32]0
	$key = [guid]::NewGuid().ToString("N")
	$start = [NvmInstallerNative]::RmStartSession([ref]$session, 0, $key)
	if ($start -ne 0) {
		return @()
	}
	try {
		$reg = [NvmInstallerNative]::RmRegisterResources($session, [uint32]@($files).Count, $files, 0, $null, 0, $null)
		if ($reg -ne 0) {
			return @()
		}
		$needed = [uint32]0
		$count = [uint32]0
		$reasons = [uint32]0
		$info = $null
		$rc = [NvmInstallerNative]::RmGetList($session, [ref]$needed, [ref]$count, $info, [ref]$reasons)
		if ($needed -lt 1) {
			return @()
		}
		$count = $needed
		$info = New-Object NvmInstallerNative+RM_PROCESS_INFO[] $count
		$rc = [NvmInstallerNative]::RmGetList($session, [ref]$needed, [ref]$count, $info, [ref]$reasons)
		if ($rc -ne 0) {
			return @()
		}
		$holders = New-Object System.Collections.Generic.List[string]
		for ($i = 0; $i -lt $count; $i++) {
			$pidValue = [int]$info[$i].Process.dwProcessId
			if ($IgnorePid -gt 0 -and $pidValue -eq $IgnorePid) {
				continue
			}
			$name = [string]$info[$i].strAppName
			try {
				$proc = Get-Process -Id $pidValue -ErrorAction SilentlyContinue
				if ($null -ne $proc) {
					$name = $proc.ProcessName
				}
			} catch {
			}
			if ([string]::IsNullOrWhiteSpace($name)) {
				$name = "pid $pidValue"
			}
			if (-not $holders.Contains($name)) {
				[void]$holders.Add($name)
			}
		}
		return @($holders)
	} finally {
		[void][NvmInstallerNative]::RmEndSession($session)
	}
}

function Get-InstallerOtherNvmPids {
	param([int]$IgnorePid = 0)
	$pids = @()
	try {
		$pids = @(Get-Process -Name "nvm" -ErrorAction SilentlyContinue | ForEach-Object { $_.Id } | Where-Object { $_ -ne $IgnorePid })
	} catch {
		$pids = @()
	}
	return $pids
}

function Get-InstallerHangSnapshot {
	param(
		[string]$ProgressPath,
		[int]$TargetPid,
		[string]$NvmExePath,
		[string]$NodeExePath,
		[int]$IgnorePid
	)
	Wait-InstallerHelperHang -Name "snapshot"
	$progress = Read-InstallerProgressFile -ProgressPath $ProgressPath
	$nodePath = $NodeExePath
	if ([string]::IsNullOrWhiteSpace($nodePath)) {
		$nodePath = [string]$progress.Node
	}
	$holders = Get-InstallerRestartManagerHolders -Paths @($NvmExePath, $nodePath) -IgnorePid $IgnorePid
	$other = Get-InstallerOtherNvmPids -IgnorePid $IgnorePid
	return [pscustomobject]@{
		ProgressStep = [string]$progress.Step
		ProgressVersion = [string]$progress.Version
		Holders = @($holders)
		OtherNvm = @($other)
		ProgressReadable = [bool]$progress.Readable
	}
}

function Test-InstallerHolderMatchesProduct {
	param(
		[string[]]$Holders,
		[string]$AntivirusLabel
	)
	$needles = New-Object System.Collections.Generic.List[string]
	foreach ($token in @("msmpeng", "mpcmdrun", "mssense", "sense", "defender", "crowdstrike", "csfalcon", "sentinel", "cylance", "carbon", "arctic", "symantec", "norton", "mcafee", "avast", "avg", "eset", "kaspersky", "bitdefender", "sophos", "trend", "malwarebytes")) {
		[void]$needles.Add($token)
	}
	if (-not [string]::IsNullOrWhiteSpace($AntivirusLabel) -and $AntivirusLabel -ne "unavailable" -and $AntivirusLabel -ne "Not Detected") {
		foreach ($part in ($AntivirusLabel -split ",")) {
			$clean = ($part.Trim() -replace '[^A-Za-z0-9]', '').ToLowerInvariant()
			if ($clean.Length -ge 4) {
				[void]$needles.Add($clean)
			}
		}
	}
	foreach ($holder in @($Holders)) {
		$key = ([string]$holder -replace '[^A-Za-z0-9]', '').ToLowerInvariant()
		foreach ($needle in $needles) {
			if ($key.Contains($needle) -or $needle.Contains($key)) {
				return $true
			}
		}
	}
	return $false
}

function Get-InstallerHangClassification {
	param(
		[string]$ProgressStep,
		[bool]$ProgressReliable,
		[bool]$SnapshotComplete,
		[string]$AntivirusLabel,
		[bool]$SampleAvailable,
		[bool]$SampleActive,
		[bool]$Last30Flat,
		[string[]]$Holders
	)
	if ((-not $SnapshotComplete) -or (-not $ProgressReliable) -or ($AntivirusLabel -eq "unavailable") -or (-not $SampleAvailable)) {
		return "inconclusive"
	}
	$step = ([string]$ProgressStep).Trim()
	$fileStep = @("version.stat", "sign", "scan") -contains $step
	if (($step -eq "" -or $step -eq "start") -and $Last30Flat) {
		return "nvm.exe started and did not enter the step"
	}
	if ($fileStep -and $Last30Flat -and @($Holders).Count -gt 0) {
		return "blocked while opening that path"
	}
	if ($step -eq "version.catalog") {
		return "catalog lookup still running or blocked"
	}
	if ($SampleActive) {
		return "step still working at the hang limit"
	}
	return "inconclusive"
}

function Format-InstallerHangFailureMessage {
	param(
		[string]$BaseMessage,
		[string]$AntivirusLabel,
		[bool]$SnapshotComplete,
		[bool]$ProgressReliable,
		[object]$Sample,
		[string]$ProgressStep,
		[string[]]$Holders
	)
	$sampleAvailable = $false
	$sampleActive = $false
	$last30 = $false
	$flatSec = 0
	if ($null -ne $Sample) {
		$sampleAvailable = [bool]$Sample.Available
		$sampleActive = [bool]$Sample.Active
		$last30 = Test-InstallerLast30Flat -Sample $Sample
		$flatSec = [int]([Math]::Floor(([int]$Sample.LongestFlatMs) / 1000))
	}
	$classification = Get-InstallerHangClassification -ProgressStep $ProgressStep -ProgressReliable $ProgressReliable -SnapshotComplete $SnapshotComplete -AntivirusLabel $AntivirusLabel -SampleAvailable $sampleAvailable -SampleActive $sampleActive -Last30Flat $last30 -Holders $Holders
	$stepText = $ProgressStep
	if ([string]::IsNullOrWhiteSpace($stepText)) {
		$stepText = "unknown"
	}
	if (-not $ProgressReliable) {
		$stepText = "unreliable"
	}
	$holderText = "none"
	if (@($Holders).Count -gt 0) {
		$holderText = (@($Holders) -join ", ")
	}
	$summary = "Last step: $stepText. Flat for $flatSec seconds. Holders: $holderText."
	$av = ""
	if ($AntivirusLabel -eq "unavailable") {
		$av = "The installed security product list could not be read. Security software can hold nvm.exe or node.exe. If policy allows, exclude the NVM data folders. Do not disable enterprise agents."
	} elseif (-not [string]::IsNullOrWhiteSpace($AntivirusLabel) -and $AntivirusLabel -ne "Not Detected") {
		$verb = "is"
		if ($AntivirusLabel.Contains(",")) { $verb = "are" }
		$av = "$AntivirusLabel $verb installed. Security software can hold nvm.exe or node.exe. If policy allows, exclude the NVM data folders. Do not disable enterprise agents."
	} else {
		$av = "Security software can hold nvm.exe or node.exe. If policy allows, exclude the NVM data folders. Do not disable enterprise agents."
	}
	$parts = @($BaseMessage.Trim(), $summary)
	if (-not $SnapshotComplete) {
		$parts += "snapshot incomplete."
	}
	$parts += "Classification: $classification."
	$parts += $av
	return (($parts | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join " ")
}

function Invoke-InstallerHangSnapshot {
	param(
		[string]$Directory = "",
		[int]$TargetPid,
		[string]$NvmExePath,
		[string]$NodeExePath,
		[string]$ProgressPath,
		[string]$AntivirusLabel,
		[string]$BaseMessage,
		[object]$Sample,
		[bool]$ProgressReliable
	)
	$dir = Get-InstallerReportDirectory $Directory
	New-Item -ItemType Directory -Force -Path $dir | Out-Null
	$output = Join-Path $dir "nvm-setup-snapshot.txt"
	$sampleAvailable = 0
	$sampleActive = 0
	$flatSec = 0
	$last30 = 0
	if ($null -ne $Sample) {
		if ($Sample.Available) { $sampleAvailable = 1 }
		if ($Sample.Active) { $sampleActive = 1 }
		$flatSec = [int]([Math]::Floor(([int]$Sample.LongestFlatMs) / 1000))
		if (Test-InstallerLast30Flat -Sample $Sample) { $last30 = 1 }
	}
	$reliable = 0
	if ($ProgressReliable) { $reliable = 1 }
	$extra = @(
		"-ReportDirectory", $dir,
		"-ProgressPath", $ProgressPath,
		"-TargetPid", "$TargetPid",
		"-IgnorePid", "$TargetPid",
		"-NvmExePath", $NvmExePath,
		"-AntivirusLabel", $AntivirusLabel,
		"-BaseMessage", $BaseMessage,
		"-SampleAvailable", "$sampleAvailable",
		"-SampleActive", "$sampleActive",
		"-LongestFlatSec", "$flatSec",
		"-Last30Flat", "$last30",
		"-ProgressReliable", "$reliable"
	)
	if (-not [string]::IsNullOrWhiteSpace($NodeExePath)) {
		$extra += @("-NodeExePath", $NodeExePath)
	}
	$ok = Invoke-InstallerNestedHelper -Action "snapshot" -TimeoutSec 5 -OutputFile $output -ExtraArgs $extra
	if (-not $ok -or -not (Test-Path -LiteralPath $output)) {
		return $null
	}
	$lines = [System.IO.File]::ReadAllLines($output)
	$message = ""
	$logLines = New-Object System.Collections.Generic.List[string]
	foreach ($line in $lines) {
		if ($line -match '^failure=(.*)$') {
			$message = $Matches[1]
		} elseif ($line -match '^log=(.*)$') {
			[void]$logLines.Add($Matches[1])
		}
	}
	if ([string]::IsNullOrWhiteSpace($message)) {
		return $null
	}
	return [pscustomobject]@{
		FailureMessage = $message
		LogLines = @($logLines)
	}
}

function Write-InstallerHelperOutput {
	param(
		[string]$Path,
		[string]$Text
	)
	if ([string]::IsNullOrWhiteSpace($Path)) {
		Write-Output $Text
		return
	}
	$dir = Split-Path -Parent $Path
	if (-not [string]::IsNullOrWhiteSpace($dir)) {
		New-Item -ItemType Directory -Force -Path $dir | Out-Null
	}
	[System.IO.File]::WriteAllText($Path, $Text, [System.Text.UTF8Encoding]::new($false))
}

if ($MyInvocation.InvocationName -eq ".") {
	return
}

if (-not [string]::IsNullOrWhiteSpace($PidFile)) {
	$pidDir = Split-Path -Parent $PidFile
	if (-not [string]::IsNullOrWhiteSpace($pidDir)) {
		New-Item -ItemType Directory -Force -Path $pidDir | Out-Null
	}
	[System.IO.File]::WriteAllText($PidFile, "$PID", [System.Text.UTF8Encoding]::new($false))
}

switch ($Action) {
	"budget" {
		Write-Output (Get-InstallerStepBudgetSeconds -Kind $BudgetKind -Count $VersionCount)
		exit 0
	}
	"antivirus" {
		$label = Get-InstallerAntivirusLabel
		Write-InstallerHelperOutput -Path $OutputFile -Text $label
		exit 0
	}
	"clearprogress" {
		Clear-InstallerSetupProgressFile -Directory $ReportDirectory
		Write-InstallerHelperOutput -Path $OutputFile -Text "ok"
		exit 0
	}
	"snapshot" {
		$progressPath = $ProgressPath
		if ([string]::IsNullOrWhiteSpace($progressPath)) {
			$progressPath = Get-InstallerSetupProgressPath -Directory $ReportDirectory
		}
		$ignore = $IgnorePid
		if ($ignore -le 0) {
			$ignore = $TargetPid
		}
		$snap = Get-InstallerHangSnapshot -ProgressPath $progressPath -TargetPid $TargetPid -NvmExePath $NvmExePath -NodeExePath $NodeExePath -IgnorePid $ignore
		$holders = @($snap.Holders)
		$sample = New-InstallerHangSample
		$sample.Available = ($SampleAvailable -eq 1)
		$sample.Active = ($SampleActive -eq 1)
		$sample.LongestFlatMs = $LongestFlatSec * 1000
		if ($Last30Flat -eq 1) {
			[void]$sample.Recent.Add($false)
		} elseif ($SampleActive -eq 1) {
			[void]$sample.Recent.Add($true)
		}
		$reliable = ($ProgressReliable -eq 1) -and [bool]$snap.ProgressReadable
		if (-not (Test-Path -LiteralPath $progressPath)) {
			$reliable = ($ProgressReliable -eq 1)
		}
		$base = $BaseMessage
		if ([string]::IsNullOrWhiteSpace($base)) {
			$base = $Message
		}
		$failure = Format-InstallerHangFailureMessage -BaseMessage $base -AntivirusLabel $AntivirusLabel -SnapshotComplete $true -ProgressReliable $reliable -Sample $sample -ProgressStep $snap.ProgressStep -Holders $holders
		$classification = Get-InstallerHangClassification -ProgressStep $snap.ProgressStep -ProgressReliable $reliable -SnapshotComplete $true -AntivirusLabel $AntivirusLabel -SampleAvailable ($SampleAvailable -eq 1) -SampleActive ($SampleActive -eq 1) -Last30Flat ($Last30Flat -eq 1) -Holders $holders
		$logLines = @(
			"hang progress=$($snap.ProgressStep)",
			"hang holders=$($holders -join ',')",
			"hang otherNvm=$($snap.OtherNvm -join ',')",
			"hang classification=$classification",
			"hang antivirus=$AntivirusLabel"
		)
		if (Test-InstallerHolderMatchesProduct -Holders $holders -AntivirusLabel $AntivirusLabel) {
			if ($AntivirusLabel -eq "unavailable") {
				$logLines += "hang holder note=the product list could not be read"
			} elseif (-not [string]::IsNullOrWhiteSpace($AntivirusLabel) -and $AntivirusLabel -ne "Not Detected") {
				$logLines += "hang holder note=$AntivirusLabel had the file open"
			}
		} elseif ($AntivirusLabel -eq "unavailable") {
			$logLines += "hang holder note=the product list could not be read"
		} elseif (-not [string]::IsNullOrWhiteSpace($AntivirusLabel) -and $AntivirusLabel -ne "Not Detected") {
			$logLines += "hang holder note=$AntivirusLabel is installed"
		}
		$body = "failure=$failure`r`n" + (($logLines | ForEach-Object { "log=$_" }) -join "`r`n") + "`r`n"
		Write-InstallerHelperOutput -Path $OutputFile -Text $body
		exit 0
	}
	"dialog" {
		Show-InstallerFailureDialog -Directory $ReportDirectory
		exit 0
	}
	"submit" {
		Open-InstallerIssue -Directory $ReportDirectory | Out-Null
		exit 0
	}
	default {
		$argumentText = $Arguments
		if (-not [string]::IsNullOrWhiteSpace($ArgumentsFile)) {
			$argumentText = [System.IO.File]::ReadAllText($ArgumentsFile)
		}
		if ([string]::IsNullOrWhiteSpace($argumentText)) {
			$parts = @($Arg1, $Arg2, $Arg3, $Arg4, $Arg5, $Arg6) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
			$argumentText = ($parts | ForEach-Object {
				if (($_ -match '\s') -and ($_ -notmatch '"')) { '"{0}"' -f $_ } else { $_ }
			}) -join ' '
		}
		$exitCode = Invoke-InstallerTimedProcess -FilePath $Exe -ArgumentText $argumentText -Seconds $TimeoutSec -FailureCode $Code -FailureMessage $Message -AllowNonZero:$SoftFail -Elevate:$RunAs -ProductCode $RollbackProductCode -ProductRollbackLog $RollbackCommandLog -Directory $ReportDirectory
		exit $exitCode
	}
}
