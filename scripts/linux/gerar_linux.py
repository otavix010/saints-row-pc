"""The Linux generator's helper (scripts/linux/gerar.sh): what gerar.ps1 does with .NET, here with Python's standard
library alone (python3 -I; SteamOS's Python takes no packages). The messages are the Windows generator's, word for
word where they apply, so the launcher shows the player the same thing on both systems. A failure prints
"ERRO: <message>" (gerar.sh shows it) and ends with 1.

    gerar_linux.py iso <a .iso or a folder>                         the image (or the extracted game) the player meant
    gerar_linux.py xex <.iso or extracted folder> <out default.xex> <config/jogo.txt>
    gerar_linux.py conferir <.iso> <config/jogo.txt> <out iso_conferida.txt>
    gerar_linux.py dlc <.iso or folder> <port folder> <config/jogo.txt>
    gerar_linux.py depfile <generated/default/codegen.d>            the translator's paths (Z:\\...) as Linux ones
"""
import hashlib
import os
import re
import struct
import subprocess
import sys
import zipfile
from pathlib import Path


class Erro(Exception):
    pass


def msg(t):
    print(f'[gerar] {t}', flush=True)


def ler_jogo(caminho):
    jogo = {}
    for linha in Path(caminho).read_text(encoding='utf-8-sig').splitlines():
        m = re.match(r'^\s*([a-z0-9_]+)\s*=\s*(.*?)\s*$', linha)
        if m:
            jogo[m.group(1)] = m.group(2)
    return jogo


# ------------------------------------------------------------------------------------------- AES-128 (decryption)
# The XEX's session key and image are AES-128 (ECB for the key, CBC with a zero IV for the image): FIPS-197's inverse
# cipher, tables built at start. Only for a default.xex that is not the port's (described, never changed).
def _aes_tabelas():
    sbox = [0] * 256
    p = q = 1
    while True:
        p = p ^ ((p << 1) & 0xFF) ^ (0x1B if p & 0x80 else 0)
        q ^= q << 1
        q ^= q << 2
        q ^= q << 4
        q &= 0xFF
        if q & 0x80:
            q ^= 0x09
        x = q ^ ((q << 1 | q >> 7) & 0xFF) ^ ((q << 2 | q >> 6) & 0xFF) ^ ((q << 3 | q >> 5) & 0xFF) ^ ((q << 4 | q >> 4) & 0xFF)
        sbox[p] = x ^ 0x63
        if p == 1:
            break
    sbox[0] = 0x63
    inv = [0] * 256
    for i, v in enumerate(sbox):
        inv[v] = i
    return sbox, inv


_SBOX, _INV_SBOX = _aes_tabelas()


def _xt(a):
    return ((a << 1) ^ 0x1B) & 0xFF if a & 0x80 else a << 1


def _mul(a, b):
    r = 0
    while b:
        if b & 1:
            r ^= a
        a = _xt(a)
        b >>= 1
    return r


_M9 = [_mul(i, 9) for i in range(256)]
_M11 = [_mul(i, 11) for i in range(256)]
_M13 = [_mul(i, 13) for i in range(256)]
_M14 = [_mul(i, 14) for i in range(256)]


def _expandir(chave):
    w = [list(chave[i:i + 4]) for i in range(0, 16, 4)]
    rcon = 1
    for i in range(4, 44):
        t = list(w[i - 1])
        if i % 4 == 0:
            t = [_SBOX[b] for b in t[1:] + t[:1]]
            t[0] ^= rcon
            rcon = _xt(rcon)
        w.append([a ^ b for a, b in zip(w[i - 4], t)])
    return [sum(w[r * 4:r * 4 + 4], []) for r in range(11)]


def _decifrar_bloco(rk, b):
    s = [x ^ y for x, y in zip(b, rk[10])]
    for r in range(9, -1, -1):
        # InvShiftRows (state column-major: s[c*4 + row])
        s = [s[((c - row) % 4) * 4 + row] for c in range(4) for row in range(4)]
        s = [_INV_SBOX[x] for x in s]
        s = [x ^ y for x, y in zip(s, rk[r])]
        if r:
            t = []
            for c in range(4):
                a0, a1, a2, a3 = s[c * 4:c * 4 + 4]
                t += [_M14[a0] ^ _M11[a1] ^ _M13[a2] ^ _M9[a3], _M9[a0] ^ _M14[a1] ^ _M11[a2] ^ _M13[a3],
                      _M13[a0] ^ _M9[a1] ^ _M14[a2] ^ _M11[a3], _M11[a0] ^ _M13[a1] ^ _M9[a2] ^ _M14[a3]]
            s = t
    return bytes(s)


def aes_ecb_decifrar(chave, dados):
    rk = _expandir(chave)
    return b''.join(_decifrar_bloco(rk, dados[i:i + 16]) for i in range(0, len(dados) - len(dados) % 16, 16))


def aes_cbc_decifrar(chave, dados):
    rk = _expandir(chave)
    saida = bytearray()
    antes = bytes(16)
    for i in range(0, len(dados) - len(dados) % 16, 16):
        bloco = dados[i:i + 16]
        saida += bytes(x ^ y for x, y in zip(_decifrar_bloco(rk, bloco), antes))
        antes = bloco
    return bytes(saida)


# ------------------------------------------------------------------------------------------- disc images (XDVDFS)
MARCA = b'MICROSOFT*XBOX*MEDIA'
GB = 1024 ** 3


def achar_xdvdfs(f, tamanho):
    # the volume descriptor at every sector of the first 512 MB, read in 8 MB blocks
    bloco = 8 * 1024 * 1024
    fim = min(tamanho, 0x20000000 + 0x10000)
    p = 0x10000
    while p < fim:
        f.seek(p)
        buf = f.read(bloco + 20)
        if len(buf) < 20:
            break
        i = buf.find(MARCA)
        while i >= 0:
            if (p + i) % 2048 == 0:
                return p + i - 0x10000
            i = buf.find(MARCA, i + 1)
        p += bloco
    return None


def outro_console(f, tamanho):
    if tamanho < 0x8800:
        return None
    f.seek(0x800)
    s1 = f.read(2048).decode('latin-1')
    f.seek(0x8000)
    pvd = f.read(2048).decode('latin-1')
    iso9660 = len(pvd) == 2048 and pvd[1:6] == 'CD001'
    sistema = pvd[8:40].strip() if iso9660 else ''
    volume = pvd[40:72].strip() if iso9660 else ''
    if s1.startswith('PlayStation3') or volume == 'PS3VOLUME':
        m = re.match(r'^[A-Z]{4}-?\d{5}', s1[16:32].strip('\0 ')) if s1.startswith('PlayStation3') else None
        return 'um disco de PlayStation 3' + (f' ({m.group(0)})' if m else '')
    if sistema == 'PSP GAME':
        return 'um disco de PSP (UMD)'
    if sistema == 'PLAYSTATION':
        return 'um disco de PlayStation 2' if tamanho > 800 * 1024 * 1024 else 'um disco de PlayStation'
    return None


def explicar_iso(f, tamanho, iso):
    gb = f'{tamanho / GB:.2f}'.replace('.', ',')
    f.seek(0)
    cab = f.read(8)
    tipo = None
    if cab.startswith(b'Rar!'):
        tipo = 'um arquivo .rar'
    elif cab[:3] == b'\x37\x7a\xbc':
        tipo = 'um arquivo .7z'
    elif cab.startswith(b'PK'):
        tipo = 'um arquivo .zip'
    elif cab.startswith(b'CISO') or cab.startswith(b'ZISO'):
        tipo = 'uma imagem comprimida (CSO/ZSO)'
    texto = f'não é uma imagem de disco do Xbox 360: {iso} ({gb} GB).'
    if tipo:
        return f'{texto} É {tipo} com o nome trocado para .iso: extraia-o primeiro e escolha a .iso de dentro.'
    outro = outro_console(f, tamanho)
    if outro:
        return f'{texto} É {outro}; este port é feito a partir do disco de Xbox 360 do jogo: escolha a .iso do Xbox 360.'
    if tamanho < 6 * GB:
        return f'{texto} É menor que um disco de Xbox 360 completo (7 a 8 GB): o download pode estar incompleto.'
    return f'{texto} Não achamos o sistema de arquivos do disco; o download pode estar incompleto ou corrompido, ou não ser uma cópia do disco (GOD/XBLA não servem).'


def achar_base(f, tamanho):
    # where the XDVDFS file system starts, or None: the known layouts first, then any sector in the first 512 MB
    for b in (0, 0x18300000, 0xFD90000, 0x2080000, 0xFB20, 0x20600):
        if b + 0x10000 + 28 > tamanho:
            continue
        f.seek(b + 0x10000)
        if f.read(20) == MARCA:
            return b
    return achar_xdvdfs(f, tamanho)


def ler_xex(iso, destino):
    if os.path.isdir(iso):
        Path(destino).write_bytes(Path(iso, 'default.xex').read_bytes())
        return
    tamanho = os.path.getsize(iso)
    with open(iso, 'rb') as f:
        base = achar_base(f, tamanho)
        if base is None:
            raise Erro(explicar_iso(f, tamanho, iso))
        f.seek(base + 0x10000 + 20)
        raiz_setor, raiz_tam = struct.unpack('<II', f.read(8))
        f.seek(base + raiz_setor * 2048)
        d = f.read(raiz_tam)
        # the root directory is a binary tree of entries: left, right (in dwords), sector, size, attributes, name
        pilha, vistos, xbe = [0], set(), False
        while pilha:
            o = pilha.pop()
            if o in vistos or o + 14 > len(d):
                continue
            vistos.add(o)
            esq, dirt, setor, tam = struct.unpack_from('<HHII', d, o)
            if esq == 0xFFFF and dirt == 0xFFFF:
                continue
            nome = d[o + 14:o + 14 + d[o + 13]].decode('ascii', 'replace')
            if nome.lower() == 'default.xbe':
                xbe = True
            if nome.lower() == 'default.xex':
                f.seek(base + setor * 2048)
                with open(destino, 'wb') as s:
                    falta = tam
                    while falta > 0:
                        b = f.read(min(falta, 1024 * 1024))
                        if not b:
                            raise Erro('a .iso acabou antes do default.xex')
                        s.write(b)
                        falta -= len(b)
                return
            if esq:
                pilha.append(esq * 4)
            if dirt:
                pilha.append(dirt * 4)
        if xbe:
            raise Erro(f'não é uma imagem de disco do Xbox 360: {iso}. É um disco do Xbox original (tem default.xbe, não default.xex); este port é feito a partir do disco de Xbox 360 do jogo: escolha a .iso do Xbox 360.')
        raise Erro(f'a .iso não tem default.xex: {iso}')


def versao_txt(v):
    return f'{v >> 28}.{(v >> 24) & 0xF}.{(v >> 8) & 0xFFFF}.{v & 0xFF}'


def descrever_xex(xex, jogo):
    """What a default.xex that is not the port's says (format, version, title) and the SHA-1 of its decoded image."""
    d = Path(xex).read_bytes()
    u32 = lambda o: struct.unpack_from('>I', d, o)[0]
    u16 = lambda o: struct.unpack_from('>H', d, o)[0]
    info = {'linhas': [f'default.xex: {len(d)} bytes'], 'sha1_imagem': None, 'midia': None, 'versao': None}
    linhas = info['linhas']
    if len(d) < 0x18 or d[:4] != b'XEX2':
        linhas.append('não é um XEX2 (cabeçalho ' + d[:4].decode('ascii', 'replace') + ')')
        return info
    dados, seg, n = u32(8), u32(0x10), u32(0x14)
    formato = execu = None
    for i in range(n):
        if 0x18 + i * 8 + 8 > len(d):
            break
        chave, valor = u32(0x18 + i * 8), u32(0x18 + i * 8 + 4)
        if chave == 0x000003FF:
            formato = valor
        if chave == 0x00040006:
            execu = valor
    linhas.append(f'module_flags 0x{u32(4):08X}, dados em 0x{dados:X}')
    ver = lambda v: f'{versao_txt(v)} (0x{v:08X})'
    if execu and execu + 0x18 <= len(d):
        linhas.append(f'title_id {u32(execu + 0xC):08X}, media_id {u32(execu):08X}, versão {ver(u32(execu + 4))}, '
                      f'versão base {ver(u32(execu + 8))}, disco {d[execu + 0x12]}/{d[execu + 0x13]}')
        info['midia'] = f'{u32(execu):08X}'
        info['versao'] = u32(execu + 4)
    if seg + 0x160 <= len(d):
        linhas.append(f'imagem: {u32(seg + 4)} bytes, carregada em 0x{u32(seg + 0x110):08X}, image_flags 0x{u32(seg + 0x10C):08X}')
    if not formato or formato + 8 > len(d):
        linhas.append('sem FILE_FORMAT_INFO')
        return info
    cifra, comp = u16(formato + 4), u16(formato + 6)
    nome_comp = {0: 'sem compressão', 1: 'compressão básica', 2: 'compressão LZX', 3: 'delta (patch)'}.get(comp, str(comp))
    linhas.append(f'formato: {"cifrado" if cifra else "sem cifra"}, {nome_comp}')
    if comp > 1:
        linhas.append('hash da imagem: não calculado neste formato')
        return info
    try:
        corpo = d[dados:]
        claro = corpo
        if cifra:
            chave_cifrada = d[seg + 0x150:seg + 0x160]
            for console in (bytes([0x20, 0xB1, 0x85, 0xA5, 0x9D, 0x28, 0xFD, 0xC3, 0x40, 0x58, 0x3F, 0xBB, 0x08, 0x96, 0xBF, 0x91]), bytes(16)):
                sessao = aes_ecb_decifrar(console, chave_cifrada)
                claro = aes_cbc_decifrar(sessao, corpo) + corpo[len(corpo) - len(corpo) % 16:]
                if comp == 1 or claro[:2] == b'MZ':
                    break
        imagem = claro
        if comp == 1:
            blocos = (u32(formato) - 8) // 8
            partes, p = [], 0
            for b in range(blocos):
                dt, zt = u32(formato + 8 + b * 8), u32(formato + 12 + b * 8)
                dt = min(dt, len(claro) - p)
                partes.append(claro[p:p + dt])
                p += dt
                if zt > 0:
                    partes.append(bytes(zt))
            imagem = b''.join(partes)
        tam_imagem = u32(seg + 4)
        if tam_imagem > 0 and len(imagem) != tam_imagem:
            imagem = imagem[:tam_imagem].ljust(tam_imagem, b'\0')
        pe = 'MZ ok' if imagem[:2] == b'MZ' else 'sem MZ: chave ou formato desconhecido'
        h = hashlib.sha1(imagem).hexdigest()
        linhas.append(f'imagem decodificada: {len(imagem)} bytes, {pe}, SHA-1 {h}')
        info['sha1_imagem'] = h
        if jogo.get('sha1_imagem'):
            linhas.append('o código é o MESMO da versão do port (só o arquivo .xex foi regravado)' if h == jogo['sha1_imagem']
                          else f'o código é de outra edição (a do port: {jogo["sha1_imagem"]})')
    except Exception as e:  # noqa: BLE001 - described in the log, never fatal
        linhas.append(f'hash da imagem: falhou ({e})')
    return info


OUTROS = {'bcaec56eabad135071ee879b4bbcc6aa1e3362b8': "Asura's Wrath",
          '98bff97ab205fc9893bf49e8c79b26711f6b18db': "Dante's Inferno",
          'cdcbe29702fbf18e3e63002096d94d081cbf488f': 'DiRT 2',
          'c2646093ff3926141fcf4fd630e876873d1caece': 'Saints Row'}


def cmd_xex(iso, destino, jogo_txt):
    jogo = ler_jogo(jogo_txt)
    lido = destino + '.novo'
    ler_xex(iso, lido)
    sha = hashlib.sha1(Path(lido).read_bytes()).hexdigest()
    if sha != jogo['sha1_xex']:
        if sha in OUTROS:
            os.remove(lido)
            raise Erro(f'a .iso escolhida é do jogo {OUTROS[sha]}, não do {jogo["titulo"]}. Escolha a .iso do {jogo["titulo"]} ({jogo["versao"]}); a que foi escolhida serve no port do {OUTROS[sha]}.')
        try:
            info = descrever_xex(lido, jogo)
            for linha in info['linhas']:
                msg(f'xex: {linha}')
        except Exception as e:  # noqa: BLE001
            info = {'sha1_imagem': None, 'midia': None, 'versao': None}
            msg(f'xex: não foi possível descrever ({e})')
        if not (jogo.get('sha1_imagem') and info['sha1_imagem'] == jogo['sha1_imagem']):
            os.remove(lido)
            if (jogo.get('media_id') and jogo.get('versao_xex') and info['midia'] == jogo['media_id'] and
                    info['versao'] is not None and info['versao'] != int(jogo['versao_xex'], 0)):
                raise Erro(f'a .iso escolhida é do disco certo ({jogo["versao"]}), mas veio com a atualização do jogo embutida no default.xex (versão {versao_txt(info["versao"])}; a do disco é {versao_txt(int(jogo["versao_xex"], 0))}). Algumas cópias baixadas vêm assim, "com update". O port é feito a partir do executável original do disco: use uma .iso do disco original, sem a atualização embutida (o gerador confere a .iso inteira e avisa se ela é idêntica à cópia conhecida do disco).')
            raise Erro(f'este jogo não é a versão do port ({jogo["versao"]}, default.xex SHA-1 {jogo["sha1_xex"]}; a sua: {sha})')
        msg('o default.xex desta cópia foi regravado, mas o código é o mesmo da versão do port: aceito')
    os.replace(lido, destino)


# ------------------------------------------------------------------------------------------- the image the player meant
def achar_extraido(pasta):
    acima = pasta
    for _ in range(3):
        if not acima:
            break
        if os.path.isfile(os.path.join(acima, 'default.xex')):
            return [acima]
        pai = os.path.dirname(acima)
        acima = pai if pai != acima else ''
    return sorted({str(p.parent) for p in arquivos_ate(pasta, 2) if p.name == 'default.xex'})


def arquivos_ate(pasta, fundo):
    """The files of a folder and of its subfolders down to <fundo> levels (Get-ChildItem -Recurse -Depth)."""
    base = len(Path(pasta).parts)
    for raiz, dirs, nomes in os.walk(pasta):
        if len(Path(raiz).parts) - base >= fundo:
            dirs[:] = []
        for n in nomes:
            yield Path(raiz, n)


# the port's own folder picked in the disc field (reports 1562, 1563, 1564, 1589): a generated port keeps its copy of
# default.xex in its assets folder, which was taken for the game unpacked from its disc; a port's folder (or a file
# in it), or the folder that holds the ports, is said in the first words of the message, with what to pick instead
PORT = Path(__file__).resolve().parents[2]


def eh_port(d):
    return os.path.isfile(os.path.join(d, 'config', 'jogo.txt')) and any(Path(d).glob('*_manifest.toml'))


def port_que_contem(caminho):
    d = os.path.abspath(caminho)
    while True:
        if os.path.isdir(d) and eh_port(d):
            return d
        pai = os.path.dirname(d)
        if pai == d:
            return None
        d = pai


def copia_do_port(pasta):
    """A port's own copy of default.xex (its assets folder): not a game unpacked from its disc."""
    return os.path.basename(pasta.rstrip('/')) == 'assets' and eh_port(os.path.dirname(pasta.rstrip('/')))


def erro_pasta_do_port(escolhida):
    try:
        titulo = ler_jogo(PORT / 'config' / 'jogo.txt').get('titulo', 'jogo')
    except OSError:
        titulo = 'jogo'
    pedido = f'No campo do disco, escolha a .iso do Xbox 360 do {titulo} (a imagem do disco do jogo), ou a pasta onde ela está'
    port = port_que_contem(escolhida)
    if port:
        qual = ('do próprio port' if os.path.realpath(port) == os.path.realpath(PORT)
                else f'de outro port ({os.path.basename(port)})')
        # a file of the port (not an image the player put there, which gets the usual check of the image)
        if os.path.isfile(escolhida):
            if os.path.splitext(escolhida)[1].lower() in ('.iso', '.xiso'):
                return None
            return (f'o arquivo escolhido é {qual}, não a imagem do disco do jogo: {escolhida} (dentro de {port}, a pasta '
                    f'onde o launcher guarda o código do port e o que a geração cria). {pedido}.')
        return (f'a pasta escolhida é a {qual}, não a do jogo: {escolhida} (a pasta onde o launcher guarda o código do '
                f'port e o que a geração cria; o jogo não fica nela). {pedido}, fora da pasta do port.')
    if not os.path.isdir(escolhida):
        return None
    # the ports one or two folders down (Get-ChildItem -Directory -Recurse -Depth 1)
    base, ports = len(Path(escolhida).parts), []
    for raiz, dirs, _ in os.walk(escolhida):
        fundo = len(Path(raiz).parts) - base
        if fundo >= 1 and eh_port(raiz):
            ports.append(os.path.basename(raiz))
            dirs[:] = []
        elif fundo >= 2:
            dirs[:] = []
    ports.sort()
    if ports:
        return f'a pasta escolhida tem as pastas dos ports do launcher ({", ".join(ports)}), não o jogo: {escolhida}. {pedido}.'
    return None


def conferir_imagem(iso):
    # the image picked, checked before the tools are fetched (reports 1536, 1538, 1539): the step's own message
    tamanho = os.path.getsize(iso)
    with open(iso, 'rb') as f:
        if achar_base(f, tamanho) is None:
            raise Erro(erro_pasta_do_port(iso) or explicar_iso(f, tamanho, iso))


def cmd_iso(iso):
    if not os.path.isdir(iso):
        conferir_imagem(iso)
        print(iso)
        return
    pasta = iso
    imagens = [p for p in arquivos_ate(pasta, 2) if p.suffix.lower() in ('.iso', '.xiso')]
    if len(imagens) == 1:
        conferir_imagem(str(imagens[0]))
        msg(f'a .iso dentro da pasta escolhida: {imagens[0]}')
        print(imagens[0])
        return
    if len(imagens) > 1:
        raise Erro(f'a pasta escolhida tem {len(imagens)} arquivos .iso; escolha o arquivo .iso do jogo (Escolher arquivo...): {", ".join(p.name for p in imagens)}')
    extraidos = [e for e in achar_extraido(pasta) if not copia_do_port(e)]
    if len(extraidos) == 1:
        msg(f'o jogo extraído do disco: {extraidos[0]}')
        print(extraidos[0])
        return
    if len(extraidos) > 1:
        raise Erro(f'a pasta escolhida tem {len(extraidos)} jogos extraídos (default.xex); escolha a pasta do jogo: {", ".join(extraidos)}')
    do_port = erro_pasta_do_port(pasta)
    if do_port:
        raise Erro(do_port)
    ps3 = sorted({p.name.upper() for p in arquivos_ate(pasta, 2) if p.name.upper() in ('EBOOT.BIN', 'PARAM.SFO', 'PS3_DISC.SFB')} |
                 {d.upper() for _, ds, _ in os.walk(pasta) for d in ds if d.upper() == 'PS3_GAME'})
    if ps3 or os.path.basename(pasta.rstrip('/')) in ('PS3_GAME', 'USRDIR'):
        vistos = f' (tem {", ".join(ps3)})' if ps3 else ''
        raise Erro(f'a pasta escolhida é a versão de PlayStation 3 do jogo{vistos}: {pasta}. Este port é feito a partir do jogo de Xbox 360: ele precisa da imagem do disco do Xbox 360 (um arquivo .iso, ou o .zip/.7z/.rar baixado com ela dentro) ou da pasta com os arquivos desse disco extraídos (com o default.xex). A versão de PS3 não serve.')
    maiores = sorted(arquivos_ate(pasta, 2), key=lambda p: p.stat().st_size, reverse=True)[:6]
    tem = (f'Os maiores arquivos dela: {", ".join(f"{p.name} ({p.stat().st_size // (1024 * 1024)} MB)" for p in maiores)}.'
           if maiores else 'Ela não tem arquivos.')
    raise Erro(f'a pasta escolhida não tem uma .iso nem o jogo extraído (default.xex): {pasta}. {tem} O port lê a imagem do disco do Xbox 360 (um arquivo .iso, ou o .zip/.7z/.rar baixado com ela dentro) ou a pasta com os arquivos do disco extraídos. Uma pasta no formato Games on Demand não serve.')


# ------------------------------------------------------------------------------------------- the image, checked whole
def cmd_conferir(iso, jogo_txt, saida):
    jogo = ler_jogo(jogo_txt)
    conhecidas = []
    for item in jogo.get('iso_ref', '').split():
        t, s = item.split(':')
        conhecidas.append((int(t), s.lower()))
    if not conhecidas:
        return
    tamanho = os.path.getsize(iso)
    gb = f'{tamanho / GB:.2f} GB'.replace('.', ',')
    tamanhos = ' ou '.join(dict.fromkeys(str(t) for t, _ in conhecidas))
    linhas = [iso, f'tamanho: {tamanho} bytes (das cópias conhecidas do disco: {tamanhos})']
    mesmo = [s for t, s in conhecidas if t == tamanho]
    if not mesmo:
        completa = f'{conhecidas[0][0] / GB:.2f}'.replace('.', ',')
        res = f'a .iso tem outro tamanho que a cópia completa do disco ({gb}; a completa tem {completa} GB): pode ser uma .iso reduzida, que funciona igual, ou um download incompleto. Se o jogo fechar ao carregar, baixe a .iso de novo.'
    else:
        msg(f'conferindo a .iso inteira ({gb}; pode levar alguns minutos) ...')
        h = hashlib.sha1()
        lido, proximo = 0, 0.25
        with open(iso, 'rb') as f:
            while True:
                b = f.read(8 * 1024 * 1024)
                if not b:
                    break
                h.update(b)
                lido += len(b)
                if lido / tamanho >= proximo:
                    msg(f'conferindo a .iso: {int(proximo * 100)} %')
                    proximo += 0.25
        hx = h.hexdigest()
        linhas.append(f'sha1: {hx} (das cópias conhecidas com esse tamanho: {", ".join(mesmo)})')
        res = ('a .iso é idêntica a uma cópia conhecida do disco (Redump): está inteira.' if hx in mesmo else
               'aviso: a .iso tem o tamanho do disco completo, mas o conteúdo é diferente das cópias conhecidas do disco (Redump). Cópias feitas por outros programas podem funcionar; mas, se o jogo fechar ao carregar, ela pode estar danificada (download corrompido ou erro de leitura): baixe a .iso de novo.')
    msg(res)
    Path(saida).write_text('\n'.join([linhas[0], res] + linhas[1:]) + '\n', encoding='utf-8')


# ------------------------------------------------------------------------------------------- DLC
PACOTE = re.compile(r'^[0-9A-Fa-f]{42}$')


def nome_do_pacote(b, jogo):
    """From a package's first 0x520 bytes: its name ('' when it has none), None when it is not this game's."""
    if len(b) < 0x520 or b[:4] not in (b'LIVE', b'PIRS', b'CON '):
        return None
    tipo = struct.unpack_from('>I', b, 0x344)[0]
    titulo = b[0x360:0x364].hex().upper()
    if tipo != 2 or titulo != jogo['title_id'].upper():
        return None
    return b[0x411:0x511].decode('utf-16-be', 'replace').split('\0')[0].strip()


def ler_pacote(arq, jogo):
    try:
        if os.path.getsize(arq) < 0xA000:
            return None
        with open(arq, 'rb') as f:
            b = f.read(0x520)
    except OSError:
        return None
    nome = nome_do_pacote(b, jogo)
    if nome == '':
        nome = os.path.basename(arq)
    return nome


def zip_de_outro_jogo(arq, jogo):
    try:
        with zipfile.ZipFile(arq) as z:
            for i in z.infolist():
                if not PACOTE.match(i.filename.replace('\\', '/').rsplit('/', 1)[-1]):
                    continue
                with z.open(i) as e:
                    if nome_do_pacote(e.read(0x520), jogo) is not None:
                        return False
        return True
    except Exception:  # noqa: BLE001
        return False


def listar_compactado(arq):
    if arq.lower().endswith('.zip'):
        try:
            with zipfile.ZipFile(arq) as z:
                return z.namelist()
        except Exception:  # noqa: BLE001
            pass
    for prog in (['bsdtar', '-tf', arq], ['7z', 'l', '-slt', '-ba', arq], ['tar', '-tf', arq]):
        try:
            r = subprocess.run(prog, capture_output=True, text=True, errors='replace', timeout=600)
        except (OSError, subprocess.TimeoutExpired):
            continue
        if r.returncode == 0 and r.stdout:
            if prog[0] == '7z':
                return [ln[7:] for ln in r.stdout.splitlines() if ln.startswith('Path = ')]
            return r.stdout.splitlines()
    return None


def extrair_compactado(arq, destino):
    os.makedirs(destino, exist_ok=True)
    if arq.lower().endswith('.zip'):
        try:
            with zipfile.ZipFile(arq) as z:
                for i in z.infolist():
                    nome = i.filename.replace('\\', '/').rsplit('/', 1)[-1]
                    if PACOTE.match(nome):
                        with z.open(i) as e, open(os.path.join(destino, nome), 'wb') as s:
                            s.write(e.read())
            return True
        except Exception:  # noqa: BLE001
            pass
    for prog in (['bsdtar', '-xf', arq, '-C', destino], ['7z', 'x', '-y', f'-o{destino}', arq], ['tar', '-xf', arq, '-C', destino]):
        try:
            if subprocess.run(prog, capture_output=True, timeout=3600).returncode == 0:
                return True
        except (OSError, subprocess.TimeoutExpired):
            continue
    return False


def windows(caminho):
    """A Linux path as the game sees it through wine (drive Z: is the root)."""
    return 'Z:' + os.path.abspath(caminho).replace('/', '\\')


def cmd_dlc(iso, porta, jogo_txt):
    jogo = ler_jogo(jogo_txt)
    if jogo.get('dlc') != 'sim':
        return
    dlc = os.path.join(porta, 'dlc')
    pasta = iso if os.path.isdir(iso) else os.path.dirname(iso)
    if not pasta or not os.path.isdir(pasta):
        return
    fundo = 0 if os.path.dirname(pasta) == pasta else 2
    porta_abs = os.path.abspath(porta)
    arquivos = [p for p in arquivos_ate(pasta, fundo) if not str(p.resolve()).startswith(porta_abs + os.sep)]
    iso_cheia = os.path.abspath(iso) if os.path.isfile(iso) else ''
    compactados = ('.zip', '.7z', '.rar', '.tar', '.gz', '.tgz', '.bz2', '.xz', '.zst', '.cab', '.iso', '.001')
    for a in arquivos:
        if a.suffix.lower() not in compactados or str(a.resolve()) == iso_cheia:
            continue
        if a.suffix.lower() == '.iso':
            # a console's disc image is not a data image: only one with the ISO 9660 mark is opened
            try:
                with open(a, 'rb') as f:
                    f.seek(0x8001)
                    if f.read(5) != b'CD001':
                        continue
            except OSError:
                continue
        destino = os.path.join(dlc, re.sub(r"[^\w\-\. \(\)']", '_', a.stem))
        marca = destino + '.ok'
        st = a.stat()
        assinatura = f'{a}|{st.st_size}|{st.st_mtime_ns}'
        if os.path.isfile(marca) and Path(marca).read_text(encoding='utf-8').splitlines()[:1] == [assinatura]:
            continue
        nomes = listar_compactado(str(a))
        if nomes is None:
            if a.suffix.lower() != '.iso':
                msg(f'DLC: não consegui abrir {a.name} para ver se tem DLC (se tiver, extraia para {dlc})')
            continue
        if not any(PACOTE.match(re.split(r'[\\/]', n.rstrip('\\/'))[-1]) for n in nomes):
            continue
        os.makedirs(dlc, exist_ok=True)
        if a.suffix.lower() == '.zip' and zip_de_outro_jogo(str(a), jogo):
            Path(marca).write_text(assinatura + '\n', encoding='utf-8')
            continue
        msg(f'DLC: extraindo de {a.name} ...')
        if not extrair_compactado(str(a), destino):
            msg(f'DLC: não consegui extrair {a.name}; extraia para {dlc}')
            continue
        if not any(PACOTE.match(p.name) and ler_pacote(p, jogo) for p in Path(destino).rglob('*') if p.is_file()):
            msg(f'DLC: {a.name} é de outro jogo; deixado de lado')
            import shutil
            shutil.rmtree(destino, ignore_errors=True)
        Path(marca).write_text(assinatura + '\n', encoding='utf-8')
    # the packages beside the disc image stay there (their folders written down for the game, as Windows paths: the
    # game runs through wine); those in the port's dlc folder are found by the game itself
    pastas, achados, vistos = [], [], set()
    extraidos = [p for p in Path(dlc).rglob('*') if p.is_file() and PACOTE.match(p.name)] if os.path.isdir(dlc) else []
    soltos = [p for p in arquivos if PACOTE.match(p.name)]
    for a in extraidos + soltos:
        nome = ler_pacote(a, jogo)
        if not nome or a.name.upper() in vistos:
            continue
        vistos.add(a.name.upper())
        achados.append(nome)
        if not str(a.resolve()).startswith(os.path.abspath(dlc) + os.sep):
            w = windows(a.parent)
            if w not in pastas:
                pastas.append(w)
    if not achados:
        return
    os.makedirs(dlc, exist_ok=True)
    Path(dlc, 'pastas.txt').write_text(''.join(p + '\r\n' for p in pastas), encoding='utf-8')
    msg(f'DLC: {len(achados)} pacote(s) do jogo: {", ".join(achados)}')


# ------------------------------------------------------------------------------------------- the translator's depfile
def cmd_depfile(arq):
    """rexglue.exe (through wine) writes its dependency file with Windows paths (Z:\\home\\...); ninja, on Linux, would
    find none of them and run the code generation on every build. Written back as Linux paths."""
    if not os.path.isfile(arq):
        return
    with open(arq, encoding='utf-8', errors='surrogateescape', newline='') as f:
        texto = f.read()
    # "Z:/home/.../codegen.build.stamp: \" and "  Z:/home/.../default.xex \": each path that starts at drive Z: (the
    # port's folder has no spaces: gerar.sh refuses one) loses the drive, its separators made forward slashes; the
    # lone "\" that continues a line is left as it is
    novo = re.sub(r'(?<!\S)[Zz]:[/\\]\S*', lambda m: m.group(0)[2:].replace('\\', '/'), texto)
    if novo != texto:
        with open(arq, 'w', encoding='utf-8', errors='surrogateescape', newline='') as f:
            f.write(novo)


# ------------------------------------------------------------------------------------------- headers by their case
INCLUDE = re.compile(r'^[ \t]*#[ \t]*include[ \t]*[<"]([^>"]+)[>"]', re.MULTILINE)


def cmd_caixa(saida, winsdk, *fontes):
    """Windows finds a header whatever its case (<ObjBase.h> is objbase.h); Linux does not, and xwin makes links
    only for the spellings the SDK's own headers use. Each header the code includes (the engine's headers, the port's
    sources and the translated ones) that exists in the CRT or the Windows SDK only in another case gets a link with
    its spelling in <saida>, which the build puts first among the system headers."""
    raizes = [Path(winsdk, 'crt', 'include')] + [Path(winsdk, 'sdk', 'include', d) for d in ('ucrt', 'um', 'shared', 'winrt')]
    raizes = [r for r in raizes if r.is_dir()]
    indice = {}
    for r in raizes:
        for p in r.rglob('*'):
            if p.is_file():
                indice.setdefault(p.relative_to(r).as_posix().lower(), p.resolve())
    pedidos = set()
    for f in fontes:
        for p in Path(f).rglob('*'):
            if p.suffix.lower() in ('.h', '.hpp', '.hh', '.inl', '.c', '.cc', '.cpp', '.cxx', '.ipp') and p.is_file():
                try:
                    texto = p.read_text(encoding='utf-8', errors='replace')
                except OSError:
                    continue
                pedidos.update(m.group(1).replace(chr(92), '/') for m in INCLUDE.finditer(texto))
    feitos = 0
    for nome in sorted(pedidos):
        if any((r / nome).exists() for r in raizes):
            continue
        alvo = indice.get(nome.lower())
        if alvo is None:
            continue
        link = Path(saida, nome)
        link.parent.mkdir(parents=True, exist_ok=True)
        if link.is_symlink() or link.exists():
            link.unlink()
        link.symlink_to(alvo)
        feitos += 1
    print(f'caixa: {feitos} cabeçalho(s) do Windows com a grafia do código')


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    cmd, args = sys.argv[1], sys.argv[2:]
    funcoes = {'iso': (cmd_iso, 1), 'xex': (cmd_xex, 3), 'conferir': (cmd_conferir, 3), 'dlc': (cmd_dlc, 3),
               'depfile': (cmd_depfile, 1), 'caixa': (cmd_caixa, -3)}
    if cmd not in funcoes or (len(args) != funcoes[cmd][1] if funcoes[cmd][1] >= 0 else len(args) < -funcoes[cmd][1]):
        sys.exit(__doc__)
    try:
        funcoes[cmd][0](*args)
    except Erro as e:
        print(f'ERRO: {e}', flush=True)
        sys.exit(1)


if __name__ == '__main__':
    main()
