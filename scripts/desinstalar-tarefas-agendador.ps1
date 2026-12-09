#Requires -RunAsAdministrator
<#
INDAB HUB - Remove as Tarefas Agendadas criadas por instalar-tarefas-agendador.ps1
====================================================================================
Para/remove as tarefas INDAB-HUB-Dev, INDAB-HUB-Homolog (se existir),
INDAB-STT e INDAB-TTS. Nao apaga nenhum arquivo do projeto nem os logs
em D:\INDAB\logs -- so as tarefas em si.

COMO RODAR (PowerShell ABERTO COMO ADMINISTRADOR):
  cd D:\INDAB\scripts
  .\desinstalar-tarefas-agendador.ps1
#>

$ErrorActionPreference = "Continue"

$principal = New-Object Security.Principal.WindowsPrincipal ([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltinRole]::Administrator)) {
    Write-Error "Rode este script num PowerShell ABERTO COMO ADMINISTRADOR."
    exit 1
}

$tarefas = @("INDAB-HUB-Dev", "INDAB-HUB-Homolog", "INDAB-STT", "INDAB-TTS")
foreach ($nome in $tarefas) {
    if (Get-ScheduledTask -TaskName $nome -ErrorAction SilentlyContinue) {
        Write-Host "Parando e removendo '$nome'..."
        Stop-ScheduledTask -TaskName $nome -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $nome -Confirm:$false
        Write-Host "  -> removida."
    } else {
        Write-Host "'$nome' nao existe -- nada a fazer."
    }
}

Write-Host ""
Write-Host "Concluido."
