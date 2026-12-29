# Runs the page's tests (dev/tests/*.html) in a headless Chromium browser, on the mock backend.
# No npm: it needs only Edge, Chrome or a Playwright Chromium that is already installed.
# Usage: powershell -File dev\test.ps1 [-Root <launcher-web>] [-Browser <exe>]
param([string]$Root = (Split-Path $PSScriptRoot), [string]$Browser)
$ErrorActionPreference = 'Stop'
$Root = (Resolve-Path $Root).Path

if (-not $Browser) {
  $known = @("${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe", "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe",
    "$env:ProgramFiles\Google\Chrome\Application\chrome.exe", "${env:ProgramFiles(x86)}\Google\Chrome\Application\chrome.exe", "$env:LOCALAPPDATA\Google\Chrome\Application\chrome.exe")
  $known += @(Get-ChildItem "$env:LOCALAPPDATA\ms-playwright\chromium_headless_shell-*\*\*.exe" -ErrorAction SilentlyContinue |
      Where-Object { $_.Name -match '^(chrome-)?headless[-_]shell\.exe$' } | Sort-Object LastWriteTime -Descending | ForEach-Object { $_.FullName })
  $Browser = $known | Where-Object { Test-Path $_ } | Select-Object -First 1
}
if (-not $Browser) { Write-Host 'No Edge, Chrome or Playwright Chromium found: pass -Browser <exe>.'; exit 2 }

# A free port, and a browser profile of its own.
$l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0); $l.Start(); $port = $l.LocalEndpoint.Port; $l.Stop()
$tmp = Join-Path ([IO.Path]::GetTempPath()) "revive-web-tests-$([guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory $tmp | Out-Null
$server = $null
$bad = 0
try {
  $server = Start-Process powershell -PassThru -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSScriptRoot\serve.ps1`" -Root `"$Root`" -Port $port"
  for ($i = 0; $i -lt 100; $i++) {
    if ($server.HasExited) { throw 'the server did not start' }
    try { $c = [System.Net.Sockets.TcpClient]::new('127.0.0.1', $port); $c.Close(); break } catch { Start-Sleep -Milliseconds 100 }
  }
  foreach ($t in Get-ChildItem "$PSScriptRoot\tests\*.html") {
    Write-Host "$($t.BaseName) ($(Split-Path $Browser -Leaf))"
    $dom = "$tmp\$($t.BaseName).txt"
    $p = Start-Process $Browser -PassThru -WindowStyle Hidden -RedirectStandardOutput $dom -RedirectStandardError "$tmp\err.txt" -ArgumentList (
      "--headless --disable-gpu --no-first-run --user-data-dir=`"$tmp\profile`" --window-size=1280,900 --virtual-time-budget=60000 --dump-dom http://127.0.0.1:$port/dev/tests/$($t.Name)")
    if (-not $p.WaitForExit(60000)) { $p.Kill(); $p.WaitForExit() }
    $m = [regex]::Match([IO.File]::ReadAllText($dom), '(?s)<pre id="test-results">(.*?)</pre>')
    $text = if ($m.Success) { [System.Net.WebUtility]::HtmlDecode($m.Groups[1].Value) } else { 'FAILED: no results (the page did not finish)' }
    Write-Host $text
    if ($text -notmatch '(?m)^PASSED ') { $bad++ }
  }
} finally {
  if ($server -and -not $server.HasExited) { $server.Kill() }
  $folder = Get-Item -LiteralPath $tmp -ErrorAction SilentlyContinue
  $parent = Get-Item -LiteralPath ([IO.Path]::GetTempPath())
  if ($folder -and $folder.Parent.FullName -eq $parent.FullName.TrimEnd('\') -and
      $folder.Name -match '^revive-web-tests-[0-9a-f]{32}$' -and
      -not ($folder.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
    Remove-Item -LiteralPath $folder.FullName -Recurse -Force -ErrorAction SilentlyContinue
  }
}
exit [int]($bad -gt 0)
