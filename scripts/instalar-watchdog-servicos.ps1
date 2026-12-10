#Requires -RunAsAdministrator
<#
INDAB HUB - Instala o inicializador automatico + watchdog dos servicos
===========================================================================
Cria/atualiza DUAS tarefas agendadas (mesmo padrao dos outros instaladores:
conta do usuario, logon S4U sem senha armazenada, nivel mais alto):

  INDAB-OLLAMA    Sobe o Ollama ("ollama serve") ao iniciar o sistema, mesmo sem
                  ninguem logado, com CUDA_VISIBLE_DEVICES e variaveis OLLAMA_*
                  gravadas na propria tarefa (nao dependem do perfil do usuario).
                  Ate hoje o Ollama so subia com login. Reinicia sozinho se cair.
  INDAB-WATCHDOG  Roda servicos-watchdog.ps1 ~2 min apos o boot e a cada 5 min:
                  testa Ollama, STT, TTS, HUB e APIs e religa o que parou ou
                  travou. Detalhes, pausa e limites: cabecalho do watchdog.

As tarefas INDAB-STT, INDAB-TTS, INDAB-HUB-* e INDAB-API-* continuam as mesmas
(instalar-tarefas-agendador.ps1 / instalar-tarefas-backend.ps1); o watchdog
apenas as vigia. Quem nao tem tarefa criada (ex.: Homolog) e ignorado.

LIMITE CONHECIDO: Docker Desktop precisa de sessao de usuario aberta para
subir. Sem login apos um reboot, o Postgres (e portanto a API) nao volta --
o watchdog so AVISA isso no log. Solucao fora deste script: login automatico
do Windows na vulcanus (netplwiz) + "Start Docker Desktop when you sign in".

COMO RODAR (PowerShell COMO ADMINISTRADOR):
  cd D:\INDAB\scripts
  .\instalar-watchdog-servicos.ps1

Idempotente (recria as tarefas). Desinstalar:
  Unregister-ScheduledTask INDAB-WATCHDOG -Confirm:$false
  Unregister-ScheduledTask INDAB-OLLAMA   -Confirm:$false
Teste do estado a qualquer hora:
  D:\INDAB\scripts\servicos-watchdog.ps1 -Status
#>

param(
    [string]$PastaScripts  = "D:\INDAB\scripts",
    [string]$PastaLogs     = "D:\INDAB\logs",
    [string]$UsuarioTarefa = "$env:USERDOMAIN\$env:USERNAME",
    [string]$OllamaPath    = "",
    [int]$IntervaloMin     = 5,
    [switch]$SemOllama
)

$ErrorActionPreference = "Stop"

$principal = New-Object Security.Principal.WindowsPrincipal ([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltinRole]::Administrator)) {
    Write-Error "Rode este script num PowerShell ABERTO COMO ADMINISTRADOR."
    exit 1
}

$scriptWatchdog = Join-Path $PastaScripts "servicos-watchdog.ps1"
if (-not (Test-Path $scriptWatchdog)) {
    Write-Error "Nao encontrei '$scriptWatchdog'."
    exit 1
}
New-Item -ItemType Directory -Force -Path $PastaLogs | Out-Null

# Variaveis OLLAMA_* e CUDA_VISIBLE_DEVICES (escopo Maquina, depois Usuario
# sobrescreve) -- serao gravadas dentro da tarefa do Ollama.
$envOllama = @{}
foreach ($escopo in @("Machine", "User")) {
    foreach ($kv in [Environment]::GetEnvironmentVariables($escopo).GetEnumerator()) {
        if ($kv.Key -like "OLLAMA_*") { $envOllama[$kv.Key] = [string]$kv.Value }
    }
}
$cuda = [Environment]::GetEnvironmentVariable("CUDA_VISIBLE_DEVICES", "User")
if (-not $cuda) { $cuda = [Environment]::GetEnvironmentVariable("CUDA_VISIBLE_DEVICES", "Machine") }
if (-not $cuda) { $cuda = "0" }   # padrao do projeto: Ollama na RTX 4000 Ada (GPU 0)
$portaOllama = 11434
if ($envOllama.ContainsKey("OLLAMA_HOST") -and $envOllama["OLLAMA_HOST"] -match ':(\d+)\s*$') {
    $portaOllama = [int]$Matches[1]
}

function Novas-Configuracoes {
    return New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -StartWhenAvailable -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) `
        -ExecutionTimeLimit (New-TimeSpan -Seconds 0) -MultipleInstances IgnoreNew
}

function Recriar-Tarefa($nome) {
    if (Get-ScheduledTask -TaskName $nome -ErrorAction SilentlyContinue) {
        Write-Host "Tarefa '$nome' ja existe -- removendo para recriar..."
        Stop-ScheduledTask -TaskName $nome -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $nome -Confirm:$false
    }
}

# ---------------------------------------------------------------- OLLAMA ----
if (-not $SemOllama) {
    if (-not $OllamaPath) {
        $cmd = Get-Command ollama.exe -ErrorAction SilentlyContinue
        if ($cmd) { $OllamaPath = $cmd.Source }
        elseif (Test-Path "$env:LOCALAPPDATA\Programs\Ollama\ollama.exe") {
            $OllamaPath = "$env:LOCALAPPDATA\Programs\Ollama\ollama.exe"
        }
    }
    if (-not $OllamaPath -or -not (Test-Path $OllamaPath)) {
        Write-Error "ollama.exe nao encontrado. Rode de novo com -OllamaPath 'C:\...\ollama.exe' (ou -SemOllama)."
        exit 1
    }
    Write-Host "Ollama: $OllamaPath (CUDA_VISIBLE_DEVICES=$cuda, porta $portaOllama)"

    # Ja tem um Ollama respondendo (aberto por login)? Entao NAO sobe outro agora.
    $ollamaVivo = $false
    try {
        Invoke-WebRequest -Uri "http://localhost:$portaOllama/api/tags" -UseBasicParsing -TimeoutSec 5 | Out-Null
        $ollamaVivo = $true
    } catch {}

    Recriar-Tarefa "INDAB-OLLAMA"
    $logOllama = Join-Path $PastaLogs "ollama.log"
    $cmdArgs = "/c set ""CUDA_VISIBLE_DEVICES=$cuda"""
    foreach ($k in $envOllama.Keys) { $cmdArgs += " && set ""$k=$($envOllama[$k])""" }
    $cmdArgs += " && ""$OllamaPath"" serve >> ""$logOllama"" 2>&1"

    $action  = New-ScheduledTaskAction -Execute "cmd.exe" -Argument $cmdArgs -WorkingDirectory $PastaLogs
    $trigger = New-ScheduledTaskTrigger -AtStartup
    $tp      = New-ScheduledTaskPrincipal -UserId $UsuarioTarefa -LogonType S4U -RunLevel Highest
    Register-ScheduledTask -TaskName "INDAB-OLLAMA" -Action $action -Trigger $trigger `
        -Principal $tp -Settings (Novas-Configuracoes) `
        -Description "INDAB HUB - Ollama (GPU $cuda) iniciado no boot, independente de login" | Out-Null
    Write-Host "Tarefa 'INDAB-OLLAMA' criada."

    if ($ollamaVivo) {
        Write-Host "  Ollama ja esta respondendo (aberto por login) -- nao subi outro. A tarefa assume no proximo boot," -ForegroundColor Yellow
        Write-Host "  ou quando o watchdog precisar religar o Ollama." -ForegroundColor Yellow
    } else {
        Start-ScheduledTask -TaskName "INDAB-OLLAMA"
        Write-Host "  Ollama iniciado pela tarefa."
    }
}

# -------------------------------------------------------------- WATCHDOG ----
Recriar-Tarefa "INDAB-WATCHDOG"
$argsWd = "-NoProfile -ExecutionPolicy Bypass -File ""$scriptWatchdog"" -PastaLogs ""$PastaLogs"" -PortaOllama $portaOllama"
$action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument $argsWd -WorkingDirectory $PastaScripts

$trigBoot = New-ScheduledTaskTrigger -AtStartup
$trigBoot.Delay = "PT2M"      # da tempo de Docker/rede/GPU subirem antes da 1a checagem
$trigRep = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes $IntervaloMin)

$tp = New-ScheduledTaskPrincipal -UserId $UsuarioTarefa -LogonType S4U -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -MultipleInstances IgnoreNew

Register-ScheduledTask -TaskName "INDAB-WATCHDOG" -Action $action -Trigger @($trigBoot, $trigRep) `
    -Principal $tp -Settings $settings `
    -Description "INDAB HUB - Vigia e religa Ollama/STT/TTS/HUB/APIs (boot + a cada $IntervaloMin min)" | Out-Null
Write-Host "Tarefa 'INDAB-WATCHDOG' criada (boot +2 min e a cada $IntervaloMin min, $UsuarioTarefa, S4U)."

Start-ScheduledTask -TaskName "INDAB-WATCHDOG"
Start-Sleep -Seconds 15
$info = Get-ScheduledTaskInfo -TaskName "INDAB-WATCHDOG"
Write-Host "Watchdog: ultimo resultado $($info.LastTaskResult) (0 = ok; 267009 = ainda rodando)."
Write-Host ""
Write-Host "Estado atual dos servicos:"
& $scriptWatchdog -Status -PastaLogs $PastaLogs -PortaOllama $portaOllama
Write-Host ""
Write-Host "Log: $PastaLogs\watchdog.log | Pausar um servico: New-Item $PastaLogs\pausa\TTS.pausa -Force"
