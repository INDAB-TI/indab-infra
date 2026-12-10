<#
INDAB HUB - Watchdog dos servicos (inicializador + vigia)
===========================================================================
Roda a cada poucos minutos (tarefa INDAB-WATCHDOG, ver instalar-watchdog-
servicos.ps1) e tambem ~2 min depois de cada boot. Para cada servico cuja
Tarefa Agendada existe, testa se ele RESPONDE e, se nao responder, sobe de
novo. Cobre o que o "reiniciar em caso de falha" do Agendador nao cobre:

  - servico parado por Stop-ScheduledTask / encerrado na mao (resultado 267014);
  - processo travado (vivo, mas sem responder);
  - tarefa que nao subiu no boot (Docker/rede/GPU ainda nao prontos);
  - Ollama, que nao era servico nem tarefa (so subia com login).

Servicos vigiados (so os que tem tarefa criada):
  OLLAMA  INDAB-OLLAMA       :11434   /api/tags
  STT     INDAB-STT          :8500    /health
  TTS     INDAB-TTS          :8600    /health
  HUB-DEV INDAB-HUB-Dev      :8080    /
  HUB-HML INDAB-HUB-Homolog  :8081    /
Apenas AVISA, nunca mexe (Postgres e APIs rodam em containers Docker com
"restart: unless-stopped"; quem os religa e o Docker, nao este script):
  Postgres 5434 (Dev) / 5433 (HML) e APIs 3001 (Dev) / 3000 (HML).
  Se aparecerem fora do ar, o Docker Desktop provavelmente nao abriu.
Este script NUNCA encerra processo do Docker/WSL (guarda em Reiniciar-Servico).

Regras de seguranca (evitam loop e briga com voce):
  - Servico recem-iniciado tem tempo de "carga" (modelos de IA demoram) e
    nao e reiniciado nesse periodo.
  - Processo vivo que nao responde so e reiniciado na 2a falha seguida.
  - No maximo 5 reinicios por hora por servico; depois desiste e registra
    ERRO no log (algo de fundo esta errado -- ver o log do servico).
  - PAUSA: para mexer num servico sem o watchdog religar, crie o arquivo
      New-Item D:\INDAB\logs\pausa\TTS.pausa -Force       # pausa so o TTS
      New-Item D:\INDAB\logs\pausa\TODOS.pausa -Force     # pausa tudo
    e remova quando terminar (Remove-Item ...). Pausa esquecida expira
    sozinha em 12 h. Nomes: OLLAMA, STT, TTS, HUB-DEV, HUB-HML.

Uso manual (PowerShell como Administrador):
  .\servicos-watchdog.ps1 -Status     # so mostra o estado, nao mexe em nada
  .\servicos-watchdog.ps1 -Simular    # mostra o que faria, sem agir
Log: D:\INDAB\logs\watchdog.log (so eventos: falha, reinicio, recuperacao).
#>

param(
    [string]$PastaLogs = "D:\INDAB\logs",
    [int]$PortaOllama = 11434,
    [int]$MaxReiniciosPorHora = 5,
    [int]$HorasMaxPausa = 12,
    [switch]$Status,
    [switch]$Simular
)

$ErrorActionPreference = "Continue"
$PastaPausa = Join-Path $PastaLogs "pausa"
$LogFile    = Join-Path $PastaLogs "watchdog.log"
$EstadoFile = Join-Path $PastaLogs "watchdog-estado.json"
New-Item -ItemType Directory -Force -Path $PastaLogs, $PastaPausa | Out-Null

# Graca = segundos que um servico recem-iniciado tem para ficar pronto
# (STT/TTS carregam modelo na GPU; API Dev compila em modo watch).
$servicos = @(
    @{ Nome="OLLAMA";  Tarefa="INDAB-OLLAMA";      Porta=$PortaOllama; Url="http://localhost:$PortaOllama/api/tags"; Graca=180 },
    @{ Nome="STT";     Tarefa="INDAB-STT";         Porta=8500; Url="http://localhost:8500/health"; Graca=300 },
    @{ Nome="TTS";     Tarefa="INDAB-TTS";         Porta=8600; Url="http://localhost:8600/health"; Graca=360 },
    @{ Nome="HUB-DEV"; Tarefa="INDAB-HUB-Dev";     Porta=8080; Url="http://localhost:8080/";       Graca=60  },
    @{ Nome="HUB-HML"; Tarefa="INDAB-HUB-Homolog"; Porta=8081; Url="http://localhost:8081/";       Graca=60  }
)
$postgres = @(
    @{ Nome="POSTGRES-DEV"; Porta=5434 },
    @{ Nome="POSTGRES-HML"; Porta=5433 },
    @{ Nome="API-DEV";      Porta=3001 },
    @{ Nome="API-HML";      Porta=3000 }
)

function Log($msg, $nivel = "INFO") {
    $linha = "{0} [{1}] {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $nivel, $msg
    Write-Host $linha
    if ($Simular -or $Status) { return }
    if ((Test-Path $LogFile) -and ((Get-Item $LogFile).Length -gt 2MB)) {
        Move-Item $LogFile "$LogFile.1" -Force
    }
    Add-Content -Path $LogFile -Value $linha -Encoding ASCII
}

# Qualquer resposta HTTP abaixo de 500 prova que o processo esta vivo e
# atendendo (um 404 na raiz da API, por exemplo, e normal).
function Testar-Url($url) {
    try {
        Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 8 | Out-Null
        return $true
    } catch {
        $resp = $_.Exception.Response
        if ($null -ne $resp) { return ([int]$resp.StatusCode -lt 500) }
        return $false
    }
}

function Testar-Porta($porta) {
    try {
        $c = New-Object System.Net.Sockets.TcpClient
        $iar = $c.BeginConnect("127.0.0.1", $porta, $null, $null)
        $ok = $iar.AsyncWaitHandle.WaitOne(3000)
        if ($ok) { $c.EndConnect($iar) }
        $c.Close()
        return $ok
    } catch { return $false }
}

function Tarefa-Existe($nome) {
    return [bool](Get-ScheduledTask -TaskName $nome -ErrorAction SilentlyContinue)
}

function Pids-Porta($porta) {
    return @(Get-NetTCPConnection -LocalPort $porta -State Listen -ErrorAction SilentlyContinue |
             Select-Object -ExpandProperty OwningProcess -Unique)
}

# Pausa valida = arquivo <NOME>.pausa ou TODOS.pausa com menos de $HorasMaxPausa h.
function Em-Pausa($nome) {
    $pausado = $false
    foreach ($arq in @("$nome.pausa", "TODOS.pausa")) {
        $f = Join-Path $PastaPausa $arq
        if (Test-Path $f) {
            $horas = ((Get-Date) - (Get-Item $f).LastWriteTime).TotalHours
            if ($horas -ge $HorasMaxPausa) {
                Log "Pausa '$arq' tem mais de $HorasMaxPausa h -- removida, servicos retomados." "AVISO"
                if (-not $Simular -and -not $Status) { Remove-Item $f -Force -ErrorAction SilentlyContinue }
            } else { $pausado = $true }
        }
    }
    return $pausado
}

# ---- Modo -Status: so mostra, nao age ---------------------------------------
if ($Status) {
    Write-Host ("{0,-13} {1,-9} {2,-9} {3}" -f "SERVICO", "TAREFA", "RESPONDE", "PAUSA")
    foreach ($s in $servicos) {
        if (-not (Tarefa-Existe $s.Tarefa)) { continue }
        $t = (Get-ScheduledTask -TaskName $s.Tarefa).State
        $r = if (Testar-Url $s.Url) { "sim" } else { "NAO" }
        $p = if (Em-Pausa $s.Nome) { "sim" } else { "-" }
        Write-Host ("{0,-13} {1,-9} {2,-9} {3}" -f $s.Nome, $t, $r, $p)
    }
    foreach ($pg in $postgres) {
        $r = if (Testar-Porta $pg.Porta) { "sim" } else { "NAO" }
        Write-Host ("{0,-13} {1,-9} {2,-9} (porta {3}, Docker)" -f $pg.Nome, "-", $r, $pg.Porta)
    }
    exit 0
}

# ---- Estado entre execucoes (falhas seguidas, reinicios da ultima hora) -----
$estado = @{}
if (Test-Path $EstadoFile) {
    try {
        $j = Get-Content $EstadoFile -Raw | ConvertFrom-Json
        foreach ($prop in $j.PSObject.Properties) {
            $estado[$prop.Name] = @{
                falhas    = [int]$prop.Value.falhas
                ok        = [bool]$prop.Value.ok
                reinicios = @($prop.Value.reinicios)
            }
        }
    } catch { $estado = @{} }
}
function Estado-De($nome) {
    if (-not $estado.ContainsKey($nome)) { $estado[$nome] = @{ falhas = 0; ok = $true; reinicios = @() } }
    return $estado[$nome]
}

function Reiniciar-Servico($s) {
    Log "Reiniciando $($s.Nome) (tarefa $($s.Tarefa))." "ACAO"
    if ($Simular) { return }
    Stop-ScheduledTask -TaskName $s.Tarefa -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 3
    # Processo orfao (travado, ou iniciado fora da tarefa) ainda segurando a porta.
    foreach ($procId in (Pids-Porta $s.Porta)) {
        $nomeProc = (Get-Process -Id $procId -ErrorAction SilentlyContinue).ProcessName
        if ($nomeProc -match 'docker|wsl|vmmem|vpnkit') {
            Log "  porta $($s.Porta) esta com '$nomeProc' (Docker/WSL) -- nao encerro." "AVISO"
        } elseif ($procId -gt 4) {
            Log "  encerrando processo $procId que segura a porta $($s.Porta)." "ACAO"
            Stop-Process -Id $procId -Force -ErrorAction SilentlyContinue
        }
    }
    Start-Sleep -Seconds 3
    Start-ScheduledTask -TaskName $s.Tarefa
}

# ---- Verificacao ------------------------------------------------------------
foreach ($s in $servicos) {
    if (-not (Tarefa-Existe $s.Tarefa)) { continue }
    # Tarefa desativada de proposito (o servico pode estar rodando por outro meio): nao mexe.
    if ((Get-ScheduledTask -TaskName $s.Tarefa).State -eq "Disabled") { continue }
    if (Em-Pausa $s.Nome) { continue }
    $st = Estado-De $s.Nome

    if (Testar-Url $s.Url) {
        if (-not $st.ok) { Log "$($s.Nome) voltou a responder." "OK" }
        $st.ok = $true; $st.falhas = 0
        continue
    }

    $tarefaEstado = (Get-ScheduledTask -TaskName $s.Tarefa).State
    $segDesdeInicio = ((Get-Date) - (Get-ScheduledTaskInfo -TaskName $s.Tarefa).LastRunTime).TotalSeconds
    if ($tarefaEstado -eq "Running" -and $segDesdeInicio -lt $s.Graca) {
        Log "$($s.Nome) ainda subindo (iniciado ha $([int]$segDesdeInicio)s, prazo $($s.Graca)s) -- aguardando."
        continue
    }

    $st.falhas = $st.falhas + 1
    $st.ok = $false
    $temProcesso = ($tarefaEstado -eq "Running") -or ((Pids-Porta $s.Porta).Count -gt 0)

    # Processo vivo que nao responde: confirma na 2a vez antes de matar.
    if ($temProcesso -and $st.falhas -lt 2) {
        Log "$($s.Nome) nao responde (falha 1 de 2) -- confirmo na proxima execucao." "AVISO"
        continue
    }

    $limite = (Get-Date).AddHours(-1)
    $st.reinicios = @($st.reinicios | Where-Object { [datetime]$_ -gt $limite })
    if ($st.reinicios.Count -ge $MaxReiniciosPorHora) {
        Log "$($s.Nome): $MaxReiniciosPorHora reinicios na ultima hora sem sucesso -- desisto ate intervencao manual (ver D:\INDAB\logs)." "ERRO"
        continue
    }

    Reiniciar-Servico $s
    $st.reinicios = @($st.reinicios) + (Get-Date).ToString("o")
    $st.falhas = 0
}

# ---- Containers Docker (Postgres e APIs): so avisa -------------------------------------------
foreach ($pg in $postgres) {
    $st = Estado-De $pg.Nome
    if (Testar-Porta $pg.Porta) {
        if (-not $st.ok) { Log "$($pg.Nome) (porta $($pg.Porta)) voltou." "OK" }
        $st.ok = $true
    } elseif ($st.ok) {
        Log "$($pg.Nome) (porta $($pg.Porta)) fora do ar -- Docker Desktop abriu? (Settings > General > Start Docker Desktop when you sign in)." "AVISO"
        $st.ok = $false
    }
}

if (-not $Simular) {
    try { $estado | ConvertTo-Json -Depth 5 | Set-Content -Path $EstadoFile -Encoding ASCII } catch {}
}
