#Requires -RunAsAdministrator
<#
INDAB HUB - Remove os Servicos do Windows criados por instalar-servicos-nssm.ps1
==================================================================================
Para/remove os servicos INDAB-HUB-Dev, INDAB-HUB-Homolog (se existir),
INDAB-STT e INDAB-TTS. Use se precisar desfazer a automacao ou
reinstalar do zero. Nao apaga nenhum arquivo do projeto nem os logs em
D:\INDAB\logs -- so os Servicos do Windows em si.

COMO RODAR (PowerShell ABERTO COMO ADMINISTRADOR):
  cd D:\INDAB\scripts
  .\desinstalar-servicos-nssm.ps1
#>

param(
    [string]$NssmPath = "C:\ProgramData\nssm\nssm.exe"
)

$ErrorActionPreference = "Continue"

$principal = New-Object Security.Principal.WindowsPrincipal ([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltinRole]::Administrator)) {
    Write-Error "Rode este script num PowerShell ABERTO COMO ADMINISTRADOR."
    exit 1
}

if (-not (Test-Path $NssmPath)) {
    Write-Error "NSSM nao encontrado em '$NssmPath'. Passe -NssmPath apontando pro seu nssm.exe."
    exit 1
}

$servicos = @("INDAB-HUB-Dev", "INDAB-HUB-Homolog", "INDAB-STT", "INDAB-TTS")
foreach ($nome in $servicos) {
    $s = Get-Service -Name $nome -ErrorAction SilentlyContinue
    if ($s) {
        Write-Host "Parando e removendo '$nome'..."
        & $NssmPath stop $nome | Out-Null
        & $NssmPath remove $nome confirm | Out-Null
        Write-Host "  -> removido."
    } else {
        Write-Host "'$nome' nao existe -- nada a fazer."
    }
}

Write-Host ""
Write-Host "Concluido."
