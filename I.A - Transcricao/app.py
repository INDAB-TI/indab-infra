"""
INDAB HUB — Serviço de Transcrição de Voz (STT)
================================================
Implementa exatamente o contrato de API que o INDAB HUB já espera
(ver "Mini-Spec - Transcricao de Atas (Onni.ai).txt", Seção 6):

  GET  /health        -> {"modelo": "..."}
  POST /transcrever    (multipart/form-data: arquivo, papel, modelo, idioma)
                       -> {"segmentos": [{"inicioSeg","fimSeg","falante","texto"}, ...]}

Papel "apresentadorConsultor": o arquivo é estéreo, canal esquerdo =
Apresentador, canal direito = Consultor. Este serviço separa os canais
com ffmpeg antes de transcrever cada um.
Papel "plateia" ou "geral": transcrito como um único falante.

PRÉ-REQUISITOS (ver mini-spec, Seção 6.1):
  pip install faster-whisper fastapi uvicorn python-multipart
  pip install nvidia-cublas-cu12 nvidia-cudnn-cu12
    (bibliotecas CUDA que o motor CTranslate2/faster-whisper precisa para
    rodar na GPU no Windows — sem elas, dá o erro
    "Library cublas64_12.dll is not found or cannot be loaded")
  ffmpeg precisa estar instalado e no PATH do sistema
    (https://www.gyan.dev/ffmpeg/builds/ — baixar o build "essentials",
    extrair, e adicionar a pasta "bin" ao PATH do Windows)

COMO RODAR:
  uvicorn app:app --host 0.0.0.0 --port 8500

Depois, configurar em Administração > IA & Relatórios > 🎙️ Transcrição de
Voz (STT): endpoint = http://localhost:8500 (ou o IP do vulcanus, se o
HUB for acessado de outra máquina na rede), modelo = large-v3 (ou o que
for definido abaixo).
"""

import os
import subprocess
import tempfile
import shutil

# ── GPU dedicada: STT e TTS ficam na RTX 2000 (indice 1), nunca na RTX 4000
#    (indice 0, reservada para o Ollama) -- ver "Planejamento - GPUs e
#    Modelos de IA (RTX 4000 Ada).md" no projeto Claude INDAB HUB. Precisa
#    ser setado ANTES de importar faster_whisper/ctranslate2 (abaixo), que
#    e quando a GPU visivel e decidida. setdefault() para nao atropelar se
#    alguem setar essa variavel na mao pra testar em outra GPU.
os.environ["CUDA_VISIBLE_DEVICES"] = "1"  # forcado, nao setdefault -- garante GPU 1 mesmo se o usuario tiver uma CUDA_VISIBLE_DEVICES diferente herdada do ambiente (ex.: setada globalmente para o Ollama)

# ── Disponibiliza as DLLs de CUDA instaladas via pip (nvidia-cublas-cu12 /
#    nvidia-cudnn-cu12) para o CTranslate2 encontrar — sem isso, no Windows
#    dá "Library cublas64_12.dll is not found or cannot be loaded" mesmo
#    com GPU e driver NVIDIA funcionando normalmente (Ollama não precisa
#    disso porque usa seu próprio runtime CUDA embutido). ──
def _adicionar_dlls_nvidia_ao_path():
    """Localiza as DLLs (Windows: pasta 'bin') ou .so (Linux: pasta 'lib')
    dos pacotes nvidia-cublas-cu12 / nvidia-cudnn-cu12 e adiciona ao PATH.
    Necessário porque a estrutura de pastas desses pacotes difere entre
    Windows (nvidia\cublas\bin\*.dll) e Linux (nvidia/cublas/lib/*.so) —
    ler sempre 'lib' quebra silenciosamente no Windows.
    nvidia.cublas / nvidia.cudnn são "namespace packages" (sem __init__.py),
    então o pacote em si não tem __file__ (vem None) — o caminho real está
    em __path__, que é o que usamos aqui."""
    caminhos = []
    for nome_pacote in ("nvidia.cublas", "nvidia.cudnn"):
        try:
            modulo = __import__(nome_pacote, fromlist=["_"])
        except ImportError:
            continue
        bases = list(getattr(modulo, "__path__", []) or [])
        arquivo = getattr(modulo, "__file__", None)
        if not bases and arquivo:
            bases = [os.path.dirname(arquivo)]
        for base in bases:
            for subpasta in ("bin", "lib"):
                caminho = os.path.join(base, subpasta)
                if os.path.isdir(caminho):
                    caminhos.append(caminho)
    if caminhos:
        os.environ["PATH"] = os.pathsep.join(caminhos) + os.pathsep + os.environ.get("PATH", "")

_adicionar_dlls_nvidia_ao_path()  # segue sem — WhisperModel abaixo cai para CPU se a GPU falhar

from fastapi import FastAPI, UploadFile, Form, HTTPException
from fastapi.middleware.cors import CORSMiddleware
from faster_whisper import WhisperModel

app = FastAPI(title="INDAB HUB — Transcrição de Voz (STT)")

# CORS liberado — o INDAB HUB é 100% frontend, chamado direto do navegador
# do usuário (mesmo padrão já usado pelo Ollama).
app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_methods=["*"],
    allow_headers=["*"],
)

# ── Modelo carregado uma vez, reaproveitado entre requisições ──
# "large-v3" tem a melhor qualidade; se a VRAM ficar apertada rodando
# junto com o Ollama, trocar para "medium" ou "small" aqui.
MODELO_PADRAO = os.environ.get("STT_MODELO", "large-v3")
_modelo_cache = {}   # nome -> WhisperModel
_usando_cpu = {}     # nome -> bool (True depois de já ter caído para CPU)


def _get_modelo(nome, forcar_cpu=False):
    chave = nome + (":cpu" if forcar_cpu else "")
    if chave not in _modelo_cache:
        if forcar_cpu:
            _modelo_cache[chave] = WhisperModel(nome, device="cpu", compute_type="int8")
        else:
            _modelo_cache[chave] = WhisperModel(nome, device="cuda", compute_type="float16")
    return _modelo_cache[chave]


@app.get("/health")
def health():
    return {"modelo": MODELO_PADRAO}


def _rodar_transcricao(modelo, caminho, idioma):
    """Força a iteração completa aqui dentro (a lib devolve um gerador —
    o carregamento de verdade da GPU só acontece ao consumi-lo, não ao
    criar o WhisperModel; por isso o fallback de GPU->CPU precisa envolver
    esta chamada, não só a criação do modelo).
    idioma vazio/None -> language=None, o que faz o faster-whisper DETECTAR
    o idioma sozinho (auto-detecção real) em vez de forçar português."""
    segments, _info = modelo.transcribe(caminho, language=(idioma or None))
    return list(segments)


def _transcrever_arquivo(caminho, modelo_nome, idioma, falante_fixo=None):
    try:
        if _usando_cpu.get(modelo_nome):
            raise RuntimeError("já em modo CPU")
        modelo = _get_modelo(modelo_nome)
        segments = _rodar_transcricao(modelo, caminho, idioma)
    except Exception as e:
        # Cobre qualquer falha de GPU (driver, DLL de CUDA ausente/
        # incompatível, VRAM insuficiente etc.) — cai para CPU
        # automaticamente, mais lento porém funcional, sem derrubar o
        # serviço nem devolver erro para quem só quer testar o fluxo.
        if not _usando_cpu.get(modelo_nome):
            print(f"[aviso] Falha ao transcrever '{modelo_nome}' na GPU ({e}) — mudando para CPU a partir de agora.")
            _usando_cpu[modelo_nome] = True
        modelo = _get_modelo(modelo_nome, forcar_cpu=True)
        segments = _rodar_transcricao(modelo, caminho, idioma)

    out = []
    for s in segments:
        out.append({
            "inicioSeg": round(s.start, 2),
            "fimSeg": round(s.end, 2),
            "falante": falante_fixo or "Participante",
            "texto": s.text.strip(),
        })
    return out


def _separar_canais_estereo(caminho_entrada, pasta_tmp):
    """Usa ffmpeg para separar um WAV/áudio estéreo em dois arquivos mono:
    esquerdo (Apresentador) e direito (Consultor)."""
    esquerdo = os.path.join(pasta_tmp, "esquerdo.wav")
    direito = os.path.join(pasta_tmp, "direito.wav")
    subprocess.run(
        ["ffmpeg", "-y", "-i", caminho_entrada,
         "-map_channel", "0.0.0", esquerdo,
         "-map_channel", "0.0.1", direito],
        check=True, capture_output=True,
    )
    return esquerdo, direito


@app.post("/transcrever")
async def transcrever(
    arquivo: UploadFile,
    papel: str = Form("geral"),
    modelo: str = Form(None),
    idioma: str = Form(""),  # vazio = detecção automática (ver _rodar_transcricao)
):
    modelo_nome = modelo or MODELO_PADRAO
    pasta_tmp = tempfile.mkdtemp(prefix="indab_stt_")
    try:
        caminho_entrada = os.path.join(pasta_tmp, arquivo.filename or "entrada")
        with open(caminho_entrada, "wb") as f:
            f.write(await arquivo.read())

        if papel == "apresentadorConsultor":
            try:
                esquerdo, direito = _separar_canais_estereo(caminho_entrada, pasta_tmp)
            except subprocess.CalledProcessError as e:
                raise HTTPException(
                    status_code=422,
                    detail="Falha ao separar canais estéreo (ffmpeg). O arquivo é estéreo de verdade? Detalhe: " + e.stderr.decode(errors="ignore")[:300],
                )
            segs_apresentador = _transcrever_arquivo(esquerdo, modelo_nome, idioma, "Apresentador")
            segs_consultor = _transcrever_arquivo(direito, modelo_nome, idioma, "Consultor")
            segmentos = sorted(segs_apresentador + segs_consultor, key=lambda s: s["inicioSeg"])
        elif papel == "plateia":
            segmentos = _transcrever_arquivo(caminho_entrada, modelo_nome, idioma, "Plateia")
        else:
            segmentos = _transcrever_arquivo(caminho_entrada, modelo_nome, idioma, "Participante")

        return {"segmentos": segmentos}
    except HTTPException:
        raise
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        shutil.rmtree(pasta_tmp, ignore_errors=True)
