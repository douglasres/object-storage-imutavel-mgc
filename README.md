# object-storage-imutavel-mgc

Script PowerShell para **criar e verificar buckets imutáveis (Object Lock / WORM)** no Object Storage da **Magalu Cloud (MGC)**, para repositórios de backup como o Veeam e para retenção de dados.

## Service points (endpoints S3) disponíveis

| Região | Local | Service point | Object Lock |
|---|---|---|---|
| `br-se1` | São Paulo (SP) | `https://br-se1.magaluobjects.com` | Sim |
| `br-ne1` | Fortaleza (CE) | `https://br-ne1.magaluobjects.com` | Sim |

> Para confirmar o endpoint no console da MGC: **Object Storage → bucket → copiar URL**. O endpoint também é o que vem pré-configurado no provider `Magalu` do rclone.

### Uso no Veeam (Backup & Replication / Veeam Agent)

`Add Backup Repository → Object Storage → S3 Compatible`

| Campo do assistente | Valor |
|---|---|
| Service point | `https://br-se1.magaluobjects.com` ou `https://br-ne1.magaluobjects.com` |
| Region | `br-se1` ou `br-ne1`. Precisa ser a **mesma** região do service point |
| Credentials | Access Key / Secret do Object Storage MGC, cadastradas no *Cloud Credentials Manager*. Nunca em script |
| Bucket | Bucket criado por este script, na mesma região |
| Immutability | *Make recent backups immutable for N days*. Usar o bucket no **modo Veeam** (ver abaixo) |

**Qual região usar:**
- **Backup primário** de VMs que estão na MGC: a **mesma região** das VMs. O tráfego fica interno e a latência é menor.
- **Cópia off-site (DR)**: a **outra região**, via *backup copy job*. Assim a cópia sobrevive à perda de uma região inteira.

## Imutabilidade na MGC: o que saber antes

| Ponto | Detalhe |
|---|---|
| Modo suportado | **Apenas COMPLIANCE**. Objeto retido não pode ser apagado nem alterado por **ninguém** (nem admin, nem suporte) até o fim da retenção |
| Pré-requisito | Bucket **versionado** |
| Retroatividade | Habilitar o lock **não** protege objetos que já existiam. Vale para o que for gravado depois |
| Consistência | Versionamento, lock e policy têm **consistência eventual**. Configure **antes** de gravar dados. O script aguarda a propagação. ⚠️ A Veeam não dá suporte a S3 compatível com consistência eventual: pedir posicionamento formal da MGC sobre o modelo de consistência da gravação de objetos e a validação com Veeam |
| Custo | Durante a retenção, o espaço ocupado é cobrado e **não pode ser liberado** |

## Modos do script

| Modo | O que faz | Para quê | Ferramenta |
|---|---|---|---|
| **1 – Veeam** | Bucket versionado + Object Lock **habilitado sem retenção padrão** | Veeam B&R / Veeam Agent. A Veeam define a retenção **por objeto** e recomenda **não** ter retenção padrão no bucket | `mgc` + **AWS CLI** (`put-object-lock-configuration` só com `ObjectLockEnabled`) |
| **2 – Retenção** | Bucket versionado + **retenção padrão COMPLIANCE** em dias/anos | rclone, scripts, arquivamento, dumps de banco | `mgc` (`object-storage buckets object-lock set`) |

> **Validação parcial (15/12/2026, br-se1):** a MGC **aceita Object Lock habilitado sem retenção padrão**, que é o requisito do Veeam. No bucket de teste, o `get-object-lock-configuration` da AWS CLI devolveu só `ObjectLockEnabled: Enabled`, e o `mgc ... object-lock get` exibiu `Rule.DefaultRetention` com `Days: 0`, `Mode: ""` e `Years: 0` (o mgc mostra assim a regra vazia; o script já interpreta isso como "sem retenção padrão"). **Ainda pendentes:** etapa 3 (job do Veeam com imutabilidade) e etapa 4 (tentativa de apagar versão retornando `AccessDenied`).

## Classificação

| Ação | Classificação | Rollback |
|---|---|---|
| Service points, listar buckets, verificar bucket | [LEITURA] | — |
| Criar bucket versionado privado | [BAIXO IMPACTO] | `mgc object-storage buckets delete --bucket=<nome>` (bucket vazio) |
| Habilitar Object Lock | **[IMPACTO]**: retenção COMPLIANCE irreversível sobre o que for gravado. Exige aprovação | Bucket **vazio**: `object-lock unset --dst=<nome>` + delete. **Com objetos retidos não há rollback** |

O script pede confirmação forte antes do passo [IMPACTO]: é preciso **digitar o nome do bucket**.

## Pré-requisitos

| Item | Detalhe |
|---|---|
| PowerShell | Windows PowerShell **5.1** ou PowerShell **7+** |
| CLI `mgc` | `mgc.exe` no PATH ou na pasta onde o script é executado |
| Autenticação mgc | `mgc auth login` **e** o key pair de Object Storage selecionado: `mgc object-storage api-key set <id>` (são credenciais separadas) |
| AWS CLI v2 (modo Veeam e verificação extra) | Perfil com as chaves S3 da MGC: `aws configure --profile mgc` (Access Key, Secret, região `br-se1`/`br-ne1`). O script injeta `--endpoint-url` sozinho |

## Preparar a AWS CLI (modo Veeam)

```powershell
# Onde: estação do operador | PowerShell como ADMINISTRADOR
# [BAIXO IMPACTO] instala software na estação. Rollback: desinstalar "AWS Command Line Interface v2" no Painel de Controle
winget install -e --id Amazon.AWSCLI
# sem winget:  msiexec.exe /i https://awscli.amazonaws.com/AWSCLIV2.msi

# [BAIXO IMPACTO] cria o perfil local com as chaves S3 do Object Storage MGC
# (o script acha o aws.exe na pasta padrão mesmo antes de o PATH da janela atualizar)
& "$env:ProgramFiles\Amazon\AWSCLIV2\aws.exe" configure --profile mgc
#   AWS Access Key ID     → Key ID da API key de Object Storage da MGC
#   AWS Secret Access Key → Secret da API key (digitado no prompt, fica em %USERPROFILE%\.aws\credentials)
#   Default region name   → br-se1 (ou br-ne1)
#   Default output format → json

# [LEITURA] teste de acesso
& "$env:ProgramFiles\Amazon\AWSCLIV2\aws.exe" s3api list-buckets --endpoint-url https://br-se1.magaluobjects.com --region br-se1 --profile mgc
```

| Resultado do teste | Ação |
|---|---|
| Lista de buckets em JSON | Pronto para o modo Veeam |
| `InvalidAccessKeyId` / `SignatureDoesNotMatch` | Chave/secret errados ou chave sem escopo de Object Storage: refazer `aws configure` |
| `AccessDenied` | Região diferente do endpoint, ou chave sem permissão |

> Use uma API key **dedicada** e restrita ao Object Storage. O arquivo `%USERPROFILE%\.aws\credentials` guarda o secret em texto: proteja o perfil do Windows e não use estação compartilhada.

## Instalação e execução (Windows)

```powershell
# Onde: estação do operador | Windows PowerShell 5.1 | pasta C:\mgc (onde está o mgc.exe)

# 1) [BAIXO IMPACTO] Baixa/atualiza o script
Invoke-WebRequest -UseBasicParsing `
  -Uri 'https://raw.githubusercontent.com/douglasres/object-storage-imutavel-mgc/main/New-MgcImmutableBucket.ps1' `
  -OutFile 'C:\mgc\New-MgcImmutableBucket.ps1'

# 2) [BAIXO IMPACTO] Remove a marca de download (Mark-of-the-Web)
Unblock-File -Path C:\mgc\New-MgcImmutableBucket.ps1

# 3) [LEITURA] Teste sem executar nada
cd C:\mgc
.\New-MgcImmutableBucket.ps1 -DryRun
```

### Parâmetros

```powershell
.\New-MgcImmutableBucket.ps1                         # região br-se1
.\New-MgcImmutableBucket.ps1 -Region br-ne1          # Fortaleza
.\New-MgcImmutableBucket.ps1 -DryRun                 # só mostra os comandos
.\New-MgcImmutableBucket.ps1 -AwsProfile mgc-backup  # perfil da AWS CLI (modo Veeam)
.\New-MgcImmutableBucket.ps1 -UseApiKeyEnv           # usa $env:MGC_API_KEY (mascarada)
.\New-MgcImmutableBucket.ps1 -DebugJson -Verbose     # diagnóstico
```

### Menu

```
   1) Criar bucket imutável
   2) Verificar bucket (versionamento + Object Lock)
   3) Listar buckets
   4) Service points (endpoints S3)

   R) Trocar região
   0) Sair
```

## Fluxo de criação

1. Nome do bucket: 3-63 caracteres, `a-z`, `0-9` e `-`, **sem pontos**.
2. Modo: **1 Veeam** ou **2 Retenção** (dias/anos; acima de 90 dias pede confirmação).
3. Resumo + comandos + rollback, depois confirmação forte (digitar o nome do bucket).
4. `mgc object-storage buckets create --bucket=<nome> --enable-versioning --private`
5. Aguarda o versionamento propagar (até 60 s).
6. Aplica o Object Lock:
   - Modo 1: `aws s3api put-object-lock-configuration --object-lock-configuration '{"ObjectLockEnabled":"Enabled"}'`
   - Modo 2: `mgc object-storage buckets object-lock set --dst=<nome> --days=<n>` (ou `--years`)
7. Exibe o status final (versionamento + lock via mgc e aws).

## Roteiro de validação em lab (modo Veeam)

Use um bucket **descartável** e imutabilidade de **1 dia**.

| Etapa | Ação | Resultado esperado | Se falhar |
|---|---|---|---|
| 1 | Opção 1, modo 1, bucket `veeam-lab-immut` | Bucket criado e versionado | Verificar autenticação mgc |
| 2 ✅ | Opção 2 no mesmo bucket | Veredito **PRONTO PARA VEEAM** (`ObjectLockEnabled: Enabled`, sem retenção padrão) | A MGC exige retenção padrão → **parar** e alinhar com a MGC. *Validado em 15/12/2026* |
| 3 | Veeam: repositório S3 compatível + imutabilidade de 1 dia + backup | Job com sucesso, sem alerta de imutabilidade | Coletar o log do Veeam |
| 4 | `aws s3api delete-object --bucket veeam-lab-immut --key <obj> --version-id <id> --endpoint-url https://br-se1.magaluobjects.com --profile mgc` | `AccessDenied`, ou seja, imutável | Se apagar, **não** há imutabilidade. Não ir para produção |
| 5 | Após o vencimento (1 dia + folga do Veeam) | Veeam remove os pontos vencidos | Revisar o ciclo de vida das versões |

**Critério de parada:** qualquer falha nas etapas 2 ou 4 encerra o lab. Nada vai para produção sem as etapas 1 a 4 aprovadas.

## Coleta de evidências: `Test-MgcVersionDelete.ps1`

Reproduz a falha encontrada na homologação: na MGC, o **`DeleteObject` com `versionId` às vezes devolve `404 NoSuchBucket`, mas a versão é apagada mesmo assim**. Isso quebra o `Cloud.AcquireLock` do Veeam. O script gera um CSV pronto para anexar a um chamado.

```powershell
# [BAIXO IMPACTO] grava e apaga objetos pequenos em lab-mgc-evidence/ (bucket SEM retenção padrão)
.\Test-MgcVersionDelete.ps1 -Bucket <bucket> -Cycles 50
```

| Saída | Conteúdo |
|---|---|
| `logs\evidencia-mgc-<bucket>-<data>.csv` | Por ciclo: hora do PUT e do DELETE, VersionId, cadeia HTTP (ex.: `500>404` indica retry da CLI), código de erro, **Request ID**, se o LIST falhou, versões restantes |
| `logs\evidencia-mgc-<bucket>-<data>-debug.log` | `--debug` completo **só das chamadas com falha**. Contém o Access Key ID (não o secret): revise antes de enviar |
| Resumo na tela | Total de falhas, quantas foram "erro falso" (versão apagada) e falhas de LIST |

## Boas práticas

- **Imutabilidade curta e suficiente**: 7 a 14 dias cobrem a janela típica de detecção de ransomware. Cada dia a mais é custo travado.
- **API key dedicada** ao Veeam, com escopo só no bucket de backup. Imutabilidade protege a cópia, não a credencial.
- **Cópia off-site imutável** na outra região (br-ne1 ↔ br-se1).
- Configure **versionamento, lock e policy antes** da primeira gravação.
- O bucket deve ser **privado**. Nunca use `--public-read` em bucket de backup.

## Erros conhecidos

| Erro | Causa | Solução |
|---|---|---|
| `não está assinado digitalmente` | Mark-of-the-Web | `Unblock-File` (passo 2 da instalação) |
| `mgc` não encontrado | Fora do PATH e fora da pasta atual | Executar de dentro da pasta do `mgc.exe` |
| `api-key not set, see how to set it with "mgc object-storage api-key -h"` | O `mgc` usa um key pair de Object Storage separado do `mgc auth login` | `mgc object-storage api-key list` → `mgc object-storage api-key set <id>` → `mgc object-storage api-key current` |
| `AccessDenied` / 401 / 403 | Credencial sem escopo de Object Storage, ou região diferente da URL | Revisar API key e região; `mgc object-storage api-key` |
| Veeam: `NoSuchBucket` em `Cloud.AcquireLock` | O bucket configurado no repositório não existe para aquela chave/região (ex.: criação falhou antes) ou o Veeam criou buckets próprios (opção de múltiplos buckets, padrão a partir do 12.3.1) | `aws s3api head-bucket --bucket <nome> ...` precisa voltar sem erro; escolher o bucket pelo **Browse**; desligar a opção de múltiplos buckets |
| `aws` não reconhecido logo após instalar | PATH da janela aberta não foi atualizado | Usar `& "$env:ProgramFiles\Amazon\AWSCLIV2\aws.exe"` ou reabrir o PowerShell |
| `AWS CLI não encontrada` | Modo Veeam requer a AWS CLI | Ver *Preparar a AWS CLI* |
| `Perfil 'mgc' da AWS CLI não configurado` | Falta o `aws configure --profile mgc` | Ver *Preparar a AWS CLI* |
| `Suggestion [3,General]: O comando mgc não foi encontrado...` ao sair | Versão antiga do script | Baixar de novo: o script agora resolve o caminho completo do `mgc.exe` |
| Lock falha no modo Veeam | A MGC pode exigir retenção padrão | Ver o aviso do modo Veeam; alinhar com a MGC |
| Versionamento não confirmado | Consistência eventual | Rodar a opção 2 depois de alguns minutos; reaplicar o lock |
| Parse error com caracteres estranhos | Arquivo salvo sem BOM | Baixar de novo (passo 1) e, ao editar, salvar como UTF-8 **com BOM** |

## Logs

Cada sessão gera um transcript em `./logs/mgc-bucket_<data_hora>.log` (pasta ignorada pelo Git).

## Referências

- MGC: Object Locking: https://docs.magalu.cloud/docs/storage/object-storage/access-control/object_lock/
- MGC: Ativando Locking: https://docs.magalu.cloud/docs/storage/object-storage/how-to/object-lock/setting-locking/
- MGC: Limitações do produto (consistência eventual): https://docs.magalu.cloud/docs/storage/object-storage/additional-explanations/product-limits
- MGC CLI: `object-storage buckets create` / `object-lock` / `versioning`: https://docs.magalu.cloud/docs/devops-tools/cli-mgc/commands-reference/object-storage/help
- Veeam: Backup Immutability (S3 compatível com Object Lock): https://helpcenter.veeam.com/docs/vbr/userguide/agents_object_storage_backup_immutability.html
