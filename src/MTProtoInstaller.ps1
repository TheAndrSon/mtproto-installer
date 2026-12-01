#requires -Version 5.1
<#
  MTProto Proxy Installer
  Устанавливает mtg (MTProto-прокси для Telegram) на Ubuntu/Debian сервер по SSH.
  Только добавляет свои файлы: /usr/local/bin/mtg, /etc/mtg-<имя>.toml, mtg-<имя>.service.
  Существующие сервисы не трогает.
#>

param(
    [switch]$Cli,
    [ValidateSet('scan', 'install', 'uninstall')][string]$Action = 'scan',
    [string]$Server = '',
    [int]$SshPort = 22,
    [string]$User = 'root',
    [string]$Password = '',
    [string]$KeyFile = '',
    [string[]]$Names = @(),
    [string[]]$Ports = @(),
    [string[]]$Snis = @()
)

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName Microsoft.VisualBasic

$script:AppName = 'MTProto Proxy Installer'
$script:Version = '1.0.0'
$script:PlinkPath = $null
$script:EmbeddedPlinkB64 = ''
$script:Links = New-Object System.Collections.ArrayList
$script:Installed = New-Object System.Collections.ArrayList

# ---------------------------------------------------------------- helpers

function Get-ScriptDir {
    if ($PSScriptRoot) { return $PSScriptRoot }
    return (Split-Path -Parent ([System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName))
}

function Get-PlinkPath {
    if ($script:PlinkPath -and (Test-Path $script:PlinkPath)) { return $script:PlinkPath }

    $candidates = @(
        (Join-Path (Get-ScriptDir) 'plink.exe'),
        (Join-Path $env:TEMP 'mtproto-installer-plink.exe')
    )
    foreach ($c in $candidates) {
        if (Test-Path $c) { $script:PlinkPath = $c; return $c }
    }

    if ($script:EmbeddedPlinkB64) {
        $dst = Join-Path $env:TEMP 'mtproto-installer-plink.exe'
        $gz = [Convert]::FromBase64String($script:EmbeddedPlinkB64)
        $ms = New-Object System.IO.MemoryStream(, $gz)
        $gzs = New-Object System.IO.Compression.GZipStream($ms, [System.IO.Compression.CompressionMode]::Decompress)
        $fs = [System.IO.File]::Create($dst)
        $gzs.CopyTo($fs)
        $fs.Close(); $gzs.Close(); $ms.Close()
        $script:PlinkPath = $dst
        return $dst
    }

    throw 'plink.exe не найден рядом с программой. Скачайте установщик заново.'
}

function Get-HostKeyFingerprint {
    param([string]$HostName, [int]$Port)
    foreach ($type in @('ed25519', 'rsa')) {
        $out = & ssh-keyscan -t $type -p $Port $HostName 2>$null
        $line = $out | Where-Object { $_ -match "^[^#].*\s+$type\s+(\S+)" } | Select-Object -First 1
        if ($line) {
            $b64 = ($line -split '\s+')[2]
            $blob = [Convert]::FromBase64String($b64)
            $sha = [Security.Cryptography.SHA256]::Create().ComputeHash($blob)
            return 'SHA256:' + [Convert]::ToBase64String($sha).TrimEnd('=')
        }
    }
    return $null
}

function Invoke-Remote {
    param([string]$ScriptText)

    $tmp = [IO.Path]::GetTempFileName()
    try {
        [IO.File]::WriteAllText($tmp, ($ScriptText -replace "`r`n", "`n"), (New-Object Text.UTF8Encoding($false)))

        if ($KeyFile) {
            foreach ($tool in @('ssh', 'scp')) {
                if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
                    throw "Не найден $tool.exe. Установите OpenSSH Client или используйте вход по паролю."
                }
            }
            $remote = '/tmp/mtg-ins-' + ([guid]::NewGuid().ToString('N').Substring(0, 8)) + '.sh'
            & scp -i $KeyFile -P "$SshPort" -o BatchMode=yes -o StrictHostKeyChecking=accept-new `
                $tmp "${User}@${Server}:$remote" 2>&1 | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "Не удалось скопировать скрипт на сервер (scp, код $LASTEXITCODE)." }

            $cmd = "bash $remote; rc=`$?; rm -f $remote; exit `$rc"
            $out = & ssh -i $KeyFile -p "$SshPort" -o BatchMode=yes -o StrictHostKeyChecking=accept-new `
                -o ConnectTimeout=20 "$User@$Server" $cmd 2>&1
            return @($out | ForEach-Object { "$_" })
        }

        $plink = Get-PlinkPath
        $plinkArgs = @('-ssh', '-P', "$SshPort", '-l', $User, '-batch', '-m', $tmp, '-pw', $Password)
        $fp = Get-HostKeyFingerprint -HostName $Server -Port $SshPort
        if ($fp) { $plinkArgs = @('-hostkey', $fp) + $plinkArgs }

        $out = & $plink @plinkArgs $Server 2>&1
        return @($out | ForEach-Object { "$_" })
    }
    finally {
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    }
}

function Test-Inputs {
    if (-not $Server) { throw 'Укажите IP или имя сервера.' }
    if (-not $User) { throw 'Укажите пользователя SSH.' }
    if (-not $KeyFile -and -not $Password) { throw 'Укажите пароль root или путь к ключу.' }
    if ($SshPort -lt 1 -or $SshPort -gt 65535) { throw 'Некорректный порт SSH.' }
}

function Test-Name([string]$n) { return ($n -match '^[a-z0-9][a-z0-9-]{0,20}$') }
function Test-Port([int]$p) { return ($p -ge 1024 -and $p -le 65535) }
function Test-Sni([string]$s) { return ($s -match '^[a-zA-Z0-9.-]+$' -and $s.Contains('.')) }

# ---------------------------------------------------------------- remote scripts

function Get-ScanScript {
    return @'
echo "RESULT|os|$( (. /etc/os-release 2>/dev/null; echo "$PRETTY_NAME") )"
echo "RESULT|arch|$(uname -m)"
echo "RESULT|mem|$(free -m 2>/dev/null | awk '/Mem:/{print $2}')"
echo "RESULT|disk|$(df -m / 2>/dev/null | awk 'NR==2{print $4}')"
echo "RESULT|systemd|$(command -v systemctl >/dev/null 2>&1 && echo yes || echo no)"
echo "RESULT|root|$(id -u)"
echo "RESULT|mtg|$(command -v mtg >/dev/null 2>&1 && (mtg --version 2>/dev/null | head -1) || echo none)"
echo "RESULT|units|$(systemctl list-unit-files 'mtg*.service' --no-legend 2>/dev/null | awk '{print $1}' | tr '\n' ' ')"
echo "RESULT|ufw|$( (ufw status 2>/dev/null | head -1) || echo none)"
echo "RESULT|net|$(curl -sI --max-time 8 https://github.com >/dev/null 2>&1 && echo ok || echo fail)"
for p in $(seq 8443 8452); do
  if ss -lnt 2>/dev/null | awk '{print $4}' | grep -q ":$p$"; then echo "RESULT|port_$p|busy"; else echo "RESULT|port_$p|free"; fi
done
'@
}

function New-InstallScript {
    param([string[]]$InstanceNames, [int[]]$InstancePorts, [string[]]$InstanceSnis)

    $sha = @{
        'amd64' = '11c038ea5eeebd5d49148048975c24f7b0c4fa4c1cf4f15a2410203e2da01812'
        'arm64' = '86e0fc6f50bfb453b7a6e8b91497c6661a7d64a3f607828e0e42f534d795ac5a'
        'armv7' = '4be262a4099807700f1a62b11d993c096a6011a510975d82ea86ca72e49ccb89'
    }

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('set -u')
    [void]$sb.AppendLine('MTG_VER="2.3.0"')
    [void]$sb.AppendLine('ARCH=$(uname -m)')
    [void]$sb.AppendLine('case "$ARCH" in')
    [void]$sb.AppendLine('  x86_64) A=amd64 ;; aarch64|arm64) A=arm64 ;; armv7l) A=armv7 ;; *) echo "ERR|unsupported_arch|$ARCH"; exit 1 ;; esac')
    [void]$sb.AppendLine('case "$A" in')
    [void]$sb.AppendLine("  amd64) SHA=$($sha['amd64']) ;; arm64) SHA=$($sha['arm64']) ;; armv7) SHA=$($sha['armv7']) ;; esac")
    [void]$sb.AppendLine('if [ ! -x /usr/local/bin/mtg ]; then')
    [void]$sb.AppendLine('  echo "STEP|download mtg"')
    [void]$sb.AppendLine('  cd /tmp || exit 1')
    [void]$sb.AppendLine('  curl -fsSL -o mtg.tgz "https://github.com/9seconds/mtg/releases/download/v${MTG_VER}/mtg-${MTG_VER}-linux-${A}.tar.gz" || { echo "ERR|download"; exit 1; }')
    [void]$sb.AppendLine('  echo "${SHA}  mtg.tgz" | sha256sum -c - >/dev/null 2>&1 || { echo "ERR|checksum"; exit 1; }')
    [void]$sb.AppendLine('  mkdir -p mtgx && tar xzf mtg.tgz -C mtgx || { echo "ERR|untar"; exit 1; }')
    [void]$sb.AppendLine('  BIN=$(find mtgx -maxdepth 2 -type f -name mtg | head -1)')
    [void]$sb.AppendLine('  install -m 0755 "$BIN" /usr/local/bin/mtg || { echo "ERR|install_bin"; exit 1; }')
    [void]$sb.AppendLine('  rm -rf mtgx mtg.tgz')
    [void]$sb.AppendLine('fi')
    [void]$sb.AppendLine('id mtg >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin mtg')
    [void]$sb.AppendLine('')

    for ($i = 0; $i -lt $InstanceNames.Count; $i++) {
        $n = $InstanceNames[$i]; $p = $InstancePorts[$i]; $s = $InstanceSnis[$i]
        [void]$sb.AppendLine("# ---- instance $n ----")
        [void]$sb.AppendLine("NAME='$n'; PORT='$p'; SNI='$s'")
        [void]$sb.AppendLine('if [ -f "/etc/mtg-$NAME.toml" ] || systemctl list-unit-files "mtg-$NAME.service" --no-legend 2>/dev/null | grep -q .; then')
        [void]$sb.AppendLine('  echo "SKIP|$NAME|already_exists"; continue')
        [void]$sb.AppendLine('fi')
        [void]$sb.AppendLine('SECRET=$(mtg generate-secret -x "$SNI") || { echo "ERR|secret|$NAME"; continue; }')
        [void]$sb.AppendLine('cat > "/etc/mtg-$NAME.toml" <<EOF')
        [void]$sb.AppendLine('secret = "$SECRET"')
        [void]$sb.AppendLine('bind-to = "0.0.0.0:$PORT"')
        [void]$sb.AppendLine('prefer-ip = "prefer-ipv4"')
        [void]$sb.AppendLine('concurrency = 4096')
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('[network]')
        [void]$sb.AppendLine('dns = "https://1.1.1.1"')
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('[stats.prometheus]')
        [void]$sb.AppendLine('enabled = false')
        [void]$sb.AppendLine('EOF')
        [void]$sb.AppendLine('chown root:mtg "/etc/mtg-$NAME.toml"; chmod 640 "/etc/mtg-$NAME.toml"')
        [void]$sb.AppendLine('cat > "/etc/systemd/system/mtg-$NAME.service" <<EOF')
        [void]$sb.AppendLine('[Unit]')
        [void]$sb.AppendLine('Description=mtg ($NAME) - MTProto proxy for Telegram')
        [void]$sb.AppendLine('After=network-online.target')
        [void]$sb.AppendLine('Wants=network-online.target')
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('[Service]')
        [void]$sb.AppendLine('Type=simple')
        [void]$sb.AppendLine('User=mtg')
        [void]$sb.AppendLine('Group=mtg')
        [void]$sb.AppendLine('ExecStart=/usr/local/bin/mtg run /etc/mtg-$NAME.toml')
        [void]$sb.AppendLine('Restart=on-failure')
        [void]$sb.AppendLine('RestartSec=5s')
        [void]$sb.AppendLine('LimitNOFILE=65536')
        [void]$sb.AppendLine('NoNewPrivileges=yes')
        [void]$sb.AppendLine('ProtectSystem=strict')
        [void]$sb.AppendLine('ProtectHome=yes')
        [void]$sb.AppendLine('PrivateTmp=yes')
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('[Install]')
        [void]$sb.AppendLine('WantedBy=multi-user.target')
        [void]$sb.AppendLine('EOF')
        [void]$sb.AppendLine('systemctl daemon-reload')
        [void]$sb.AppendLine('systemctl enable --now "mtg-$NAME" >/dev/null 2>&1 || true')
        [void]$sb.AppendLine('ufw allow "$PORT/tcp" >/dev/null 2>&1 || true')
        [void]$sb.AppendLine('sleep 2')
        [void]$sb.AppendLine('if systemctl is-active --quiet "mtg-$NAME"; then')
        [void]$sb.AppendLine('  URL=$(mtg access "/etc/mtg-$NAME.toml" 2>/dev/null | sed -n "s/.*\"tg_url\": \"\([^\"]*\)\".*/\1/p" | head -1)')
        [void]$sb.AppendLine('  echo "OK|$NAME|$PORT|$URL"')
        [void]$sb.AppendLine('else')
        [void]$sb.AppendLine('  echo "FAIL|$NAME"')
        [void]$sb.AppendLine('fi')
        [void]$sb.AppendLine('')
    }
    return $sb.ToString()
}

function New-UninstallScript {
    param([string[]]$InstanceNames, [int[]]$InstancePorts)
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('set -u')
    for ($i = 0; $i -lt $InstanceNames.Count; $i++) {
        $n = $InstanceNames[$i]; $p = $InstancePorts[$i]
        [void]$sb.AppendLine("NAME='$n'; PORT='$p'")
        [void]$sb.AppendLine('systemctl disable --now "mtg-$NAME" >/dev/null 2>&1 || true')
        [void]$sb.AppendLine('rm -f "/etc/systemd/system/mtg-$NAME.service" "/etc/mtg-$NAME.toml"')
        [void]$sb.AppendLine('ufw delete allow "$PORT/tcp" >/dev/null 2>&1 || true')
        [void]$sb.AppendLine('echo "REMOVED|$NAME"')
    }
    [void]$sb.AppendLine('systemctl daemon-reload')
    return $sb.ToString()
}

# ---------------------------------------------------------------- GUI

function Show-Gui {
    [System.Windows.Forms.Application]::EnableVisualStyles()

    $form = New-Object System.Windows.Forms.Form
    $form.Text = "$script:AppName $script:Version"
    $form.Size = New-Object System.Drawing.Size(760, 640)
    $form.StartPosition = 'CenterScreen'
    $form.Font = New-Object System.Drawing.Font('Segoe UI', 9)

    function Add-Label($text, $x, $y, $w = 120) {
        $l = New-Object System.Windows.Forms.Label
        $l.Text = $text; $l.Location = New-Object System.Drawing.Point($x, $y)
        $l.Size = New-Object System.Drawing.Size($w, 20)
        $form.Controls.Add($l); return $l
    }

    $lblHost = Add-Label 'Сервер (IP):' 15 18
    $txtHost = New-Object System.Windows.Forms.TextBox
    $txtHost.Location = New-Object System.Drawing.Point(130, 15)
    $txtHost.Size = New-Object System.Drawing.Size(200, 23)
    $form.Controls.Add($txtHost)

    $lblPort = Add-Label 'Порт SSH:' 350 18 70
    $txtPort = New-Object System.Windows.Forms.TextBox
    $txtPort.Text = '22'
    $txtPort.Location = New-Object System.Drawing.Point(430, 15)
    $txtPort.Size = New-Object System.Drawing.Size(60, 23)
    $form.Controls.Add($txtPort)

    $lblUser = Add-Label 'Пользователь:' 510 18 80
    $txtUser = New-Object System.Windows.Forms.TextBox
    $txtUser.Text = 'root'
    $txtUser.Location = New-Object System.Drawing.Point(600, 15)
    $txtUser.Size = New-Object System.Drawing.Size(80, 23)
    $form.Controls.Add($txtUser)

    $lblPass = Add-Label 'Пароль:' 15 52
    $txtPass = New-Object System.Windows.Forms.TextBox
    $txtPass.UseSystemPasswordChar = $true
    $txtPass.Location = New-Object System.Drawing.Point(130, 49)
    $txtPass.Size = New-Object System.Drawing.Size(200, 23)
    $form.Controls.Add($txtPass)

    $lblKey = Add-Label 'или ключ:' 350 52 90
    $txtKey = New-Object System.Windows.Forms.TextBox
    $txtKey.Location = New-Object System.Drawing.Point(430, 49)
    $txtKey.Size = New-Object System.Drawing.Size(200, 23)
    $form.Controls.Add($txtKey)
    $btnKey = New-Object System.Windows.Forms.Button
    $btnKey.Text = '...'
    $btnKey.Location = New-Object System.Drawing.Point(636, 48)
    $btnKey.Size = New-Object System.Drawing.Size(40, 24)
    $btnKey.Add_Click({
        $dlg = New-Object System.Windows.Forms.OpenFileDialog
        if ($dlg.ShowDialog() -eq 'OK') { $txtKey.Text = $dlg.FileName }
    })
    $form.Controls.Add($btnKey)

    $btnScan = New-Object System.Windows.Forms.Button
    $btnScan.Text = 'Проверить сервер'
    $btnScan.Location = New-Object System.Drawing.Point(15, 85)
    $btnScan.Size = New-Object System.Drawing.Size(160, 30)
    $form.Controls.Add($btnScan)

    $txtInfo = New-Object System.Windows.Forms.TextBox
    $txtInfo.Multiline = $true
    $txtInfo.ReadOnly = $true
    $txtInfo.ScrollBars = 'Vertical'
    $txtInfo.Location = New-Object System.Drawing.Point(15, 125)
    $txtInfo.Size = New-Object System.Drawing.Size(715, 90)
    $form.Controls.Add($txtInfo)

    $lblCount = Add-Label 'Экземпляров:' 15 230 90
    $numCount = New-Object System.Windows.Forms.NumericUpDown
    $numCount.Minimum = 1; $numCount.Maximum = 6; $numCount.Value = 3
    $numCount.Location = New-Object System.Drawing.Point(110, 227)
    $numCount.Size = New-Object System.Drawing.Size(50, 23)
    $form.Controls.Add($numCount)

    $lblPorts = Add-Label 'Порты (через запятую):' 180 230 140
    $txtPorts = New-Object System.Windows.Forms.TextBox
    $txtPorts.Text = '8443,8444,8445'
    $txtPorts.Location = New-Object System.Drawing.Point(330, 227)
    $txtPorts.Size = New-Object System.Drawing.Size(150, 23)
    $form.Controls.Add($txtPorts)

    $lblPrefix = Add-Label 'Имена:' 500 230 45
    $txtPrefix = New-Object System.Windows.Forms.TextBox
    $txtPrefix.Text = 'proxy'
    $txtPrefix.Location = New-Object System.Drawing.Point(550, 227)
    $txtPrefix.Size = New-Object System.Drawing.Size(80, 23)
    $form.Controls.Add($txtPrefix)

    $lblSni = Add-Label 'SNI (по одному на экземпляр):' 15 265 220
    $txtSni = New-Object System.Windows.Forms.TextBox
    $txtSni.Text = 'www.cloudflare.com, www.microsoft.com, www.apple.com'
    $txtSni.Location = New-Object System.Drawing.Point(240, 262)
    $txtSni.Size = New-Object System.Drawing.Size(490, 23)
    $form.Controls.Add($txtSni)

    $btnInstall = New-Object System.Windows.Forms.Button
    $btnInstall.Text = 'Установить'
    $btnInstall.Location = New-Object System.Drawing.Point(15, 300)
    $btnInstall.Size = New-Object System.Drawing.Size(150, 34)
    $form.Controls.Add($btnInstall)

    $btnUninstall = New-Object System.Windows.Forms.Button
    $btnUninstall.Text = 'Удалить по именам'
    $btnUninstall.Location = New-Object System.Drawing.Point(175, 300)
    $btnUninstall.Size = New-Object System.Drawing.Size(150, 34)
    $form.Controls.Add($btnUninstall)

    $btnSave = New-Object System.Windows.Forms.Button
    $btnSave.Text = 'Сохранить ссылки'
    $btnSave.Location = New-Object System.Drawing.Point(335, 300)
    $btnSave.Size = New-Object System.Drawing.Size(150, 34)
    $btnSave.Enabled = $false
    $form.Controls.Add($btnSave)

    $txtLog = New-Object System.Windows.Forms.TextBox
    $txtLog.Multiline = $true
    $txtLog.ReadOnly = $true
    $txtLog.ScrollBars = 'Vertical'
    $txtLog.Location = New-Object System.Drawing.Point(15, 345)
    $txtLog.Size = New-Object System.Drawing.Size(715, 240)
    $txtLog.Font = New-Object System.Drawing.Font('Consolas', 8.5)
    $form.Controls.Add($txtLog)

    function Log([string]$msg) {
        $txtLog.AppendText(("[{0}] {1}`r`n" -f (Get-Date -Format 'HH:mm:ss'), $msg))
        $txtLog.SelectionStart = $txtLog.Text.Length
        $txtLog.ScrollToCaret()
        [System.Windows.Forms.Application]::DoEvents()
    }

    function Set-State([bool]$busy) {
        foreach ($c in @($btnScan, $btnInstall, $btnUninstall, $btnSave)) { $c.Enabled = -not $busy }
        if (-not $busy -and $script:Links.Count -eq 0) { $btnSave.Enabled = $false }
        [System.Windows.Forms.Application]::DoEvents()
    }

    function Read-Form {
        $script:Server = $txtHost.Text.Trim()
        $script:SshPort = [int]$txtPort.Text
        $script:User = $txtUser.Text.Trim()
        $script:Password = $txtPass.Text
        $script:KeyFile = $txtKey.Text.Trim()
        Test-Inputs
    }

    $btnScan.Add_Click({
        try {
            Read-Form
            Set-State $true
            Log "Подключение к $($script:Server):$($script:SshPort)..."
            $out = Invoke-Remote -ScriptText (Get-ScanScript)
            $info = @{}
            foreach ($line in $out) {
                if ($line -match '^RESULT\|([^|]+)\|(.*)$') { $info[$Matches[1]] = $Matches[2].Trim() }
            }
            $txtInfo.Text = @(
                "ОС:          $($info['os'])",
                "Архитектура: $($info['arch'])",
                "RAM:         $($info['mem']) MB",
                "Диск свободно: $($info['disk']) MB",
                "systemd:     $($info['systemd'])",
                "root:        $(if ($info['root'] -eq '0') { 'да' } else { 'НЕТ (нужен root)' })",
                "mtg:         $($info['mtg'])",
                "Юниты mtg:   $($info['units'])",
                "UFW:         $($info['ufw'])",
                "GitHub:      $($info['net'])"
            ) -join "`r`n"
            Log 'Сканирование завершено.'
        } catch {
            Log "ОШИБКА: $($_.Exception.Message)"
            [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, 'Ошибка', 'OK', 'Error') | Out-Null
        } finally { Set-State $false }
    })

    $btnInstall.Add_Click({
        try {
            Read-Form
            $n = [int]$numCount.Value
            $portList = @($txtPorts.Text -split '[,\s]+' | Where-Object { $_ })
            $sniList = @($txtSni.Text -split '[,\s]+' | Where-Object { $_ })
            if ($portList.Count -lt $n) { throw "Укажите $n портов (сейчас $($portList.Count))." }
            if ($sniList.Count -lt $n) { throw "Укажите $n SNI-доменов (сейчас $($sniList.Count))." }
            $names = @(); $ports = @(); $snis = @()
            for ($i = 0; $i -lt $n; $i++) {
                $nm = ("{0}-{1}" -f $txtPrefix.Text.Trim().ToLower(), ($i + 1))
                if (-not (Test-Name $nm)) { throw "Некорректное имя: $nm" }
                $pj = [int]$portList[$i]
                if (-not (Test-Port $pj)) { throw "Некорректный порт: $pj" }
                if (-not (Test-Sni $sniList[$i])) { throw "Некорректный SNI: $($sniList[$i])" }
                $names += $nm; $ports += $pj; $snis += $sniList[$i]
            }

            Set-State $true
            Log "Установка: $($names -join ', ') (порты $($ports -join ', '))"
            $out = Invoke-Remote -ScriptText (New-InstallScript -InstanceNames $names -InstancePorts $ports -InstanceSnis $snis)
            foreach ($line in $out) {
                Log $line
                if ($line -match '^OK\|([^|]+)\|(\d+)\|(tg://\S+)') {
                    [void]$script:Links.Add([pscustomobject]@{ Name = $Matches[1]; Port = [int]$Matches[2]; Url = $Matches[3] })
                }
            }
            if ($script:Links.Count -gt 0) {
                $btnSave.Enabled = $true
                Log ''
                Log 'Ссылки для Telegram:'
                foreach ($l in $script:Links) { Log ("  {0} (порт {1}): {2}" -f $l.Name, $l.Port, $l.Url) }
            }
        } catch {
            Log "ОШИБКА: $($_.Exception.Message)"
        } finally { Set-State $false }
    })

    $btnUninstall.Add_Click({
        try {
            Read-Form
            $namesInput = [Microsoft.VisualBasic.Interaction]::InputBox('Имена экземпляров через запятую (например: proxy-1,proxy-2)', 'Удаление', $txtPrefix.Text)
            if (-not $namesInput) { return }
            $names = @($namesInput -split '[,\s]+' | Where-Object { $_ })
            $ports = @()
            foreach ($nm in $names) {
                $cfg = "/etc/mtg-$nm.toml"
                $p = $null
                if ($txtPorts.Text -match '\d+') {
                    $idx = [array]::IndexOf($names, $nm)
                    if ($idx -lt ($txtPorts.Text -split '[,\s]+').Count) { $p = [int](($txtPorts.Text -split '[,\s]+')[$idx]) }
                }
                if (-not $p) { throw "Не удалось определить порт для $nm. Укажите порты в поле 'Порты' в том же порядке." }
                $ports += $p
            }
            $confirm = [System.Windows.Forms.MessageBox]::Show("Удалить: $($names -join ', ')?", 'Подтверждение', 'YesNo', 'Warning')
            if ($confirm -ne 'Yes') { return }

            Set-State $true
            $out = Invoke-Remote -ScriptText (New-UninstallScript -InstanceNames $names -InstancePorts $ports)
            foreach ($line in $out) { Log $line }
        } catch {
            Log "ОШИБКА: $($_.Exception.Message)"
        } finally { Set-State $false }
    })

    $btnSave.Add_Click({
        $dlg = New-Object System.Windows.Forms.SaveFileDialog
        $dlg.Filter = 'Текстовый файл (*.txt)|*.txt'
        $dlg.FileName = 'telegram-proxy-links.txt'
        if ($dlg.ShowDialog() -eq 'OK') {
            $lines = @('MTProto proxy links', '')
            foreach ($l in $script:Links) { $lines += ("{0}`t{1}`t{2}" -f $l.Name, $l.Port, $l.Url) }
            [IO.File]::WriteAllLines($dlg.FileName, $lines, (New-Object Text.UTF8Encoding($false)))
            Log "Сохранено: $($dlg.FileName)"
        }
    })

    [void]$form.ShowDialog()
}

# ---------------------------------------------------------------- entry

if ($Cli) {
    try {
        Test-Inputs
        switch ($Action) {
            'scan' { Invoke-Remote -ScriptText (Get-ScanScript) }
            'install' {
                $names = @($Names | ForEach-Object { $_ -split '[,\s]+' } | Where-Object { $_ })
                $ports = @($Ports | ForEach-Object { $_ -split '[,\s]+' } | Where-Object { $_ } | ForEach-Object { [int]$_ })
                $snis = @($Snis | ForEach-Object { $_ -split '[,\s]+' } | Where-Object { $_ })
                Invoke-Remote -ScriptText (New-InstallScript -InstanceNames $names -InstancePorts $ports -InstanceSnis $snis)
            }
            'uninstall' {
                $names = @($Names | ForEach-Object { $_ -split '[,\s]+' } | Where-Object { $_ })
                $ports = @($Ports | ForEach-Object { $_ -split '[,\s]+' } | Where-Object { $_ } | ForEach-Object { [int]$_ })
                Invoke-Remote -ScriptText (New-UninstallScript -InstanceNames $names -InstancePorts $ports)
            }
        }
    } catch {
        Write-Error $_.Exception.Message
        exit 1
    }
    exit 0
}

Show-Gui
