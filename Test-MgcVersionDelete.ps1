#Requires -Version 5.1
<#
.SYNOPSIS
    Coleta evidências da falha "DeleteObject com versionId → 404 NoSuchBucket" no Object Storage MGC.

.DESCRIPTION
    Repete N ciclos de:
      PutObject  → DeleteObject(versionId) → ListObjectVersions (a versão ainda existe?)
    e grava um CSV com data/hora, operação, versão, HTTP/erro, Request ID e se a versão sumiu.
    Também registra falhas intermitentes de ListObjectVersions (ex.: AccessDenied "url is malformed").

    Classificação: [BAIXO IMPACTO] — grava e apaga objetos pequenos sob o prefixo de teste.
    Use em bucket SEM retenção padrão (senão as versões ficam retidas e não podem ser apagadas).

.PARAMETER Bucket
    Bucket de teste (versionado; Object Lock opcional, sem retenção padrão).

.PARAMETER Cycles
    Número de ciclos (padrão 50).

.PARAMETER Region
    br-se1 (padrão) ou br-ne1.

.PARAMETER AwsProfile
    Perfil da AWS CLI com as chaves S3 da MGC (padrão "mgc").

.PARAMETER Prefix
    Prefixo dos objetos de teste (padrão "lab-mgc-evidence/").

.EXAMPLE
    .\Test-MgcVersionDelete.ps1 -Bucket hml-imutavel-veeam -Cycles 50
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Bucket,
    [ValidateRange(1, 500)][int]$Cycles = 50,
    [ValidateSet('br-se1', 'br-ne1')][string]$Region = 'br-se1',
    [string]$AwsProfile = 'mgc',
    [string]$Prefix = 'lab-mgc-evidence/'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$endpoint = "https://$Region.magaluobjects.com"
$aws = (Get-Command aws -CommandType Application -ErrorAction Ignore | Select-Object -First 1).Source
if (-not $aws) { $aws = Join-Path $env:ProgramFiles 'Amazon\AWSCLIV2\aws.exe' }
if (-not (Test-Path $aws)) { throw 'AWS CLI v2 não encontrada.' }

$logDir = Join-Path $PSScriptRoot 'logs'
New-Item -ItemType Directory -Path $logDir -Force | Out-Null
$stamp   = Get-Date -Format 'yyyyMMdd_HHmmss'
$csvPath = Join-Path $logDir "evidencia-mgc-$Bucket-$stamp.csv"
$dbgPath = Join-Path $logDir "evidencia-mgc-$Bucket-$stamp-debug.log"
$body    = Join-Path $env:TEMP 'mgc-evidence.txt'
'evidencia mgc' | Out-File $body -Encoding ascii

$common = @('--endpoint-url', $endpoint, '--region', $Region, '--profile', $AwsProfile, '--output', 'json')

function Invoke-AwsTraced {
    <#
      Executa a AWS CLI com --debug, devolve stdout, exit code, HTTP status e Request ID.
      O debug completo de chamadas com falha vai para o arquivo *-debug.log.
    #>
    param([string[]]$CliArgs, [string]$Label)
    $eap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $raw  = & $aws @CliArgs @common --debug 2>&1
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $eap }

    $out = (@($raw | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" }) -join "`n").Trim()
    $dbg = (@($raw | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" }) -join "`n")

    # Último status HTTP e Request ID vistos no debug (cobre retries automáticos da CLI)
    $httpAll  = @([regex]::Matches($dbg, '"(?:PUT|GET|DELETE|HEAD|POST) [^"]*" (\d{3})') | ForEach-Object { $_.Groups[1].Value })
    $reqIds   = @([regex]::Matches($dbg, "(?i)'x-amz-request-id': '([^']+)'") | ForEach-Object { $_.Groups[1].Value })
    # A MGC não envia x-amz-request-id no header; o Request ID vem no corpo XML do erro
    if (-not $reqIds) { $reqIds = @([regex]::Matches($dbg, '<RequestId>([^<]+)</RequestId>') | ForEach-Object { $_.Groups[1].Value }) }
    $errCode = ([regex]::Match($dbg + "`n" + $out, '\(([A-Za-z]+)\) when calling')).Groups[1].Value
    $errMsg  = ([regex]::Match($dbg, '<Message>([^<]+)</Message>')).Groups[1].Value
    $srvDate = ([regex]::Match($dbg, "'date': '([^']+)'")).Groups[1].Value
    $attempt = ([regex]::Matches($dbg, 'attempt=(\d+)') | ForEach-Object { [int]$_.Groups[1].Value } | Measure-Object -Maximum).Maximum

    if ($code -ne 0) {
        Add-Content -Path $dbgPath -Value ("===== {0:yyyy-MM-dd HH:mm:ss.fff} {1} (exit {2})" -f (Get-Date), $Label, $code)
        Add-Content -Path $dbgPath -Value $dbg
    }
    [pscustomobject]@{
        Code       = $code
        Out        = $out
        HttpChain  = ($httpAll -join '>')      # ex.: 500>404 indica retry da CLI
        RequestIds = ($reqIds | Select-Object -Unique) -join ' | '
        ErrorCode  = $errCode
        ErrorMsg   = $errMsg
        ServerDate = $srvDate
        Attempts   = $attempt
    }
}

Write-Host "Bucket: $Bucket | Região: $Region | Endpoint: $endpoint | Ciclos: $Cycles" -ForegroundColor Cyan
Write-Host "CSV:   $csvPath" -ForegroundColor DarkGray
Write-Host "Debug: $dbgPath (só chamadas com falha)" -ForegroundColor DarkGray

$waits = @(0, 3, 10)
$rows  = New-Object System.Collections.Generic.List[object]

for ($i = 1; $i -le $Cycles; $i++) {
    $key  = "$Prefix" + "obj-$stamp-$i"
    $wait = $waits[$i % $waits.Count]

    # PUT
    $tPut = Get-Date
    $put  = Invoke-AwsTraced -CliArgs @('s3api', 'put-object', '--bucket', $Bucket, '--key', $key, '--body', $body) -Label "PUT $key"
    $ver  = ''
    if ($put.Code -eq 0 -and $put.Out) { $ver = ($put.Out | ConvertFrom-Json).VersionId }

    Start-Sleep -Seconds $wait

    # DELETE versionId
    $tDel = Get-Date
    $del  = if ($ver) { Invoke-AwsTraced -CliArgs @('s3api', 'delete-object', '--bucket', $Bucket, '--key', $key, '--version-id', $ver) -Label "DELETE $key v=$ver" } else { $null }

    # LIST (a versão ainda existe?)
    Start-Sleep -Seconds 2
    $lst = Invoke-AwsTraced -CliArgs @('s3api', 'list-object-versions', '--bucket', $Bucket, '--prefix', $key) -Label "LIST $key"
    $remain = ''
    if ($lst.Code -eq 0) {
        $j = if ($lst.Out) { $lst.Out | ConvertFrom-Json } else { $null }
        $remain = if ($j -and $j.PSObject.Properties['Versions'] -and $j.Versions) { @($j.Versions).Count } else { 0 }
    }

    $row = [pscustomobject]@{
        Ciclo             = $i
        EsperaS           = $wait
        PutHora           = $tPut.ToString('yyyy-MM-dd HH:mm:ss.fff')
        PutOK             = ($put.Code -eq 0)
        PutRequestId      = $put.RequestIds
        VersionId         = $ver
        DeleteHora        = $tDel.ToString('yyyy-MM-dd HH:mm:ss.fff')
        DeleteOK          = $(if ($del) { $del.Code -eq 0 } else { $false })
        DeleteHttp        = $(if ($del) { $del.HttpChain } else { '' })
        DeleteErro        = $(if ($del) { $del.ErrorCode } else { 'sem versionId' })
        DeleteRequestId   = $(if ($del) { $del.RequestIds } else { '' })
        DeleteMensagem    = $(if ($del) { $del.ErrorMsg } else { '' })
        DeleteTentativas  = $(if ($del) { $del.Attempts } else { '' })
        DeleteDataServidor= $(if ($del -and -not ($del.Code -eq 0)) { $del.ServerDate } else { '' })
        ListOK            = ($lst.Code -eq 0)
        ListErro          = $lst.ErrorCode
        ListRequestId     = $(if ($lst.Code -ne 0) { $lst.RequestIds } else { '' })
        VersoesRestantes  = $remain
    }
    $rows.Add($row)
    $flag = if (-not $row.DeleteOK -or -not $row.ListOK) { 'FALHA' } else { 'ok' }
    Write-Host ("[{0,3}/{1}] espera {2,2}s  put={3} delete={4} {5} list={6} restantes={7}  {8}" -f `
        $i, $Cycles, $wait, $row.PutOK, $row.DeleteOK, $row.DeleteErro, $row.ListOK, $remain, $flag) `
        -ForegroundColor $(if ($flag -eq 'ok') { 'Gray' } else { 'Yellow' })
}

$rows | Export-Csv -Path $csvPath -NoTypeInformation -Encoding UTF8

# ── Resumo ──────────────────────────────────────────────────────────────────
$delFail  = @($rows | Where-Object { -not $_.DeleteOK })
$delGhost = @($delFail | Where-Object { "$($_.VersoesRestantes)" -eq '0' })
$listFail = @($rows | Where-Object { -not $_.ListOK })

Write-Host ''
Write-Host '================ RESUMO ================' -ForegroundColor Cyan
Write-Host ("Ciclos ......................... {0}" -f $Cycles)
Write-Host ("DELETE com erro ................ {0} ({1:P1})" -f $delFail.Count, ($delFail.Count / [double]$Cycles))
Write-Host ("  ...mas versão foi apagada .... {0}  (erro falso)" -f $delGhost.Count)
Write-Host ("LIST com erro .................. {0}" -f $listFail.Count)
if ($delFail) {
    Write-Host ''
    Write-Host 'Falhas de DELETE (para o ticket):' -ForegroundColor Yellow
    $delFail | Select-Object Ciclo, DeleteHora, VersionId, DeleteHttp, DeleteErro, DeleteRequestId, DeleteTentativas, VersoesRestantes | Format-Table -AutoSize | Out-Host
    $msgs = @($delFail | Group-Object DeleteMensagem | ForEach-Object { "  {0}x  {1}" -f $_.Count, $_.Name })
    if ($msgs) { Write-Host 'Mensagens de erro:' -ForegroundColor Yellow; $msgs | ForEach-Object { Write-Host $_ } }
}
if ($listFail) {
    Write-Host 'Falhas de LIST:' -ForegroundColor Yellow
    $listFail | Select-Object Ciclo, ListErro, ListRequestId | Format-Table -AutoSize | Out-Host
}
Write-Host "Anexe ao ticket: $csvPath" -ForegroundColor Green
if (Test-Path $dbgPath) { Write-Host "e o debug das falhas: $dbgPath (revise: não contém o secret, mas contém o Access Key ID)" -ForegroundColor Green }

# Limpeza de sobras (versões que não foram apagadas). Objetos retidos por Object Lock não saem.
$ErrorActionPreference = 'Continue'
$left = & $aws s3api list-object-versions --bucket $Bucket --prefix $Prefix @common 2>$null | ConvertFrom-Json
$leftovers = @()
if ($left) {
    if ($left.PSObject.Properties['Versions'] -and $left.Versions)           { $leftovers += @($left.Versions) }
    if ($left.PSObject.Properties['DeleteMarkers'] -and $left.DeleteMarkers) { $leftovers += @($left.DeleteMarkers) }
}
if ($leftovers.Count -gt 0) {
    Write-Host "Limpando $($leftovers.Count) sobra(s) em '$Prefix'..." -ForegroundColor DarkGray
    $kept = 0
    foreach ($o in $leftovers) {
        & $aws s3api delete-object --bucket $Bucket --key $o.Key --version-id $o.VersionId @common 2>$null | Out-Null
        if ($LASTEXITCODE -ne 0) { $kept++ }
    }
    if ($kept) { Write-Host "$kept sobra(s) não puderam ser apagadas (provável retenção de Object Lock no bucket). Verifique: aws s3api get-object-lock-configuration --bucket $Bucket" -ForegroundColor Yellow }
}
