#!/bin/bash
set -e
# ============================================================
# Script de renderizacao "faceless" formato LONGO (~10min, 16:9 horizontal,
# libera anuncio no meio a partir de 8min) + extracao de 2 Shorts verticais
# de dentro dele -- mesma arquitetura ja provada no Dormindo com Jesus
# (render_video_com_legenda.sh), adaptada pra narracao falada (nao cantada)
# sobre fotos de banco de imagens (Pexels) em vez de musica de fundo.
#
# Variaveis esperadas:
#   AUDIO_URLS_JSON  -> array de blocos SEQUENCIAIS da narracao (concatenar
#                       em ordem, NAO em loop -- juntos formam a narracao inteira)
#   IMAGE_URLS_JSON  -> array de URLs de imagens da Pexels (cicladas em loop
#                       ao longo do video, tipo ja funciona no Dormindo com Jesus)
#   TITULO           -> titulo do video (usado na thumbnail)
# ============================================================
WORKDIR="render_work"
rm -rf "$WORKDIR" && mkdir -p "$WORKDIR"
cd "$WORKDIR"
XFADE_DUR=0.5

FONT="/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf"

echo "== Instalando Pillow (thumbnail) e faster-whisper (legenda) =="
pip install pillow faster-whisper "av==15.1.0" --break-system-packages --quiet 2>/dev/null || pip install pillow faster-whisper "av==15.1.0" --quiet
python3 -c "import av; print(\"av versao:\", av.__version__)"

echo "== Aguardando 10s pra dar tempo do ultimo commit do n8n propagar na API do GitHub =="
sleep 10

# Baixa com retry + validacao real (mesma tecnica provada no Dormindo com Jesus):
# --fail detecta erro HTTP de verdade; se o CDN do GitHub ainda nao propagou um
# arquivo recem-commitado, cai pro fallback via api.github.com/.../contents/.
baixar_com_retry() {
  local url="$1"
  local destino="$2"
  local tipo="${3:-}"
  local tentativas=6
  local tentativa=1
  while [ "$tentativa" -le "$tentativas" ]; do
    if curl -sL --fail --max-time 30 -o "$destino" "$url" && [ -s "$destino" ]; then
      if [ "$tipo" = "img" ]; then
        local assinatura
        assinatura=$(od -An -tx1 -N4 "$destino" 2>/dev/null | tr -d ' \n')
        case "$assinatura" in
          ffd8ff*|89504e47*) : ;;
          *)
            echo "  Aviso: arquivo baixado nao e imagem valida (tentativa $tentativa/$tentativas): $url"
            tentativa=$((tentativa + 1)); sleep 4; continue
            ;;
        esac
      fi
      return 0
    fi
    echo "  Aviso: falha ao baixar (tentativa $tentativa/$tentativas): $url"
    tentativa=$((tentativa + 1))
    sleep 4
  done
  if [[ "$url" == https://raw.githubusercontent.com/* ]] && [ -n "${GH_TOKEN:-}" ]; then
    local api_url
    api_url=$(echo "$url" | sed -E 's#https://raw.githubusercontent.com/([^/]+)/([^/]+)/([^/]+)/(.*)#https://api.github.com/repos/\1/\2/contents/\4?ref=\3#')
    local fallback_tentativa=1
    local fallback_max=10
    while [ "$fallback_tentativa" -le "$fallback_max" ]; do
      echo "  Tentando via api.github.com (sem lag de CDN) - tentativa $fallback_tentativa/$fallback_max..."
      if curl -sL --fail --max-time 30 -H "Authorization: token $GH_TOKEN" -H "Accept: application/vnd.github.raw" -o "$destino" "$api_url" && [ -s "$destino" ]; then
        if [ "$tipo" = "img" ]; then
          local assinatura2
          assinatura2=$(od -An -tx1 -N4 "$destino" 2>/dev/null | tr -d ' \n')
          case "$assinatura2" in
            ffd8ff*|89504e47*) return 0 ;;
          esac
        else
          return 0
        fi
      fi
      fallback_tentativa=$((fallback_tentativa + 1))
      sleep 6
    done
  fi
  echo "ERRO FATAL: nao foi possivel baixar apos $tentativas tentativas: $url"
  exit 1
}

# ============================================================
# 23/12/2026 (estrategia de 14 dias): Shorts com roteiro proprio, em vez de
# pedacos cortados do video longo. O n8n manda client_payload.shorts =
# [{titulo, texto, audioUrl, videoUrls:[...]}, ...] e somenteShorts=true/false.
# ============================================================
set -E
trap 'echo "::error::parou na linha $LINENO: ${BASH_COMMAND:0:200}"' ERR
EVENTO="${GITHUB_EVENT_PATH:-/dev/null}"
QTD_SHORTS=$(jq -r '(.client_payload.shorts // []) | length' "$EVENTO" 2>/dev/null || echo 0)
SOMENTE_SHORTS=$(jq -r '.client_payload.somenteShorts // false' "$EVENTO" 2>/dev/null || echo false)
cortar_cena() {
  ffmpeg -y -stream_loop -1 -ss "$2" -i "$1" -t "$3" -an \
    -vf "scale=1080:1920:force_original_aspect_ratio=increase:out_range=tv,format=yuv420p,crop=1080:1920,fps=30,setsar=1" \
    -color_range tv -c:v libx264 -preset veryfast -crf 19 -pix_fmt yuv420p "$4" -loglevel error 2> cena_erro.txt \
    || { echo "::warning::$(tr '\n' ' ' < cena_erro.txt | head -c 300)"; return 1; }
}
fazer_shorts_proprios() {
  cat > short_legenda.py << 'PYEOF'
import difflib, json, os, re, sys
from faster_whisper import WhisperModel
n = sys.argv[1]
ev = json.load(open(os.environ["GITHUB_EVENT_PATH"], encoding="utf-8"))
texto = ev["client_payload"]["shorts"][int(n) - 1].get("texto", "")
segs, _ = WhisperModel("small", device="cpu", compute_type="int8").transcribe(f"voz_{n}.m4a", word_timestamps=True, language="en", condition_on_previous_text=False)
pal = [[w.start, w.end, w.word.strip()] for s in segs for w in s.words if w.word.strip()]
# legenda = palavras do ROTEIRO, no tempo em que cada uma foi ouvida
certo = texto.split()
limpa = lambda w: re.sub(r"[^a-z0-9]", "", w.lower())
casadas = {}
for b in difflib.SequenceMatcher(None, [limpa(w) for w in certo], [limpa(p[2]) for p in pal], autojunk=False).get_matching_blocks():
    for k in range(b.size): casadas[b.a + k] = pal[b.b + k]
print(f"short {n}: {len(certo)} palavras no roteiro, {len(casadas)} encontradas na voz")
if len(casadas) < 0.7 * len(certo):
    sys.exit(f"::error::short {n}: so {len(casadas)} de {len(certo)} palavras encontradas na voz")
novo, i = [], 0
fim_voz = pal[-1][1]
while i < len(certo):
    if i in casadas:
        novo.append([casadas[i][0], casadas[i][1], certo[i]]); i += 1; continue
    j = i
    while j < len(certo) and j not in casadas: j += 1
    a = novo[-1][1] if novo else 0.0
    z = casadas[j][0] if j < len(certo) else max(fim_voz, a + 0.25 * (j - i))
    passo = max(0.05, (z - a) / (j - i))
    for k in range(i, j): novo.append([a + passo * (k - i), a + passo * (k - i + 1), certo[k]])
    i = j
pal = novo
buraco = max([pal[0][0]] + [pal[k + 1][0] - pal[k][1] for k in range(len(pal) - 1)])
if buraco > 2.5: sys.exit(f"::error::short {n}: legenda com buraco de {buraco:.1f}s")
t = lambda s: f"{int(s//3600)}:{int(s%3600//60):02d}:{s%60:05.2f}"
grupos, g = [], []
for p in pal:
    if g and (len(g) >= 3 or p[0] - g[-1][1] > 0.4 or re.search(r"[.!?,]$", g[-1][2]) or len(" ".join(x[2] for x in g + [p])) > 18):
        grupos.append(g); g = []
    g.append(p)
if g: grupos.append(g)
ev_l = []
for k, g in enumerate(grupos):
    prox = grupos[k + 1][0][0] if k + 1 < len(grupos) else g[-1][1] + 0.4
    for i, p in enumerate(g):
        fim = g[i + 1][0] if i + 1 < len(g) else min(prox, p[1] + 0.35)
        if fim <= p[0]: continue
        frase = " ".join(("{\\c&H00D7FF&}" + x[2].upper() + "{\\c&HFFFFFF&}") if j == i else x[2].upper() for j, x in enumerate(g))
        ev_l.append(f"Dialogue: 0,{t(p[0])},{t(fim)},S,,0,0,0,,{frase}")
open(f"short_{n}.ass", "w", encoding="utf-8").write("""[Script Info]
ScriptType: v4.00+
PlayResX: 1080
PlayResY: 1920
WrapStyle: 0

[V4+ Styles]
Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
Style: S,DejaVu Sans,82,&H00FFFFFF,&H00FFFFFF,&H00000000,&H90000000,1,0,0,0,100,100,0,0,1,8,3,2,70,70,620,1

[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
""" + "\n".join(ev_l))
PYEOF
  local s
  for ((s=1; s<=QTD_SHORTS; s++)); do
    echo "== Short proprio $s =="
    baixar_com_retry "$(jq -r ".client_payload.shorts[$((s-1))].audioUrl" "$EVENTO")" "voz_$s.mp3"
    ffmpeg -y -i "voz_$s.mp3" -af "loudnorm=I=-15:TP=-1.5:LRA=11,apad=pad_dur=0.4" -ar 44100 -ac 2 -c:a aac -b:a 160k "voz_$s.m4a" -loglevel error
    local dur qtd parte i url dc ini
    dur=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "voz_$s.m4a")
    if (( $(echo "$dur > 59.5 || $dur < 15" | bc -l) )); then echo "ERRO: short $s com ${dur}s (fora de 15 a 59s)"; exit 1; fi
    qtd=$(jq ".client_payload.shorts[$((s-1))].videoUrls | length" "$EVENTO")
    # baixa tudo antes; clipe que falhar e pulado, e o tempo e dividido entre os que vieram
    local bons=0
    for ((i=0; i<qtd; i++)); do
      url=$(jq -r ".client_payload.shorts[$((s-1))].videoUrls[$i]" "$EVENTO")
      if curl -sL --fail --retry 4 --retry-all-errors --max-time 180 -A "Mozilla/5.0" -o "clipe_${s}_$bons.mp4" "$url" \
        && dc=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "clipe_${s}_$bons.mp4") && [ -n "$dc" ] && [ "$dc" != "N/A" ]; then
        bons=$((bons+1))
      else
        echo "::warning::short $s: clipe $i nao veio: $url"
      fi
    done
    if [ "$bons" -lt 5 ]; then echo "::error::short $s com so $bons cenas"; exit 1; fi
    parte=$(echo "$dur / $bons" | bc -l)
    > "cenas_$s.txt"
    for ((i=0; i<bons; i++)); do
      dc=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "clipe_${s}_$i.mp4")
      ini=$(echo "x=($dc - $parte)/3; if (x<0) x=0; x" | bc -l); ini=$(LC_ALL=C printf "%.3f" "$ini") # o ffmpeg novo recusa ".71" sem zero
      cortar_cena "clipe_${s}_$i.mp4" "$ini" "$parte" "cena_${s}_$i.mp4" \
        || { echo "::warning::short $s: cena $i trocada pela vizinha"; cortar_cena "clipe_${s}_$(( (i+1) % bons )).mp4" 0 "$parte" "cena_${s}_$i.mp4"; }
      echo "file '$(pwd)/cena_${s}_$i.mp4'" >> "cenas_$s.txt"
    done
    ffmpeg -y -f concat -safe 0 -i "cenas_$s.txt" -c copy "mudo_$s.mp4" -loglevel error
    python3 short_legenda.py "$s"
    ffmpeg -y -i "mudo_$s.mp4" -i "voz_$s.m4a" -vf "tpad=stop_mode=clone:stop_duration=2,ass=short_$s.ass:fontsdir=/usr/share/fonts" \
      -t "$dur" -map 0:v -map 1:a -c:v libx264 -preset fast -crf 20 -pix_fmt yuv420p -c:a copy -movflags +faststart "short_$s.mp4" -loglevel error
    ffprobe -v error -show_entries stream=codec_type,duration -of csv=p=0 "short_$s.mp4"
  done
}
if [ "$SOMENTE_SHORTS" = "true" ]; then
  [ "$QTD_SHORTS" -ge 2 ] || { echo "ERRO: faltam shorts no pedido"; exit 1; }
  fazer_shorts_proprios
  # a publicacao espera 4 arquivos; sem video longo, estes dois sao so marcadores e nao vao pro YouTube
  cp short_1.mp4 video_final.mp4
  ffmpeg -y -ss 1 -i short_1.mp4 -frames:v 1 thumbnail.jpg -loglevel error
  ls -la short_1.mp4 short_2.mp4
  exit 0
fi

echo "== Baixando blocos da narracao =="
echo "$AUDIO_URLS_JSON" | jq -r '.[]' | nl -w2 -nrz | while read -r idx url; do
  baixar_com_retry "$url" "audio_${idx}.mp3"
done

echo "== Concatenando blocos da narracao (ordem sequencial, sem loop) =="
> narracao_concat_list.txt
for f in $(ls audio_*.mp3 | sort); do
  echo "file '$(pwd)/$f'" >> narracao_concat_list.txt
done
ffmpeg -y -f concat -safe 0 -i narracao_concat_list.txt -c:a aac -ar 44100 narracao_completa.m4a -loglevel error
DURACAO_TOTAL=$(ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 narracao_completa.m4a)
echo "Duracao total da narracao: ${DURACAO_TOTAL}s"

echo "== Baixando imagens =="
echo "$IMAGE_URLS_JSON" | jq -r '.[]' | nl -w2 -nrz | while read -r idx url; do
  baixar_com_retry "$url" "img_${idx}.jpg" img
done
NUM_IMAGENS=$(echo "$IMAGE_URLS_JSON" | jq 'length')
echo "Total de imagens: $NUM_IMAGENS"

echo "== Transcrevendo narracao com faster-whisper (timestamps por palavra, ingles) =="
cat > transcrever.py << 'PYEOF'
import json
from faster_whisper import WhisperModel

model = WhisperModel("small", device="cpu", compute_type="int8")
segments, info = model.transcribe("narracao_completa.m4a", word_timestamps=True, language="en")

palavras = []
for seg in segments:
    for w in seg.words:
        texto = w.word.strip()
        if texto:
            palavras.append({"start": w.start, "end": w.end, "text": texto})

with open("palavras.json", "w", encoding="utf-8") as f:
    json.dump(palavras, f, ensure_ascii=False)
print(f"{len(palavras)} palavras transcritas")
PYEOF
python3 transcrever.py

echo "== Gerando legenda karaoke (.ass, formato 1920x1080) =="
cat > gerar_ass.py << 'PYEOF'
import json

with open("palavras.json", encoding="utf-8") as f:
    palavras = json.load(f)

def fmt_ass_time(segundos):
    h = int(segundos // 3600)
    m = int((segundos % 3600) // 60)
    s = segundos % 60
    return f"{h}:{m:02d}:{s:05.2f}"

HEADER = """[Script Info]
ScriptType: v4.00+
PlayResX: 1920
PlayResY: 1080
WrapStyle: 0
ScaledBorderAndShadow: yes

[V4+ Styles]
Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
Style: Karaoke,DejaVu Sans,64,&H00FFFFFF,&H00FFFFFF,&H00000000,&H64000000,1,0,0,0,100,100,0,0,1,5,2,2,80,80,90,1

[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
"""

PALETA = ["&H1ED6FF&", "&H27B7FF&", "&H4FD16C&", "&HF2C40E&", "&HE383C5&"]

linhas_evento = []
grupo = []
ultimo_fim = None
indice_cor = [0]

def emitir(grupo_palavras):
    if not grupo_palavras:
        return
    inicio = grupo_palavras[0]["start"]
    fim = grupo_palavras[-1]["end"]
    partes = ""
    for p in grupo_palavras:
        dur_cs = max(1, int(round((p["end"] - p["start"]) * 100)))
        cor = PALETA[indice_cor[0] % len(PALETA)]
        indice_cor[0] += 1
        partes += f"{{\\2c&HFFFFFF&\\1c{cor}\\k{dur_cs}}}{p['text']} "
    linhas_evento.append(f"Dialogue: 0,{fmt_ass_time(inicio)},{fmt_ass_time(fim)},Karaoke,,0,0,0,,{partes.strip()}")

for p in palavras:
    if ultimo_fim is not None and (p["start"] - ultimo_fim) > 0.5 and grupo:
        emitir(grupo)
        grupo = []
    grupo.append(p)
    ultimo_fim = p["end"]
    if len(grupo) >= 8:
        emitir(grupo)
        grupo = []
if grupo:
    emitir(grupo)

with open("legendas.ass", "w", encoding="utf-8") as f:
    f.write(HEADER)
    f.write("\n".join(linhas_evento))
print(f"{len(linhas_evento)} linhas de legenda geradas")
PYEOF
python3 gerar_ass.py

echo "== Gerando segmentos de imagem (Ken Burns, 1920x1080, ciclando as imagens) =="
DURACAO_POR_IMAGEM_ALVO=20
CICLO_DURACAO=$(echo "$NUM_IMAGENS * $DURACAO_POR_IMAGEM_ALVO" | bc -l)
CICLOS=$(echo "($DURACAO_TOTAL / $CICLO_DURACAO) + 1" | bc)
NUM_SEGMENTOS=$(( NUM_IMAGENS * CICLOS ))
echo "Ciclos de imagens necessarios: $CICLOS (total de $NUM_SEGMENTOS trocas de cena)"

PERDA_TOTAL=$(echo "($NUM_SEGMENTOS - 1) * $XFADE_DUR" | bc -l)
DURACAO_COM_COMPENSACAO=$(echo "$DURACAO_TOTAL + $PERDA_TOTAL" | bc -l)
DURACAO_POR_IMAGEM=$(echo "$DURACAO_COM_COMPENSACAO / $NUM_SEGMENTOS" | bc -l)
echo "Duracao real por cena: ${DURACAO_POR_IMAGEM}s"

for ((i=1; i<=NUM_IMAGENS; i++)); do
  IDX=$(printf "%02d" "$i")
  ffmpeg -y -loop 1 -i "img_${IDX}.jpg" -t "$DURACAO_POR_IMAGEM" \
    -vf "scale=1920:1080:force_original_aspect_ratio=increase,crop=1920:1080,zoompan=z='min(zoom+0.0008,1.3)':d=$(echo "$DURACAO_POR_IMAGEM * 25" | bc | cut -d. -f1):s=1920x1080:fps=25" \
    -c:v libx264 -preset veryfast -pix_fmt yuv420p "seg_${IDX}.mp4" -loglevel error
done

echo "== Montando video em lotes (evita filtro gigante do ffmpeg) =="
BATCH_SIZE=10
NUM_BATCHES=$(( (NUM_SEGMENTOS + BATCH_SIZE - 1) / BATCH_SIZE ))
> concat_batches_list.txt
BATCH_IDX=0
for ((start=1; start<=NUM_SEGMENTOS; start+=BATCH_SIZE)); do
  BATCH_IDX=$((BATCH_IDX + 1))
  end=$((start + BATCH_SIZE - 1))
  if [ "$end" -gt "$NUM_SEGMENTOS" ]; then end=$NUM_SEGMENTOS; fi
  BATCH_COUNT=$((end - start + 1))
  BATCH_OUT=$(printf "batch_%03d.mp4" "$BATCH_IDX")

  if [ "$BATCH_COUNT" -eq 1 ]; then
    IMG_INDEX=$(( ((start - 1) % NUM_IMAGENS) + 1 ))
    IDX=$(printf "%02d" "$IMG_INDEX")
    cp "seg_${IDX}.mp4" "$BATCH_OUT"
  else
    BATCH_INPUTS=""
    for ((n=start; n<=end; n++)); do
      IMG_INDEX=$(( ((n - 1) % NUM_IMAGENS) + 1 ))
      IDX=$(printf "%02d" "$IMG_INDEX")
      BATCH_INPUTS="$BATCH_INPUTS -i seg_${IDX}.mp4"
    done
    BATCH_FILTER=""
    OFFSET=$(echo "$DURACAO_POR_IMAGEM - $XFADE_DUR" | bc -l)
    PREV="[0:v]"
    for ((i=1; i<BATCH_COUNT; i++)); do
      NEXT_LABEL="[v$i]"
      if [ "$i" -eq $((BATCH_COUNT-1)) ]; then NEXT_LABEL="[vbatch]"; fi
      BATCH_FILTER="${BATCH_FILTER}${PREV}[${i}:v]xfade=transition=fade:duration=${XFADE_DUR}:offset=${OFFSET}${NEXT_LABEL}; "
      PREV="[v$i]"
      OFFSET=$(echo "$OFFSET + $DURACAO_POR_IMAGEM - $XFADE_DUR" | bc -l)
    done
    BATCH_FILTER=${BATCH_FILTER%; }
    eval ffmpeg -y $BATCH_INPUTS -filter_complex \"$BATCH_FILTER\" -map \"[vbatch]\" -c:v libx264 -preset veryfast -pix_fmt yuv420p "$BATCH_OUT" -loglevel error
  fi
  echo "file '$(pwd)/$BATCH_OUT'" >> concat_batches_list.txt
  echo "  Lote $BATCH_IDX/$NUM_BATCHES pronto ($BATCH_COUNT cenas)"
done

echo "== Concatenando lotes =="
ffmpeg -y -f concat -safe 0 -i concat_batches_list.txt -c copy video_sem_audio.mp4 -loglevel error

echo "== Juntando video + audio + legenda + marca d'agua =="
ffmpeg -y -i video_sem_audio.mp4 -i narracao_completa.m4a \
  -vf "ass=legendas.ass:fontsdir=/usr/share/fonts,drawtext=fontfile=${FONT}:text='Subscribe':fontsize=44:fontcolor=white:borderw=5:bordercolor=black@0.7:box=1:boxcolor=black@0.4:boxborderw=12:x=w-tw-40:y=40" \
  -c:v libx264 -preset veryfast -pix_fmt yuv420p -c:a aac -shortest video_final.mp4 -loglevel error
echo "== Video principal pronto =="
ffprobe -v error -show_entries format=duration -of default=noprint_wrappers=1:nokey=1 video_final.mp4
ls -la video_final.mp4

echo "== Gerando 2 Shorts verticais cortados do video principal =="
SHORT_DUR=50
INICIO_SHORT_1=$(echo "$DURACAO_TOTAL * 0.15" | bc | cut -d. -f1)
INICIO_SHORT_2=$(echo "$DURACAO_TOTAL * 0.6" | bc | cut -d. -f1)
MAX_INICIO=$(echo "$DURACAO_TOTAL - $SHORT_DUR" | bc)
if (( $(echo "$INICIO_SHORT_2 > $MAX_INICIO" | bc -l) )); then INICIO_SHORT_2=$MAX_INICIO; fi

gerar_short() {
  local INICIO=$1
  local OUT=$2
  ffmpeg -y -ss "$INICIO" -i video_final.mp4 -t "$SHORT_DUR" \
    -filter_complex "[0:v]split=2[bg][fg]; \
      [bg]scale=1080:1920,gblur=sigma=20,crop=1080:1920[bgblur]; \
      [fg]scale=1080:-2[fgscaled]; \
      [bgblur][fgscaled]overlay=(W-w)/2:(H-h)/2[base]; \
      [base]drawtext=fontfile=${FONT}:text='Subscribe for more!':fontsize=48:fontcolor=white:borderw=8:bordercolor=black@0.85:shadowx=3:shadowy=3:shadowcolor=black@0.6:box=1:boxcolor=black@0.35:boxborderw=16:x=(w-text_w)/2:y=140" \
    -c:v libx264 -preset veryfast -pix_fmt yuv420p -c:a aac "$OUT" -loglevel error
}
if [ "$QTD_SHORTS" -ge 2 ]; then
  fazer_shorts_proprios
else
  gerar_short "$INICIO_SHORT_1" "short_1.mp4"
  gerar_short "$INICIO_SHORT_2" "short_2.mp4"
fi
echo "== Shorts gerados =="
ls -la short_1.mp4 short_2.mp4

echo "== Gerando thumbnail (1280x720) =="
cat > make_thumbnail.py << 'PYEOF'
import sys, textwrap
from PIL import Image, ImageDraw, ImageFont, ImageFilter

def main():
    titulo, out_path = sys.argv[1], sys.argv[2]
    base = Image.open("img_01.jpg").convert("RGB").resize((1280, 720))
    overlay = Image.new("RGBA", base.size, (0, 0, 0, 0))
    d = ImageDraw.Draw(overlay)
    font = ImageFont.truetype("/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf", 70)
    linhas = textwrap.wrap(titulo.upper(), width=20)[:3]
    y = 720 - (len(linhas) * 88) - 60
    for linha in linhas:
        bbox = d.textbbox((0, 0), linha, font=font)
        w = bbox[2] - bbox[0]
        x = (1280 - w) / 2
        d.rectangle([x - 20, y - 8, x + w + 20, y + 80], fill=(230, 30, 38, 220))
        d.text((x, y), linha, font=font, fill=(255, 255, 255, 255))
        y += 88
    combined = Image.alpha_composite(base.convert("RGBA"), overlay)
    combined.convert("RGB").save(out_path, quality=92)

if __name__ == "__main__":
    main()
PYEOF
python3 make_thumbnail.py "$TITULO" thumbnail.jpg
echo "== Thumbnail gerada =="
ls -la thumbnail.jpg video_final.mp4 short_1.mp4 short_2.mp4
