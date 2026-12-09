<#
INDAB HUB - Backup do Postgres (Dev e Homologacao) + copia cifrada no OneDrive
===========================================================================
Executa um pg_dump do ambiente indicado e grava em disco com duas camadas
de retencao locais, conforme a politica fechada em MODELO_DADOS_FUNDACAO.md
(projeto Claude INDAB HUB), Secao 6:

  - Camada 1 (diario, LOCAL): rotacao por CONTAGEM -- mantem sempre os 14
    dumps mais recentes em "<PastaDestino>\<ambiente>\diario\".
  - Camada 2 (mensal, LOCAL): no dia 1 de cada mes, copia o dump do dia
    tambem para "<PastaDestino>\<ambiente>\mensal\slot-N\",
    N = ((mes-1) % 6) + 1 -- 6 pontos de retorno "inicio de mes".

Ate 08/12/2026 esta politica so existia documentada e so cobria
Homologacao -- Dev ficava sem nenhum backup (decisao revista: o Dev
passou a guardar dado real, nao so dado de teste descartavel).

CAMADA 3 (mensal/diario, NUVEM -- OneDrive), opcional via -PastaOneDrive:
---------------------------------------------------------------------------
O backup local sozinho nao protege contra desastre na propria maquina
(incendio, roubo, falha de disco, ransomware). Quando -PastaOneDrive e
informado, o script:
  1. Cifra o dump do dia com 7-Zip (AES-256, cabecalho e nomes tambem
     cifrados via -mhe=on) usando uma senha lida de uma VARIAVEL DE
     AMBIENTE da propria maquina (nunca gravada neste script, nunca
     passada em texto puro por parametro).
  2. Copia o .7z resultante para dentro da pasta sincronizada pelo
     OneDrive, espelhando a MESMA estrutura diario/mensal do backup
     local (mesma retencao: 14 diarios + 6 slots mensais).
O dump .bak local NUNCA sai da rede da INDAB sem estar cifrado -- se a
senha nao estiver configurada, o script FALHA alto (nunca copia em
texto puro para a pasta do OneDrive).

Pre-requisitos da Camada 3 (ver "Planejamento - Backup em Nuvem
(OneDrive).md" no projeto Claude INDAB HUB):
  - 7-Zip instalado (instalador oficial, 7-zip.org) -- por padrao este
    script espera "C:\Program Files\7-Zip\7z.exe" (ajustavel via
    -Caminho7zip).
  - Uma variavel de ambiente DE MAQUINA (nao de usuario -- a Tarefa
    Agendada roda sem sessao interativa) com a senha de cifra, definida
    ANTES de rodar este script. Para gerar uma senha forte e configurar
    de uma vez (gera so alfanumerico, evita qualquer problema de
    aspas/escape na hora de repassar pro 7-Zip):

      $senha = -join ((48..57)+(65..90)+(97..122) | Get-Random -Count 32 | % {[char]$_})
      setx INDAB_BACKUP_CRYPT_KEY $senha /M
      Write-Host "ANOTE em lugar seguro (cofre de senhas da equipe) -- nao aparece de novo: $senha"

    (rodar como Administrador; a senha some da tela depois -- guardar no
    cofre de senhas da equipe antes de fechar o terminal). Depois de
    rodar o setx, abrir um PowerShell NOVO (como Administrador) para a
    variavel valer nessa sessao -- Tarefas Agendadas criadas depois
    disso ja pegam o valor automaticamente, sem precisar reiniciar a
    maquina.
  - A pasta do OneDrive dedicada ja criada e sincronizada (ex.:
    "C:\Users\<usuario>\OneDrive\INDAB-Backups-DB") -- passada via
    -PastaOneDrive.

NAO precisa de usuario/senha do Postgres passados aqui: o pg_dump roda
DENTRO do proprio container via "docker exec", usando as variaveis de
ambiente (POSTGRES_USER/POSTGRES_DB) que o container ja tem desde que
subiu (vindas do docker-compose.yml de cada ambiente) -- a senha do
Postgres nunca passa pelo host nem fica gravada neste script.

COMO RODAR (manual, pra testar):
  cd D:\INDAB\scripts
  .\backup-postgres.ps1 -Ambiente dev
  .\backup-postgres.ps1 -Ambiente dev -PastaOneDrive "C:\Users\SeuUsuario\OneDrive\INDAB-Backups-DB"

Rodar sem -Ambiente mostra erro pedindo pra escolher -- nunca faz os
dois de uma vez, pra cada Tarefa Agendada poder falhar/logar de forma
independente. Sem -PastaOneDrive, o script faz so a Camada 1+2 (local),
exatamente como antes -- a Camada 3 e aditiva e opcional.
#>

param(
    [Parameter(Mandatory=$true)]
    [ValidateSet("dev", "hml")]
    [string]$Ambiente,

    [string]$PastaDestino = "D:\INDAB\backups\db",
    [string]$PastaLogs    = "D:\INDAB\logs",
    [int]$RetencaoDiaria  = 14,
    [int]$SlotsMensais    = 6,

    # Camada 3 (nuvem) -- opcional. Deixar em branco pula essa camada
    # inteira (so backup local, igual ao comportamento original).
    [string]$PastaOneDrive = "",
    [string]$Caminho7zip   = "C:\Program Files\7-Zip\7z.exe",
    [string]$EnvVarSenha   = "INDAB_BACKUP_CRYPT_KEY"
)

$ErrorActionPreference = "Stop"

$containerPorAmbiente = @{ dev = "indab-postgres-dev"; hml = "indab-postgres-hml" }
$container = $containerPorAmbiente[$Ambiente]

New-Item -ItemType Directory -Force -Path $PastaLogs | Out-Null
$logFile = Join-Path $PastaLogs "backup-postgres-$Ambiente.log"

function Log($msg) {
    $linha = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') [$Ambiente] $msg"
    Write-Host $linha
    Add-Content -Path $logFile -Value $linha
}

try {
    Log "Iniciando backup do ambiente '$Ambiente' (container '$container')..."

    # Confirma que o container esta de pe antes de tentar o dump -- falhar
    # cedo e com mensagem clara, em vez de um erro confuso do docker exec.
    $rodando = docker inspect -f '{{.State.Running}}' $container 2>$null
    if ($rodando -ne "true") {
        throw "Container '$container' nao esta rodando (docker inspect retornou '$rodando'). Backup nao realizado."
    }

    $data = Get-Date -Format "yyyy-MM-dd"
    $nomeArquivo = "dump_${Ambiente}_${data}.bak"
    $tmpNoContainer = "/tmp/$nomeArquivo"

    # pg_dump -Fc: formato customizado/comprimido -- permite restaurar
    # tabela por tabela com pg_restore em vez de tudo ou nada.
    # $POSTGRES_USER/$POSTGRES_DB vem do AMBIENTE DO PROPRIO CONTAINER
    # (ja setados pelo docker-compose.yml) -- nunca passam por aqui.
    # Sem aspas duplas em volta das variaveis de proposito: a forma como o
    # PowerShell (sobretudo 5.1) repassa aspas incorporadas para um
    # executavel nativo e inconsistente -- nomes de usuario/banco do
    # Postgres aqui nunca tem espaco, entao expansao sem aspas e segura e
    # evita esse problema por completo.
    Log "Rodando pg_dump dentro do container..."
    $bashCmd = 'pg_dump -U $POSTGRES_USER -d $POSTGRES_DB -Fc -f ' + $tmpNoContainer
    docker exec $container bash -c $bashCmd
    if ($LASTEXITCODE -ne 0) { throw "pg_dump falhou dentro do container (exit code $LASTEXITCODE)." }

    # Camada 1 -- diario (local)
    $pastaDiaria = Join-Path $PastaDestino "$Ambiente\diario"
    New-Item -ItemType Directory -Force -Path $pastaDiaria | Out-Null
    $destinoDiario = Join-Path $pastaDiaria $nomeArquivo

    Log "Copiando dump do container para '$destinoDiario'..."
    docker cp "${container}:${tmpNoContainer}" $destinoDiario
    if ($LASTEXITCODE -ne 0) { throw "docker cp falhou (exit code $LASTEXITCODE)." }
    docker exec $container rm -f $tmpNoContainer | Out-Null

    $tamanhoMB = [math]::Round((Get-Item $destinoDiario).Length / 1MB, 1)
    Log "Dump diario gravado localmente ($tamanhoMB MB)."

    # Rotacao por contagem (local): mantem so os $RetencaoDiaria mais recentes.
    $existentes = Get-ChildItem -Path $pastaDiaria -Filter "dump_${Ambiente}_*.bak" | Sort-Object LastWriteTime -Descending
    if ($existentes.Count -gt $RetencaoDiaria) {
        $antigos = $existentes | Select-Object -Skip $RetencaoDiaria
        foreach ($f in $antigos) {
            Remove-Item $f.FullName -Force
            Log "Removido dump diario antigo (rotacao de $RetencaoDiaria): $($f.Name)"
        }
    }

    # Camada 2 -- mensal local (so no dia 1, slot rotativo de 6)
    if ((Get-Date).Day -eq 1) {
        $slot = (((Get-Date).Month - 1) % $SlotsMensais) + 1
        $pastaMensal = Join-Path $PastaDestino "$Ambiente\mensal\slot-$slot"
        New-Item -ItemType Directory -Force -Path $pastaMensal | Out-Null
        $destinoMensal = Join-Path $pastaMensal $nomeArquivo

        # Limpa o conteudo antigo do slot antes de copiar (slot roda a
        # cada 6 meses -- o dump de 6 meses atras nao deve sobrar junto).
        Get-ChildItem -Path $pastaMensal -Filter "dump_${Ambiente}_*.bak" -ErrorAction SilentlyContinue | Remove-Item -Force
        Copy-Item $destinoDiario $destinoMensal -Force
        Log "Snapshot mensal local gravado em slot-$slot (dia 1 do mes)."
    }

    # Camada 3 -- copia cifrada no OneDrive (opcional)
    if ($PastaOneDrive -ne "") {
        Log "Pasta OneDrive informada -- iniciando Camada 3 (copia cifrada)..."

        if (-not (Test-Path $Caminho7zip)) {
            throw "7-Zip nao encontrado em '$Caminho7zip'. Instale o 7-Zip (7-zip.org) ou ajuste -Caminho7zip. A copia para o OneDrive NUNCA e feita sem cifra."
        }

        $senha = [Environment]::GetEnvironmentVariable($EnvVarSenha, "Machine")
        if ([string]::IsNullOrWhiteSpace($senha)) {
            throw "Variavel de ambiente de maquina '$EnvVarSenha' nao esta definida (ou esta vazia). A copia para o OneDrive NUNCA e feita sem cifra -- configure a senha antes (ver cabecalho deste script) ou rode sem -PastaOneDrive."
        }

        if (-not (Test-Path $PastaOneDrive)) {
            throw "Pasta do OneDrive '$PastaOneDrive' nao existe neste computador. Confirme que a pasta foi criada e esta sincronizando antes de rodar com -PastaOneDrive."
        }

        $nomeCifrado = "dump_${Ambiente}_${data}.bak.7z"

        # Diario (nuvem)
        $pastaDiariaCloud = Join-Path $PastaOneDrive "$Ambiente\diario"
        New-Item -ItemType Directory -Force -Path $pastaDiariaCloud | Out-Null
        $destinoDiarioCloud = Join-Path $pastaDiariaCloud $nomeCifrado

        # -mhe=on cifra tambem o cabecalho (nomes de arquivo ficam
        # ilegiveis sem a senha, nao so o conteudo). -mx=5 = compressao
        # "normal", equilibrio entre tempo de CPU e tamanho pro upload.
        Log "Cifrando dump com 7-Zip (AES-256) para o OneDrive..."
        & $Caminho7zip a "-p$senha" -mhe=on -mx=5 $destinoDiarioCloud $destinoDiario | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "7-Zip falhou ao cifrar o dump (exit code $LASTEXITCODE)." }

        $tamanhoCloudMB = [math]::Round((Get-Item $destinoDiarioCloud).Length / 1MB, 1)
        Log "Copia cifrada gravada em '$destinoDiarioCloud' ($tamanhoCloudMB MB)."

        # Mesma rotacao por contagem aplicada aos arquivos cifrados no OneDrive.
        $existentesCloud = Get-ChildItem -Path $pastaDiariaCloud -Filter "dump_${Ambiente}_*.bak.7z" | Sort-Object LastWriteTime -Descending
        if ($existentesCloud.Count -gt $RetencaoDiaria) {
            $antigosCloud = $existentesCloud | Select-Object -Skip $RetencaoDiaria
            foreach ($f in $antigosCloud) {
                Remove-Item $f.FullName -Force
                Log "Removida copia cifrada antiga no OneDrive (rotacao de $RetencaoDiaria): $($f.Name)"
            }
        }

        # Mensal (nuvem) -- mesmo esquema de slot-N do local.
        if ((Get-Date).Day -eq 1) {
            $slot = (((Get-Date).Month - 1) % $SlotsMensais) + 1
            $pastaMensalCloud = Join-Path $PastaOneDrive "$Ambiente\mensal\slot-$slot"
            New-Item -ItemType Directory -Force -Path $pastaMensalCloud | Out-Null
            $destinoMensalCloud = Join-Path $pastaMensalCloud $nomeCifrado

            Get-ChildItem -Path $pastaMensalCloud -Filter "dump_${Ambiente}_*.bak.7z" -ErrorAction SilentlyContinue | Remove-Item -Force
            Copy-Item $destinoDiarioCloud $destinoMensalCloud -Force
            Log "Snapshot mensal cifrado gravado no OneDrive em slot-$slot (dia 1 do mes)."
        }
    }

    Log "Backup concluido com sucesso."
    exit 0
} catch {
    Log "ERRO: $($_.Exception.Message)"
    exit 1
}
