# Сборка установщика: zip + single exe
$ErrorActionPreference = 'Stop'
Import-Module ps2exe

$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$src = Join-Path $root 'src'
$out = Join-Path $root 'build'
New-Item -ItemType Directory -Force $out | Out-Null

$ps1 = Join-Path $src 'MTProtoInstaller.ps1'
$plink = Join-Path $src 'plink.exe'
$bat = Join-Path $src 'Установить.bat'
$readme = Join-Path $src 'README.txt'

# plink не хранится в репозитории: скачиваем официальную сборку PuTTY при сборке
if (-not (Test-Path $plink)) {
    Write-Host 'Скачивание plink.exe (PuTTY)...'
    Invoke-WebRequest 'https://the.earth.li/~sgtatham/putty/latest/w64/plink.exe' -OutFile $plink -UseBasicParsing
}

foreach ($f in @($ps1, $plink, $bat, $readme)) {
    if (-not (Test-Path $f)) { throw "Не найден $f" }
}

# --- 1. ZIP ---
$zipStage = Join-Path $out 'zip-stage'
if (Test-Path $zipStage) { Remove-Item $zipStage -Recurse -Force }
New-Item -ItemType Directory -Force $zipStage | Out-Null
Copy-Item $ps1, $plink, $bat, $readme $zipStage
$zipPath = Join-Path $out 'MTProto-Installer-Windows.zip'
if (Test-Path $zipPath) { Remove-Item $zipPath -Force }
Compress-Archive -Path (Join-Path $zipStage '*') -DestinationPath $zipPath -CompressionLevel Optimal
Write-Host "ZIP: $zipPath ($([math]::Round((Get-Item $zipPath).Length/1KB)) KB)"

# --- 2. EXE с встроенным plink ---
$bytes = [IO.File]::ReadAllBytes($plink)
$ms = New-Object IO.MemoryStream
$gz = New-Object IO.Compression.GZipStream($ms, [IO.Compression.CompressionMode]::Compress)
$gz.Write($bytes, 0, $bytes.Length); $gz.Close()
$b64 = [Convert]::ToBase64String($ms.ToArray()); $ms.Close()

$tmpPs1 = Join-Path $out '_embedded.ps1'
$text = [IO.File]::ReadAllText($ps1, [Text.Encoding]::UTF8)
$text = $text.Replace("`$script:EmbeddedPlinkB64 = ''", "`$script:EmbeddedPlinkB64 = '$b64'")
[IO.File]::WriteAllText($tmpPs1, $text, (New-Object Text.UTF8Encoding($true)))

$exePath = Join-Path $out 'MTProtoInstaller.exe'
if (Test-Path $exePath) { Remove-Item $exePath -Force }
Invoke-ps2exe -inputFile $tmpPs1 -outputFile $exePath -STA -noConsole `
    -title 'MTProto Proxy Installer' -product 'MTProto Proxy Installer' `
    -description 'Установка MTProto-прокси для Telegram на VPS' `
    -company 'MTProto Proxy Installer' -version '1.0.0.0' | Out-Null

Remove-Item $tmpPs1 -Force
Write-Host "EXE: $exePath ($([math]::Round((Get-Item $exePath).Length/1MB,1)) MB)"

# контрольный список
Get-ChildItem $out -File | Select-Object Name, Length | Format-Table -AutoSize
