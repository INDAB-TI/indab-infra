# INDAB Infra (vulcanus)

Servicos de IA e scripts de operacao da maquina **vulcanus**. O codigo da
plataforma fica em outros repositorios: frontend (`indab-hub`) e backend
(`indab-hub-backend`).

## Conteudo

| Pasta | O que e |
|---|---|
| `I.A - Transcricao/` | Servico STT (Whisper), `app.py`. Fixado na GPU 1 por codigo. |
| `I.A - TTS/` | Servico de voz sintetica (XTTS-v2), `app.py`. Fixado na GPU 1 por codigo. |
| `scripts/` | Instaladores de Tarefas Agendadas e scripts de backup (Postgres e geral). |

## Fora do repositorio (de proposito)

- `I.A - TTS/vozes/` — amostras de voz (dado pessoal; so com consentimento explicito).
- `.env` e senhas — nunca versionados; entram no **backup geral cifrado** (`scripts/backup-geral.ps1`).
- Modelos de IA, Stable Diffusion, `pgdata`, logs, `dev/` e `homolog/` (tem repos proprios).

## Variaveis de ambiente usadas

| Variavel | Escopo | Uso |
|---|---|---|
| `CUDA_VISIBLE_DEVICES=0` | usuario | Ollama na GPU 0 (RTX 4000 Ada). STT/TTS sobrescrevem para `1` no proprio codigo. |
| `INDAB_FFMPEG_DLL_DIR` | usuario/maquina | Pasta `Library\bin` do Miniconda com `ffmpeg<8` (TTS). |
| `INDAB_TTS_TEMPERATURE`, `_REPETITION_PENALTY`, `_LENGTH_PENALTY`, `_TOP_K`, `_TOP_P`, `_SPEED`, `_MAX_CHARS_POR_FRASE` | usuario/maquina | Ajuste fino da voz (defaults no `app.py`). |
| `INDAB_BACKUP_CRYPT_KEY` | maquina | Senha 7-Zip dos backups cifrados. **Guardar no cofre da equipe.** |

## Backups

- `scripts/backup-postgres.ps1` — dump diario do Postgres (Dev e HML) + copia cifrada no OneDrive.
- `scripts/backup-geral.ps1` — codigo dos servicos, anexos (`backend\*\storage`), `.env`/compose, variaveis de ambiente e Tarefas Agendadas, num unico `.7z` cifrado, local e no OneDrive (subpasta `geral`).
- Instalacao das tarefas: `instalar-tarefas-backup-postgres.ps1` e `instalar-tarefa-backup-geral.ps1` (PowerShell como Administrador).

## Inicializacao automatica e watchdog

- `scripts/instalar-watchdog-servicos.ps1` cria duas tarefas: `INDAB-OLLAMA` (Ollama no boot, sem depender de login, com `CUDA_VISIBLE_DEVICES`/`OLLAMA_*` gravados na tarefa) e `INDAB-WATCHDOG` (boot +2 min e a cada 5 min).
- `scripts/servicos-watchdog.ps1` testa Ollama, STT, TTS e HUB (so os que tem tarefa; Postgres e APIs do Docker so geram aviso) e religa o que parou ou travou. Limite de 5 reinicios/hora por servico; log em `logs\watchdog.log`.
- Estado a qualquer hora: `scripts\servicos-watchdog.ps1 -Status`.
- **Antes de parar um servico de proposito** (teste, manutencao), pause-o: `New-Item D:\INDAB\logs\pausa\TTS.pausa -Force` (e `Remove-Item` depois). `TODOS.pausa` pausa tudo; pausa esquecida expira em 12 h.
- Limite: Docker Desktop precisa de sessao de usuario; sem login apos reboot o Postgres nao volta (o watchdog so avisa).

## Fluxo

Mensagens de commit em portugues, `git add` por nome de arquivo (nunca `-A`/`.`). Depois de editar um `app.py`, reiniciar o servico (`Stop-ScheduledTask` + `Start-ScheduledTask INDAB-STT` / `INDAB-TTS`; sem pausa, o watchdog tambem religa em ate 5 min).
