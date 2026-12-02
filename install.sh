#!/bin/sh
# Instalador do mjsv.
#
#   curl -q -fsSL https://raw.githubusercontent.com/majesticsv/mjsv-cli/master/install.sh | sh
#
# `sh -eu` e nunca `-x`: o padrão dos scripts do MJSV, porque o xtrace já vazou credencial em log
# de CI uma vez. Aqui não há segredo, mas a regra vale para não abrir exceção que alguém copie.
#
# POSIX sh de propósito — este script roda antes de qualquer coisa estar instalada, inclusive em
# imagens que não têm bash.
#
# O repositório é público: tudo sai de URLs anônimas de github.com, sem token e sem a API REST do
# GitHub. A API tem limite de requisições por IP e, com um GITHUB_TOKEN herdado do
# ambiente (comum em CI), passava a responder com as permissões — ou a falta delas — daquele
# token. Por isso o script não lê nenhuma variável de credencial e não envia cabeçalho de
# autenticação. `scripts/test-install.sh` confere isso.
set -eu

REPO="majesticsv/mjsv-cli"
BIN="mjsv"
PREFIX="${MJSV_INSTALL_DIR:-}"
VERSAO_ARG=""
RELEASES="https://github.com/${REPO}/releases"

erro() {
    echo "erro: $*" >&2
    exit 1
}

uso() {
    cat <<FIM
Instala o mjsv.

Uso:
  install.sh [--prefix DIR] [--version vX.Y.Z]
  curl -fsSL .../install.sh | sh -s -- --prefix ~/.local/bin

Opções:
  --prefix DIR       Onde instalar. Padrão: /usr/local/bin se gravável, senão ~/.local/bin.
                     Equivale a MJSV_INSTALL_DIR.
  --version vX.Y.Z   Versão a instalar, com o \`v\` (ex.: v0.3.1). Padrão: a última release.
                     Equivale a MJSV_VERSION.
  -h, --help         Esta ajuda.

Precisa de curl ou de GNU Wget (o wget do BusyBox não serve). Não precisa de credencial do
GitHub: os binários são públicos.
FIM
}

# Um instalador que aceita a bandeira errada em silêncio é pior do que um que não aceita bandeira
# nenhuma: quem escreveu `--prefix /opt/bin` vai jurar que instalou lá. Argumento desconhecido é
# erro, com a ajuda junto.
while [ $# -gt 0 ]; do
    case "$1" in
        --prefix)  [ $# -ge 2 ] || erro "--prefix exige um diretório"; PREFIX="$2"; shift 2 ;;
        --prefix=*) PREFIX="${1#--prefix=}"; shift ;;
        --version) [ $# -ge 2 ] || erro "--version exige uma versão (ex.: v0.2.1)"; VERSAO_ARG="$2"; shift 2 ;;
        --version=*) VERSAO_ARG="${1#--version=}"; shift ;;
        -h|--help) uso; exit 0 ;;
        *)
            uso >&2
            erro "argumento desconhecido: $1"
            ;;
    esac
done

# Versão vira pedaço de URL e de nome de arquivo, então só passa o formato de tag do projeto, como
# foi escrito (sem acrescentar `v` nem normalizar nada): vMAJOR.MINOR.PATCH, com pré-release/build
# opcionais em componentes separados por ponto (v1.2.3-rc.1, v1.2.3+abc.7). Sem `/`, sem espaço e,
# como cada componente é não vazio, sem `..` nem ponto no começo/fim do sufixo. O `case` barra
# qualquer byte fora do alfabeto (inclusive quebra de linha, que o grep trataria como duas
# entradas); o grep confere a forma.
versao_valida() {
    case "$1" in
        ''|*[!0-9A-Za-z.+-]*) return 1 ;;
    esac
    [ "${#1}" -le 64 ] || return 1
    printf '%s\n' "$1" \
        | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?(\+[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?$'
}

VERSAO="${VERSAO_ARG:-${MJSV_VERSION:-}}"
if [ -n "$VERSAO" ]; then
    versao_valida "$VERSAO" || erro "versão inválida: '${VERSAO}' (use a tag exata, vX.Y.Z, ex.: v0.3.1)"
fi

if [ -n "$PREFIX" ]; then
    case "$PREFIX" in
        -*) erro "--prefix inválido: '${PREFIX}' (começa com '-'; use ./${PREFIX} se for mesmo esse o nome)" ;;
    esac
    case "$PREFIX" in
        *"
"*) erro "--prefix inválido: contém quebra de linha" ;;
    esac
fi

need() {
    command -v "$1" >/dev/null 2>&1 || erro "$1 é necessário e não está instalado"
}

need uname
need tar
need mktemp

# Conferir a soma não é opcional: o script roda por pipe para o shell e instala um executável, então
# sem SHA-256 ele não instala nada.
if command -v sha256sum >/dev/null 2>&1; then
    sha256() { sha256sum "$1" | awk '{ print tolower($1) }'; }
elif command -v shasum >/dev/null 2>&1; then
    sha256() { shasum -a 256 "$1" | awk '{ print tolower($1) }'; }
else
    erro "sha256sum ou shasum é necessário para conferir o download"
fi

case "$(uname -s)" in
    Linux)  SO="unknown-linux-musl" ;;
    Darwin) SO="apple-darwin" ;;
    *)      erro "sistema não suportado: $(uname -s). No Windows, baixe o .zip da página de releases." ;;
esac

case "$(uname -m)" in
    x86_64|amd64)  ARCH="x86_64" ;;
    aarch64|arm64) ARCH="aarch64" ;;
    *)             erro "arquitetura não suportada: $(uname -m)" ;;
esac

ALVO="${ARCH}-${SO}"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
DIAG="${TMP}/diagnostico.log"

# curl de preferência; GNU Wget como alternativa. Os dois quietos no caminho feliz, mas com o stderr
# guardado: quando falham, o que o downloader disse (DNS, TLS, proxy, 404...) vai junto na mensagem
# de erro em vez de sumir. Tempo limitado nos dois para não pendurar um CI.
#
# curl: `-q` PRECISA ser o primeiro argumento — é o que faz o curl ignorar o ~/.curlrc, que pode
# trazer cabeçalho, proxy ou `--netrc` de outra coisa. `--proto =https` restringe a transferência e
# `--proto-redir =https` deixa explícito o mesmo para os redirecionamentos (github.com -> CDN).
DICA_DL="Instale o curl (no Alpine e em imagens mínimas: apk add curl) ou o GNU Wget e rode de novo."
if command -v curl >/dev/null 2>&1; then
    DOWNLOADER=curl
    baixar() {
        curl -q --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
            --connect-timeout 20 --max-time 300 --retry 2 \
            --output "$2" "$1" 2>"$DIAG"
    }
elif command -v wget >/dev/null 2>&1; then
    # Só o GNU Wget. O do BusyBox (o `wget` do Alpine) não tem como desligar config/netrc e, segundo a
    # própria documentação do BusyBox, o TLS embutido pode não verificar o certificado — e cada build
    # se comporta de um jeito. Em vez de adivinhar, pergunta ao `wget --help` (uma chamada só, sem
    # rede) se é o GNU e se conhece as opções de que o script precisa.
    AJUDA=$(wget --help 2>/dev/null || true)
    case "$AJUDA" in
        "GNU Wget "*) ;;
        *) erro "o wget instalado não é o GNU Wget (BusyBox?), e o instalador não usa outro. ${DICA_DL}" ;;
    esac
    for opcao in --no-config --no-netrc --no-hsts --no-verbose; do
        case "$AJUDA" in
            *"$opcao"*) ;;
            *) erro "este GNU Wget é antigo demais (não conhece ${opcao}). ${DICA_DL}" ;;
        esac
    done
    DOWNLOADER=wget
    # `--no-config` ignora o .wgetrc (de sistema e do usuário), `--no-netrc` não pega credencial do
    # ~/.netrc — o equivalente do `-q` do curl — e `--no-hsts` não lê nem grava o ~/.wget-hsts.
    # `-nv` em vez de `-q`: o `-q` cala também os erros. `-T` limita conexão e leitura (o wget não
    # tem limite de tempo total como o --max-time do curl). A verificação abaixo detecta um arquivo
    # diferente daquele descrito pelo manifesto da release.
    baixar() {
        wget --no-config --no-netrc --no-hsts -nv -T 30 -t 2 -O "$2" "$1" 2>"$DIAG"
    }
else
    erro "curl ou GNU Wget é necessário. ${DICA_DL}"
fi

# falha ETAPA URL DETALHE — a mensagem diz em que etapa parou, o que estava sendo baixado e o que o
# downloader respondeu.
falha() {
    {
        echo "erro: $1"
        echo "  URL: $2"
        if [ -s "$DIAG" ]; then
            echo "  ${DOWNLOADER} respondeu:"
            tail -n 10 "$DIAG" | sed 's/^/    /'
        fi
        echo "$3"
    } >&2
    exit 1
}

DICA_REDE="Confira a conexão (e o proxy, se houver) e tente de novo; as releases estão em ${RELEASES}"

# 1. Manifesto. O SHA256SUMS de cada release lista os arquivos com o nome completo
#    (mjsv-vX.Y.Z-ALVO.tar.gz), então ele diz ao mesmo tempo QUAL versão é a última e QUAL soma
#    esperar — sem API. Para a última, o redirecionamento anônimo /releases/latest/download/; para
#    versão fixada, a URL da própria tag.
if [ -n "$VERSAO" ]; then
    SOMAS_URL="${RELEASES}/download/${VERSAO}/SHA256SUMS"
    ONDE="da release ${VERSAO}"
else
    SOMAS_URL="${RELEASES}/latest/download/SHA256SUMS"
    ONDE="da última release"
fi

baixar "$SOMAS_URL" "${TMP}/SHA256SUMS" || falha \
    "etapa manifesto: não foi possível baixar o SHA256SUMS ${ONDE}." "$SOMAS_URL" \
    "${DICA_REDE}${VERSAO:+ (a versão ${VERSAO} existe?)}"

# Linhas do formato do sha256sum ("<soma>  <arquivo>", ou "<soma> *<arquivo>"). Fica só o .tar.gz
# desta plataforma; a versão é o que sobra entre "mjsv-" e "-ALVO.tar.gz". Comparação por
# prefixo/sufixo literal, sem regex montada com o nome do alvo.
awk -v bin="$BIN" -v alvo="$ALVO" -v versao="$VERSAO" '
    {
        sub(/\r$/, "")
        if (NF != 2) next
        f = $2
        sub(/^\*/, "", f)
        pre = bin "-"
        suf = "-" alvo ".tar.gz"
        if (length(f) <= length(pre) + length(suf)) next
        if (substr(f, 1, length(pre)) != pre) next
        if (substr(f, length(f) - length(suf) + 1) != suf) next
        v = substr(f, length(pre) + 1, length(f) - length(pre) - length(suf))
        if (versao != "" && v != versao) next
        print v, tolower($1)
    }
' "${TMP}/SHA256SUMS" >"${TMP}/candidatos"

QTD=$(wc -l <"${TMP}/candidatos" | tr -d ' ')
case "$QTD" in
    0) erro "etapa manifesto: o SHA256SUMS ${ONDE} não tem binário para ${ALVO}.
Veja os arquivos disponíveis em ${RELEASES}" ;;
    1) ;;
    *) erro "etapa manifesto: o SHA256SUMS ${ONDE} tem ${QTD} entradas para ${ALVO}; recusando adivinhar qual instalar." ;;
esac

read -r VERSAO ESPERADA <"${TMP}/candidatos"
versao_valida "$VERSAO" || erro "etapa manifesto: o SHA256SUMS ${ONDE} traz uma versão inválida: '${VERSAO}'"
case "$ESPERADA" in
    *[!0-9a-f]*) erro "etapa manifesto: soma SHA-256 malformada no SHA256SUMS ${ONDE}" ;;
esac
[ "${#ESPERADA}" -eq 64 ] || erro "etapa manifesto: soma SHA-256 malformada no SHA256SUMS ${ONDE}"

# 2. Download pela URL FIXA da versão descoberta, nunca por /latest/: se uma release sair entre o
#    manifesto e o binário, o binário continua sendo o que a soma descreve.
NOME="${BIN}-${VERSAO}-${ALVO}"
ARQUIVO_URL="${RELEASES}/download/${VERSAO}/${NOME}.tar.gz"
ARQUIVO="${TMP}/${NOME}.tar.gz"

echo "Baixando ${NOME}..."
baixar "$ARQUIVO_URL" "$ARQUIVO" || falha \
    "etapa download: não foi possível baixar ${NOME}.tar.gz." "$ARQUIVO_URL" "$DICA_REDE"

# 3. Verificação, ANTES de extrair qualquer coisa.
SOMA=$(sha256 "$ARQUIVO")
if [ "$SOMA" != "$ESPERADA" ]; then
    erro "etapa verificação: a soma SHA-256 de ${NOME}.tar.gz NÃO confere com o SHA256SUMS — download corrompido ou adulterado. Nada foi instalado.
  esperada: ${ESPERADA}
  obtida:   ${SOMA}"
fi
echo "Soma conferida."

# 4. Extração e instalação.
mkdir "${TMP}/x"
tar -xzf "$ARQUIVO" -C "${TMP}/x" 2>"$DIAG" \
    || erro "etapa extração: não foi possível abrir ${NOME}.tar.gz: $(tail -n 3 "$DIAG")"
[ -f "${TMP}/x/${NOME}/${BIN}" ] || erro "etapa extração: ${NOME}.tar.gz não contém ${NOME}/${BIN}"

# Sem sudo automático: um instalador que escala privilégio sozinho é o tipo de coisa que ninguém
# revisa quando vem por pipe. Se /usr/local/bin não for gravável, cai em ~/.local/bin e diz o que
# fazer para o PATH.
if [ -z "$PREFIX" ]; then
    if [ -w /usr/local/bin ] 2>/dev/null; then
        PREFIX=/usr/local/bin
    else
        [ -n "${HOME:-}" ] || erro "HOME não definido; escolha o destino com --prefix DIR"
        PREFIX="${HOME}/.local/bin"
    fi
fi

mkdir -p "$PREFIX" || erro "etapa instalação: não foi possível criar ${PREFIX} (sem permissão? use --prefix ou MJSV_INSTALL_DIR)"
install -m 0755 "${TMP}/x/${NOME}/${BIN}" "${PREFIX}/${BIN}" \
    || erro "etapa instalação: não foi possível gravar ${PREFIX}/${BIN} (sem permissão? use --prefix ou MJSV_INSTALL_DIR)"

echo "Instalado em ${PREFIX}/${BIN}"

case ":${PATH}:" in
    *":${PREFIX}:"*) ;;
    *) echo "Adicione ao PATH:  export PATH=\"${PREFIX}:\$PATH\"" ;;
esac

"${PREFIX}/${BIN}" --version
