r"""
INDAB HUB — Serviço de Síntese de Voz (TTS com clonagem de voz)
=================================================================
Espelha o mesmo padrão do serviço de Transcrição de Voz (STT) em
"D:\INDAB\I.A - Transcricao\app.py" (faster-whisper): um servidor HTTP
próprio, local ao vulcanus, separado do Ollama, chamado direto pelo
navegador do usuário (INDAB HUB é 100% frontend).

Contrato de API esperado pelo INDAB HUB (ver js/modules/tts-voz.js):

  GET  /health
       -> {"modelo": "xtts_v2", "vozes": ["<nome1>", "<nome2>", ...]}

  POST /falar   (JSON: {"texto": "...", "voz": "<nome da voz>", "idioma": "pt"})
       -> audio/wav (arquivo de áudio pronto para tocar)

  POST /vozes            (multipart/form-data: nome, arquivo)
       -> {"ok": true, "voz": "<nome>"}
       Cadastra uma nova voz de referência (ex.: a voz de uma pessoa
       específica) a partir de uma amostra de áudio curta (10-30s,
       áudio limpo, sem ruído de fundo/eco). O arquivo fica salvo em
       vozes/<nome>.wav, reaproveitado em toda chamada futura a /falar
       com esse mesmo "voz".

  GET  /vozes
       -> {"vozes": ["<nome1>", "<nome2>", ...]}
       Lista as vozes já cadastradas (para popular um <select> na tela
       de Administração do HUB).

PRÉ-REQUISITOS:
  pip install coqui-tts fastapi uvicorn python-multipart
  (o pacote "TTS" original da Coqui parou de ser atualizado e não
  instala em Python 3.12+; "coqui-tts" é o fork ativo da comunidade,
  mesma API — import continua sendo "from TTS.api import TTS". Se o
  Python da máquina for 3.9-3.11, "pip install TTS" também funciona.
  Traz o modelo XTTS-v2 — multilíngue, com clonagem de voz a partir de
  poucos segundos de áudio de referência; primeira execução baixa o
  modelo, ~2GB, uma vez só, de um repositório público — depois disso
  roda 100% offline, ver seção PRIVACIDADE abaixo.)
  GPU NVIDIA com CUDA ajuda bastante na velocidade, mas não é
  obrigatória — sem ela, roda em CPU (mais lento, ainda funcional).

COMO RODAR:
  uvicorn app:app --host 0.0.0.0 --port 8600

Depois, configurar em Administração > IA & Relatórios > 🔊 Voz Sintética
(TTS): endpoint = http://localhost:8600 (ou o IP do vulcanus, se o HUB
for acessado de outra máquina na rede).

PRIVACIDADE — TUDO LOCAL (pedido explícito do usuário, mesmo princípio
já aplicado ao Ollama e ao serviço de STT):
  - "pip install" baixa só o CÓDIGO da biblioteca do PyPI — nenhum dado
    seu é enviado nesse passo.
  - A primeira execução baixa os PESOS do modelo XTTS-v2 (~2GB) de um
    repositório público (Hugging Face) — de novo, é baixar um arquivo
    público, não enviar nada seu.
  - A partir daí, toda síntese de voz (texto -> áudio, incluindo a
    amostra de voz clonada) roda localmente na GPU/CPU desta máquina.
    Nem o texto pedido, nem a amostra de voz, nem o áudio gerado saem
    da rede da INDAB durante o uso normal.
  - COQUI_TOS_AGREED=1 abaixo desliga o prompt interativo de aceite de
    licença do modelo (senão o serviço travaria esperando um "y" no
    terminal na primeira chamada) — é só uma tela de aceite de licença,
    não telemetria, mas documentado aqui por transparência.
  - Para conferir com os próprios olhos que nada sai da máquina depois
    do modelo baixado: com o serviço já rodando e o modelo já baixado
    uma vez, bloqueie a saída de internet deste processo (Firewall do
    Windows -> Regra de saída bloqueando python.exe/uvicorn.exe) e
    chame POST /falar normalmente — se funcionar com a internet
    bloqueada, é prova de que a síntese não depende de nenhuma chamada
    externa. Alternativa mais simples, sem mexer no firewall: rodar
    `netstat -ano | findstr :ESTABLISHED` num terminal separado durante
    uma chamada a /falar e conferir que nenhuma conexão nova aparece
    associada ao PID do uvicorn.

IMPORTANTE — LICENÇA DO MODELO (verificar antes de uso comercial): o
XTTS-v2 é distribuído sob a Coqui Public Model License (CPML), que
permite uso não-comercial livremente mas trata uso comercial (caso de
uma empresa como a INDAB) como algo a verificar/licenciar à parte —
vale uma checagem jurídica rápida antes de considerar este serviço
"aprovado para produção", independente da parte técnica já estar 100%
local.

COMO CADASTRAR UMA VOZ (ex.: a voz do usuário):
  1. Grave 15-30 segundos de áudio limpo (sem música/ruído de fundo,
     fala natural, sem gritar nem sussurrar) em qualquer formato comum
     (wav, mp3, m4a) — pode ser pelo celular mesmo.
  2. Envie o arquivo para POST /vozes (campo "arquivo") com um "nome"
     (ex.: "adilson"). Isso pode ser feito por uma tela de
     Administração no HUB (a implementar) ou, por enquanto, com um
     comando curl/Postman direto neste serviço.
  3. A partir daí, qualquer chamada a /falar com "voz": "adilson" lê o
     texto pedido com essa voz clonada.

IMPORTANTE — CONSENTIMENTO: cada voz cadastrada aqui deve ser de uma
pessoa que autorizou explicitamente o uso da própria voz para essa
finalidade (mesmo padrão de cuidado dos Guardrails de IA do HUB,
Seção 9.1 do Manual de Suporte — humano no controle, uso íntegro e
consentido, nunca usado para se passar por alguém sem autorização).
"""

import os
import re
import tempfile

# ── GPU dedicada: STT e TTS ficam na RTX 2000 (indice 1), nunca na RTX 4000
#    (indice 0, reservada para o Ollama) -- ver "Planejamento - GPUs e
#    Modelos de IA (RTX 4000 Ada).md" no projeto Claude INDAB HUB. Precisa
#    ser setado ANTES de importar TTS/torch (abaixo), que e quando a GPU
#    visivel e decidida. setdefault() para nao atropelar se alguem setar
#    essa variavel na mao pra testar em outra GPU.
os.environ["CUDA_VISIBLE_DEVICES"] = "1"  # forcado, nao setdefault -- garante GPU 1 mesmo se o usuario tiver uma CUDA_VISIBLE_DEVICES diferente herdada do ambiente (ex.: setada globalmente para o Ollama)

# ── Fix para o torchcodec no Windows (DLL do FFmpeg) ──────────────────────
# Desde o Python 3.8, o Windows parou de procurar DLLs dependentes na
# variavel de ambiente PATH por seguranca -- so colocar o FFmpeg no PATH do
# sistema NAO resolve (mesmo com os nomes de DLL certos). A forma correta e
# registrar a pasta explicitamente via os.add_dll_directory(), ANTES de
# importar qualquer coisa que carregue o torchcodec (TTS/torch/torchaudio,
# logo abaixo) -- o coqui-tts usa torchaudio internamente, que usa
# torchcodec pra decodificar audio, e o torchcodec so sabe decodificar se
# achar as DLLs do FFmpeg (avcodec-*.dll, avformat-*.dll, avutil-*.dll).
# Suporta FFmpeg 4 a 7 no Windows (8+ ainda nao suportado la).
#
# Caminho padrao abaixo = instalacao do FFmpeg via conda-forge, modo
# "Just Me" (ver claude/arquivo/Setup - Voz Sintetica (TTS) - vulcanus.md,
# projeto Claude INDAB HUB, para o passo a passo de instalacao). Se a pasta
# real for outra, ajuste via variavel de ambiente INDAB_FFMPEG_DLL_DIR
# (nao precisa editar este arquivo de novo).
_FFMPEG_DLL_DIR = os.environ.get(
    "INDAB_FFMPEG_DLL_DIR",
    os.path.expandvars(r"%USERPROFILE%\miniconda3\Library\bin"),
)
if os.name == "nt":
    if os.path.isdir(_FFMPEG_DLL_DIR):
        os.add_dll_directory(_FFMPEG_DLL_DIR)
        print(f"[tts] DLLs do FFmpeg registradas a partir de: {_FFMPEG_DLL_DIR}")
    else:
        print(
            f"[aviso] Pasta de DLLs do FFmpeg nao encontrada em '{_FFMPEG_DLL_DIR}' -- "
            "a sintese de voz provavelmente vai falhar com erro do torchcodec. "
            "Instale o FFmpeg via conda-forge (ver docstring deste arquivo / "
            "Setup - Voz Sintetica (TTS) - vulcanus.md) ou aponte a variavel de "
            "ambiente INDAB_FFMPEG_DLL_DIR para a pasta certa."
        )

# Aceita a licença do modelo (CPML) de forma não-interativa -- sem isso,
# a lib TTS tenta perguntar "y/n" no terminal na primeira execução, o que
# trava um serviço rodando como processo em segundo plano (uvicorn não
# tem terminal interativo para responder). Isso é só a tela de aceite de
# licença do modelo, não telemetria de uso (ver docstring, seção
# PRIVACIDADE) -- mas antes de aceitar, leia a licença uma vez (link
# impresso pela própria lib na primeira execução manual) e confirme que
# o uso pretendido está dentro dela.
os.environ.setdefault("COQUI_TOS_AGREED", "1")

from fastapi import FastAPI, UploadFile, Form, HTTPException
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse
from TTS.api import TTS

app = FastAPI(title="INDAB HUB — Síntese de Voz (TTS)")

# CORS liberado — mesmo padrão já usado pelo Ollama e pelo serviço de STT
# (o INDAB HUB é 100% frontend, chamado direto do navegador do usuário).
app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_methods=["*"],
    allow_headers=["*"],
)

MODELO_PADRAO = os.environ.get("TTS_MODELO", "tts_models/multilingual/multi-dataset/xtts_v2")
PASTA_VOZES = os.path.join(os.path.dirname(os.path.abspath(__file__)), "vozes")
os.makedirs(PASTA_VOZES, exist_ok=True)

# ── Parametros de naturalidade da sintese (XTTS-v2) ────────────────────────
# Ajustaveis por variavel de ambiente, sem precisar editar nem reiniciar o
# codigo-fonte a cada teste -- so reiniciar o servico (uvicorn) depois de
# mudar. Valores abaixo = o DEFAULT da propria biblioteca nesta versao
# instalada (coqui-tts 0.27.5, confirmado via
# "inspect.signature(Xtts.inference)" em 08/12/2026) -- ponto de partida
# documentado, NAO valores testados/escolhidos por nos como "os certos".
# A biblioteca nao publica um guia de "como soar menos robotico" -- o
# caminho e testar no ouvido. Pontos de partida razoaveis pra experimentar
# (baseado na propria descricao de cada parametro na doc da lib):
#   INDAB_TTS_REPETITION_PENALTY mais baixo (ex.: 4.0-6.0, default e 10.0)
#     -- repetition_penalty muito alto tende a deixar a entonacao mais
#     "achatada" (forca o modelo a nunca repetir padroes de prosodia).
#   INDAB_TTS_TEMPERATURE um pouco mais alto (ex.: 0.8-0.85, default 0.75)
#     -- mais variacao natural, risco de leve instabilidade se for longe
#     demais.
#   INDAB_TTS_SPEED (ex.: 1.05-1.1, default 1.0) -- fala um pouco mais
#     rapida pode reduzir a sensacao de "pausado"; a propria lib avisa que
#     valores longe de 1.0 podem gerar artefatos.
# Mude UM parametro de cada vez e reouça, pra saber o que realmente ajudou.
_TTS_TEMPERATURE = float(os.environ.get("INDAB_TTS_TEMPERATURE", "0.75"))
_TTS_REPETITION_PENALTY = float(os.environ.get("INDAB_TTS_REPETITION_PENALTY", "10.0"))
_TTS_LENGTH_PENALTY = float(os.environ.get("INDAB_TTS_LENGTH_PENALTY", "1.0"))
_TTS_TOP_K = int(os.environ.get("INDAB_TTS_TOP_K", "50"))
_TTS_TOP_P = float(os.environ.get("INDAB_TTS_TOP_P", "0.85"))
_TTS_SPEED = float(os.environ.get("INDAB_TTS_SPEED", "1.0"))

# ── Corte de seguranca contra "alucinacao" do XTTS em frases longas ────────
# O XTTS-v2 quebra o texto em frases (split_sentences=True, ate o ponto
# final) antes de sintetizar cada uma -- mas um UNICO trecho continuo sem
# ponto final (so virgulas), passando de uns 200-250 caracteres, faz o
# modelo historicamente "fugir" do texto no meio da frase (repete trechos,
# gera ruido/fala sem relacao com o texto). Observado na pratica em
# 08/12/2026 com uma frase composta longa gerada pelo resumo de IA.
# split_sentences da biblioteca NAO protege disso (so corta em . ! ?, nunca
# em virgula) -- por isso esse corte adicional acontece ANTES de chegar no
# modelo, forcando um ponto final em virgulas/espacos de frases longas.
# Mitiga, nao elimina 100% (uma frase longa SEM nenhuma virgula nem espaco
# curto continuaria intacta, caso raro) -- mas cobre o caso real observado.
_TTS_MAX_CHARS_POR_FRASE = int(os.environ.get("INDAB_TTS_MAX_CHARS_POR_FRASE", "200"))

def _dividir_frases_longas(texto, max_chars=None):
    max_chars = max_chars or _TTS_MAX_CHARS_POR_FRASE
    frases_finais = []
    for trecho in re.split(r"(?<=[.!?])\s+", texto.strip()):
        trecho = trecho.strip()
        if not trecho:
            continue
        restante = trecho
        while len(restante) > max_chars:
            corte = restante.rfind(",", 0, max_chars)
            if corte == -1:
                corte = restante.rfind(" ", 0, max_chars)
            if corte == -1:
                break
            frases_finais.append(restante[:corte].strip().rstrip(",") + ".")
            restante = restante[corte + 1:].strip()
        frases_finais.append(restante)
    return " ".join(f for f in frases_finais if f)

# ── Modelo carregado uma vez, reaproveitado entre requisições (mesmo
#    princípio de cache do serviço de STT) — tenta GPU primeiro, cai para
#    CPU automaticamente se não houver GPU/CUDA disponível. ──
_modelo = None
def _get_modelo():
    global _modelo
    if _modelo is None:
        try:
            _modelo = TTS(MODELO_PADRAO, gpu=True)
        except Exception as e:
            print(f"[aviso] Falha ao carregar TTS na GPU ({e}) — usando CPU (mais lento).")
            _modelo = TTS(MODELO_PADRAO, gpu=False)
    return _modelo


def _nome_seguro(nome):
    """Sanitiza o nome da voz para uso como nome de arquivo — evita
    path traversal (../) e caracteres inválidos em nome de arquivo
    Windows, já que 'nome' vem direto de um campo de formulário."""
    nome = (nome or "").strip().lower()
    nome = re.sub(r"[^a-z0-9_-]+", "-", nome).strip("-")
    return nome or "voz"


def _listar_vozes():
    if not os.path.isdir(PASTA_VOZES):
        return []
    return sorted(
        os.path.splitext(f)[0]
        for f in os.listdir(PASTA_VOZES)
        if f.lower().endswith((".wav", ".mp3", ".m4a"))
    )


@app.get("/health")
def health():
    return {"modelo": MODELO_PADRAO, "vozes": _listar_vozes()}


@app.get("/vozes")
def listar_vozes():
    return {"vozes": _listar_vozes()}


@app.post("/vozes")
async def cadastrar_voz(nome: str = Form(...), arquivo: UploadFile = None):
    if not arquivo:
        raise HTTPException(status_code=422, detail="Envie o campo 'arquivo' com a amostra de áudio.")
    nome_seguro = _nome_seguro(nome)
    ext = os.path.splitext(arquivo.filename or "")[1].lower() or ".wav"
    if ext not in (".wav", ".mp3", ".m4a"):
        ext = ".wav"
    caminho = os.path.join(PASTA_VOZES, nome_seguro + ext)
    with open(caminho, "wb") as f:
        f.write(await arquivo.read())
    return {"ok": True, "voz": nome_seguro}


@app.post("/falar")
async def falar(texto: str = Form(None), voz: str = Form(None), idioma: str = Form("pt")):
    if not texto or not texto.strip():
        raise HTTPException(status_code=422, detail="Campo 'texto' vazio.")
    # Limite de segurança — texto muito longo numa única chamada síncrona
    # trava o serviço por minutos e arrisca timeout no navegador; telas que
    # precisarem ler textos maiores devem dividir em trechos no frontend.
    if len(texto) > 4000:
        raise HTTPException(status_code=422, detail="Texto muito longo para uma única chamada (máx. 4000 caracteres). Divida em trechos menores.")

    vozes_disponiveis = _listar_vozes()
    if not vozes_disponiveis:
        raise HTTPException(status_code=422, detail="Nenhuma voz cadastrada ainda — cadastre uma em POST /vozes antes de usar /falar.")
    voz_escolhida = voz if voz in vozes_disponiveis else vozes_disponiveis[0]
    arquivo_ref = next(
        (os.path.join(PASTA_VOZES, f) for f in os.listdir(PASTA_VOZES) if os.path.splitext(f)[0] == voz_escolhida),
        None,
    )
    if not arquivo_ref:
        raise HTTPException(status_code=404, detail=f"Voz '{voz_escolhida}' não encontrada.")

    modelo = _get_modelo()
    texto = _dividir_frases_longas(texto)
    saida = tempfile.NamedTemporaryFile(suffix=".wav", delete=False)
    saida.close()
    try:
        modelo.tts_to_file(
            text=texto,
            speaker_wav=arquivo_ref,
            language=idioma or "pt",
            file_path=saida.name,
            temperature=_TTS_TEMPERATURE,
            repetition_penalty=_TTS_REPETITION_PENALTY,
            length_penalty=_TTS_LENGTH_PENALTY,
            top_k=_TTS_TOP_K,
            top_p=_TTS_TOP_P,
            speed=_TTS_SPEED,
        )
        return FileResponse(saida.name, media_type="audio/wav", filename="fala.wav")
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    # Observação: o arquivo temporário não é removido aqui de propósito —
    # FileResponse faz streaming assíncrono do disco, apagar antes do fim
    # do envio quebraria a resposta. O SO limpa a pasta temp periodicamente,
    # mesmo padrão aceitável já usado (implicitamente) pelo serviço de STT.
