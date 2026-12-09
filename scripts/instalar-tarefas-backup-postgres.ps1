#Requires -RunAsAdministrator
<#
INDAB HUB - Instala/atualiza as Tarefas Agendadas de backup do Postgres
===========================================================================
Mesmo padrao dos outros scripts desta pasta (instalar-tarefas-backend.ps1,
instalar-tarefas-agendador.ps1). Registra DUAS Tarefas Agendadas, uma por
ambiente, cada uma rodando backup-postgres.ps1 (mesma pasta) de madrugada,
todo dia:

  - INDAB-BACKUP-POSTGRES-DEV  -> backup-postgres.ps1 -Ambiente dev
  - INDAB-BACKUP-POSTGRES-HML  -> backup-postgres.ps1 -Ambiente hml

Ate 08/12/2026 esse backup so existia documentado (MODELO_DADOS_FUNDACAO.md,
Secao 6) e so cobria Homologacao -- este script cobre os DOIS ambientes de
uma vez (decisao revista: o Dev passou a guardar dado real da Base
Comercial do CRM, deixou de ser so dado de teste descartavel).

Cada tarefa roda 1x por dia, as 03:00 (horario de menor uso, "de
madrugada" conforme o desenho original da politica). Se o PC estiver
desligado nesse horario, "StartWhenAvailable" faz rodar assim que ligar.

CAMADA NUVEM (OneDrive), opcional via -PastaOneDrive deste instalador:
quando informado, as Tarefas Agendadas ja sao criadas chamando
backup-postgres.ps1 com -PastaOneDrive apontado pra essa pasta, entao a
cada backup diario/mensal local ja sai tambem uma copia CIFRADA (7-Zip,
AES-256) dentro da pasta sincronizada pelo OneDrive. Pre-requisitos
(ver cabecalho de backup-postgres.ps1 e o doc "Planejamento - Backup em
Nuvem (OneDrive).md" no projeto Claude INDAB HUB):
  - 7-Zip instalado (7-zip.org).
  - Variavel de ambiente DE MAQUINA com a senha de cifra ja configurada
    (gerar com o comando no cabecalho de backup-postgres.ps1) ANTES de
    rodar este instalador.
  - A pasta do OneDrive dedicada ja criada e sincronizando.
Sem -PastaOneDrive, as tarefas sao instaladas so com a Camada 1+2
(backup local) -- igual ao comportamento original.

COMO RODAR (PowerShell ABERTO COMO ADMINISTRADOR):
  cd D:\INDAB\scripts
  .\instalar-tarefas-backup-postgres.ps1
  .\instalar-tarefas-backup-postgres.ps1 -PastaOneDrive "C:\Users\SeuUsuario\OneDrive\INDAB-Backups-DB"

Rodar de novo (idempotente) recria as tarefas do zero com a config atual
-- nao duplica. Para testar uma tarefa na hora, sem esperar as 03:00:
  Start-ScheduledTask -TaskName "INDAB-BACKUP-POSTGRES-DEV"
  Get-Content D:\INDAB\logs\backup-postgres-dev.log -Tail 20
#>

param(
    [string]$PastaScripts = "D:\INDAB\scripts",
    [string]$PastaLogs    = "D:\INDAB\logs",
    [string]$HoraExecucao = "03:00",
    # Conta que vai "rodar" a tarefa -- precisa estar no grupo que pode
    # usar "docker" sem senha interativa (mesmo usuario que ja usa o
    # Docker Desktop manualmente). Mesmo esquema S4U dos outros scripts.
    [string]$UsuarioTarefa = "$env:USERDOMAIN\$env:USERNAME",

    # Camada nuvem (opcional) -- repassado como -PastaOneDrive para cada
    # chamada de backup-postgres.ps1. Em branco = so backup local.
    [string]$PastaOneDrive = ""
)

$ErrorActionPreference = "Stop"

# 0. Confirma que esta rodando como Administrador
$principal = New-Object Security.Principal.WindowsPrincipal ([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltinRole]::Administrator)) {
    Write-Error "Rode este script num PowerShell ABERTO COMO ADMINISTRADOR (botao direito no icone do PowerShell > 'Executar como administrador')."
    exit 1
}

# 1. Confirma que o script de trabalho existe antes de criar tarefas que vao chama-lo
$scriptBackup = Join-Path $PastaScripts "backup-postgres.ps1"
if (-not (Test-Path $scriptBackup)) {
    Write-Error "Nao encontrei '$scriptBackup'. Copie backup-postgres.ps1 para essa pasta antes de rodar este instalador."
    exit 1
}

# 1b. Se a camada nuvem foi pedida, avisa cedo se faltar pre-requisito --
# melhor falhar aqui do que a tarefa falhar sozinha de madrugada.
if ($PastaOneDrive -ne "") {
    if (-not (Test-Path $PastaOneDrive)) {
        Write-Error "Pasta do OneDrive '$PastaOneDrive' nao existe neste computador. Crie/confirme a pasta sincronizada antes de instalar com -PastaOneDrive."
        exit 1
    }
    $senhaConfigurada = [Environment]::GetEnvironmentVariable("INDAB_BACKUP_CRYPT_KEY", "Machine")
    if ([string]::IsNullOrWhiteSpace($senhaConfigurada)) {
        Write-Error "Variavel de ambiente de maquina 'INDAB_BACKUP_CRYPT_KEY' nao esta definida. Gere e configure a senha (ver cabecalho de backup-postgres.ps1) antes de instalar com -PastaOneDrive."
        exit 1
    }
}

New-Item -ItemType Directory -Force -Path $PastaLogs | Out-Null
Write-Host "Tarefas vao rodar como: $UsuarioTarefa (logon S4U -- sem senha armazenada)"
Write-Host "Horario: $HoraExecucao, todo dia"
if ($PastaOneDrive -ne "") {
    Write-Host "Camada nuvem: ATIVADA -- copia cifrada tambem sera enviada para '$PastaOneDrive'"
} else {
    Write-Host "Camada nuvem: desativada (so backup local) -- use -PastaOneDrive para ativar"
}
Write-Host ""

function Instalar-TarefaBackup {
    param($Nome, $Ambiente)

    if (Get-ScheduledTask -TaskName $Nome -ErrorAction SilentlyContinue) {
        Write-Host "Tarefa '$Nome' ja existe -- removendo para recriar com a config atual..."
        Unregister-ScheduledTask -TaskName $Nome -Confirm:$false
    } else {
        Write-Host "Criando tarefa '$Nome'..."
    }

    # -NoProfile/-ExecutionPolicy Bypass: roda o .ps1 sem depender do perfil
    # do usuario nem de uma politica de execucao ja liberada na maquina.
    $argumentos = "-NoProfile -ExecutionPolicy Bypass -File `"$scriptBackup`" -Ambiente $Ambiente"
    if ($PastaOneDrive -ne "") {
        $argumentos += " -PastaOneDrive `"$PastaOneDrive`""
    }

    $action    = New-ScheduledTaskAction -Execute "powershell.exe" -Argument $argumentos -WorkingDirectory $PastaScripts
    $trigger   = New-ScheduledTaskTrigger -Daily -At $HoraExecucao
    $taskPrincipal = New-ScheduledTaskPrincipal -UserId $UsuarioTarefa -LogonType S4U -RunLevel Highest
    $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Hours 1) -MultipleInstances IgnoreNew

    Register-ScheduledTask -TaskName $Nome -Action $action -Trigger $trigger `
        -Principal $taskPrincipal -Settings $settings `
        -Description "INDAB HUB - Backup diario/mensal do Postgres de $Ambiente (ver MODELO_DADOS_FUNDACAO.md, Secao 6)" | Out-Null

    Write-Host "  -> $Nome criada. Rodando uma vez agora para validar..."
    Start-ScheduledTask -TaskName $Nome

    # Espera ate 1 minuto em vez de um sleep fixo curto: um pg_dump real
    # (a Base Comercial do CRM tem ~315 mil linhas) pode levar mais que
    # alguns segundos, e com a Camada 3 ativada ainda tem a cifragem com
    # 7-Zip depois -- um sleep curto reportaria um resultado antigo/errado.
    $tentativas = 0
    while ((Get-ScheduledTask -TaskName $Nome).State -eq "Running" -and $tentativas -lt 30) {
        Start-Sleep -Seconds 2
        $tentativas++
    }
    $info = Get-ScheduledTaskInfo -TaskName $Nome
    if ((Get-ScheduledTask -TaskName $Nome).State -eq "Running") {
        Write-Host "  -> Ainda rodando apos ~1 minuto (normal se a base for grande) -- confira o log daqui a pouco."
    } else {
        Write-Host "  -> Ultimo resultado: $($info.LastTaskResult) (0 = sucesso; confira o log se for diferente)"
    }
}

Instalar-TarefaBackup -Nome "INDAB-BACKUP-POSTGRES-DEV" -Ambiente "dev"
Instalar-TarefaBackup -Nome "INDAB-BACKUP-POSTGRES-HML" -Ambiente "hml"

Write-Host ""
Write-Host "Pronto. Confira em 'Agendador de Tarefas' (taskschd.msc) ou com 'Get-ScheduledTask INDAB-BACKUP-POSTGRES-*'."
Write-Host "Logs em: $PastaLogs (backup-postgres-dev.log / backup-postgres-hml.log)"
Write-Host "Dumps locais em: D:\INDAB\backups\db\<dev|hml>\diario e \mensal\slot-N"
if ($PastaOneDrive -ne "") {
    Write-Host "Copias cifradas no OneDrive em: $PastaOneDrive\<dev|hml>\diario e \mensal\slot-N"
}
Write-Host ""
Write-Host "Se 'LastTaskResult' nao for 0, confira se '$UsuarioTarefa' consegue rodar 'docker' sem" -ForegroundColor Yellow
Write-Host "senha interativa (precisa estar no grupo 'docker-users' no Windows) e se a permissao" -ForegroundColor Yellow
Write-Host "'Log on as a batch job' esta concedida (secpol.msc > Local Policies > User Rights" -ForegroundColor Yellow
Write-Host "Assignment) -- mesmo requisito dos outros scripts desta pasta." -ForegroundColor Yellow
