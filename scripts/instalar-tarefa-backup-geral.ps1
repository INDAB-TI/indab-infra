#Requires -RunAsAdministrator
<#
INDAB HUB - Instala/atualiza a Tarefa Agendada do backup GERAL
===========================================================================
Mesmo padrao de instalar-tarefas-backup-postgres.ps1. Registra UMA tarefa,
INDAB-BACKUP-GERAL, que roda backup-geral.ps1 todo dia as 03:30 (depois do
backup do Postgres, 03:00, para nao disputarem disco). StartWhenAvailable:
se o PC estiver desligado nesse horario, roda assim que ligar.

Pre-requisitos (os mesmos do backup do Postgres com OneDrive):
  - 7-Zip instalado.
  - Variavel de ambiente de MAQUINA INDAB_BACKUP_CRYPT_KEY ja configurada
    (a mesma que o backup do Postgres usa).
  - Pasta do OneDrive ja sincronizando. Passe a MESMA pasta do backup do
    Postgres; este backup grava na subpasta "geral". Para descobrir a pasta:
      (Get-ScheduledTask INDAB-BACKUP-POSTGRES-DEV).Actions.Arguments

COMO RODAR (PowerShell COMO ADMINISTRADOR):
  cd D:\INDAB\scripts
  .\backup-geral.ps1 -Simular      # confira o que entra ANTES de instalar
  .\instalar-tarefa-backup-geral.ps1 -PastaOneDrive "C:\...\INDAB - Backups - DB"

Idempotente: rodar de novo recria a tarefa. Teste na hora:
  Start-ScheduledTask -TaskName "INDAB-BACKUP-GERAL"
  Get-Content D:\INDAB\logs\backup-geral.log -Tail 20
#>

param(
    [string]$PastaScripts  = "D:\INDAB\scripts",
    [string]$PastaLogs     = "D:\INDAB\logs",
    [string]$HoraExecucao  = "03:30",
    [string]$UsuarioTarefa = "$env:USERDOMAIN\$env:USERNAME",
    [string]$PastaOneDrive = ""
)

$ErrorActionPreference = "Stop"

$principal = New-Object Security.Principal.WindowsPrincipal ([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltinRole]::Administrator)) {
    Write-Error "Rode este script num PowerShell ABERTO COMO ADMINISTRADOR."
    exit 1
}

$scriptBackup = Join-Path $PastaScripts "backup-geral.ps1"
if (-not (Test-Path $scriptBackup)) {
    Write-Error "Nao encontrei '$scriptBackup'."
    exit 1
}

# Falhar aqui e melhor do que a tarefa falhar sozinha de madrugada.
if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable("INDAB_BACKUP_CRYPT_KEY", "Machine"))) {
    Write-Error "Variavel de ambiente de maquina 'INDAB_BACKUP_CRYPT_KEY' nao esta definida (ver cabecalho de backup-postgres.ps1). O backup geral e sempre cifrado."
    exit 1
}
if (-not (Test-Path "C:\Program Files\7-Zip\7z.exe")) {
    Write-Error "7-Zip nao encontrado em 'C:\Program Files\7-Zip\7z.exe'. Instale (7-zip.org)."
    exit 1
}
if ($PastaOneDrive -ne "" -and -not (Test-Path $PastaOneDrive)) {
    Write-Error "Pasta do OneDrive '$PastaOneDrive' nao existe neste computador."
    exit 1
}
if ($PastaOneDrive -eq "") {
    Write-Host "AVISO: sem -PastaOneDrive o backup geral fica so LOCAL (cifrado)." -ForegroundColor Yellow
}

New-Item -ItemType Directory -Force -Path $PastaLogs | Out-Null
$nome = "INDAB-BACKUP-GERAL"
if (Get-ScheduledTask -TaskName $nome -ErrorAction SilentlyContinue) {
    Write-Host "Tarefa '$nome' ja existe -- removendo para recriar..."
    Unregister-ScheduledTask -TaskName $nome -Confirm:$false
}

$argumentos = "-NoProfile -ExecutionPolicy Bypass -File `"$scriptBackup`""
if ($PastaOneDrive -ne "") { $argumentos += " -PastaOneDrive `"$PastaOneDrive`"" }

$action   = New-ScheduledTaskAction -Execute "powershell.exe" -Argument $argumentos -WorkingDirectory $PastaScripts
$trigger  = New-ScheduledTaskTrigger -Daily -At $HoraExecucao
$taskPrincipal = New-ScheduledTaskPrincipal -UserId $UsuarioTarefa -LogonType S4U -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Hours 1) -MultipleInstances IgnoreNew

Register-ScheduledTask -TaskName $nome -Action $action -Trigger $trigger `
    -Principal $taskPrincipal -Settings $settings `
    -Description "INDAB HUB - Backup geral cifrado (codigo IA/scripts, anexos, configs) + copia no OneDrive" | Out-Null
Write-Host "Tarefa '$nome' criada ($UsuarioTarefa, S4U, $HoraExecucao). Rodando uma vez para validar..."

Start-ScheduledTask -TaskName $nome
$tentativas = 0
while ((Get-ScheduledTask -TaskName $nome).State -eq "Running" -and $tentativas -lt 30) {
    Start-Sleep -Seconds 2
    $tentativas++
}
if ((Get-ScheduledTask -TaskName $nome).State -eq "Running") {
    Write-Host "Ainda rodando apos ~1 minuto -- confira o log daqui a pouco."
} else {
    $info = Get-ScheduledTaskInfo -TaskName $nome
    Write-Host "Ultimo resultado: $($info.LastTaskResult) (0 = sucesso; se diferente, confira o log)"
}
Write-Host "Log: $PastaLogs\backup-geral.log | Local: D:\INDAB\backups\geral | OneDrive: <pasta>\geral"
