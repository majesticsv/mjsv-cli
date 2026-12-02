#!/bin/sh
# Teste de regressão do install.sh, sem rede.
#
#   sh scripts/test-install.sh
#
# curl e wget são trocados por stubs que servem arquivos de um "github.com" falso montado num
# diretório temporário e registram cada chamada. O PATH do instalador é um diretório só com as
# ferramentas de que ele precisa, então dá para forçar o caminho do curl ou do wget. Confere:
#   - URLs da última versão (manifesto /latest/download/ + binário pela URL fixa da tag) e da versão
#     fixada, com --version vencendo MJSV_VERSION; versão sem `v` ou com sufixo malformado é recusada;
#   - GITHUB_TOKEN/GH_TOKEN herdados são ignorados: nenhum cabeçalho, nenhuma API REST;
#   - wget: só o GNU, sempre com --no-config/--no-netrc/--no-hsts/-nv; a sondagem (`wget --help`) é
#     registrada à parte das requisições; wget do BusyBox ou GNU antigo para com mensagem acionável;
#   - falhas dizem a etapa e trazem o diagnóstico do downloader, sem pedir token;
#   - soma errada impede extração e instalação; manifesto sem entrada ou com entrada duplicada e
#     arquivo ausente param na etapa certa.
set -eu

RAIZ=$(cd "$(dirname "$0")/.." && pwd)
INSTALADOR="${RAIZ}/install.sh"
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT

TOKEN_FALSO="ghp_tokenFalsoQueNaoPodeVazar0000000000"
SITE="${W}/site"
REL="${SITE}/majesticsv/mjsv-cli/releases"
FALHAS=0

if command -v sha256sum >/dev/null 2>&1; then
    somar() { sha256sum "$@"; }
else
    somar() { shasum -a 256 "$@"; }
fi

# ---- github.com falso -------------------------------------------------------------------------

empacotar() { # versão alvo destino
    d="${W}/build/mjsv-$1-$2"
    mkdir -p "$d"
    printf '#!/bin/sh\necho "mjsv %s (%s)"\n' "${1#v}" "$2" >"${d}/mjsv"
    chmod 755 "${d}/mjsv"
    (cd "${W}/build" && tar czf "$3/mjsv-$1-$2.tar.gz" "mjsv-$1-$2")
}

release() { # versão
    dir="${REL}/download/$1"
    mkdir -p "$dir"
    for alvo in x86_64-unknown-linux-musl aarch64-unknown-linux-musl aarch64-apple-darwin; do
        empacotar "$1" "$alvo" "$dir"
    done
    echo "fake" >"${dir}/mjsv-$1-x86_64-pc-windows-msvc.zip"
    (cd "$dir" && somar ./*.tar.gz ./*.zip | sed 's#  \./#  #') >"${dir}/SHA256SUMS"
}

release v9.8.6
release v9.8.7
mkdir -p "${REL}/latest/download"
cp "${REL}/download/v9.8.7/SHA256SUMS" "${REL}/latest/download/SHA256SUMS"

# v9.8.5: o binário publicado não é o que o SHA256SUMS descreve.
release v9.8.5
printf 'lixo' >>"${REL}/download/v9.8.5/mjsv-v9.8.5-x86_64-unknown-linux-musl.tar.gz"

# v9.8.4: SHA256SUMS sem a linha do alvo. v9.8.3: com a linha do alvo duplicada. v9.8.2: o .tar.gz
# está no SHA256SUMS mas não foi publicado.
X86=x86_64-unknown-linux-musl
release v9.8.4
grep -v "$X86" "${REL}/download/v9.8.4/SHA256SUMS" >"${W}/s" && mv "${W}/s" "${REL}/download/v9.8.4/SHA256SUMS"
release v9.8.3
grep "$X86" "${REL}/download/v9.8.3/SHA256SUMS" >"${W}/s" && cat "${W}/s" >>"${REL}/download/v9.8.3/SHA256SUMS"
release v9.8.2
rm "${REL}/download/v9.8.2/mjsv-v9.8.2-${X86}.tar.gz"

# ---- PATH controlado --------------------------------------------------------------------------

mkdir -p "${W}/bin" "${W}/bin-curl" "${W}/bin-wget" "${W}/home"
for t in sh awk sed grep tr cat head tail wc mkdir rm mktemp gzip install sha256sum shasum cut chmod cp mv ls env dirname; do
    p=$(command -v "$t" 2>/dev/null || true)
    case "$p" in /*) ln -s "$p" "${W}/bin/${t}" ;; esac
done

TAR_REAL=$(command -v tar)
cat >"${W}/bin/tar" <<EOF
#!/bin/sh
echo "TAR: \$*" >>"\$STUB_LOG"
exec "${TAR_REAL}" "\$@"
EOF

cat >"${W}/bin/uname" <<'EOF'
#!/bin/sh
case "$1" in
    -s) echo "${STUB_UNAME_S:-Linux}" ;;
    -m) echo "${STUB_UNAME_M:-x86_64}" ;;
    *)  echo "${STUB_UNAME_S:-Linux}" ;;
esac
EOF

# Um stub só, que se comporta como curl ou wget conforme o nome com que foi chamado. `wget --help` é
# a sondagem do instalador: vai para o log como PROBE (não ARGS/URL) e responde como o GNU Wget, o
# do BusyBox ou um GNU antigo, conforme STUB_WGET.
cat >"${W}/downloader" <<'EOF'
#!/bin/sh
eu=${0##*/}
if [ "$eu" = wget ] && [ "$*" = --help ]; then
    echo "PROBE: ${eu} $*" >>"$STUB_LOG"
    case "${STUB_WGET:-gnu}" in
        gnu) printf '%s\n' 'GNU Wget 1.21.1, a non-interactive network retriever.' \
                '  -nv, --no-verbose                turn off verboseness, without being quiet' \
                '       --no-config                 do not read any config file' \
                '       --no-netrc                  do not try to obtain credentials from .netrc' \
                '       --no-hsts                   disable HSTS' ;;
        antigo) printf '%s\n' 'GNU Wget 1.14, a non-interactive network retriever.' \
                '  -nv, --no-verbose                turn off verboseness, without being quiet' ;;
        busybox) printf '%s\n' 'BusyBox v1.36.1 (2024-06-10 07:11:47 UTC) multi-call binary.' '' \
                'Usage: wget [-cqS] [--spider] [-O FILE] [-o LOGFILE] [--header STR]' >&2; exit 1 ;;
    esac
    exit 0
fi
echo "ARGS: ${eu} $*" >>"$STUB_LOG"
url=""; saida=""
while [ $# -gt 0 ]; do
    case "$1" in
        --output|-o|-O) saida="$2"; shift 2 ;;
        https://*|http://*) url="$1"; shift ;;
        *) shift ;;
    esac
done
echo "URL: ${url}" >>"$STUB_LOG"
if [ "${STUB_FALHA:-}" = dns ]; then
    if [ "$eu" = curl ]; then echo "curl: (6) Could not resolve host: github.com" >&2; exit 6
    else echo "wget: unable to resolve host address 'github.com'" >&2; exit 4; fi
fi
case "$url" in
    https://github.com/*) arquivo="${STUB_SITE}/${url#https://github.com/}" ;;
    *) arquivo="" ;;
esac
if [ -z "$arquivo" ] || [ ! -f "$arquivo" ]; then
    if [ "$eu" = curl ]; then echo "curl: (22) The requested URL returned error: 404" >&2; exit 22
    else echo "${url}:" >&2; echo "2026-01-01 00:00:00 ERROR 404: Not Found." >&2; exit 8; fi
fi
cp "$arquivo" "$saida"
EOF
chmod 755 "${W}/bin/tar" "${W}/bin/uname" "${W}/downloader"
ln -s "${W}/downloader" "${W}/bin-curl/curl"
ln -s "${W}/downloader" "${W}/bin-wget/wget"

# ---- execução e asserções ---------------------------------------------------------------------

# rodar CASO DOWNLOADER [args do instalador...]
# Variáveis opcionais para o caso: VERSAO_ENV (vira MJSV_VERSION), FALHA, UNAME_M.
rodar() {
    CASO="$1"; DL="$2"; shift 2
    LOG="${W}/${CASO}.log"; OUT="${W}/${CASO}.out"; PREFIXO="${W}/${CASO}/prefix"
    : >"$LOG"
    set +e
    env -i PATH="${W}/bin-${DL}:${W}/bin" HOME="${W}/home" \
        GITHUB_TOKEN="$TOKEN_FALSO" GH_TOKEN="$TOKEN_FALSO" \
        MJSV_VERSION="${VERSAO_ENV:-}" STUB_FALHA="${FALHA:-}" STUB_UNAME_M="${UNAME_M:-x86_64}" \
        STUB_WGET="${WGET:-gnu}" \
        STUB_LOG="$LOG" STUB_SITE="$SITE" \
        sh "$INSTALADOR" --prefix "$PREFIXO" "$@" >"$OUT" 2>&1
    STATUS=$?
    set -e
    VERSAO_ENV=""; FALHA=""; UNAME_M=""; WGET=""
}

confere() { # descrição comando...
    d="$1"; shift
    if "$@"; then
        echo "ok   - ${CASO}: ${d}"
    else
        echo "FALHA - ${CASO}: ${d}"
        sed 's/^/    saída | /' "$OUT"
        sed 's/^/    stub  | /' "$LOG"
        FALHAS=$((FALHAS + 1))
    fi
}

nao() { ! "$@"; }
tem() { grep -q -- "$1" "$OUT"; }
urls() { grep '^URL: ' "$LOG" | sed 's/^URL: //' | tr '\n' ' ' | sed 's/ $//'; }
urls_sao() { [ "$(urls)" = "$*" ]; }
passou() { [ "$STATUS" -eq 0 ]; }
falhou() { [ "$STATUS" -ne 0 ]; }
instalado() { [ -x "${PREFIXO}/mjsv" ]; }

# Nada de credencial nem de API: nenhum argumento com o token, cabeçalho ou api.github.com.
limpo() {
    nao grep -q -e "$TOKEN_FALSO" -e 'Authorization' -e '[Bb]earer' -e 'header' -e 'api\.github\.com' "$LOG"
}
# O curl ignora o ~/.curlrc só com -q como PRIMEIRO argumento.
curl_q_primeiro() {
    [ "$DL" != curl ] || { grep -q '^ARGS: curl -q ' "$LOG" && ! grep '^ARGS:' "$LOG" | grep -qv '^ARGS: curl -q '; }
}
# wget: uma sondagem e todas as requisições com as opções que isolam config, netrc e HSTS.
wget_gnu() {
    [ "$DL" != wget ] || {
        [ "$(grep -c '^PROBE: wget --help$' "$LOG")" -eq 1 ] \
            && ! grep '^ARGS:' "$LOG" | grep -qv '^ARGS: wget --no-config --no-netrc --no-hsts -nv -T 30 -t 2 -O '
    }
}
sem_requisicao() { ! grep -q '^ARGS:' "$LOG"; }
# Todas as chamadas foram ao downloader do caso (e houve pelo menos uma).
so_usou_dl() {
    grep -q "^ARGS: ${DL} " "$LOG" && ! grep '^ARGS:' "$LOG" | grep -qv "^ARGS: ${DL} "
}

G="https://github.com/majesticsv/mjsv-cli/releases"

# Estático: o instalador não expande variável de token nem fala com a API REST.
CASO=estatico; OUT=/dev/null; LOG=/dev/null
confere "não lê GITHUB_TOKEN/GH_TOKEN" nao grep -Eq '\$\{?(GITHUB_TOKEN|GH_TOKEN)' "$INSTALADOR"
confere "não cita api.github.com" nao grep -q 'api\.github\.com' "$INSTALADOR"

for dl in curl wget; do
    rodar "${dl}-ultima" "$dl"
    confere "instala a última versão" passou
    confere "binário instalado responde" tem "mjsv 9.8.7 (x86_64-unknown-linux-musl)"
    confere "manifesto pelo /latest/, binário pela tag" urls_sao \
        "${G}/latest/download/SHA256SUMS" "${G}/download/v9.8.7/mjsv-v9.8.7-x86_64-unknown-linux-musl.tar.gz"
    confere "token herdado ignorado, sem API" limpo
    confere "usou só o ${dl}" so_usou_dl
    confere "curl -q primeiro" curl_q_primeiro
    confere "GNU Wget sondado uma vez, requisições com as opções" wget_gnu

    VERSAO_ENV=v9.8.7
    rodar "${dl}-fixada" "$dl" --version v9.8.6
    confere "instala a versão fixada (--version vence MJSV_VERSION)" passou
    confere "binário da versão fixada" tem "mjsv 9.8.6"
    confere "manifesto e binário pela tag fixada" urls_sao \
        "${G}/download/v9.8.6/SHA256SUMS" "${G}/download/v9.8.6/mjsv-v9.8.6-x86_64-unknown-linux-musl.tar.gz"
    confere "token herdado ignorado, sem API" limpo

    FALHA=dns
    rodar "${dl}-sem-rede" "$dl"
    confere "falha" falhou
    confere "diz a etapa" tem "etapa manifesto"
    if [ "$dl" = curl ]; then diag="Could not resolve host"; else diag="unable to resolve host address"; fi
    confere "traz o diagnóstico do ${dl}" tem "$diag"
    confere "não pede token" nao grep -qi 'token' "$OUT"
    confere "nada instalado" nao instalado

    rodar "${dl}-soma-errada" "$dl" --version v9.8.5
    confere "falha" falhou
    confere "diz a etapa" tem "etapa verificação"
    confere "não extrai" nao grep -q '^TAR:' "$LOG"
    confere "nada instalado" nao instalado
done

rodar curl-versao-inexistente curl --version v1.0.0
confere "falha" falhou
confere "diz a etapa e a URL" tem "etapa manifesto"
confere "traz o 404" tem "404"
confere "pergunta pela versão" tem "v1.0.0 existe"
confere "não pede token" nao grep -qi 'token' "$OUT"

for v in '../../x/../v1.0.0' 9.8.6 v1.0.0-rc..1 v1.0.0-rc. v1.0.0+; do
    rodar "curl-versao-invalida-${v##*/}" curl --version "$v"
    confere "recusa '${v}'" tem "versão inválida"
    confere "não baixa nada" urls_sao ""
done
VERSAO_ENV=9.8.6
rodar curl-versao-env-sem-v curl
confere "recusa MJSV_VERSION sem v" tem "versão inválida: '9.8.6'"
confere "não baixa nada" urls_sao ""

rodar curl-versao-prerelease curl --version v1.0.0-rc.1+b.7
confere "aceita pré-release/build com pontos (vai ao manifesto)" urls_sao "${G}/download/v1.0.0-rc.1+b.7/SHA256SUMS"

rodar curl-manifesto-sem-alvo curl --version v9.8.4
confere "falha na etapa manifesto" tem "não tem binário para x86_64-unknown-linux-musl"
confere "não baixa o binário" urls_sao "${G}/download/v9.8.4/SHA256SUMS"

rodar curl-manifesto-duplicado curl --version v9.8.3
confere "recusa entrada duplicada" tem "tem 2 entradas"
confere "não baixa o binário" urls_sao "${G}/download/v9.8.3/SHA256SUMS"

rodar curl-arquivo-ausente curl --version v9.8.2
confere "falha na etapa download" tem "etapa download"
confere "traz o 404" tem "404"
confere "nada instalado" nao instalado

for tipo in busybox antigo; do
    WGET=$tipo
    rodar "wget-${tipo}" wget
    confere "falha" falhou
    confere "diz o que instalar" tem "Instale o curl"
    confere "sondou o wget" grep -q '^PROBE: wget --help$' "$LOG"
    confere "nenhuma requisição" sem_requisicao
    confere "nada instalado" nao instalado
done

UNAME_M=arm64
rodar curl-aarch64 curl
confere "instala o binário do alvo certo" tem "mjsv 9.8.7 (aarch64-unknown-linux-musl)"
confere "URL do alvo" urls_sao \
    "${G}/latest/download/SHA256SUMS" "${G}/download/v9.8.7/mjsv-v9.8.7-aarch64-unknown-linux-musl.tar.gz"

echo
if [ "$FALHAS" -ne 0 ]; then
    echo "${FALHAS} verificação(ões) falharam."
    exit 1
fi
echo "Todas as verificações passaram."
