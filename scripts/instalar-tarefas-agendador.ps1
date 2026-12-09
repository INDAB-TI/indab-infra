#Requires -RunAsAdministrator
<#
INDAB HUB - Instala/atualiza os servicos como Tarefas Agendadas do Windows
============================================================================
Versao 100% nativa (sem NSSM nem nenhum utilitario extra) usando o
Agendador de Tarefas do Windows (modulo ScheduledTasks do PowerShell, ja
vem instalado). Cria/atualiza tarefas que:

  - Disparam "Ao iniciar o sistema" (mesmo sem ninguem logado).
  - Rodam com a conta do usuario informado (-UsuarioTarefa), via logon
    tipo S4U -- NAO pede/guarda senha, e ainda assim enxerga os pacotes
    Python instalados so para esse usuario (o problema mais comum com
    "Sistema Local").
  - Reiniciam sozinhas se o processo cair (ate 999 vezes, a cada 1 minuto
    -- na pratica, "para sempre" dentro de uma sessao do Windows).
  - Gravam a saida (stdout/stderr) num arquivo de log em D:\INDAB\logs\.

Cria:
  - INDAB-HUB-Dev      -> servidor estatico da plataforma (porta 8080)
  - INDAB-HUB-Homolog  -> idem, pasta de Homologacao (porta 8081) -- so com -IncluirHomolog
  - INDAB-STT          -> servico de transcricao de voz (porta 8500)
  - INDAB-TTS          -> servico de voz sintetica/clonagem de voz (porta 8600)

Ver SETUP_SERVIDOR.md, Secao 11, para o guia completo.

LIMITACAO (em relacao ao NSSM): o Agendador so percebe que o processo
"morreu" quando ele de fato ENCERRA (sai com erro) -- se travar sem
fechar (hang), nao reinicia sozinho. Para a imensa maioria dos casos
(crash, falta de energia, erro do Python) isso nao importa.

COMO RODAR (PowerShell ABERTO COMO ADMINISTRADOR):
  cd D:\INDAB\scripts
  .\instalar-tarefas-agendador.ps1

  # Para tambem subir a tarefa de Homologacao:
  .\instalar-tarefas-agendador.ps1 -IncluirHomolog

Rodar de novo (idempotente) recria a tarefa do zero com a config atual
-- nao duplica.
#>

param(
    [string]$PythonPath    = "",   # vazio = autodetectar via PATH
    [string]$PastaDev      = "D:\INDAB\dev\indab-hub",
    [string]$PastaHomolog  = "D:\INDAB\homolog\indab-hub",
    [string]$PastaSTT      = "D:\INDAB\I.A - Transcricao",
    [string]$PastaTTS      = "D:\INDAB\I.A - TTS",
    [string]$PastaLogs     = "D:\INDAB\logs",
    [switch]$IncluirHomolog,
    [int]$PortaDev     = 8080,
    [int]$PortaHomolog = 8081,
    [int]$PortaSTT     = 8500,
    [int]$PortaTTS     = 8600,
    # Conta que vai "rodar" a tarefa -- padrao: o proprio usuario que esta
    # executando este script agora (o mesmo que provavelmente tem o Python
    # e os pacotes instalados). Troque se quiser rodar com outra conta.
    [string]$UsuarioTarefa = "$env:USERDOMAIN\$env:USERNAME"
)

$ErrorActionPreference = "Stop"

# 0. Confirma que esta rodando como Administrador
$principal = New-Object Security.Principal.WindowsPrincipal ([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltinRole]::Administrator)) {
    Write-Error "Rode este script num PowerShell ABERTO COMO ADMINISTRADOR (botao direito no icone do PowerShell > 'Executar como administrador')."
    exit 1
}

# 1. Autodetecta o Python, se nao informado
if (-not $PythonPath) {
    $cmd = Get-Command python.exe -ErrorAction SilentlyContinue
    if (-not $cmd) {
        Write-Error "python.exe nao encontrado no PATH. Rode de novo passando -PythonPath 'C:\caminho\para\python.exe'."
        exit 1
    }
    $PythonPath = $cmd.Source
}
Write-Host "Usando Python em: $PythonPath"
Write-Host "Tarefas vao rodar como: $UsuarioTarefa (logon S4U -- sem senha armazenada)"
Write-Host ""

New-Item -ItemType Directory -Force -Path $PastaLogs | Out-Null

function Instalar-Tarefa {
    param($Nome, $ArgsPython, $PastaTrabalho, $LogFile)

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
    $cmdArgs = "/c cd /d ""$PastaTrabalho"" && ""$PythonPath"" $ArgsPython >> ""$logPath"" 2>&1"

    $action    = New-ScheduledTaskAction -Execute "cmd.exe" -Argument $cmdArgs -WorkingDirectory $PastaTrabalho
    $trigger   = New-ScheduledTaskTrigger -AtStartup
    $taskPrincipal = New-ScheduledTaskPrincipal -UserId $UsuarioTarefa -LogonType S4U -RunLevel Highest
    $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -StartWhenAvailable -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) `
        -ExecutionTimeLimit (New-TimeSpan -Seconds 0) -MultipleInstances IgnoreNew

    Register-ScheduledTask -TaskName $Nome -Action $action -Trigger $trigger `
        -Principal $taskPrincipal -Settings $settings `
        -Description "INDAB HUB - $Nome (Agendador de Tarefas -- ver SETUP_SERVIDOR.md Secao 11)" | Out-Null

    Start-ScheduledTask -TaskName $Nome
    Start-Sleep -Seconds 2
    $estado = (Get-ScheduledTask -TaskName $Nome).State
    Write-Host "  -> $Nome : estado = $estado (deve ser 'Running')"
}

Instalar-Tarefa -Nome "INDAB-HUB-Dev" -ArgsPython "-m http.server $PortaDev" -PastaTrabalho $PastaDev -LogFile "hub-dev.log"

if ($IncluirHomolog) {
    Instalar-Tarefa -Nome "INDAB-HUB-Homolog" -ArgsPython "-m http.server $PortaHomolog" -PastaTrabalho $PastaHomolog -LogFile "hub-homolog.log"
}

Instalar-Tarefa -Nome "INDAB-STT" -ArgsPython "-m uvicorn app:app --host 0.0.0.0 --port $PortaSTT" -PastaTrabalho $PastaSTT -LogFile "stt.log"

Instalar-Tarefa -Nome "INDAB-TTS" -ArgsPython "-m uvicorn app:app --host 0.0.0.0 --port $PortaTTS" -PastaTrabalho $PastaTTS -LogFile "tts.log"

Write-Host ""
Write-Host "Pronto. Confira em 'Agendador de Tarefas' (taskschd.msc, pasta raiz) ou com 'Get-ScheduledTask INDAB-*'."
Write-Host "Teste: http://localhost:$PortaDev (Hub Dev), http://localhost:$PortaSTT/health (STT) e http://localhost:$PortaTTS/health (TTS)."
Write-Host "Logs em: $PastaLogs"
Write-Host ""
Write-Host "Se a tarefa ficar 'Ready' e nao 'Running' (ou some rapido), veja o log correspondente" -ForegroundColor Yellow
Write-Host "e confira se '$UsuarioTarefa' tem a permissao 'Log on as a batch job' (secpol.msc >" -ForegroundColor Yellow
Write-Host "Local Policies > User Rights Assignment) -- normalmente ja vem liberada, mas em" -ForegroundColor Yellow
Write-Host "algumas edicoes/politicas de servidor precisa ser adicionada manualmente." -ForegroundColor Yellow
