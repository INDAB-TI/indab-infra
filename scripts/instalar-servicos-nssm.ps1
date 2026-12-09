#Requires -RunAsAdministrator
<#
INDAB HUB - Instala/atualiza os servicos como Servicos do Windows via NSSM
============================================================================
Cria (ou atualiza) Servicos do Windows que sobem sozinhos no boot da
maquina -- mesmo sem ninguem logado -- e reiniciam automaticamente se o
processo cair:

  - INDAB-HUB-Dev      -> servidor estatico da plataforma (python -m http.server, porta 8080)
  - INDAB-HUB-Homolog  -> idem, pasta de Homologacao (porta 8081) -- so criado com -IncluirHomolog
  - INDAB-STT          -> servico de transcricao de voz (uvicorn/faster-whisper, porta 8500)
  - INDAB-TTS          -> servico de voz sintetica/clonagem de voz (uvicorn/coqui-tts, porta 8600)

Ver SETUP_SERVIDOR.md, Secao 11, para o guia completo (pre-requisitos,
troubleshooting, como conferir se subiu certo).

PRE-REQUISITO: baixar o NSSM em https://nssm.cc/download, extrair o
nssm.exe da pasta win64\ para C:\ProgramData\nssm\nssm.exe (ou apontar
-NssmPath para onde voce extraiu).

COMO RODAR (PowerShell ABERTO COMO ADMINISTRADOR):
  cd D:\INDAB\scripts
  .\instalar-servicos-nssm.ps1

  # Para tambem subir o servico de Homologacao:
  .\instalar-servicos-nssm.ps1 -IncluirHomolog

Rodar de novo (idempotente) so ATUALIZA a configuracao dos servicos
existentes -- nao duplica nem quebra nada.
#>

param(
    [string]$NssmPath     = "C:\ProgramData\nssm\nssm.exe",
    [string]$PythonPath   = "",   # vazio = autodetectar via PATH
    [string]$PastaDev     = "D:\INDAB\dev\indab-hub",
    [string]$PastaHomolog = "D:\INDAB\homolog\indab-hub",
    [string]$PastaSTT     = "D:\INDAB\I.A - Transcricao",
    [string]$PastaTTS     = "D:\INDAB\I.A - TTS",
    [string]$PastaLogs    = "D:\INDAB\logs",
    [switch]$IncluirHomolog,
    [int]$PortaDev     = 8080,
    [int]$PortaHomolog = 8081,
    [int]$PortaSTT     = 8500,
    [int]$PortaTTS     = 8600
)

$ErrorActionPreference = "Stop"

# 0. Confirma que esta rodando como Administrador (Servicos do Windows exigem)
$principal = New-Object Security.Principal.WindowsPrincipal ([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltinRole]::Administrator)) {
    Write-Error "Rode este script num PowerShell ABERTO COMO ADMINISTRADOR (botao direito no icone do PowerShell > 'Executar como administrador')."
    exit 1
}

# 1. Confirma o NSSM
if (-not (Test-Path $NssmPath)) {
    Write-Error "NSSM nao encontrado em '$NssmPath'. Baixe em https://nssm.cc/download, extraia o nssm.exe da pasta win64\ para essa pasta (ou rode de novo com -NssmPath apontando pro seu nssm.exe)."
    exit 1
}

# 2. Autodetecta o Python, se nao informado -- precisa ser o MESMO Python que
#    tem faster-whisper/fastapi/uvicorn instalados (o app.py do STT usa essas
#    libs) e que consegue rodar "python -m http.server" (biblioteca padrao,
#    qualquer Python 3 serve para isso).
if (-not $PythonPath) {
    $cmd = Get-Command python.exe -ErrorAction SilentlyContinue
    if (-not $cmd) {
        Write-Error "python.exe nao encontrado no PATH deste terminal. Rode de novo passando -PythonPath 'C:\caminho\para\python.exe' (o mesmo que voce usou para 'pip install faster-whisper fastapi uvicorn ...')."
        exit 1
    }
    $PythonPath = $cmd.Source
}
Write-Host "Usando Python em: $PythonPath"
Write-Host ""
Write-Host "ATENCAO: se esse Python foi instalado so para o seu usuario (padrao do" -ForegroundColor Yellow
Write-Host "winget/instalador oficial sem marcar 'Install for all users'), o Servico" -ForegroundColor Yellow
Write-Host "do Windows (que roda como 'Sistema Local' por padrao) pode nao enxergar" -ForegroundColor Yellow
Write-Host "esse python.exe ou os pacotes instalados. Se o servico INDAB-STT nao" -ForegroundColor Yellow
Write-Host "subir, va em services.msc > INDAB-STT > aba 'Logon' > 'Esta conta' e" -ForegroundColor Yellow
Write-Host "informe o mesmo usuario do Windows que instalou o Python/pip." -ForegroundColor Yellow
Write-Host ""

New-Item -ItemType Directory -Force -Path $PastaLogs | Out-Null

function Instalar-Servico {
    param($Nome, $Args, $PastaTrabalho, $LogFile)

    if (-not (Test-Path $PastaTrabalho)) {
        Write-Warning "Pasta de trabalho '$PastaTrabalho' nao existe -- pulando o servico '$Nome'."
        return
    }

    $servico = Get-Service -Name $Nome -ErrorAction SilentlyContinue
    if ($servico) {
        Write-Host "Servico '$Nome' ja existe -- parando para atualizar..."
        & $NssmPath stop $Nome | Out-Null
        Start-Sleep -Seconds 2
    } else {
        Write-Host "Criando servico '$Nome'..."
        & $NssmPath install $Nome $PythonPath $Args | Out-Null
    }

    & $NssmPath set $Nome AppDirectory $PastaTrabalho | Out-Null
    & $NssmPath set $Nome AppParameters $Args | Out-Null
    & $NssmPath set $Nome Start SERVICE_AUTO_START | Out-Null
    & $NssmPath set $Nome AppStdout (Join-Path $PastaLogs $LogFile) | Out-Null
    & $NssmPath set $Nome AppStderr (Join-Path $PastaLogs $LogFile) | Out-Null
    & $NssmPath set $Nome AppRotateFiles 1 | Out-Null
    & $NssmPath set $Nome AppRotateOnline 1 | Out-Null
    & $NssmPath set $Nome AppRotateBytes 10485760 | Out-Null
    & $NssmPath set $Nome AppExit Default Restart | Out-Null
    & $NssmPath set $Nome AppRestartDelay 5000 | Out-Null
    & $NssmPath set $Nome Description "INDAB HUB - $Nome (gerenciado por NSSM -- ver SETUP_SERVIDOR.md Secao 11)" | Out-Null

    & $NssmPath start $Nome | Out-Null
    Start-Sleep -Seconds 2
    $status = & $NssmPath status $Nome
    Write-Host "  -> $Nome : $status"
}

# 3. Servidor estatico -- Dev (sempre criado)
Instalar-Servico -Nome "INDAB-HUB-Dev" -Args "-m http.server $PortaDev" -PastaTrabalho $PastaDev -LogFile "hub-dev.log"

# 4. Servidor estatico -- Homologacao (so com -IncluirHomolog)
if ($IncluirHomolog) {
    Instalar-Servico -Nome "INDAB-HUB-Homolog" -Args "-m http.server $PortaHomolog" -PastaTrabalho $PastaHomolog -LogFile "hub-homolog.log"
}

# 5. Servico de transcricao (STT)
Instalar-Servico -Nome "INDAB-STT" -Args "-m uvicorn app:app --host 0.0.0.0 --port $PortaSTT" -PastaTrabalho $PastaSTT -LogFile "stt.log"

# 6. Servico de voz sintetica (TTS)
Instalar-Servico -Nome "INDAB-TTS" -Args "-m uvicorn app:app --host 0.0.0.0 --port $PortaTTS" -PastaTrabalho $PastaTTS -LogFile "tts.log"

Write-Host ""
Write-Host "Pronto. Confira com 'Get-Service INDAB-*' se todos aparecem como 'Running'."
Write-Host "Teste: http://localhost:$PortaDev (Hub Dev), http://localhost:$PortaSTT/health (STT -> deve responder {\"modelo\":\"large-v3\"}) e http://localhost:$PortaTTS/health (TTS)."
Write-Host "Logs em: $PastaLogs"
