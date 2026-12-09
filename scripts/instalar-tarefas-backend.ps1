#Requires -RunAsAdministrator
<#
INDAB HUB - Instala/atualiza as tarefas agendadas da API (backend NestJS)
===========================================================================
Mesmo padrao do instalar-tarefas-agendador.ps1 (que ja cuida do frontend
estatico), agora para os processos da API (Node/NestJS), que ate hoje so
rodavam "na mao" dentro de um terminal aberto -- fechar o terminal
derrubava a API e a plataforma parava de responder.

Cria:
  - INDAB-API-Dev      -> API Dev, "npm run start:dev" (modo watch/hot-reload,
                          mesmo comportamento que voce ja usa manualmente)
  - INDAB-API-Homolog  -> API Homologacao, builda e roda em modo producao
                          ("npm run build" + "npm run start:prod") -- mais
                          estavel para HML, que nao precisa de hot-reload --
                          so criada com -IncluirHomolog

Reiniciam sozinhas se o processo cair (ate 999 vezes, a cada 1 minuto),
gravam stdout/stderr em D:\INDAB\logs\, e tem um atraso de 90s no boot
pra dar tempo do Docker Desktop (ver nota abaixo) subir o Postgres antes
da API tentar conectar.

IMPORTANTE -- Docker Desktop / Postgres:
  Os containers Postgres (dev e hml) ja tem "restart: unless-stopped" no
  docker-compose.yml de cada ambiente, entao ELES VOLTAM SOZINHOS sempre
  que o motor do Docker (dockerd) estiver rodando. O que falta e o
  proprio Docker Desktop abrir sozinho quando voce liga o PC -- isso e
  uma configuracao do aplicativo, feita UMA UNICA VEZ, fora deste script:

    Abra o Docker Desktop > icone de engrenagem (Settings) > General >
    marque "Start Docker Desktop when you sign in" > Apply & Restart.

  Sem isso, mesmo com as tarefas da API rodando, a API sobe mas fica
  tentando falar com um Postgres que nao existe ate alguem abrir o
  Docker Desktop manualmente.

COMO RODAR (PowerShell ABERTO COMO ADMINISTRADOR):
  cd D:\INDAB\scripts
  .\instalar-tarefas-backend.ps1

  # Para tambem subir a tarefa da API de Homologacao:
  .\instalar-tarefas-backend.ps1 -IncluirHomolog

Rodar de novo (idempotente) recria a tarefa do zero com a config atual
-- nao duplica.
#>

param(
    [string]$PastaApiDev     = "D:\INDAB\backend\dev\api",
    [string]$PastaApiHomolog = "D:\INDAB\backend\hml\api",
    [string]$PastaLogs       = "D:\INDAB\logs",
    [switch]$IncluirHomolog,
    # Conta que vai "rodar" a tarefa -- padrao: o proprio usuario que esta
    # executando este script agora (mesmo esquema do script do frontend).
    [string]$UsuarioTarefa = "$env:USERDOMAIN\$env:USERNAME"
)

$ErrorActionPreference = "Stop"

# 0. Confirma que esta rodando como Administrador
$principal = New-Object Security.Principal.WindowsPrincipal ([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltinRole]::Administrator)) {
    Write-Error "Rode este script num PowerShell ABERTO COMO ADMINISTRADOR (botao direito no icone do PowerShell > 'Executar como administrador')."
    exit 1
}

# 1. Localiza o npm no PATH
$npmCmd = Get-Command npm.cmd -ErrorAction SilentlyContinue
if (-not $npmCmd) {
    Write-Error "npm.cmd nao encontrado no PATH. Confirme que o Node.js esta instalado e visivel pro sistema (nao so pro seu usuario)."
    exit 1
}
$npmPath = $npmCmd.Source
Write-Host "Usando npm em: $npmPath"
Write-Host "Tarefas vao rodar como: $UsuarioTarefa (logon S4U -- sem senha armazenada)"
Write-Host ""

New-Item -ItemType Directory -Force -Path $PastaLogs | Out-Null

function Instalar-TarefaNpm {
    param($Nome, $ScriptNpm, $PastaTrabalho, $LogFile, $PreComando = $null)

    if (-not (Test-Path $PastaTrabalho)) {
        Write-Warning "Pasta de trabalho '$PastaTrabalho' nao existe -- pulando a tarefa '$Nome'."
        return
    }

    if (Get-ScheduledTask -TaskName $Nome -ErrorAction SilentlyContinue) {
        Write-Host "Tarefa '$Nome' ja existe -- removendo para recriar com a config atual..."
        Stop-ScheduledTask -TaskName $Nome -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $Nome -Confirm:$false
    } else {
        Write-Host "Criando tarefa '$Nome'..."
    }

    $logPath = Join-Path $PastaLogs $LogFile
    $pre = if ($PreComando) { "$PreComando && " } else { "" }
    $cmdArgs = "/c cd /d ""$PastaTrabalho"" && $pre""$npmPath"" run $ScriptNpm >> ""$logPath"" 2>&1"

    $action    = New-ScheduledTaskAction -Execute "cmd.exe" -Argument $cmdArgs -WorkingDirectory $PastaTrabalho
    $trigger   = New-ScheduledTaskTrigger -AtStartup
    # Atraso de 90s: da tempo do Docker Desktop (que tambem deve subir
    # sozinho no login -- ver nota no topo do script) terminar de subir
    # o Postgres antes da API tentar conectar pela primeira vez.
    $trigger.Delay = "PT90S"
    $taskPrincipal = New-ScheduledTaskPrincipal -UserId $UsuarioTarefa -LogonType S4U -RunLevel Highest
    $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -StartWhenAvailable -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) `
        -ExecutionTimeLimit (New-TimeSpan -Seconds 0) -MultipleInstances IgnoreNew

    Register-ScheduledTask -TaskName $Nome -Action $action -Trigger $trigger `
        -Principal $taskPrincipal -Settings $settings `
        -Description "INDAB HUB - $Nome (Agendador de Tarefas -- ver SETUP_SERVIDOR.md)" | Out-Null

    Start-ScheduledTask -TaskName $Nome
    Start-Sleep -Seconds 3
    $estado = (Get-ScheduledTask -TaskName $Nome).State
    Write-Host "  -> $Nome : estado = $estado (deve ser 'Running')"
}

Instalar-TarefaNpm -Nome "INDAB-API-Dev" -ScriptNpm "start:dev" -PastaTrabalho $PastaApiDev -LogFile "api-dev.log"

if ($IncluirHomolog) {
    # HML builda antes de cada start (garante que reflete o ultimo codigo
    # promovido) e roda em modo producao -- nao precisa de watch/hot-reload
    # la, e "node dist/main" e mais leve e estavel que o modo watch.
    Instalar-TarefaNpm -Nome "INDAB-API-Homolog" -ScriptNpm "start:prod" -PastaTrabalho $PastaApiHomolog `
        -LogFile "api-homolog.log" -PreComando ("""" + $npmPath + """ run build")
}

Write-Host ""
Write-Host "Pronto. Confira em 'Agendador de Tarefas' (taskschd.msc, pasta raiz) ou com 'Get-ScheduledTask INDAB-API-*'."
Write-Host "Logs em: $PastaLogs (api-dev.log / api-homolog.log)"
Write-Host ""
Write-Host "LEMBRETE: isso so resolve a API. Confirme tambem que o Docker Desktop esta com" -ForegroundColor Yellow
Write-Host "'Start Docker Desktop when you sign in' ativado (Settings > General) -- sem isso" -ForegroundColor Yellow
Write-Host "a API sobe mas o Postgres so volta quando alguem abrir o Docker Desktop na mao." -ForegroundColor Yellow
Write-Host ""
Write-Host "Se a tarefa ficar 'Ready' e nao 'Running' (ou some rapido), veja o log correspondente" -ForegroundColor Yellow
Write-Host "e confira se '$UsuarioTarefa' tem a permissao 'Log on as a batch job' (secpol.msc >" -ForegroundColor Yellow
Write-Host "Local Policies > User Rights Assignment) -- mesmo requisito do script do frontend." -ForegroundColor Yellow
