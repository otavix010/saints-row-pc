#!/bin/bash
# Otavix: gerador dos ports de Xbox 360 no Linux (SteamOS e outras distros x86-64). Faz o mesmo que o gerar.ps1, e o
# .exe sai igual ao do Windows (o mesmo clang 23.1.3, as mesmas opções) e roda pelo Proton (vkd3d-proton):
#   - a leitura da .iso, a conferência do jogo e as DLC: scripts/linux/gerar_linux.py, no python3 do sistema;
#   - o tradutor do SDK (rexglue.exe) roda pelo wine do Proton;
#   - a compilação usa o clang/lld do LLVM oficial para Linux mirando o Windows, com o CRT e o Windows SDK baixados
#     pelo xwin (as ferramentas são as dos outros ports Otavix, na mesma pasta: quem já gerou um não baixa de novo;
#     só o LLVM 23 é deste gerador, em llvm23/).
#
# Uso: bash scripts/linux/gerar.sh --iso <a .iso do Xbox 360, ou a pasta do jogo extraído> [--de <etapa>] [--jobs N]
#   etapas: 1_ferramentas 2_jogo 3_traducao 4_compilar 5_jogar (--de 3_traducao refaz a tradução e o resto)
# Saída 0 ok; 1 com "[gerar] ERRO: ..." (o launcher mostra). Marcadores out/gerar_linux/<etapa>.ok, log
# out/gerar_linux/gerar.log. Ferramentas em OTX_FERR (padrão ~/.local/share/otavix/ferr). O wine: OTX_WINE, senão o
# Proton mais novo da Steam.
set -u -o pipefail
R=$(cd "$(dirname "$0")/../.." && pwd)
# nem espaço nem apóstrofo no caminho: as ferramentas (xargs, as flags do CMake, o wine) os tomariam por separador
# ou aspas (report 1613: D:\Asura's.Wrath no Windows; aqui o xargs parava em "unmatched single quote")
case "$R" in *[\ \']*) echo "[gerar] ERRO: coloque o port numa pasta sem espaços nem apóstrofos (') no caminho (agora: $R)"; exit 1 ;; esac
OUT=$R/out/gerar_linux; mkdir -p "$OUT"
LOG=$OUT/gerar.log
ISO=''; DE=''; JOBS=''
while [ $# -gt 0 ]; do
    case "$1" in
        --iso) ISO=${2:-}; shift 2 ;;
        --de) DE=${2:-}; shift 2 ;;
        --jobs) JOBS=${2:-}; shift 2 ;;
        *) echo "[gerar] ERRO: opção desconhecida: $1"; exit 2 ;;
    esac
done
echo "== gerar.sh $(date)" >> "$LOG"

AJ=$R/scripts/linux/gerar_linux.py
PROJETO=$(ls "$R"/*_manifest.toml 2>/dev/null | head -1 | xargs -r basename | sed 's/_manifest\.toml$//')
JOGO_TXT=$R/config/jogo.txt
TITULO=$(sed -n 's/^titulo=//p' "$JOGO_TXT" 2>/dev/null | tr -d '\r' | head -1)

# o SDK (a Otavix Engine 360) vem do gerar.ps1: uma fonte só para os dois sistemas
SDK_VERSAO=$(sed -n "s/^\$SDK_VERSAO = '\(.*\)'.*/\1/p" "$R/gerar.ps1" | head -1)
SDK_SHA=$(sed -n "s/^\$SDK_SHA256 = '\(.*\)'.*/\1/p" "$R/gerar.ps1" | head -1 | tr 'A-F' 'a-f')
SDK_URLS=$(grep -o "https://[^']*otavix-engine-360[^']*\.zip" "$R/gerar.ps1" | tr '\n' ' ')
# o LLVM do Windows é o 23.1.3 (gerar.ps1); o mesmo aqui, a versão para Linux (sha256 da release do GitHub)
LLVM_VERSAO=23.1.3
SHA_LLVM23=ca9fe385a5d9e2d88132dc0e23a00e9f87f38fa75f67207b5e457d208e71d013
# as ferramentas comuns aos ports Otavix no Linux (as mesmas versões e sha256 dos geradores do Ascension e do PSP)
SHA_CMAKE=5a1133ff103c71eb5120e2cc3de922733e7d8a26a98ae716397e8676adb367bf
SHA_NINJA=6f98805688d19672bd699fbbfa2c2cf0fc054ac3df1f0e6a47664d963d530255
SHA_XWIN=d870eb4b2f390878af6da1ccd3cf321d22fcb72720984853b4be732ae597fc88
SHA_DEB_LIBXML2=b29ea9026561ef0019a57b8b192bf08f725976cd1dddd3fc6bcf876840350989
SHA_DEB_ICU67=2bf5c46254f527865bfd6368e1120908755fa57d83634bd7d316c9b3cfd57303

msg() { echo "[gerar] $*" | tee -a "$LOG"; }
falha() { echo "[gerar] ERRO: $*" | tee -a "$LOG"; exit 1; }
# o prefixo do Proton (out/proton) é feito de links simbólicos: num disco que não os aceita (exFAT, FAT) o script do
# Proton para no os.symlink e o passo 3 cai em "could not load kernel32.dll" (report 1625). Testa antes de tudo
[ -w "$OUT" ] || falha "não consigo gravar na pasta do port (agora: $R): confira as permissões dela"
L=$OUT/.teste_link; rm -f "$L"
if ln -s gerar.log "$L" 2>/dev/null && [ -L "$L" ]; then rm -f "$L"; else
    rm -f "$L"
    falha "a pasta do port fica num disco que não aceita links simbólicos (como exFAT ou FAT), e o Proton precisa deles (agora: $R). Mova o port (pelo launcher: a pasta Otavix-Launcher inteira) para a sua pasta pessoal ou para um disco ext4 ou btrfs e gere de novo"
fi
for v in PROJETO TITULO SDK_VERSAO SDK_SHA SDK_URLS; do
    [ -n "${!v}" ] || falha "não achei $v no port (o port está incompleto: baixe de novo)"
done
[ -f "$AJ" ] || falha 'falta o scripts/linux/gerar_linux.py (o port está incompleto: baixe de novo)'

# o processador: o motor (tradutor, runtime e o jogo) é compilado com -msse4.1 e usa SSSE3; sem elas o primeiro binário
# do motor morre ao carregar, na 3_traducao (reports 1546/1547: um Phenom II, depois de todos os downloads). Conferido
# antes de baixar qualquer coisa; sem /proc/cpuinfo legível, segue
if [ -r /proc/cpuinfo ] && grep -q '^flags' /proc/cpuinfo; then
    _flags=$(grep -m1 '^flags' /proc/cpuinfo)
    if ! grep -qw ssse3 <<< "$_flags" || ! grep -qw sse4_1 <<< "$_flags"; then
        _cpu=$(grep -m1 '^model name' /proc/cpuinfo | cut -d: -f2- | sed 's/^ *//')
        falha "o processador deste PC (${_cpu:-desconhecido}) não tem todas as instruções SSSE3 e SSE4.1, que o port usa (o tradutor e o jogo dependem delas). Servem os processadores Intel Core 2 de 45 nm (2008) em diante e qualquer Core i, e os AMD FX (2011) em diante e qualquer Ryzen; Phenom, Athlon II e anteriores não têm essas instruções. A geração parou aqui, antes de baixar e compilar."
    fi
fi

# roda um programa com a saída no log; falhando, mostra as últimas linhas dele (vão para o report do launcher)
ex() {
    echo "> $*" >> "$LOG"
    local antes; antes=$(wc -l < "$LOG")
    "$@" >> "$LOG" 2>&1 && return 0
    local fim; fim=$(tail -n +$((antes + 1)) "$LOG" | grep -av "^\s*$" | tail -12)
    [ -n "$fim" ] && echo "$fim" | sed "s/^/[gerar]   /"
    local erro; erro=$(tail -n +$((antes + 1)) "$LOG" | grep -a '^ERRO: ' | tail -1 | sed 's/^ERRO: //')
    [ -n "$erro" ] && falha "$erro"
    falha "$(basename "$1") falhou (veja $LOG)"
}
# o ajudante em Python: as linhas "[gerar] ..." dele aparecem para o jogador, tudo vai para o log, e o resto da saída
# fica em AJ_RESTO; um "ERRO: ..." dele vira a falha do gerador
aj() {
    echo "> gerar_linux.py $*" >> "$LOG"
    local saida e
    saida=$(python3 -I -X utf8 "$AJ" "$@" 2>&1); e=$?
    echo "$saida" >> "$LOG"
    echo "$saida" | grep -a '^\[gerar\] ' || true
    AJ_RESTO=$(echo "$saida" | grep -av '^\[gerar\] ')
    [ $e -eq 0 ] && return 0
    local erro; erro=$(echo "$saida" | grep -a '^ERRO: ' | tail -1 | sed 's/^ERRO: //')
    falha "${erro:-o gerar_linux.py $1 falhou (veja $LOG)}"
}
baixar() {   # url destino: retoma quedas
    local i
    for i in 1 2 3 4; do
        curl -L --fail --retry 5 --retry-all-errors --retry-delay 3 -C - -o "$2" "$1" >> "$LOG" 2>&1 && return 0
        [ $? -eq 33 ] && rm -f "$2"
        msg "o download caiu; tentando de novo ($i)"
    done
    return 1
}
confere() { [ -f "$2" ] && [ "$(sha256sum "$2" | cut -d' ' -f1)" = "$1" ]; }
baixar_ferr() {   # url destino sha256: deixa o arquivo inteiro e conferido, ou nenhum
    local t
    confere "$3" "$2" && return 0
    for t in 1 2; do
        if baixar "$1" "$2"; then
            confere "$3" "$2" && return 0
            msg 'o arquivo baixado veio diferente do esperado (sha256); baixando de novo do começo'
        fi
        rm -f "$2"
    done
    return 1
}
etapa() {   # nome função: pula as etapas feitas (marcadas), a não ser a partir de --de
    if [ -n "$DE" ] && { [ "$1" \> "$DE" ] || [ "$1" = "$DE" ]; }; then rm -f "$OUT/$1.ok"; fi
    if [ -f "$OUT/$1.ok" ]; then msg "$1: já feita (pulando)"; return; fi
    local t0; t0=$(date +%s)
    msg "$1 ..."; "$2"; date > "$OUT/$1.ok"
    msg "$1: ok ($(( $(date +%s) - t0 )) s)"
}
tira_marcas() { local m; for m in "$OUT"/*.ok; do [ -e "$m" ] || continue; [ "$(basename "$m")" \< "$1" ] || rm -f "$m"; done; }
# um zip feito no Windows pode ter os nomes com \: vira pasta; nada sai da pasta de destino
extrair_zip() {
    python3 -I - "$1" "$2" <<'EOF'
import os, sys, zipfile
dest = os.path.realpath(sys.argv[2])
with zipfile.ZipFile(sys.argv[1]) as z:
    for i in z.infolist():
        nome = i.filename.replace('\\', '/')
        alvo = os.path.realpath(os.path.join(dest, nome))
        if not (alvo == dest or alvo.startswith(dest + os.sep)):
            sys.exit(f'caminho fora da pasta no zip: {i.filename}')
        if nome.endswith('/'):
            os.makedirs(alvo, exist_ok=True); continue
        os.makedirs(os.path.dirname(alvo), exist_ok=True)
        with z.open(i) as e, open(alvo, 'wb') as s:
            while True:
                b = e.read(1 << 20)
                if not b: break
                s.write(b)
EOF
}

# ---------------------------------------------------------------------------- pré-requisitos
prerequisitos() {
    local falta='' c
    for c in curl python3 tar xz sha256sum; do command -v "$c" >/dev/null 2>&1 || falta="$falta $c"; done
    [ "$(uname -m)" = x86_64 ] || falha "o port precisa de um PC x86-64 (este é $(uname -m))"
    [ -z "$falta" ] || falha "faltam programas do sistema:$falta (no SteamOS já vêm; em outras distros, instale pelo gerenciador de pacotes)"
    local livre; livre=$(df -Pk "$R" | awk 'NR==2{print int($4/1048576)}')
    [ "${livre:-99}" -ge 12 ] || falha "pouco espaço em $(df -P "$R" | awk 'NR==2{print $6}'): ${livre} GB livres, e a geração precisa de uns 12 GB (mais uns 4 GB para as ferramentas, na primeira vez)"
}
prerequisitos

# uma geração por vez nesta pasta (pelo PID e não por flock: o wineserver herdaria a trava)
TRAVA=$OUT/gerar.pid
if [ -f "$TRAVA" ]; then
    outro=$(cat "$TRAVA" 2>/dev/null)
    if [ -n "$outro" ] && [ "$outro" != "$$" ] && tr '\0' ' ' 2>/dev/null < "/proc/$outro/cmdline" | grep -q 'gerar\.sh'; then
        falha "já há uma geração rodando nesta pasta (processo $outro): espere ela terminar ou feche-a antes de gerar de novo"
    fi
fi
echo $$ > "$TRAVA"
trap 'rm -f "$TRAVA"' EXIT

# os núcleos: o código traduzido é grande e cada compilação em paralelo chega a ~2,2 GB de memória (35 GB com 16 no
# Windows): no Steam Deck e na maioria dos PCs a memória limita antes dos núcleos
if [ -z "$JOBS" ]; then
    mem=$(awk '/^MemAvailable:/{print int($2/1048576)}' /proc/meminfo 2>/dev/null)
    JOBS=$(nproc)
    pela_mem=$(( ${mem:-8} * 10 / 22 )); [ "$pela_mem" -ge 1 ] || pela_mem=1
    [ "$JOBS" -gt "$pela_mem" ] && JOBS=$pela_mem
fi

# ---------------------------------------------------------------------------- wine
# Reports 1586/1587 (06/12): o laço antigo, "for w in $(ls -dt ...)", partia nos espaços os Protons da Steam ("Proton -
# Experimental", "Proton 11.0", "Proton Hotfix"), que nunca eram achados; com só um GE-Proton 6.21 em
# compatibilitytools.d, o gerador usava o wine 6.21 (no Ascension, o pkg.exe parou em "init_sys_streams ... Invalid
# handle"). Agora, pela ordem, só com wine 7 ou mais novo (pelo "wine --version"):
#   1. o de compatibilitytools.d (GE-Proton e afins) mais recente, como antes;
#   2. senão, um Proton da Steam (com espaço no nome também): o de wine mais novo, e no empate o build mais novo;
#   3. senão, o wine do sistema.
# Só com wine antigo, o gerador para e explica o que instalar (aviso_wine_antigo). O OTX_WINE do usuário vale como está.
WINE_MIN=7
wine_major() { "$1" --version 2>/dev/null | sed -n 's/^wine-\([0-9][0-9]*\).*/\1/p' | head -1; }
candidatos_wine() {   # "grupo caminho" por linha
    local w
    for w in "$HOME"/.local/share/Steam/compatibilitytools.d/*/files/bin/wine \
             "$HOME"/.steam/steam/compatibilitytools.d/*/files/bin/wine \
             "$HOME"/.var/app/com.valvesoftware.Steam/.local/share/Steam/compatibilitytools.d/*/files/bin/wine \
             /usr/share/steam/compatibilitytools.d/*/files/bin/wine; do
        [ -x "$w" ] && printf '1 %s\n' "$w"
    done
    for w in "$HOME"/.local/share/Steam/steamapps/common/Proton*/files/bin/wine \
             "$HOME"/.steam/steam/steamapps/common/Proton*/files/bin/wine \
             "$HOME"/.var/app/com.valvesoftware.Steam/.local/share/Steam/steamapps/common/Proton*/files/bin/wine; do
        [ -x "$w" ] && printf '2 %s\n' "$w"
    done
    # reports 1387/1388 (20/11, CachyOS): sem Proton achado, o wine do sistema gerava o jogo, mas o D3D12 dele não abre a
    # engine (D3D12CreateDevice falhou; numa outra vez "free(): invalid size"). Ele ainda serve para os programas da
    # geração; o jogar (etapa 5) para e explica.
    w=$(command -v wine) && printf '3 %s\n' "$w"
}
achar_wine() {
    [ -n "${OTX_WINE:-}" ] && [ -x "$OTX_WINE" ] && { echo "$OTX_WINE"; return; }
    local g w m t melhor='' mg=9 mm=-1 mt=0 qualquer=''
    while read -r g w; do
        [ -n "$w" ] || continue
        qualquer=${qualquer:-$w}
        m=$(wine_major "$w"); m=${m:-0}
        [ "$m" -ge "$WINE_MIN" ] || continue
        # o build: o 1º campo do arquivo version do Proton (data do build); sem ele, a data do arquivo
        t=$(cut -d' ' -f1 "$(dirname "$(dirname "$(dirname "$w")")")/version" 2>/dev/null)
        case "$t" in ''|*[!0-9]*) t=$(stat -c %Y "$w" 2>/dev/null || echo 0) ;; esac
        [ "$g" = 1 ] && { m=0; t=$(stat -c %Y "$w" 2>/dev/null || echo 0); }   # grupo 1: o mais recente, como antes
        if [ "$g" -lt "$mg" ] || { [ "$g" -eq "$mg" ] && { [ "$m" -gt "$mm" ] || { [ "$m" -eq "$mm" ] && [ "$t" -gt "$mt" ]; }; }; }; then
            melhor=$w; mg=$g; mm=$m; mt=$t
        fi
    done < <(candidatos_wine)
    echo "${melhor:-$qualquer}"
}
# o escolhido abaixo do mínimo (não havia outro): para e diz o que foi achado e o que instalar
aviso_wine_antigo() {
    local m; m=$(wine_major "$1"); m=${m:-0}
    [ "$m" -ge "$WINE_MIN" ] && return 0
    local w l=''
    local g; while read -r g w; do [ -n "$w" ] && l="$l; $("$w" --version 2>/dev/null || echo '?') em $w"; done < <(candidatos_wine)
    falha "só achei wine/Proton antigo demais para os programas da geração (precisa do wine $WINE_MIN ou mais novo; achados${l#;}). Na Steam, instale o \"Proton Experimental\" (Biblioteca > Ferramentas) ou um GE-Proton recente e gere de novo; ou defina OTX_WINE com o caminho de um wine novo"
}
# o wine achado é de um Proton (tem o script proton três pastas acima)
wine_do_proton() { [ -x "$(dirname "$(dirname "$(dirname "$1")")")/proton" ]; }
WINE=$(achar_wine)
[ -n "$WINE" ] || falha 'nenhum Proton achado: na Steam, instale o "Proton Experimental" ou o GE-Proton (ou defina OTX_WINE com o caminho de um wine)'
msg "wine: $WINE"
[ -n "${OTX_WINE:-}" ] && [ "$OTX_WINE" = "$WINE" ] || aviso_wine_antigo "$WINE"   # o OTX_WINE do usuário vale como está
# o prefixo do wine: o mesmo do jogo (out/proton, o do jogar.sh), criado uma vez pelo script do Proton, que instala nele
# o DXVK e o vkd3d-proton. O tradutor do SDK precisa disso: ele importa o dxgi.dll (pelo runtime), e o dxgi de um
# prefixo simples do wine depende das DLLs do vkd3d que só o Proton põe lá ("Library dxgi.dll ... not found")
COMPAT=${OTX_COMPAT:-$R/out/proton}
prefixo() {
    [ -n "${OTX_WINEPREFIX:-}" ] && { WINE_PREFIXO=$OTX_WINEPREFIX; mkdir -p "$WINE_PREFIXO"; return; }
    local p v; p=$(dirname "$(dirname "$(dirname "$WINE")")")/proton
    # e de novo quando o Proton muda de versão (o Experimental se atualiza na mesma pasta): é o script dele que põe no
    # prefixo o DXVK e o vkd3d-proton da versão nova; a versão da última vez fica em otx_proton (o marcador dos ports Otavix)
    v=$(cat "$(dirname "$p")/version" 2>/dev/null)
    if [ -x "$p" ] && { [ ! -d "$COMPAT/pfx/drive_c" ] || [ "$(cat "$COMPAT/otx_proton" 2>/dev/null)" != "$v" ]; }; then
        msg 'preparando o prefixo do Proton'
        mkdir -p "$COMPAT"
        STEAM_COMPAT_DATA_PATH=$COMPAT STEAM_COMPAT_CLIENT_INSTALL_PATH=${STEAM_COMPAT_CLIENT_INSTALL_PATH:-$HOME/.local/share/Steam} \
            "$p" run cmd.exe /c exit >> "$LOG" 2>&1 && printf '%s' "$v" > "$COMPAT/otx_proton"
    fi
    if [ -d "$COMPAT/pfx/drive_c" ]; then WINE_PREFIXO=$COMPAT/pfx; else WINE_PREFIXO=$R/out/wineprefix; mkdir -p "$WINE_PREFIXO"; fi
}
prefixo

# ---------------------------------------------------------------------------- 1. ferramentas
F=${OTX_FERR:-${GOWA_FERR:-$HOME/.local/share/otavix/ferr}}
SDK=$F/x360/rexglue-sdk-$SDK_VERSAO
LLVM=$F/llvm23
# baixa um .deb do Debian (o pool atual e o arquivo de versões antigas) e põe em libextra as bibliotecas pedidas
deb_libs() {   # nome sha256 caminho_no_pool bibliotecas...
    local d=$1 h=$2 p=$3 m; shift 3
    for m in https://deb.debian.org/debian/pool/main https://archive.debian.org/debian/pool/main; do
        baixar_ferr "$m/$p/$d" "$d" "$h" && break
    done
    confere "$h" "$d" || return 1
    python3 -I - "$d" libextra "$@" <<'EOF' || { rm -f "$d"; return 1; }
import io, os, sys, tarfile
deb, dest, nomes = sys.argv[1], sys.argv[2], sys.argv[3:]
b = open(deb, 'rb').read()
if b[:8] != b'!<arch>\n':
    sys.exit('não é um .deb')
i, dados = 8, None
while i + 60 <= len(b):
    nome, tam = b[i:i + 16].decode().strip().rstrip('/'), int(b[i + 48:i + 58])
    if nome.startswith('data.tar'):
        dados = b[i + 60:i + 60 + tam]
    i += 60 + tam + (tam & 1)
if dados is None:
    sys.exit('o .deb não tem data.tar')
with tarfile.open(fileobj=io.BytesIO(dados)) as t:
    membros = {os.path.normpath(m.name): m for m in t.getmembers()}
    for n in nomes:
        c = os.path.normpath('./usr/lib/x86_64-linux-gnu/' + n)
        for _ in range(8):
            m = membros.get(c)
            if m is None or not m.issym():
                break
            c = os.path.normpath(os.path.join(os.path.dirname(c), m.linkname))
        if m is None or not m.isfile():
            sys.exit(f'{n} não está no .deb')
        with open(os.path.join(dest, n + '.tmp'), 'wb') as f:
            f.write(t.extractfile(m).read())
        os.replace(os.path.join(dest, n + '.tmp'), os.path.join(dest, n))
EOF
    rm -f "$d"
}
libxml_debian() {
    deb_libs libxml2_2.9.10+dfsg-6.7+deb11u4_amd64.deb $SHA_DEB_LIBXML2 libx/libxml2 libxml2.so.2 &&
    deb_libs libicu67_67.1-7_amd64.deb $SHA_DEB_ICU67 i/icu libicuuc.so.67 libicudata.so.67
}
# o que falta a um programa do LLVM (ldd), com as bibliotecas de libextra
falta_lib() { LD_LIBRARY_PATH=$F/libextra ldd "$1" 2>/dev/null | grep 'not found' | awk '{print $1}' | tr '\n' ' '; }
ferramentas() {
    mkdir -p "$F"; cd "$F" || falha "não deu para criar $F"
    # a pasta das ferramentas é a mesma para os ports do Ascension, do PSP, do PS2 e do 360: duas gerações ao mesmo
    # tempo baixariam o mesmo arquivo juntas (o report 1450 entre ports). Uma espera a outra só aqui, onde não roda
    # wine (o wineserver herdaria a trava)
    exec 9>"$F/.trava"
    if command -v flock >/dev/null 2>&1 && ! flock -n 9; then
        msg 'outra geração está baixando as ferramentas: esperando ela terminar'
        flock 9
    fi
    if [ ! -x llvm23/bin/clang ] || [ ! -e llvm23/bin/lld-link ]; then
        msg "baixando o LLVM $LLVM_VERSAO para Linux (2 GB; o mesmo compilador do port no Windows)"
        rm -rf llvm23 llvm23.tmp
        # só o que a compilação do port usa: o compilador, o linker, o arquivador e os cabeçalhos do próprio compilador
        baixar_ferr "https://github.com/llvm/llvm-project/releases/download/llvmorg-$LLVM_VERSAO/LLVM-$LLVM_VERSAO-Linux-X64.tar.xz" llvm23.tar.xz $SHA_LLVM23 &&
            mkdir -p llvm23.tmp &&
            msg 'extraindo o LLVM ...' &&
            tar -C llvm23.tmp --strip-components=1 --wildcards -xJf llvm23.tar.xz \
                '*/bin/clang' '*/bin/clang++' '*/bin/clang-[0-9]*' '*/bin/lld' '*/bin/lld-link' '*/bin/ld.lld' \
                '*/bin/llvm-ar' '*/bin/llvm-ranlib' '*/bin/llvm-rc' '*/lib/clang/*' >> "$LOG" 2>&1 &&
            [ -x llvm23.tmp/bin/clang ] && mv llvm23.tmp llvm23 && rm -f llvm23.tar.xz ||
            { rm -rf llvm23.tar.xz llvm23.tmp llvm23; falha 'o LLVM não baixou (confira a internet e o espaço livre)'; }
    fi
    [ -x cmake/bin/cmake ] || { msg 'baixando o CMake'; baixar_ferr https://github.com/Kitware/CMake/releases/download/v3.31.6/cmake-3.31.6-linux-x86_64.tar.gz cmake.tgz $SHA_CMAKE && mkdir -p cmake && tar -C cmake --strip-components=1 -xzf cmake.tgz && rm cmake.tgz || { rm -rf cmake.tgz cmake; falha 'o CMake não baixou'; }; }
    [ -x ninja ] || { msg 'baixando o Ninja'; baixar_ferr https://github.com/ninja-build/ninja/releases/download/v1.12.1/ninja-linux.zip ninja.zip $SHA_NINJA && python3 -I -c "import zipfile;zipfile.ZipFile('ninja.zip').extractall('.')" && chmod +x ninja && rm ninja.zip || { rm -f ninja.zip ninja; falha 'o Ninja não baixou'; }; }
    [ -x xwin ] || { msg 'baixando o xwin'; baixar_ferr https://github.com/Jake-Shadle/xwin/releases/download/0.10.0/xwin-0.10.0-x86_64-unknown-linux-musl.tar.gz xwin.tgz $SHA_XWIN && tar --strip-components=1 -xzf xwin.tgz && rm xwin.tgz || { rm -f xwin.tgz xwin; falha 'o xwin não baixou'; }; }
    [ -d winsdk/crt/include ] || { msg 'baixando o CRT e o Windows SDK da Microsoft (licença da Microsoft aceita, como no Visual Studio)'; ./xwin --accept-license --arch x86_64 splat --output winsdk >> "$LOG" 2>&1 || falha 'o xwin não baixou o SDK'; }
    # o lld e o clang do LLVM oficial podem querer a libxml2.so.2 (ICU 67), que distros novas não têm: a cópia do
    # runtime da Steam, a do sistema ou, sem nenhuma, a do Debian 11 (report 1522 do Ascension)
    mkdir -p libextra
    if [ -n "$(falta_lib llvm23/bin/lld)$(falta_lib llvm23/bin/clang)" ]; then
        local rt l s
        rt=$(ls -d "$HOME"/.local/share/Steam/steamrt64/steam-runtime-steamrt/steamrt3c_platform_*/files/lib/x86_64-linux-gnu \
                   "$HOME"/.local/share/Steam/steamapps/common/SteamLinuxRuntime_sniper/sniper_platform_*/files/lib/x86_64-linux-gnu \
                   "$HOME"/.steam/root/steamrt64/steam-runtime-steamrt/steamrt3c_platform_*/files/lib/x86_64-linux-gnu \
                   "$HOME"/.var/app/com.valvesoftware.Steam/.local/share/Steam/steamrt64/steam-runtime-steamrt/steamrt3c_platform_*/files/lib/x86_64-linux-gnu \
                   2>/dev/null | head -1)
        for l in libxml2.so.2 libicuuc.so.67 libicudata.so.67; do
            [ -e libextra/$l ] && continue
            s=$(ls "$rt"/$l* /usr/lib/$l* /usr/lib64/$l* /usr/lib/x86_64-linux-gnu/$l* 2>/dev/null | head -1)
            [ -n "$s" ] && cp -L "$s" libextra/$l
        done
        if [ -n "$(falta_lib llvm23/bin/lld)$(falta_lib llvm23/bin/clang)" ]; then
            msg 'baixando a libxml2 2.9 e a ICU 67 do Debian (o LLVM oficial precisa delas)'
            libxml_debian || msg 'a libxml2 do Debian não baixou'
        fi
        [ -z "$(falta_lib llvm23/bin/lld)$(falta_lib llvm23/bin/clang)" ] ||
            falha "o LLVM precisa de: $(falta_lib llvm23/bin/lld)$(falta_lib llvm23/bin/clang)(instale o libxml2 2.9 a 2.13 da sua distro, ou abra a Steam uma vez e gere de novo)"
    fi
    # o SDK (Otavix Engine 360): o mesmo pacote do Windows, conferido pelo sha256
    if [ ! -f "$SDK/bin/rexglue.exe" ]; then
        mkdir -p x360; local zip=x360/rexglue-sdk-$SDK_VERSAO.zip u ok=''
        for u in $SDK_URLS; do
            msg "baixando a Otavix Engine 360 ($SDK_VERSAO)"
            baixar_ferr "$u" "$zip" "$SDK_SHA" && { ok=1; break; }
            msg "não veio de $u"
        done
        [ -n "$ok" ] || falha 'não deu para baixar o SDK de nenhum endereço (veja a internet)'
        rm -rf x360/sdk.tmp; mkdir -p x360/sdk.tmp
        extrair_zip "$zip" x360/sdk.tmp >> "$LOG" 2>&1 || { rm -rf x360/sdk.tmp; falha 'o SDK baixou inteiro, mas não foi extraído (confira o espaço livre)'; }
        rm -rf "$SDK"; mv x360/sdk.tmp/win-amd64 "$SDK" && rm -rf x360/sdk.tmp "$zip" || falha 'o SDK baixado não tem a pasta win-amd64'
    fi
    exec 9>&-
    cd "$R" || exit 1
}
# ---------------------------------------------------------------------------- 2. jogo: a escolha (antes das ferramentas)
# conferida antes de baixar as ferramentas (reports 1536, 1538 e 1539: um disco de PS3 e uma pasta vazia só eram ditos
# depois de um minuto de downloads): as mesmas mensagens da etapa, em um segundo
ISO_TXT=$OUT/iso.txt
if [ -n "$ISO" ]; then
    [ -e "$ISO" ] || falha "a .iso (ou a pasta do jogo) não existe: $ISO"
    ISO=$(realpath "$ISO")
    # uma pasta escolhida no lugar da .iso: a única .iso dela, ou o jogo extraído do disco (o ajudante explica o resto)
    aj iso "$ISO"
    ISO=$(echo "$AJ_RESTO" | tail -1)
    # a .iso escolhida de novo (movida, ou outra cópia): conferida de novo; a tradução e a compilação ficam (o mesmo
    # default.xex, que a conferência garante)
    if [ -f "$ISO_TXT" ] && [ "$(head -1 "$ISO_TXT")" != "$ISO" ]; then
        msg "a .iso mudou: $ISO"
        rm -f "$OUT/2_jogo.ok" "$OUT/5_jogar.ok"
    fi
fi
if [ ! -f "$OUT/2_jogo.ok" ] || { [ -n "$DE" ] && [ ! "2_jogo" \< "$DE" ]; }; then
    [ -n "$ISO" ] || falha 'falta a .iso do jogo (--iso)'
fi

# feito antes, mas as ferramentas que este gerador quer não estão lá (um SDK novo, uma pasta apagada): de novo
if [ ! -f "$SDK/bin/rexglue.exe" ] || [ ! -x "$LLVM/bin/clang" ] || [ ! -d "$F/winsdk/crt/include" ] || [ ! -x "$F/cmake/bin/cmake" ] || [ ! -x "$F/ninja" ]; then
    rm -f "$OUT/1_ferramentas.ok"
fi
etapa 1_ferramentas ferramentas

# ---------------------------------------------------------------------------- 2. jogo
jogo() {
    [ -n "$ISO" ] || falha 'falta a .iso do jogo (--iso)'
    mkdir -p "$R/assets"
    aj xex "$ISO" "$R/assets/default.xex" "$JOGO_TXT"
    printf '%s\n' "$ISO" > "$ISO_TXT"
}
etapa 2_jogo jogo
[ -n "$ISO" ] || ISO=$(head -1 "$ISO_TXT" 2>/dev/null)

# as DLC do jogo (config/jogo.txt dlc=sim), achadas ao lado da .iso a cada vez que isto roda; nada delas é necessário
if grep -q '^dlc=sim' "$JOGO_TXT" && [ -n "$ISO" ]; then
    python3 -I -X utf8 "$AJ" dlc "$ISO" "$R" "$JOGO_TXT" 2>&1 | tee -a "$LOG" | grep -a '^\[gerar\] ' || true
fi

# o SDK mudou desde a última tradução (uma engine nova): tradução, compilação e o jogar.sh de novo
SDK_TXT=$OUT/sdk.txt
if [ "$(head -1 "$SDK_TXT" 2>/dev/null)" != "$SDK_VERSAO" ]; then
    [ -f "$OUT/3_traducao.ok" ] && msg "o SDK mudou ($(head -1 "$SDK_TXT") -> $SDK_VERSAO): tradução e compilação de novo"
    rm -f "$OUT/3_traducao.ok" "$OUT/4_compilar.ok" "$OUT/5_jogar.ok"
    echo "$SDK_VERSAO" > "$SDK_TXT"
fi

# a .iso conferida inteira uma vez com as cópias conhecidas do disco (iso_ref): só avisa, nada para por ela
CONF=$OUT/iso_conferida.txt
if grep -q '^iso_ref=' "$JOGO_TXT" && [ -f "$ISO" ] && [ "$(head -1 "$CONF" 2>/dev/null)" != "$ISO" ]; then
    python3 -I -X utf8 "$AJ" conferir "$ISO" "$JOGO_TXT" "$CONF" 2>&1 | tee -a "$LOG" | grep -a '^\[gerar\] ' ||
        msg 'não foi possível conferir a .iso inteira; seguindo'
fi

# ---------------------------------------------------------------------------- o tradutor e o compilador
# o rexglue.exe pelo wine: os caminhos de Linux nos argumentos viram os do drive Z:, e o arquivo de dependências que
# ele escreve volta a ter caminhos de Linux (senão o ninja refaria a tradução a cada compilação)
REXW=$OUT/rexglue-wine.sh
cat > "$REXW" <<EOF
#!/bin/bash
# Gerado pelo scripts/linux/gerar.sh: o tradutor do SDK (rexglue.exe) pelo wine.
# a libxml2 e a ICU do libextra (para o lld, pelo LD_LIBRARY_PATH da compilação) não entram no wine do Proton
unset LD_LIBRARY_PATH
export WINEPREFIX=$WINE_PREFIXO WINEDEBUG=\${WINEDEBUG:--all} WINEDLLOVERRIDES="d3d12,d3d12core,dxgi=n,b"
a=()
for x in "\$@"; do case "\$x" in /*) a+=("Z:\$(printf '%s' "\$x" | tr / '\\\\')") ;; *) a+=("\$x") ;; esac; done
"$WINE" "$SDK/bin/rexglue.exe" "\${a[@]}"
e=\$?
python3 -I "$AJ" depfile "$R/generated/default/codegen.d"
exit \$e
EOF
chmod +x "$REXW"

# o arquivo de toolchain: o clang do LLVM 23 mirando o Windows x64 (o mesmo alvo do clang++.exe do Windows), com o CRT
# e o Windows SDK do xwin como cabeçalhos de sistema e as bibliotecas deles
TOOLCHAIN=$OUT/windows-cruzado.cmake
W=$F/winsdk
cat > "$TOOLCHAIN" <<EOF
# Gerado pelo scripts/linux/gerar.sh: compilar o port (Windows x64) no Linux, para rodar pelo Proton.
set(CMAKE_SYSTEM_NAME Windows)
set(CMAKE_SYSTEM_VERSION 10.0)
set(CMAKE_SYSTEM_PROCESSOR AMD64)
set(CMAKE_C_COMPILER "$LLVM/bin/clang")
set(CMAKE_CXX_COMPILER "$LLVM/bin/clang++")
set(CMAKE_C_COMPILER_TARGET x86_64-pc-windows-msvc)
set(CMAKE_CXX_COMPILER_TARGET x86_64-pc-windows-msvc)
set(CMAKE_LINKER "$LLVM/bin/lld-link")
set(CMAKE_AR "$LLVM/bin/llvm-ar")
set(CMAKE_RANLIB "$LLVM/bin/llvm-ranlib")
set(CMAKE_RC_COMPILER "$LLVM/bin/llvm-rc")
# a versão do MSVC que o clang simula: a do CRT e do STL do xwin (14.44, o mesmo do Visual Studio 2022 17.14 com que o
# SDK e o port são compilados no Windows); sem isto o clang do Linux diz 19.33 e o STL e o simde mudam de caminho.
# Os cabeçalhos do Windows DEPOIS dos do próprio clang (-idirafter), como no Windows: lá o clang põe os do Visual Studio
# depois dos dele. Com -isystem, o mmintrin.h do MSVC (o __m64 como union) passava na frente do do clang e o simde não
# compilava ("address argument to nontemporal builtin ... union __m64"). Antes deles, os links com a grafia do código
# (gerar_linux.py caixa: o Linux diferencia maiúsculas)
set(_inc "-fms-compatibility-version=19.44 -idirafter $OUT/caixa -idirafter $W/crt/include -idirafter $W/sdk/include/ucrt -idirafter $W/sdk/include/um -idirafter $W/sdk/include/shared -idirafter $W/sdk/include/winrt")
set(CMAKE_C_FLAGS_INIT "\${_inc}")
set(CMAKE_CXX_FLAGS_INIT "\${_inc}")
# o lld-link, como no Windows (lá o CMake já o escolhe; aqui, sem ele, o clang procuraria o link.exe do Visual Studio)
set(_lib "-fuse-ld=lld -L$W/crt/lib/x86_64 -L$W/sdk/lib/um/x86_64 -L$W/sdk/lib/ucrt/x86_64")
set(CMAKE_EXE_LINKER_FLAGS_INIT "\${_lib}")
set(CMAKE_SHARED_LINKER_FLAGS_INIT "\${_lib}")
set(CMAKE_MODULE_LINKER_FLAGS_INIT "\${_lib}")
# o xwin não traz as bibliotecas de depuração (msvcrtd.lib): os testes do CMake compilam em Release
set(CMAKE_TRY_COMPILE_CONFIGURATION Release)
# nada do Linux entra na busca de bibliotecas e cabeçalhos (o SDK do port entra pelo CMAKE_PREFIX_PATH)
set(CMAKE_FIND_ROOT_PATH "$W;$SDK")
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE BOTH)
EOF

# ---------------------------------------------------------------------------- 3. tradução
traducao() {
    ( cd "$R" && ex "$REXW" codegen "$R/${PROJETO}_manifest.toml" ) || exit 1
    # as seções atômicas do código traduzido travadas pelo endereço, não pela trava global do runtime (guest_lock.h)
    ex python3 -I "$R/scripts/reservas.py" "$R/generated/default"
}
etapa 3_traducao traducao

# ---------------------------------------------------------------------------- 4. compilação
BUILD=$R/out/build/linux-win64
EXE=$BUILD/$PROJETO.exe
limpa_cmake() { rm -rf "$1/CMakeCache.txt" "$1/CMakeFiles" "$1/build.ninja" "$1/.ninja_deps" "$1/.ninja_log" "$1/cmake_install.cmake"; }
compilar() {
    # o lld/clang do LLVM oficial podem querer a libxml2 de libextra
    export LD_LIBRARY_PATH="$F/libextra${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
    # arquivos com data no futuro (um zip guarda a hora local de quem o fez) deixariam o build.ninja sempre velho
    local futuros; futuros=$(find "$SDK" "$R/generated" "$R/src" "$R/config" "$R/CMakeLists.txt" "$R/port.cmake" -newermt '+1 minute' -type f 2>/dev/null)
    if [ -n "$futuros" ]; then
        echo "$futuros" | while IFS= read -r a; do touch "$a"; done
        echo "$(echo "$futuros" | wc -l) arquivo(s) com data no futuro: datados de agora" >> "$LOG"
    fi
    # configurada de novo (o SDK ou o compilador podem ter mudado), o resto da pasta fica: os objetos ainda bons são
    # reaproveitados. Uma build configurada em outra pasta (o port foi movido) compila do zero aqui
    local antigo; antigo=$(sed -n 's/^CMAKE_CACHEFILE_DIR:INTERNAL=//p' "$BUILD/CMakeCache.txt" 2>/dev/null | head -1)
    if [ -n "$antigo" ] && [ "$(realpath -m "$antigo")" != "$(realpath -m "$BUILD")" ]; then
        msg "a compilação anterior foi feita em outra pasta ($antigo): compilando do zero aqui"
        rm -rf "$BUILD"
    fi
    rm -rf "$BUILD/CMakeCache.txt" "$BUILD/CMakeFiles"
    rm -rf "$OUT/caixa"; mkdir -p "$OUT/caixa"
    ex python3 -I "$AJ" caixa "$OUT/caixa" "$F/winsdk" "$SDK/include" "$R/src" "$R/generated"
    msg "compilando com $JOBS núcleo(s) em paralelo (pode levar de 15 minutos a mais de uma hora na primeira vez)"
    ex "$F/cmake/bin/cmake" -S "$R" -B "$BUILD" -G Ninja "-DCMAKE_MAKE_PROGRAM=$F/ninja" \
        "-DCMAKE_TOOLCHAIN_FILE=$TOOLCHAIN" -DCMAKE_BUILD_TYPE=Release "-DCMAKE_PREFIX_PATH=$SDK" \
        -DPORT_CPU_NATIVO=ON "-DPORT_REXGLUE_WINE=$REXW"
    if ! ( cd "$BUILD" && ex "$F/ninja" -j "$JOBS" ); then exit 1; fi
    [ -f "$EXE" ] || falha "a compilação não gerou o $PROJETO.exe"
}
etapa 4_compilar compilar

# ---------------------------------------------------------------------------- 5. pronto
jogar() {
    [ -f "$EXE" ] || falha "o executável não foi gerado (rode com --de 4_compilar)"
    if [ -z "${OTX_WINE:-}" ] && ! wine_do_proton "$WINE"; then
        falha "o jogo precisa de um Proton (ele traz o vkd3d-proton, o Direct3D 12 que o jogo usa) e só achei o wine do sistema ($WINE). Instale na Steam o \"Proton Experimental\" ou o GE-Proton, abra a Steam uma vez e gere de novo. (Quem já tem um wine com o vkd3d-proton pode apontar OTX_WINE para ele.)"
    fi
    cat > "$R/jogar.sh" <<EOF
#!/bin/bash
# Gerado pelo scripts/linux/gerar.sh: $TITULO, o port lendo a .iso direto (out/gerar_linux/iso.txt), pelo Proton.
# Opções: opcoes.toml aqui, ou --nome valor. Saves em saves/. Log em out/jogo.log.
# O prefixo é criado uma vez pelo script do Proton (que instala o vkd3d-proton e o DXVK); o jogo roda pelo wine dele.
R=\$(cd "\$(dirname "\$0")" && pwd)
W=\${OTX_WINE:-$WINE}
P=\$(dirname "\$(dirname "\$(dirname "\$W")")")/proton
z() { printf 'Z:%s' "\$(printf '%s' "\$1" | tr / '\\\\')"; }
ISO=\$(head -1 "\$R/out/gerar_linux/iso.txt")
[ -e "\$ISO" ] || { echo "A .iso não está mais em \$ISO. Gere de novo escolhendo a .iso."; exit 1; }
export STEAM_COMPAT_DATA_PATH=\${OTX_COMPAT:-\$R/out/proton} STEAM_COMPAT_CLIENT_INSTALL_PATH=\${STEAM_COMPAT_CLIENT_INSTALL_PATH:-\$HOME/.local/share/Steam}
mkdir -p "\$STEAM_COMPAT_DATA_PATH" "\$R/out" "\$R/saves" "\$R/cache"
# de novo quando o Proton muda de versão (o Experimental se atualiza na mesma pasta): o script dele atualiza o DXVK e o
# vkd3d-proton do prefixo; a versão da última vez fica em otx_proton
V=\$(cat "\$(dirname "\$P")/version" 2>/dev/null)
if [ -x "\$P" ] && { [ ! -d "\$STEAM_COMPAT_DATA_PATH/pfx/drive_c" ] || [ "\$(cat "\$STEAM_COMPAT_DATA_PATH/otx_proton" 2>/dev/null)" != "\$V" ]; }; then
    "\$P" run cmd.exe /c exit >/dev/null 2>&1 && printf '%s' "\$V" > "\$STEAM_COMPAT_DATA_PATH/otx_proton"
fi
if [ -d "\$STEAM_COMPAT_DATA_PATH/pfx/drive_c" ]; then export WINEPREFIX=\$STEAM_COMPAT_DATA_PATH/pfx; else export WINEPREFIX=\$R/out/wineprefix; fi
export WINEDEBUG=\${WINEDEBUG:--all} WINEDLLOVERRIDES="d3d12,d3d12core,dxgi=n,b"
export PORT_OPCOES=\$(z "\$R/opcoes.toml")
cd "\$R/out/build/linux-win64" && exec "\$W" $PROJETO.exe --game_data_root "\$(z "\$R/assets")" --iso "\$(z "\$ISO")" \\
    --user_data_root "\$(z "\$R/saves")" --cache_root "\$(z "\$R/cache")" "\$@" > "\$R/out/jogo.log" 2>&1
EOF
    chmod +x "$R/jogar.sh"
}
# o jogar.sh guarda o wine com que foi feito: com outro wine achado agora (um Proton instalado depois), ele se refaz
# e se é de antes da atualização do prefixo quando o Proton muda de versão (sem "otx_proton")
{ grep -qF "W=\${OTX_WINE:-$WINE}" "$R/jogar.sh" && grep -q otx_proton "$R/jogar.sh"; } 2>/dev/null || rm -f "$OUT/5_jogar.ok"
etapa 5_jogar jogar
msg "pronto: $R/jogar.sh"
