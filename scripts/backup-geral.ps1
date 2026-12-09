<#
INDAB HUB - Backup GERAL (alem do Postgres) + copia cifrada no OneDrive
===========================================================================
Complementa backup-postgres.ps1. Aquele script cobre o BANCO; este cobre o
que NAO esta no banco nem no GitHub e se perderia junto com o disco da
vulcanus:

  1. CODIGO dos servicos de IA e scripts (STT, TTS, scripts\) -- tambem
     versionados em git, mas o git so protege se o push foi feito.
  2. ARQUIVOS ENVIADOS (anexos do INDAB Connect etc.): pasta
     backend\<ambiente>\storage (FilesModule). Sem este backup, o banco
     restaurado teria os registros dos anexos mas nao os arquivos.
  3. CONFIGURACOES E SEGREDOS: .env e docker-compose.yml do backend e dos
     frontends, variaveis de ambiente INDAB_* / CUDA_VISIBLE_DEVICES /
     OLLAMA_HOST (exportadas para um .txt) e as Tarefas Agendadas INDAB-*
     (exportadas em XML). Sem isso, reconstruir a vulcanus do zero vira
     adivinhacao.

NAO entram (de proposito): amostras de voz (I.A - TTS\vozes -- consentimento;
regravaveis), modelos de IA e Stable Diffusion (grandes e rebaixaveis),
pgdata (o pg_dump do outro script ja cobre), node_modules, venv, logs.

CIFRAGEM: tudo vai para UM arquivo 7-Zip AES-256 (-mhe=on) e esse arquivo e
cifrado MESMO no disco local, porque contem .env. Usa a MESMA variavel de
maquina do backup do Postgres (INDAB_BACKUP_CRYPT_KEY). Essa variavel e
EXCLUIDA da exportacao de variaveis -- a chave nunca viaja dentro do backup
que ela protege. GUARDE A SENHA NO COFRE DE SENHAS DA EQUIPE: sem ela, o
backup nao abre.

RETENCAO (igual ao backup do Postgres): 14 diarios + 6 slots mensais
(dia 1), localmente e no OneDrive (opcional via -PastaOneDrive, que recebe
a subpasta "geral").

COMO RODAR (teste manual):
  cd D:\INDAB\scripts
  .\backup-geral.ps1 -Simular        # so lista o que entraria, nao cria nada
  .\backup-geral.ps1                 # so local (cifrado)
  .\backup-geral.ps1 -PastaOneDrive "C:\Users\...\OneDrive - ...\INDAB - Backups - DB"

Para restaurar: 7z x geral_AAAA-MM-DD.7z -pSENHA (ou clique direito > 7-Zip).
#>

param(
    [string]$Raiz          = "D:\INDAB",
    [string]$PastaDestino  = "D:\INDAB\backups\geral",
    [string]$PastaLogs     = "D:\INDAB\logs",
    [int]$RetencaoDiaria   = 14,
    [int]$SlotsMensais     = 6,
    [string]$PastaOneDrive = "",
    [string]$Caminho7zip   = "C:\Program Files\7-Zip\7z.exe",
    [string]$EnvVarSenha   = "INDAB_BACKUP_CRYPT_KEY",
    [switch]$Simular
)

$ErrorActionPreference = "Stop"

New-Item -ItemType Directory -Force -Path $PastaLogs | Out-Null
$logFile = Join-Path $PastaLogs "backup-geral.log"
function Log($msg) {
    $linha = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') [geral] $msg"
    Write-Host $linha
    Add-Content -Path $logFile -Value $linha
}

# Itens do backup, relativos a $Raiz. Pasta = entra inteira (com as exclusoes
# abaixo). Item que nao existir e apenas avisado (ex.: hml\storage so existe
# depois que o FilesModule for promovido para HML).
$itens = @(
    "I.A - Transcricao",
    "I.A - TTS",
    "scripts",
    "backend\dev\storage",
    "backend\hml\storage",
    "backend\dev\.env",
    "backend\dev\api\.env",
    "backend\dev\docker-compose.yml",
    "backend\hml\.env",
    "backend\hml\api\.env",
    "backend\hml\docker-compose.yml",
    "dev\docker-compose.yml",
    "homolog\docker-compose.yml"
)
# Exclusoes (por nome de pasta, em qualquer nivel). "vozes" = amostras de voz
# (fora de proposito, ver cabecalho). Nao excluimos por extensao (*.wav etc.)
# para nunca deixar de fora um anexo de usuario dentro de storage.
$exclusoes = @("vozes", "venv", ".venv", "__pycache__", "node_modules")

try {
    Log "Iniciando backup geral$(if ($Simular) { ' (SIMULACAO -- nada sera criado)' })..."

    $gerado = Join-Path $Raiz "backups\geral\_gerado"
    if (Test-Path $gerado) { Remove-Item $gerado -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $gerado | Out-Null

    # --- Gera os arquivos de configuracao exportados ---------------------
    # Variaveis de ambiente (Machine e User; o Ollama usa CUDA_VISIBLE_DEVICES
    # de USUARIO). A chave de cifra e excluida de proposito.
    $linhasEnv = @()
    foreach ($escopo in @("Machine", "User")) {
        $vars = [Environment]::GetEnvironmentVariables($escopo)
        foreach ($k in ($vars.Keys | Sort-Object)) {
            if ($k -eq $EnvVarSenha) { continue }
            if ($k -like "INDAB_*" -or $k -eq "CUDA_VISIBLE_DEVICES" -or $k -eq "OLLAMA_HOST") {
                $linhasEnv += "[$escopo] $k=$($vars[$k])"
            }
        }
    }
    Set-Content -Path (Join-Path $gerado "variaveis-ambiente.txt") -Value $linhasEnv -Encoding UTF8

    # Tarefas Agendadas INDAB-* (XML reimportavel com Register-ScheduledTask -Xml)
    $tarefas = @(Get-ScheduledTask -TaskName "INDAB-*" -ErrorAction SilentlyContinue)
    foreach ($t in $tarefas) {
        Export-ScheduledTask -TaskName $t.TaskName | Set-Content -Path (Join-Path $gerado "tarefa-$($t.TaskName).xml") -Encoding UTF8
    }
    Log "Exportadas $($linhasEnv.Count) variaveis de ambiente e $($tarefas.Count) tarefas agendadas."

    # --- Monta a lista do que entra --------------------------------------
    $lista = @()
    foreach ($item in $itens) {
        $abs = Join-Path $Raiz $item
        if (Test-Path $abs) {
            $lista += $item
            if ((Get-Item $abs).PSIsContainer) {
                $mb = [math]::Round(((Get-ChildItem $abs -Recurse -File -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum) / 1MB, 2)
                Log "  + $item (pasta, ~$mb MB antes das exclusoes)"
            } else {
                Log "  + $item"
            }
        } else {
            Log "  - $item (nao existe -- ignorado)"
        }
    }
    $lista += "backups\geral\_gerado"
    if ($lista.Count -le 1) { throw "Nenhum item encontrado em '$Raiz'. Confira o parametro -Raiz." }

    if ($Simular) {
        Log "SIMULACAO concluida. Nenhum arquivo de backup foi criado."
        Remove-Item $gerado -Recurse -Force
        exit 0
    }

    # --- Pre-requisitos de cifra (falha alto, nunca grava sem cifra) -----
    if (-not (Test-Path $Caminho7zip)) {
        throw "7-Zip nao encontrado em '$Caminho7zip'. Instale (7-zip.org) ou ajuste -Caminho7zip. O backup geral NUNCA e gravado sem cifra (contem .env)."
    }
    $senha = [Environment]::GetEnvironmentVariable($EnvVarSenha, "Machine")
    if ([string]::IsNullOrWhiteSpace($senha)) {
        throw "Variavel de ambiente de maquina '$EnvVarSenha' nao esta definida. Configure a senha (ver cabecalho de backup-postgres.ps1) antes de rodar."
    }
    if ($PastaOneDrive -ne "" -and -not (Test-Path $PastaOneDrive)) {
        throw "Pasta do OneDrive '$PastaOneDrive' nao existe neste computador."
    }

    # --- Cria o arquivo cifrado local ------------------------------------
    $data = Get-Date -Format "yyyy-MM-dd"
    $nomeArquivo = "geral_$data.7z"
    $pastaDiaria = Join-Path $PastaDestino "diario"
    New-Item -ItemType Directory -Force -Path $pastaDiaria | Out-Null
    $destino = Join-Path $pastaDiaria $nomeArquivo
    if (Test-Path $destino) { Remove-Item $destino -Force }   # rodar 2x no mesmo dia recria

    $arqLista = Join-Path $gerado "..\_lista.txt"
    Set-Content -Path $arqLista -Value $lista -Encoding ASCII
    $args7z = @("a", "-p$senha", "-mhe=on", "-mx=5", $destino, "@$arqLista")
    foreach ($e in $exclusoes) { $args7z += "-xr!$e" }

    Log "Cifrando com 7-Zip (AES-256)..."
    Push-Location $Raiz
    try { & $Caminho7zip @args7z | Out-Null; $codigo = $LASTEXITCODE } finally { Pop-Location }
    # 7-Zip: 0 = ok, 1 = aviso (ex.: arquivo em uso, ignorado) -- tratamos 1 como aviso, >=2 como erro.
    if ($codigo -ge 2) { throw "7-Zip falhou ao criar o backup (exit code $codigo)." }
    if ($codigo -eq 1) { Log "AVISO: 7-Zip terminou com aviso (algum arquivo em uso foi pulado) -- confira o conteudo." }

    # Teste de integridade: um backup que nao abre nao e backup.
    & $Caminho7zip t "-p$senha" $destino | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Teste de integridade do 7-Zip FALHOU para '$destino' (exit code $LASTEXITCODE)." }
    $mb = [math]::Round((Get-Item $destino).Length / 1MB, 1)
    Log "Backup geral gravado e verificado: $destino ($mb MB)."

    Remove-Item $gerado -Recurse -Force
    Remove-Item $arqLista -Force -ErrorAction SilentlyContinue

    # --- Retencao local --------------------------------------------------
    $antigos = Get-ChildItem $pastaDiaria -Filter "geral_*.7z" | Sort-Object LastWriteTime -Descending | Select-Object -Skip $RetencaoDiaria
    foreach ($f in $antigos) { Remove-Item $f.FullName -Force; Log "Removido backup diario antigo (rotacao de $RetencaoDiaria): $($f.Name)" }

    if ((Get-Date).Day -eq 1) {
        $slot = (((Get-Date).Month - 1) % $SlotsMensais) + 1
        $pastaMensal = Join-Path $PastaDestino "mensal\slot-$slot"
        New-Item -ItemType Directory -Force -Path $pastaMensal | Out-Null
        Get-ChildItem $pastaMensal -Filter "geral_*.7z" -ErrorAction SilentlyContinue | Remove-Item -Force
        Copy-Item $destino (Join-Path $pastaMensal $nomeArquivo) -Force
        Log "Snapshot mensal local gravado em slot-$slot."
    }

    # --- Copia para o OneDrive (o arquivo JA esta cifrado) ---------------
    if ($PastaOneDrive -ne "") {
        $pastaDiariaCloud = Join-Path $PastaOneDrive "geral\diario"
        New-Item -ItemType Directory -Force -Path $pastaDiariaCloud | Out-Null
        Copy-Item $destino (Join-Path $pastaDiariaCloud $nomeArquivo) -Force
        Log "Copia gravada no OneDrive: $pastaDiariaCloud\$nomeArquivo"

        $antigosCloud = Get-ChildItem $pastaDiariaCloud -Filter "geral_*.7z" | Sort-Object LastWriteTime -Descending | Select-Object -Skip $RetencaoDiaria
        foreach ($f in $antigosCloud) { Remove-Item $f.FullName -Force; Log "Removida copia antiga no OneDrive: $($f.Name)" }

        if ((Get-Date).Day -eq 1) {
            $slot = (((Get-Date).Month - 1) % $SlotsMensais) + 1
            $pastaMensalCloud = Join-Path $PastaOneDrive "geral\mensal\slot-$slot"
            New-Item -ItemType Directory -Force -Path $pastaMensalCloud | Out-Null
            Get-ChildItem $pastaMensalCloud -Filter "geral_*.7z" -ErrorAction SilentlyContinue | Remove-Item -Force
            Copy-Item $destino (Join-Path $pastaMensalCloud $nomeArquivo) -Force
            Log "Snapshot mensal gravado no OneDrive em slot-$slot."
        }
    }

    Log "Backup geral concluido com sucesso."
    exit 0
} catch {
    Log "ERRO: $($_.Exception.Message)"
    exit 1
}
