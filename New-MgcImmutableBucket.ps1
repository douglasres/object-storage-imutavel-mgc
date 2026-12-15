#Requires -Version 5.1
<#
.SYNOPSIS
    Criação e verificação de buckets IMUTÁVEIS (Object Lock / WORM) no Object Storage da Magalu Cloud.

.DESCRIPTION
    Menu interativo:
      1) Criar bucket imutável
      2) Verificar bucket (versionamento + Object Lock)
      3) Listar buckets
      4) Exibir service points (endpoints S3) por região

    Dois modos de imutabilidade:

      Veeam      → bucket versionado + Object Lock HABILITADO SEM retenção padrão.
                   Quem define a retenção de cada objeto é o Veeam ("Make recent backups immutable").
                   A Veeam recomenda NÃO ter retenção padrão no bucket.
                   Usa AWS CLI (put-object-lock-configuration), pois o "mgc ... object-lock set"
                   sempre grava retenção padrão. **Pendente de validação em lab na MGC.**

      Retencao   → bucket versionado + retenção padrão COMPLIANCE em dias/anos
                   (mgc object-storage buckets object-lock set). Para rclone, scripts, arquivamento.

    A MGC suporta apenas o modo COMPLIANCE: objetos gravados NÃO podem ser apagados
    nem alterados por ninguém até o fim da retenção.

    Classificação:
      Criar bucket / versionamento ...... [BAIXO IMPACTO]
      Habilitar Object Lock ............. [IMPACTO] (retenção COMPLIANCE irreversível sobre o que for gravado)
      Verificar / listar / service points [LEITURA]

.PARAMETER Region
    br-se1 (São Paulo, padrão) ou br-ne1 (Fortaleza).

.PARAMETER DryRun
    Mostra os comandos, não executa nada.

.PARAMETER UseApiKeyEnv
    Usa $env:MGC_API_KEY (--api-key) no mgc. A chave é mascarada em tela/log.

.PARAMETER AwsProfile
    Perfil da AWS CLI com as credenciais S3 (Access Key/Secret) do Object Storage MGC.
    Usado só no modo Veeam. Padrão: "mgc".

.PARAMETER DebugJson
    Exibe o JSON bruto das respostas do mgc.

.EXAMPLE
    .\New-MgcImmutableBucket.ps1
.EXAMPLE
    .\New-MgcImmutableBucket.ps1 -Region br-ne1 -DryRun

.NOTES
    Pré-requisitos:
      - Windows PowerShell 5.1 ou PowerShell 7+ (arquivo em UTF-8 com BOM)
      - CLI mgc (mgc.exe no PATH ou na pasta atual) autenticada para Object Storage
      - Modo Veeam: AWS CLI v2 com perfil configurado para as chaves S3 do Object Storage MGC
    Repositório: https://github.com/douglasres/object-storage-imutavel-mgc
#>
[CmdletBinding()]
param(
    [ValidateSet('br-se1', 'br-ne1')]
    [string]$Region = 'br-se1',
    [switch]$DryRun,
    [switch]$UseApiKeyEnv,
    [string]$AwsProfile = 'mgc',
    [switch]$DebugJson
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:Region    = $Region
$script:MgcExe    = $null
$script:AwsExe    = $null
$script:DebugJson = [bool]$DebugJson

# Service points (endpoint S3) por região do Object Storage MGC
$script:ServicePoints = [ordered]@{
    'br-se1' = [pscustomobject]@{ Regiao = 'br-se1'; Local = 'São Paulo (SP)';  ServicePoint = 'https://br-se1.magaluobjects.com'; ObjectLock = 'Sim' }
    'br-ne1' = [pscustomobject]@{ Regiao = 'br-ne1'; Local = 'Fortaleza (CE)';  ServicePoint = 'https://br-ne1.magaluobjects.com'; ObjectLock = 'Sim' }
}

# 5.1 / pwsh < 7.3: aspas internas somem ao chamar executável nativo → escapamos manualmente
$script:LegacyArgPassing = $PSVersionTable.PSVersion -lt [version]'7.3'
if (-not $script:LegacyArgPassing) { $PSNativeCommandArgumentPassing = 'Standard' }

$script:OrigOutputEncoding = [Console]::OutputEncoding
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

#region ── Saída ─────────────────────────────────────────────────────────────

function Write-Title([string]$Text) {
    Write-Host ''
    Write-Host ('═' * 70) -ForegroundColor DarkRed
    Write-Host "  $Text" -ForegroundColor Red
    Write-Host ('═' * 70) -ForegroundColor DarkRed
}
function Write-Info([string]$Text) { Write-Host "[i] $Text" -ForegroundColor Cyan }
function Write-Ok([string]$Text)   { Write-Host "[OK] $Text" -ForegroundColor Green }
function Write-Warn([string]$Text) { Write-Host "[!] $Text" -ForegroundColor Yellow }
function Write-Err([string]$Text)  { Write-Host "[X] $Text" -ForegroundColor Red }

class MgcCancelException : System.Exception {
    MgcCancelException() : base('Operação cancelada pelo usuário.') {}
}

function Read-Line([string]$Prompt) {
    $v = Read-Host $Prompt
    if ($null -eq $v) { return '' }
    return $v.Trim()
}

function Read-YesNo([string]$Question, [bool]$Default = $false) {
    $suffix = if ($Default) { '[S/n]' } else { '[s/N]' }
    while ($true) {
        $a = (Read-Line "$Question $suffix").ToLower()
        if ($a -eq '')                { return $Default }
        if ($a -in 's', 'sim', 'y')   { return $true }
        if ($a -in 'n', 'nao', 'não') { return $false }
        if ($a -eq 'q')               { throw [MgcCancelException]::new() }
    }
}

#endregion

#region ── Execução de CLIs nativas (mgc / aws) ───────────────────────────────

function Format-CommandLine([string]$Exe, [string[]]$CliArgs) {
    $parts = foreach ($a in $CliArgs) {
        $shown = $a -replace '^(--api-key=).+$', '$1********'
        if ($shown -match '[\s"\[\]{}]') { "'" + $shown + "'" } else { $shown }
    }
    return "$Exe " + ($parts -join ' ')
}

function Invoke-Native {
    <#
      Executa um executável nativo, separa stdout/stderr e devolve:
        @{ Code = <int>; Out = <string>; Err = <string>; CommandLine = <string> }
      Não lança exceção; quem chama decide.
    #>
    param([Parameter(Mandatory)][string]$Exe, [Parameter(Mandatory)][string[]]$CliArgs)

    $cmdLine = Format-CommandLine $Exe $CliArgs
    Write-Verbose $cmdLine
    $native = if ($script:LegacyArgPassing) { @($CliArgs | ForEach-Object { $_ -replace '"', '\"' }) } else { $CliArgs }

    $eapBackup = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $raw  = & $Exe @native 2>&1
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $eapBackup }

    $out = (@($raw | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" }) -join "`n").Trim()
    $err = (@($raw | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { $_.ToString() }) -join "`n").Trim()

    if ($script:DebugJson -and $out) {
        Write-Host "---- saída bruta: $cmdLine ----" -ForegroundColor DarkYellow
        Write-Host $out -ForegroundColor DarkYellow
        Write-Host ('-' * 45) -ForegroundColor DarkYellow
    }
    return @{ Code = $code; Out = $out; Err = $err; CommandLine = $cmdLine }
}

function Get-MgcGlobalArgs {
    $g = @("--region=$script:Region", '-o', 'json', '--raw')
    if ($UseApiKeyEnv) { $g += "--api-key=$($env:MGC_API_KEY)" }
    return $g
}

function Invoke-Mgc {
    <# Executa mgc; lança exceção se exit code != 0. Retorna o texto de saída. #>
    param([Parameter(Mandatory)][string[]]$CliArgs, [switch]$NoConfirm)
    $full = @($CliArgs) + (Get-MgcGlobalArgs)
    # Prompts internos do mgc ficam invisíveis com a saída capturada e são respondidos "não".
    # Só usamos --no-confirm depois da confirmação explícita no script.
    if ($NoConfirm) { $full += '--no-confirm' }
    $r = Invoke-Native -Exe $script:MgcExe -CliArgs $full
    if ($r.Code -ne 0) {
        $msg = if ($r.Err) { $r.Err } else { $r.Out }
        if ($msg -match '(?i)api-key not set') {
            $msg += "`n    → O mgc precisa do key pair de Object Storage (separado do 'mgc auth login'):"
            $msg += "`n      mgc object-storage api-key list   → copie o ID da chave"
            $msg += "`n      mgc object-storage api-key set <id>"
            $msg += "`n      mgc object-storage api-key current"
        }
        elseif ($msg -match '(?i)401|403|unauthori|forbidden|access ?denied|not logged|login|token|api.?key') {
            $msg += "`n    → Verifique a autenticação do mgc para Object Storage (mgc auth login / mgc object-storage api-key)."
        }
        throw "mgc retornou código $($r.Code)`n    Comando: $($r.CommandLine)`n    $msg"
    }
    return $r.Out
}

function Get-AwsArgsCommon {
    return @(
        '--endpoint-url', $script:ServicePoints[$script:Region].ServicePoint,
        '--region', $script:Region,
        '--profile', $AwsProfile,
        '--output', 'json'
    )
}

function Invoke-Aws {
    param([Parameter(Mandatory)][string[]]$CliArgs)
    $r = Invoke-Native -Exe $script:AwsExe -CliArgs (@($CliArgs) + (Get-AwsArgsCommon))
    if ($r.Code -ne 0) {
        $msg = if ($r.Err) { $r.Err } else { $r.Out }
        throw "aws retornou código $($r.Code)`n    Comando: $($r.CommandLine)`n    $msg"
    }
    return $r.Out
}

function Resolve-Exe {
    <#
      Resolve o caminho completo de um executável: PATH → pasta atual → pasta do script → caminhos extras.
      Retorna $null se não achar. -ErrorAction Ignore evita a "Suggestion" do PowerShell ao sair.
    #>
    param([string]$Name, [string[]]$ExtraPaths = @())
    $cmd = Get-Command $Name -CommandType Application -ErrorAction Ignore | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    $candidates = @(
        (Join-Path (Get-Location).Path "$Name.exe"),
        (Join-Path $PSScriptRoot "$Name.exe")
    ) + $ExtraPaths
    foreach ($c in $candidates) { if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) { return $c } }
    return $null
}

function Test-Prerequisites {
    $script:MgcExe = Resolve-Exe 'mgc'
    if (-not $script:MgcExe) {
        Write-Err 'CLI "mgc" não encontrada no PATH, na pasta atual nem na pasta do script.'
        exit 1
    }
    Write-Verbose "mgc: $script:MgcExe"
    if ($UseApiKeyEnv -and [string]::IsNullOrWhiteSpace($env:MGC_API_KEY)) {
        Write-Err '-UseApiKeyEnv informado, mas $env:MGC_API_KEY está vazia.'
        exit 1
    }
}

function Test-AwsCli {
    # Inclui o caminho padrão do MSI: logo após instalar, o PATH da sessão aberta ainda não foi atualizado
    $script:AwsExe = Resolve-Exe 'aws' @(
        (Join-Path $env:ProgramFiles 'Amazon\AWSCLIV2\aws.exe')
    )
    if (-not $script:AwsExe) {
        Write-Err 'AWS CLI não encontrada. O modo Veeam precisa dela (Object Lock sem retenção padrão).'
        Write-Host '    Instale (PowerShell admin):  winget install -e --id Amazon.AWSCLI' -ForegroundColor DarkGray
        Write-Host '      ou:                        msiexec.exe /i https://awscli.amazonaws.com/AWSCLIV2.msi' -ForegroundColor DarkGray
        Write-Host "    Depois configure o perfil:   aws configure --profile $AwsProfile" -ForegroundColor DarkGray
        return $false
    }
    Write-Verbose "aws: $script:AwsExe"
    # Perfil configurado?
    $r = Invoke-Native -Exe $script:AwsExe -CliArgs @('configure', 'get', 'aws_access_key_id', '--profile', $AwsProfile)
    if ($r.Code -ne 0 -or -not $r.Out) {
        Write-Err "Perfil '$AwsProfile' da AWS CLI não configurado."
        Write-Host "    Rode: aws configure --profile $AwsProfile   (Access Key ID / Secret do Object Storage MGC; região $script:Region; output json)" -ForegroundColor DarkGray
        return $false
    }
    return $true
}

#endregion

#region ── Operações de bucket ────────────────────────────────────────────────

function Read-BucketName {
    while ($true) {
        $n = Read-Line 'Nome do bucket (3-63: a-z, 0-9, "-"; q=cancelar)'
        if ($n -eq 'q') { throw [MgcCancelException]::new() }
        # Padrão S3 sem pontos (pontos quebram TLS em virtual-host style)
        if ($n -notmatch '^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$' -or $n -match '--') {
            Write-Warn 'Nome inválido: 3-63 caracteres, minúsculas, números e "-" (sem "--", sem começar/terminar com "-", sem pontos).'
            continue
        }
        return $n
    }
}

function Read-Retention {
    while ($true) {
        $unit = (Read-Line 'Unidade da retenção padrão: [d]ias ou [a]nos? (q=cancelar)').ToLower()
        if ($unit -eq 'q') { throw [MgcCancelException]::new() }
        if ($unit -notin 'd', 'a') { continue }
        $v = Read-Line ('Quantidade de ' + $(if ($unit -eq 'd') { 'dias' } else { 'anos' }))
        $n = 0
        if (-not [int]::TryParse($v, [ref]$n) -or $n -lt 1) { Write-Warn 'Informe um inteiro >= 1.'; continue }
        $days = if ($unit -eq 'd') { $n } else { $n * 365 }
        if ($days -gt 90) {
            Write-Warn "Retenção de ~$days dias em COMPLIANCE: nada gravado pode ser apagado nesse período (custo travado)."
            if (-not (Read-YesNo 'Confirmar essa retenção?')) { continue }
        }
        return [pscustomobject]@{ Unit = $(if ($unit -eq 'd') { 'days' } else { 'years' }); Value = $n; Days = $days }
    }
}

function Get-BucketVersioning([string]$Bucket) {
    try   { return Invoke-Mgc @('object-storage', 'buckets', 'versioning', 'get', "--bucket=$Bucket") }
    catch { return "ERRO: $($_.Exception.Message)" }
}

function Get-BucketLockMgc([string]$Bucket) {
    try   { return Invoke-Mgc @('object-storage', 'buckets', 'object-lock', 'get', "--dst=$Bucket") }
    catch { return "ERRO: $($_.Exception.Message)" }
}

function Wait-VersioningEnabled([string]$Bucket) {
    # Versionamento/lock têm consistência eventual na MGC → aguarda antes de aplicar o lock
    for ($i = 1; $i -le 6; $i++) {
        $v = Get-BucketVersioning $Bucket
        if ($v -match '(?i)"?status"?\s*[:=]\s*"?enabled' -or $v -match '(?i)\benabled\b') { Write-Ok 'Versionamento ativo.'; return $true }
        Write-Info "Aguardando versionamento propagar ($i/6)..."
        Start-Sleep -Seconds 10
    }
    Write-Warn "Versionamento não confirmado. Última resposta: $v"
    return $false
}

function Test-AwsCliQuiet {
    if (-not $script:AwsExe) { $script:AwsExe = Resolve-Exe 'aws' @((Join-Path $env:ProgramFiles 'Amazon\AWSCLIV2\aws.exe')) }
    return [bool]$script:AwsExe
}

function Get-JsonOrNull([string]$Text) {
    if (-not $Text -or $Text -like 'ERRO:*') { return $null }
    try { return (ConvertFrom-Json -InputObject $Text) } catch { return $null }
}

function Get-LockVerdict($LockObj) {
    <#
      Normaliza a configuração de Object Lock (formato mgc ou aws) e devolve:
        Enabled (bool), HasDefault (bool), Mode, Days, Years
      O mgc exibe regra vazia como Rule.DefaultRetention { Days:0, Mode:"", Years:0 } → tratado como SEM retenção padrão.
    #>
    if ($null -eq $LockObj) { return $null }
    $cfg = if ($LockObj.PSObject.Properties['ObjectLockConfiguration']) { $LockObj.ObjectLockConfiguration } else { $LockObj }
    $enabled = ($cfg.PSObject.Properties['ObjectLockEnabled'] -and "$($cfg.ObjectLockEnabled)" -eq 'Enabled')
    $mode = ''; $days = 0; $years = 0
    if ($cfg.PSObject.Properties['Rule'] -and $cfg.Rule -and $cfg.Rule.PSObject.Properties['DefaultRetention']) {
        $dr = $cfg.Rule.DefaultRetention
        if ($dr.PSObject.Properties['Mode'])  { $mode  = "$($dr.Mode)" }
        if ($dr.PSObject.Properties['Days'])  { $days  = [int]("0$($dr.Days)") }
        if ($dr.PSObject.Properties['Years']) { $years = [int]("0$($dr.Years)") }
    }
    $hasDefault = ($mode -ne '' -or $days -gt 0 -or $years -gt 0)
    return [pscustomobject]@{ Enabled = $enabled; HasDefault = $hasDefault; Mode = $mode; Days = $days; Years = $years }
}

function Show-BucketStatus([string]$Bucket) {
    Write-Title "Status do bucket '$Bucket'  (região: $script:Region)  [LEITURA]"

    $verRaw  = Get-BucketVersioning $Bucket
    $lockRaw = Get-BucketLockMgc $Bucket
    $awsRaw  = $null

    Write-Host 'Versionamento:' -ForegroundColor Gray
    Write-Host ('  ' + $verRaw)
    Write-Host 'Object Lock (mgc):' -ForegroundColor Gray
    Write-Host ('  ' + $lockRaw)
    if (Test-AwsCliQuiet) {
        Write-Host "Object Lock (aws, perfil '$AwsProfile'):" -ForegroundColor Gray
        try   { $awsRaw = Invoke-Aws @('s3api', 'get-object-lock-configuration', '--bucket', $Bucket); Write-Host ('  ' + $awsRaw) }
        catch { Write-Host "  $($_.Exception.Message)" -ForegroundColor DarkGray }
    }

    # ── Veredito ────────────────────────────────────────────────────────────
    $ver = Get-JsonOrNull $verRaw
    $versioningOn = ($ver -and $ver.PSObject.Properties['Status'] -and "$($ver.Status)" -eq 'Enabled')
    $lock = Get-LockVerdict (Get-JsonOrNull $(if ($awsRaw) { $awsRaw } else { $lockRaw }))

    Write-Host ''
    Write-Host 'Veredito:' -ForegroundColor Gray
    if (-not $versioningOn) {
        Write-Err  'Versionamento NÃO está ativo → bucket NÃO serve para imutabilidade.'
    }
    elseif ($null -eq $lock -or -not $lock.Enabled) {
        Write-Err  'Object Lock NÃO está habilitado → bucket NÃO é imutável.'
    }
    elseif (-not $lock.HasDefault) {
        Write-Ok   'PRONTO PARA VEEAM: versionamento ativo + Object Lock habilitado, SEM retenção padrão (Veeam define a retenção por objeto).'
    }
    else {
        $ret = if ($lock.Years -gt 0) { "$($lock.Years) ano(s)" } else { "$($lock.Days) dia(s)" }
        Write-Warn "RETENÇÃO PADRÃO ATIVA: $($lock.Mode) por $ret em todo objeto novo. Adequado para rclone/scripts; a Veeam recomenda NÃO usar retenção padrão."
    }
}

function Show-ServicePoints {
    Write-Title 'Service points do Object Storage MGC  [LEITURA]'
    $script:ServicePoints.Values | Format-Table -AutoSize | Out-Host
    Write-Info 'No Veeam: Service point = URL acima | Region = código da região | bucket na MESMA região.'
}

function New-ImmutableBucket {
    Write-Title "Criar bucket imutável  (região: $script:Region → $($script:ServicePoints[$script:Region].ServicePoint))"

    $bucket = Read-BucketName

    Write-Host ''
    Write-Host 'Modo de imutabilidade:' -ForegroundColor Gray
    Write-Host '  1) Veeam    → Object Lock habilitado SEM retenção padrão (Veeam define a retenção por objeto) [requer AWS CLI]'
    Write-Host '  2) Retenção → retenção padrão COMPLIANCE em dias/anos para todo objeto novo (rclone, scripts, arquivo)'
    $mode = ''
    while ($mode -notin '1', '2') {
        $mode = Read-Line 'Modo [1/2] (q=cancelar)'
        if ($mode -eq 'q') { throw [MgcCancelException]::new() }
    }

    $retention = $null
    if ($mode -eq '1') {
        if (-not (Test-AwsCli)) { return }
    }
    else {
        $retention = Read-Retention
    }

    # ── Comandos ────────────────────────────────────────────────────────────
    $createArgs = @('object-storage', 'buckets', 'create', "--bucket=$bucket", '--enable-versioning', '--private')
    if ($mode -eq '1') {
        $lockDesc = 'Object Lock habilitado, SEM retenção padrão (aws s3api put-object-lock-configuration)'
        $lockJson = '{"ObjectLockEnabled":"Enabled"}'
        $lockArgs = @('s3api', 'put-object-lock-configuration', '--bucket', $bucket, '--object-lock-configuration', $lockJson)
        $lockCmd  = Format-CommandLine 'aws' (@($lockArgs) + (Get-AwsArgsCommon))
    }
    else {
        $lockDesc = "Retenção padrão COMPLIANCE de $($retention.Value) $(if ($retention.Unit -eq 'days') { 'dia(s)' } else { 'ano(s)' })"
        $lockArgs = @('object-storage', 'buckets', 'object-lock', 'set', "--dst=$bucket", "--$($retention.Unit)=$($retention.Value)")
        $lockCmd  = Format-CommandLine 'mgc' (@($lockArgs) + (Get-MgcGlobalArgs))
    }

    Write-Title 'Resumo'
    [pscustomobject][ordered]@{
        'Região'        = $script:Region
        'Service point' = $script:ServicePoints[$script:Region].ServicePoint
        'Bucket'        = $bucket
        'Acesso'        = 'privado'
        'Versionamento' = 'habilitado'
        'Imutabilidade' = $lockDesc
        'Modo MGC'      = 'COMPLIANCE (único suportado) — ninguém apaga/altera objeto retido antes do vencimento'
    } | Format-List | Out-Host

    Write-Host 'Comandos:' -ForegroundColor DarkGray
    Write-Host ('  1. [BAIXO IMPACTO] ' + (Format-CommandLine 'mgc' (@($createArgs) + (Get-MgcGlobalArgs)))) -ForegroundColor DarkGray
    Write-Host ('  2. [IMPACTO]       ' + $lockCmd) -ForegroundColor DarkGray
    Write-Host ''
    Write-Host 'Rollback:' -ForegroundColor DarkGray
    Write-Host "  Bucket vazio: mgc object-storage buckets object-lock unset --dst=$bucket ; mgc object-storage buckets delete --bucket=$bucket" -ForegroundColor DarkGray
    Write-Host '  Com objetos retidos: NÃO há rollback — os objetos ficam até o fim da retenção.' -ForegroundColor DarkGray

    if ($DryRun) { Write-Warn 'DryRun ativo: nada foi executado.'; return }

    # Confirmação forte para operação [IMPACTO]
    $typed = Read-Line "Para confirmar, digite o nome do bucket ($bucket)"
    if ($typed -ne $bucket) { Write-Warn 'Nome não confere. Abortado.'; return }

    # ── 1) Bucket versionado ────────────────────────────────────────────────
    Write-Info 'Criando bucket versionado e privado...'
    $null = Invoke-Mgc $createArgs -NoConfirm
    Write-Ok "Bucket '$bucket' criado."

    if (-not (Wait-VersioningEnabled $bucket)) {
        Write-Err 'Object Lock exige versionamento ativo. Parando aqui (bucket criado, SEM lock).'
        Write-Host "    Tente depois: opção 2 do menu para verificar; ou mgc object-storage buckets versioning enable --bucket=$bucket" -ForegroundColor DarkGray
        return
    }

    # ── 2) Object Lock ──────────────────────────────────────────────────────
    Write-Info 'Aplicando Object Lock...'
    try {
        if ($mode -eq '1') { $null = Invoke-Aws $lockArgs }
        else               { $null = Invoke-Mgc $lockArgs -NoConfirm }
    }
    catch {
        Write-Err "Falha ao aplicar Object Lock: $($_.Exception.Message)"
        if ($mode -eq '1') {
            Write-Warn 'Se a MGC exigir retenção padrão, NÃO use o modo 2 para Veeam sem validar com a MGC (Veeam recomenda bucket sem retenção padrão).'
        }
        Write-Host "    Bucket '$bucket' ficou criado e versionado, SEM lock. Rollback: mgc object-storage buckets delete --bucket=$bucket" -ForegroundColor DarkGray
        return
    }

    Start-Sleep -Seconds 5
    Show-BucketStatus $bucket
    Write-Ok "Bucket imutável '$bucket' configurado. Aplique a política de acesso (API key dedicada) antes de gravar dados."
}

function Show-Buckets {
    Write-Title "Buckets  (região: $script:Region)  [LEITURA]"
    $out = Invoke-Mgc @('object-storage', 'buckets', 'list')
    try {
        $obj = ConvertFrom-Json -InputObject $out
        $items = if ($obj -is [array]) { $obj } else {
            $p = @($obj.PSObject.Properties | Where-Object { $_.Value -is [array] } | Select-Object -First 1)
            if ($p) { $p[0].Value } else { @() }
        }
        if (@($items).Count -eq 0) { Write-Warn 'Nenhum bucket encontrado.'; return }
        @($items) | Select-Object @{ n = 'Nome';  e = { if ($_.PSObject.Properties['name']) { $_.name } else { $_.Name } } },
                                  @{ n = 'Criado'; e = { if ($_.PSObject.Properties['creation_date']) { $_.creation_date } elseif ($_.PSObject.Properties['CreationDate']) { $_.CreationDate } else { '' } } } |
            Format-Table -AutoSize | Out-Host
    }
    catch { Write-Host $out }
}

#endregion

#region ── Menu / Main ────────────────────────────────────────────────────────

function Show-Menu {
    Write-Title "MGC — Object Storage imutável   |   Região: $script:Region$(if ($DryRun) { '   |   DRY-RUN' })"
    @(
        '   1) Criar bucket imutável',
        '   2) Verificar bucket (versionamento + Object Lock)',
        '   3) Listar buckets',
        '   4) Service points (endpoints S3)',
        '',
        '   R) Trocar região',
        '   0) Sair'
    ) | ForEach-Object { Write-Host $_ }
}

Test-Prerequisites

$logDir = Join-Path $PSScriptRoot 'logs'
New-Item -ItemType Directory -Path $logDir -Force | Out-Null
$logFile = Join-Path $logDir ("mgc-bucket_{0:yyyyMMdd_HHmmss}.log" -f (Get-Date))
Start-Transcript -Path $logFile -Append | Out-Null

$nullReads = 0
try {
    while ($true) {
        Show-Menu
        $in = Read-Host 'Opção'
        if ($null -eq $in) {
            $nullReads++
            if ($nullReads -ge 3) { Write-Warn 'Entrada do console encerrada. Saindo.'; break }
            continue
        }
        $nullReads = 0
        $choice = $in.Trim()
        if ($choice -eq '')  { continue }
        if ($choice -eq '0') { break }
        try {
            switch ($choice) {
                '1' { New-ImmutableBucket }
                '2' {
                    $b = Read-Line 'Nome do bucket'
                    if ($b) { Show-BucketStatus $b }
                }
                '3' { Show-Buckets }
                '4' { Show-ServicePoints }
                'r' {
                    $r = Read-Line "Nova região (br-se1 | br-ne1) [Enter=$script:Region]"
                    if ($r -in 'br-se1', 'br-ne1') { $script:Region = $r; Write-Ok "Região: $r" }
                    elseif ($r) { Write-Warn "Região inválida: $r" }
                }
                default { Write-Warn 'Opção inválida.' }
            }
        }
        catch [MgcCancelException] { Write-Warn $_.Exception.Message }
        catch { Write-Err $_.Exception.Message }
    }
}
finally {
    Stop-Transcript | Out-Null
    try { [Console]::OutputEncoding = $script:OrigOutputEncoding } catch { }
    Write-Info "Log da sessão: $logFile"
}

#endregion
