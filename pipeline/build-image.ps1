<#
Build a RHEL image with the hosted Red Hat Image Builder API (Windows PowerShell 5.1 or PowerShell 7).

  # one-time per session (token is not echoed or stored in history)
  $s = Read-Host "Offline token" -AsSecureString
  $env:RH_OFFLINE_TOKEN = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($s))
  $env:TMPADMIN_SSH_KEY = (Get-Content $HOME\.ssh\id_ed25519.pub -Raw).Trim()   # optional dry-run user
  $env:TMPADMIN_PW_HASH = '$6$...'                                              # optional, from: openssl passwd -6

  .\build-image.ps1 schema Distributions
  .\build-image.ps1 render request-rhel9-tke.json
  .\build-image.ps1 build  request-rhel9-tke.json .\output
  .\build-image.ps1 status <compose-id>
  .\build-image.ps1 list                      # connectivity/auth check

If scripts are blocked:  powershell -ExecutionPolicy Bypass -File .\build-image.ps1 <args>
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0, Mandatory)][ValidateSet('render', 'build', 'status', 'schema', 'list')][string]$Command,
    [Parameter(Position = 1)][string]$Arg1,
    [Parameter(Position = 2)][string]$Arg2
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$Api = 'https://console.redhat.com/api/image-builder/v1'
$Sso = 'https://sso.redhat.com/auth/realms/redhat-external/protocol/openid-connect/token'
$Dir = $PSScriptRoot

# Access tokens are short-lived, so fetch a fresh one per call.
function Get-Token {
    if (-not $env:RH_OFFLINE_TOKEN) { throw 'Set $env:RH_OFFLINE_TOKEN first.' }
    $r = Invoke-RestMethod -Method Post -Uri $Sso -Body @{
        grant_type    = 'refresh_token'
        client_id     = 'rhsm-api'
        refresh_token = $env:RH_OFFLINE_TOKEN
    }
    $r.access_token
}

# Calls the API and prints the server's error body on HTTP >= 400.
function Invoke-Api([string]$Method, [string]$Path, [string]$Body = $null) {
    $headers = @{ Authorization = "Bearer $(Get-Token)" }
    try {
        if ($Body) {
            Invoke-RestMethod -Method $Method -Uri "$Api$Path" -Headers $headers `
                -ContentType 'application/json' -Body ([Text.Encoding]::UTF8.GetBytes($Body))
        } else {
            Invoke-RestMethod -Method $Method -Uri "$Api$Path" -Headers $headers
        }
    } catch {
        $msg = $_.ErrorDetails.Message
        if (-not $msg -and $_.Exception.Response) {
            $sr = New-Object IO.StreamReader($_.Exception.Response.GetResponseStream())
            $msg = $sr.ReadToEnd()
        }
        Write-Host "API error from $Path :" -ForegroundColor Red
        Write-Host $msg -ForegroundColor Red
        throw
    }
}

# Fill placeholders: script/unit contents (LF endings, since they run on Linux) and the dry-run user.
function Get-Request([string]$Path) {
    $req  = Get-Content -Raw -Path $Path | ConvertFrom-Json
    $sh   = (Get-Content -Raw -Path (Join-Path $Dir 'files\ds-activate.sh')) -replace "`r`n", "`n"
    $unit = (Get-Content -Raw -Path (Join-Path $Dir 'files\ds-activate.service')) -replace "`r`n", "`n"
    $ccfg = (Get-Content -Raw -Path (Join-Path $Dir 'files\cloud.cfg')) -replace "`r`n", "`n"

    foreach ($f in $req.customizations.files) {
        if     ($f.data -eq '__DS_ACTIVATE_SH__')      { $f.data = $sh }
        elseif ($f.data -eq '__DS_ACTIVATE_SERVICE__') { $f.data = $unit }
        elseif ($f.data -eq '__CLOUD_CFG__')           { $f.data = $ccfg }
        # Base64 so the Red Hat Akamai filter does not block config/script text.
        if ($f.data -is [string] -and -not $f.PSObject.Properties['data_encoding']) {
            $f.data = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($f.data))
            $f | Add-Member -NotePropertyName data_encoding -NotePropertyValue 'base64'
        }
    }

    $key = "$env:TMPADMIN_SSH_KEY".Trim()
    $pw  = "$env:TMPADMIN_PW_HASH".Trim()
    if (-not $key) {
        $req.customizations.PSObject.Properties.Remove('users')
    } else {
        $u = $req.customizations.users[0]
        $u.ssh_key = $key
        if ($pw) { $u.password = $pw } else { $u.PSObject.Properties.Remove('password') }
    }
    $req
}

switch ($Command) {

    'render' {
        if (-not $Arg1) { throw 'usage: .\build-image.ps1 render <request.json>' }
        $copy = (Get-Request $Arg1 | ConvertTo-Json -Depth 20) | ConvertFrom-Json   # deep copy
        foreach ($u in @($copy.customizations.users)) { if ($u -and $u.password) { $u.password = '***' } }
        $copy | ConvertTo-Json -Depth 20
    }

    'build' {
        if (-not $Arg1) { throw 'usage: .\build-image.ps1 build <request.json> [outdir]' }
        $out = if ($Arg2) { $Arg2 } else { '.\output' }
        New-Item -ItemType Directory -Force -Path $out | Out-Null

        $body = Get-Request $Arg1 | ConvertTo-Json -Depth 20
        $id   = (Invoke-Api POST '/compose' $body).id
        Write-Host "Compose started: $id"

        while ($true) {
            $r  = Invoke-Api GET "/composes/$id"
            $st = $r.image_status.status
            Write-Host ("{0}  status: {1}" -f (Get-Date -Format 'HH:mm:ss'), $st)
            if ($st -eq 'success') { break }
            if ($st -eq 'failure') {
                $r.image_status | ConvertTo-Json -Depth 10 | Write-Host -ForegroundColor Red
                exit 1
            }
            Start-Sleep -Seconds 30
        }

        $name = $r.request.image_name; if (-not $name) { $name = $id }
        $url  = $r.image_status.upload_status.options.url
        $file = Join-Path $out "$name.qcow2"

        Write-Host 'Downloading image...'
        # curl.exe ships with Windows 10+ and streams large files to disk (Invoke-WebRequest can buffer in memory).
        & curl.exe -fL --progress-bar -o $file $url
        if ($LASTEXITCODE -ne 0) { throw "Download failed (curl exit $LASTEXITCODE)" }

        $hash = (Get-FileHash -Algorithm SHA256 -Path $file).Hash.ToLower()
        "$hash  $name.qcow2" | Tee-Object -FilePath "$file.sha256"
        Write-Host "Done: $file   (compose id: $id)"
    }

    'list' {
        (Invoke-Api GET '/composes').data | Select-Object id, image_name, created_at | Format-Table -AutoSize
    }

    'status' {
        if (-not $Arg1) { throw 'usage: .\build-image.ps1 status <compose-id>' }
        (Invoke-Api GET "/composes/$Arg1").image_status | ConvertTo-Json -Depth 10
    }

    'schema' {
        $name = if ($Arg1) { $Arg1 } else { 'Customizations' }
        $spec = Invoke-RestMethod -Uri "$Api/openapi.json"
        $spec.components.schemas.$name | ConvertTo-Json -Depth 20
    }
}