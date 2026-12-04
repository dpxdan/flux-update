#!/bin/bash
###############################################################################
# FluxSBC - Upgrade Debian 10 (Buster) ou 11 (Bullseye) -> Debian 12 (Bookworm)
#
# Automatiza o runbook de upgrade preservando PHP 7.3 (CodeIgniter 2),
# recompilando modulos .so customizados e reconfigurando ODBC/Lua/Git.
#
# Recursos:
#   --config=FILE   Carrega variaveis por servidor (ex: config/gvn.conf).
#   --dry-run       Mostra o plano sem executar nada que altere o sistema.
#   --rollback      Restaura a camada FluxSBC (app/config/DB) de um backup.
#   --stage N       Executa um estagio (1, 2 ou 3). Ver sequencia abaixo.
#   --phase NOME    Executa uma unica fase (check|prepare|sources|upgrade|
#                   legacy|php|odbc|modules|finalize|tools|smoke).
#   --backup-dir D  Diretorio de backup (para rollback e validacao).
#   --yes           Nao interativo (assume "yes" nas confirmacoes).
#   --skip-migrations  Nao roda migrations de banco na finalizacao.
#   --force         Ignora o registro de estagios ja concluidos.
#
# Sequencia recomendada:
#   Bullseye: --stage 1 -> REBOOT -> --stage 2 -> REBOOT -> --stage 3
#   Buster:   --stage 1 -> REBOOT -> --stage 2 (Bullseye) -> REBOOT
#             -> --stage 2 (Bookworm) -> REBOOT -> --stage 3
#
# Estagio 3 (ordem): legacy -> php -> odbc -> modules -> finalize -> tools
#                   -> smoke.
# legacy = libssl1.1 (compat ionCube 7.3) + OpenSSL legacy provider + Java 11.
# finalize = migracao Git por CLONE novo (historias independentes), preservando
# a arvore antiga em ${FLUX_SOURCE_DIR}_legado_<timestamp> (nao deleta).
# tools = fail2ban (Event Guard), logrotate e sudoers.d a partir de
# ${FLUX_SOURCE_DIR}/config, como no flux_install.sh.
#
# Portabilidade: codename de origem e arquitetura sao detectados em runtime.
# As fases especificas do FluxSBC sao ignoradas (com aviso) quando o
# componente correspondente nao existe no host.
#
# Pre-requisitos: root, snapshot da VM feito, backup validado
# (flux_backup_pre_upgrade.sh). NAO substitui o snapshot da VM.
###############################################################################

set -uo pipefail

# Pre-carrega config por servidor (--config=FILE) ANTES dos defaults,
# para que os valores do arquivo tenham precedencia sobre os padroes.
for __a in "$@"; do
    case "$__a" in
        --config=*)
            __cfg="${__a#*=}"
            [ -f "$__cfg" ] || { echo "ERRO: config inexistente: $__cfg" >&2; exit 1; }
            # shellcheck disable=SC1090
            . "$__cfg"
            ;;
    esac
done

#################################
##########  variaveis ###########
#################################

# Ambiente (override via env, config ou flags)
FLUX_SOURCE_DIR="${FLUX_SOURCE_DIR:-/opt/flux}"
FLUXDIR="${FLUXDIR:-/var/lib/flux}"
FS_DIR="${FS_DIR:-/usr/share/freeswitch}"
FS_MOD_DIR="${FS_MOD_DIR:-/usr/lib/freeswitch/mod}"
WWWDIR="${WWWDIR:-/var/www/html}"
DB_NAME="${DB_NAME:-flux}"
DB_USER="${FLUX_DB_USER:-}"
DB_PASS="${FLUX_DB_PASS:-}"
DB_HOST="${FLUX_DB_HOST:-localhost}"
NGINX_URL="${NGINX_URL:-localhost}"

# Alvo do upgrade
TARGET_CODENAME="${TARGET_CODENAME:-bookworm}"
INTERMEDIATE_CODENAME="bullseye"
TRANSITION_TARGET=""

# Reescrita do /etc/apt/sources.list (evita heranca de mirrors invalidos,
# como archive.debian.org apontando para uma suite ainda suportada).
# DEBIAN_MIRROR vazio = detectar do sources.list atual; fallback deb.debian.org.
DEBIAN_MIRROR="${DEBIAN_MIRROR:-}"
SECURITY_MIRROR="${SECURITY_MIRROR:-http://security.debian.org/debian-security}"
DEBIAN_COMPONENTS="${DEBIAN_COMPONENTS:-main contrib non-free non-free-firmware}"
ENABLE_DEB_SRC="${ENABLE_DEB_SRC:-auto}"   # auto|true|false
REWRITE_SOURCES_LIST="${REWRITE_SOURCES_LIST:-true}"

# Repo MySQL (repo.mysql.com)
# MYSQL_APT_COMPONENT: serie do servidor no mysql.list (mysql-8.0, mysql-8.4-lts).
#   Deve ser a MESMA serie ja instalada; trocar de serie aqui = upgrade de MySQL.
# MANAGE_MYSQL_REPO: auto = so gerencia se o host ja usa repo.mysql.com ou
#   mysql-community-server; true = sempre; false = nunca.
MYSQL_APT_COMPONENT="${MYSQL_APT_COMPONENT:-mysql-8.0}"
MANAGE_MYSQL_REPO="${MANAGE_MYSQL_REPO:-auto}"

# PHP alvo (requisito CodeIgniter 2)
PHP_VER="${PHP_VER:-7.3}"
PHP_API="${PHP_API:-20180731}"   # extension dir do PHP 7.3
IONCUBE_SO="/usr/lib/php/${PHP_API}/ioncube_loader_lin_${PHP_VER}.so"

# Git
GIT_REMOTE="${GIT_REMOTE:-origin}"
# Direcao conforme especificacao: sbc-fluxv6 (atual) -> Amax-Software/sbc (novo)
GIT_URL_OLD="${GIT_URL_OLD:-https://github.com/Flux-Tecnologia/sbc-fluxv6}"
GIT_URL_NEW="${GIT_URL_NEW:-https://github.com/Amax-Software/sbc}"
GIT_BRANCH="${GIT_BRANCH:-master}"

# Modulos .so customizados: "nome|git_url" (pode ser definido no --config)
if [ -z "${CUSTOM_MODULES+x}" ]; then
    CUSTOM_MODULES=(
        "mod_bcg729|https://github.com/xadhoom/mod_bcg729.git"
    )
fi

# Fase legacy (Debian 12)
INSTALL_LIBSSL11="${INSTALL_LIBSSL11:-true}"
LIBSSL11_VERSION="${LIBSSL11_VERSION:-1.1.1w-0+deb11u1}"
INSTALL_JAVA11="${INSTALL_JAVA11:-true}"

# Fase tools (paridade com o flux_install.sh): usa os arquivos de
# ${FLUX_CONFIG_SRC} do repositorio novo, disponivel apos o finalize.
FLUX_CONFIG_SRC="${FLUX_CONFIG_SRC:-${FLUX_SOURCE_DIR}/config}"
INSTALL_FAIL2BAN="${INSTALL_FAIL2BAN:-true}"
CONFIGURE_LOGROTATE="${CONFIGURE_LOGROTATE:-true}"
CONFIGURE_SUDOERS="${CONFIGURE_SUDOERS:-true}"
# Arquivos de ${FLUX_CONFIG_SRC}/sudoers.d a instalar. O "jsoncdr" do
# instalador (www-data ALL=(ALL) NOPASSWD: /bin/systemctl) da ao www-data
# controle total do systemctl como root; so inclua aqui por decisao explicita.
if [ -z "${SUDOERS_FILES+x}" ]; then
    SUDOERS_FILES=(fluxsbc-event-guard fluxsbc-translations)
fi

# Perfis SIP (sofia) que o smoke exige. Vazio = usar a linha de base gravada
# antes do upgrade em ${SOFIA_BASELINE_FILE}. Ex.: EXPECTED_SOFIA_PROFILES="internal external"
EXPECTED_SOFIA_PROFILES="${EXPECTED_SOFIA_PROFILES:-}"

# Rotulo do servidor (para logs/config)
SERVER_LABEL="${SERVER_LABEL:-$(hostname -s 2>/dev/null || hostname)}"

# Backup / estado
BACKUP_ROOT="${BACKUP_ROOT:-/var/backups/flux}"
BACKUP_DIR="${BACKUP_DIR:-}"
STATE_FILE="${STATE_FILE:-${FLUXDIR}/.upgrade_state}"
SOFIA_BASELINE_FILE="${SOFIA_BASELINE_FILE:-${FLUXDIR}/.sofia_profiles_pre_upgrade}"
LOG_DIR="${LOG_DIR:-/var/log/flux}"
TIMESTAMP="$(date '+%Y%m%d_%H%M%S')"
LOG_FILE="${LOG_DIR}/flux_upgrade_${TIMESTAMP}.log"
# Copia dos arquivos que a fase tools substitui (mesmo caminho absoluto).
TOOLS_BACKUP_DIR="${TOOLS_BACKUP_DIR:-${BACKUP_ROOT}/tools_${TIMESTAMP}}"

# Runtime dinamico
ARCH="$(dpkg --print-architecture 2>/dev/null || echo amd64)"

# Tripla multiarch (ex.: x86_64-linux-gnu). O dpkg-architecture vem do
# dpkg-dev, ausente na maioria dos servidores; "${ARCH}-linux-gnu" daria
# "amd64-linux-gnu", diretorio que nao existe.
resolve_multiarch() {
    local m=""
    m="$(dpkg-architecture -qDEB_HOST_MULTIARCH 2>/dev/null || true)"
    [ -n "$m" ] || m="$(gcc -print-multiarch 2>/dev/null || true)"
    if [ -z "$m" ]; then
        case "$ARCH" in
            amd64) m="x86_64-linux-gnu" ;;
            arm64) m="aarch64-linux-gnu" ;;
            i386)  m="i386-linux-gnu" ;;
            armhf) m="arm-linux-gnueabihf" ;;
            *)     m="$(uname -m)-linux-gnu" ;;
        esac
    fi
    printf '%s\n' "$m"
}
MULTIARCH="${MULTIARCH:-$(resolve_multiarch)}"
ODBC_DRIVER_DIR="${ODBC_DRIVER_DIR:-/usr/lib/${MULTIARCH}/odbc}"
CURRENT_CODENAME=""

# Saida dos comandos no terminal alem do log (mantem prompts visiveis)
SHOW_OUTPUT="${SHOW_OUTPUT:-true}"

# Flags
DRY_RUN="false"
ASSUME_YES="false"
DO_ROLLBACK="false"
SKIP_MIGRATIONS="false"
FORCE="false"
STAGE=""
SINGLE_PHASE=""

TMP_MYCNF=""

#################################
####  funcoes utilitarias  ######
#################################

log()   { echo "$(date '+%Y-%m-%d %H:%M:%S') - $1" | tee -a "$LOG_FILE"; }
warn()  { echo "$(date '+%Y-%m-%d %H:%M:%S') - AVISO: $1" | tee -a "$LOG_FILE" >&2; }
err()   { echo "$(date '+%Y-%m-%d %H:%M:%S') - ERRO: $1" | tee -a "$LOG_FILE" >&2; }
die()   { err "$1"; exit "${2:-1}"; }
is_dry() { [ "$DRY_RUN" = "true" ]; }

# Imprime apenas o bloco de cabecalho (para no primeiro 'set -'), sem
# vazar os comentarios internos das funcoes.
usage() {
    awk '
        NR==1 && /^#!/ {next}
        /^set -/ {exit}
        /^#/ {line=$0; sub(/^#[[:space:]]?/,"",line);
              if (line !~ /^#+$/) print line; next}
        {next}
    ' "$0"
    exit "${1:-0}"
}

# Executa um comando (argv). Em dry-run apenas exibe.
# Com SHOW_OUTPUT=true a saida vai para o terminal E para o log, de modo que
# prompts interativos (ex: gpg "Overwrite? (y/N)") fiquem visiveis ao operador.
run() {
    if is_dry; then
        printf '[DRY-RUN] %s\n' "$*" | tee -a "$LOG_FILE"
        return 0
    fi
    printf 'EXEC: %s\n' "$*" | tee -a "$LOG_FILE"
    if [ "$SHOW_OUTPUT" = "true" ]; then
        "$@" 2>&1 | tee -a "$LOG_FILE"
        return "${PIPESTATUS[0]}"
    fi
    "$@" >>"$LOG_FILE" 2>&1
}

# Executa uma linha de shell (para pipes/redirecionamentos). Em dry-run exibe.
run_sh() {
    if is_dry; then
        printf '[DRY-RUN] sh: %s\n' "$1" | tee -a "$LOG_FILE"
        return 0
    fi
    printf 'EXEC sh: %s\n' "$1" | tee -a "$LOG_FILE"
    if [ "$SHOW_OUTPUT" = "true" ]; then
        bash -c "$1" 2>&1 | tee -a "$LOG_FILE"
        return "${PIPESTATUS[0]}"
    fi
    bash -c "$1" >>"$LOG_FILE" 2>&1
}

confirm() {
    local prompt="$1"
    [ "$ASSUME_YES" = "true" ] && return 0
    if is_dry; then log "[DRY-RUN] (auto-sim) $prompt"; return 0; fi
    local ans
    read -r -p "$prompt [yes/NO]: " ans
    [ "$ans" = "yes" ] || [ "$ans" = "YES" ]
}

need_cmd() { command -v "$1" >/dev/null 2>&1 || die "comando obrigatorio ausente: $1" 2; }

state_done()  { grep -qx "$1" "$STATE_FILE" 2>/dev/null; }
state_mark()  { is_dry && return 0; mkdir -p "$(dirname "$STATE_FILE")"; echo "$1" >> "$STATE_FILE"; }

resolve_transition_target() {
    case "$CURRENT_CODENAME" in
        buster)   TRANSITION_TARGET="$INTERMEDIATE_CODENAME" ;;
        bullseye) TRANSITION_TARGET="$TARGET_CODENAME" ;;
        "$TARGET_CODENAME") TRANSITION_TARGET="$TARGET_CODENAME" ;;
        *)
            err "Origem '${CURRENT_CODENAME}' nao suportada; esperado buster, bullseye ou ${TARGET_CODENAME}."
            return 1
            ;;
    esac
    if [ "$TARGET_CODENAME" != "bookworm" ]; then
        err "TARGET_CODENAME='${TARGET_CODENAME}' nao suportado; este fluxo termina em bookworm."
        return 1
    fi
}

cleanup() { [ -n "$TMP_MYCNF" ] && [ -f "$TMP_MYCNF" ] && rm -f "$TMP_MYCNF"; }
trap cleanup EXIT INT TERM

detect_os() {
    [ -r /etc/os-release ] || die "/etc/os-release ausente."
    # shellcheck disable=SC1091
    . /etc/os-release
    CURRENT_CODENAME="${VERSION_CODENAME:-}"
    [ -n "$CURRENT_CODENAME" ] || CURRENT_CODENAME="$(awk -F/ 'NR==1{print $1}' /etc/debian_version 2>/dev/null)"
    log "SO atual: ${PRETTY_NAME:-desconhecido} (codename=${CURRENT_CODENAME}, arch=${ARCH})"
}

resolve_db_credentials() {
    [ -z "$DB_USER" ] && DB_USER="fluxuser"
    if [ -z "$DB_PASS" ] && [ -f "${FLUXDIR}/flux-config.conf" ]; then
        DB_PASS="$(grep -E '^[[:space:]]*dbpass[[:space:]]*=' "${FLUXDIR}/flux-config.conf" \
            | head -1 | cut -d'=' -f2- | tr -d ' "')"
    fi
}

mysql_cnf() {
    TMP_MYCNF="$(mktemp)"; chmod 600 "$TMP_MYCNF"
    cat > "$TMP_MYCNF" <<EOF
[client]
user=${DB_USER}
password=${DB_PASS}
host=${DB_HOST}
EOF
    echo "$TMP_MYCNF"
}

apt_opts=(-o "Dpkg::Options::=--force-confold" -o "Dpkg::Options::=--force-confdef")

#################################
####  sources.list base  ########
#################################

# Detecta o mirror Debian em uso, ignorando hosts de arquivo e o host de
# seguranca. Buster e Bullseye sao direcionados ao arquivo Debian durante
# seus respectivos saltos.
detect_debian_mirror() {
    local m=""
    if [ -r /etc/apt/sources.list ]; then
        m=$(awk '$1=="deb" && $2 ~ /^https?:\/\// {
                     if ($2 ~ /security\.debian\.org/) next
                     if ($2 ~ /archive\.debian\.org/) next
                     print $2; exit
                 }' /etc/apt/sources.list)
    fi
    case "$m" in
        ''|*archive.debian.org*|*security.debian.org*) m="http://deb.debian.org/debian" ;;
    esac
    printf '%s' "$m"
}

# Reescreve /etc/apt/sources.list por completo, de forma deterministica.
# Preserva o mirror local e quaisquer linhas de terceiros encontradas.
# NAO toca em /etc/apt/sources.list.d/ (tratado por fix_third_party_repos
# e pelo ajuste de codename das listas restantes).
rewrite_debian_sources() {
    local codename="$1"
    local sl="/etc/apt/sources.list"
    local mirror security_mirror security_suite updates_suite components src_enabled extras

    if [ -z "$codename" ]; then
        err "rewrite_debian_sources: codename indeterminado; sources.list NAO alterado."
        return 1
    fi

    if [ "$codename" = "buster" ] || [ "$codename" = "bullseye" ]; then
        mirror="${DEBIAN_MIRROR:-http://archive.debian.org/debian}"
        if [ "$SECURITY_MIRROR" = "http://security.debian.org/debian-security" ]; then
            security_mirror="http://archive.debian.org/debian-security"
        else
            security_mirror="$SECURITY_MIRROR"
        fi
        if [ "$codename" = "buster" ]; then
            security_suite="buster/updates"
            updates_suite=""
        else
            security_suite="bullseye-security"
            updates_suite="bullseye-updates"
        fi
    else
        mirror="${DEBIAN_MIRROR:-$(detect_debian_mirror)}"
        security_mirror="$SECURITY_MIRROR"
        security_suite="${codename}-security"
        updates_suite="${codename}-updates"
    fi
    components="$DEBIAN_COMPONENTS"
    if [ "$codename" != "bookworm" ]; then
        components="$(printf '%s\n' "$components" | sed -E 's/(^|[[:space:]])non-free-firmware([[:space:]]|$)/ /g; s/[[:space:]]+/ /g; s/^ | $//g')"
    fi

    # deb-src: preserva o comportamento atual quando ENABLE_DEB_SRC=auto
    case "$ENABLE_DEB_SRC" in
        true)  src_enabled="true" ;;
        false) src_enabled="false" ;;
        *)     if grep -qE '^[[:space:]]*deb-src[[:space:]]' "$sl" 2>/dev/null; then
                   src_enabled="true"; else src_enabled="false"; fi ;;
    esac

    # Linhas de terceiros dentro do sources.list (nao sao mirror Debian nem
    # security): preservadas para nao remover repositorio em uso sem aviso.
    extras=""
    if [ -r "$sl" ]; then
        extras=$(awk '($1=="deb"||$1=="deb-src") && $2 ~ /^https?:\/\// {
                          if ($2 ~ /debian\.org/)      next
                          if ($2 ~ /\/debian(\/|$)/)    next
                          if ($2 ~ /ubuntu\.com/)      next
                          print
                      }' "$sl")
    fi

    log "Reescrevendo ${sl} | mirror=${mirror} | suite=${codename} | components=${components} | deb-src=${src_enabled}"
    if is_dry; then
        if [ -n "$updates_suite" ]; then
            log "[DRY-RUN] gravar ${sl} com ${codename}, ${updates_suite} e ${security_suite}"
        else
            log "[DRY-RUN] gravar ${sl} com ${codename} e ${security_suite}"
        fi
        [ -n "$extras" ] && log "[DRY-RUN] preservar $(printf '%s' "$extras" | wc -l) linha(s) de terceiros"
        return 0
    fi

    if [ -e "$sl" ]; then
        cp -a "$sl" "${sl}.bak_${TIMESTAMP}" 2>/dev/null || {
            err "Falha ao salvar backup de ${sl}; fontes APT nao alteradas."
            return 1
        }
    fi

    if ! {
        echo "# Gerado por flux_upgrade_debian12.sh em $(date '+%Y-%m-%d %H:%M:%S')"
        echo "# Backup do arquivo anterior: ${sl}.bak_${TIMESTAMP}"
        echo
        echo "deb ${mirror} ${codename} ${components}"
        if [ -n "$updates_suite" ]; then
            echo "deb ${mirror} ${updates_suite} ${components}"
        fi
        echo "deb ${security_mirror} ${security_suite} ${components}"
        if [ "$src_enabled" = "true" ]; then
            echo
            echo "deb-src ${mirror} ${codename} ${components}"
            if [ -n "$updates_suite" ]; then
                echo "deb-src ${mirror} ${updates_suite} ${components}"
            fi
            echo "deb-src ${security_mirror} ${security_suite} ${components}"
        fi
        if [ -n "$extras" ]; then
            echo
            echo "# Linhas de terceiros preservadas do arquivo anterior:"
            printf '%s\n' "$extras"
        fi
    } > "$sl"; then
        err "Falha ao gravar ${sl} para suite ${codename}."
        return 1
    fi
    chmod 0644 "$sl" || {
        err "Falha ao ajustar permissoes de ${sl}."
        return 1
    }

    log "sources.list reescrito. Conteudo:"
    run_sh "grep -vE '^[[:space:]]*(#|$)' '$sl' || true"
    [ -n "$extras" ] && warn "Linhas de terceiros preservadas no sources.list; revise se ainda sao validas."
    return 0
}

# Retorna 0 se as linhas ativas do repo.mysql.com usam a suite informada e
# um keyring signed-by existente. O mysql-apt-config, ao ser atualizado no
# salto de versao, regrava o mysql.list com a suite que ele mesmo escolhe
# (ex.: stretch) e signed-by=/usr/share/keyrings/mysql-apt-config.gpg.
mysql_list_ok() {
    local suite="$1" line kr s
    while IFS= read -r line; do
        s="$(printf '%s\n' "$line" | sed -E 's/^[[:space:]]*deb[[:space:]]+(\[[^]]*\][[:space:]]+)?[^[:space:]]+[[:space:]]+([^[:space:]]+).*/\2/')"
        [ "$s" = "$suite" ] || return 1
        kr="$(printf '%s\n' "$line" | sed -n -E 's/.*signed-by=([^] ]+).*/\1/p')"
        [ -z "$kr" ] || [ -s "$kr" ] || return 1
    done < <(grep -rhsE '^[[:space:]]*deb[[:space:]].*repo\.mysql\.com' /etc/apt/sources.list /etc/apt/sources.list.d/)
    return 0
}

# No codename alvo, refaz as listas sury/MySQL se o mysql.list estiver fora
# da suite ou com keyring ausente. Nao age em buster/bullseye (fases prepare
# e sources ja tratam os repos de terceiros nesses saltos).
ensure_third_party_target() {
    local suite="$1"
    [ "$suite" = "$TARGET_CODENAME" ] || return 0
    mysql_repo_in_use || return 0
    if mysql_list_ok "$suite"; then
        return 0
    fi
    warn "mysql.list fora de '${suite}' ou com keyring ausente (mysql-apt-config). Reescrevendo."
    run_sh "grep -rhsE '^[[:space:]]*deb[[:space:]].*repo\.mysql\.com' /etc/apt/sources.list /etc/apt/sources.list.d/ || true"
    fix_third_party_repos "$suite"
}

# apt-get update com diagnostico: em caso de falha, mostra as linhas Err/W
# para identificar qual repositorio quebrou.
apt_update_checked() {
    local out rc suite="${1:-$CURRENT_CODENAME}"
    if [ -z "$suite" ]; then detect_os; suite="$CURRENT_CODENAME"; fi
    ensure_third_party_target "$suite" || return 1
    if is_dry; then
        if [ "$suite" = "buster" ] || [ "$suite" = "bullseye" ]; then
            log "[DRY-RUN] apt-get -o Acquire::Check-Valid-Until=false update"
        else
            log "[DRY-RUN] apt-get update"
        fi
        return 0
    fi
    if [ "$suite" = "buster" ] || [ "$suite" = "bullseye" ]; then
        log "EXEC: apt-get -o Acquire::Check-Valid-Until=false update"
    else
        log "EXEC: apt-get update"
    fi
    if [ "$suite" = "buster" ] || [ "$suite" = "bullseye" ]; then
        out="$(apt-get -o Acquire::Check-Valid-Until=false update 2>&1)"; rc=$?
    else
        out="$(apt-get update 2>&1)"; rc=$?
    fi
    printf '%s\n' "$out" >> "$LOG_FILE"
    if [ "$rc" -ne 0 ]; then
        err "apt-get update falhou (rc=${rc}). Repositorios com problema:"
        printf '%s\n' "$out" | grep -E '^(Err|E:|W:)' | tee -a "$LOG_FILE" >&2
        err "Corrija o repositorio acima e repita a fase (use --force)."
        return "$rc"
    fi
    printf '%s\n' "$out" | grep -E '^(W:)' | tee -a "$LOG_FILE" >&2 || true
    log "apt-get update OK."
    return 0
}

#################################
####  repos de terceiros  #######
#################################

# Retorna 0 se o repo MySQL da Oracle deve ser gerenciado neste host.
mysql_repo_in_use() {
    case "$MANAGE_MYSQL_REPO" in
        true)  return 0 ;;
        false) return 1 ;;
    esac
    grep -rqs 'repo\.mysql\.com' /etc/apt/sources.list /etc/apt/sources.list.d/ && return 0
    dpkg -l mysql-community-server 2>/dev/null | grep -q '^ii' && return 0
    return 1
}

# Corrige EXPKEYSIG/NO_PUBKEY nos repos sury (PHP) e MySQL:
#   - baixa os keyrings atuais (sury rotacionou a chave; a chave MySQL
#     importada via apt-key expirou);
#   - grava em /usr/share/keyrings (signed-by) e /etc/apt/trusted.gpg.d
#     (fallback caso o mysql-apt-config regenere o .list sem signed-by);
#   - reescreve os .list com signed-by para o codename informado,
#     recriando-os caso tenham sido removidos manualmente.
# Nao remove pacotes nem altera pinning. Idempotente.
fix_third_party_repos() {
    local codename="$1"
    local kr_sury="/usr/share/keyrings/deb.sury.org-php.gpg"
    # NAO usar /usr/share/keyrings/mysql-apt-config.gpg: esse caminho pertence
    # ao pacote mysql-apt-config, cujo postinst roda "gpg --dearmor --output"
    # nele e trava pedindo confirmacao de sobrescrita quando o arquivo existe.
    local kr_mysql="/usr/share/keyrings/mysql-flux.gpg"
    local kr_pkg="/usr/share/keyrings/mysql-apt-config.gpg"
    local list_sury="/etc/apt/sources.list.d/php7.3.list"
    local list_mysql="/etc/apt/sources.list.d/mysql.list"
    local f k ok

    # Guarda critica: codename vazio geraria suites invalidas nos .list
    # ("deb <url>  main"), quebrando o apt update.
    if [ -z "$codename" ]; then
        detect_os
        codename="${CURRENT_CODENAME:-}"
    fi
    if [ -z "$codename" ]; then
        err "fix_third_party_repos: codename indeterminado; repos NAO alterados."
        return 1
    fi

    log "Atualizando chaves e listas dos repos sury/MySQL para '${codename}'..."
    if is_dry; then
        log "[DRY-RUN] baixar keyrings sury/MySQL e reescrever ${list_sury} e ${list_mysql} com signed-by"
        return 0
    fi

    # --- sury (ondrej/php) ---
    if wget -q https://packages.sury.org/php/apt.gpg -O "${kr_sury}.tmp" 2>>"$LOG_FILE"; then
        mv "${kr_sury}.tmp" "$kr_sury"
        chmod 0644 "$kr_sury"
        cp -f "$kr_sury" /etc/apt/trusted.gpg.d/php.gpg
        # Remove entradas sury duplicadas em outros arquivos
        while IFS= read -r -d '' f; do
            [ "$f" = "$list_sury" ] || sed -i '\#packages\.sury\.org/php#d' "$f"
        done < <(grep -rlZ 'packages.sury.org/php' /etc/apt/sources.list /etc/apt/sources.list.d/ 2>/dev/null)
        echo "deb [signed-by=${kr_sury}] https://packages.sury.org/php/ ${codename} main" > "$list_sury"
        log "Repo sury reescrito: ${list_sury} (${codename})"
    else
        rm -f "${kr_sury}.tmp"
        warn "Falha ao baixar keyring do sury; repo PHP pode continuar com EXPKEYSIG."
    fi

    # --- MySQL (repo.mysql.com) ---
    # So gerencia o repo da Oracle quando o host ja o utiliza. Em hosts com
    # MariaDB/MySQL do Debian, criar o repo traria mysql-common da Oracle no
    # proximo upgrade.
    if ! mysql_repo_in_use; then
        log "repo.mysql.com nao utilizado neste host; repo MySQL NAO alterado."
        return 0
    fi

    # Se o keyring do pacote existir mas NAO pertencer a nenhum pacote dpkg,
    # foi criado por execucao anterior deste script: remover evita o prompt
    # interativo do postinst do mysql-apt-config.
    if [ -e "$kr_pkg" ] && ! dpkg -S "$kr_pkg" >/dev/null 2>&1; then
        rm -f "$kr_pkg"
        log "Removido keyring orfao ${kr_pkg} (evita prompt do mysql-apt-config)."
    fi

    ok="false"
    for k in RPM-GPG-KEY-mysql-2025 RPM-GPG-KEY-mysql-2023; do
        if wget -qO- "https://repo.mysql.com/${k}" 2>>"$LOG_FILE" \
                | gpg --dearmor > "${kr_mysql}.tmp" 2>>"$LOG_FILE" \
                && [ -s "${kr_mysql}.tmp" ]; then
            mv "${kr_mysql}.tmp" "$kr_mysql"
            chmod 0644 "$kr_mysql"
            cp -f "$kr_mysql" /etc/apt/trusted.gpg.d/mysql-flux.gpg
            ok="true"
            log "Keyring MySQL atualizado a partir de ${k}."
            break
        fi
    done
    rm -f "${kr_mysql}.tmp"
    if [ "$ok" = "true" ]; then
        while IFS= read -r -d '' f; do
            [ "$f" = "$list_mysql" ] || sed -i '\#repo\.mysql\.com#d' "$f"
        done < <(grep -rlZ 'repo.mysql.com' /etc/apt/sources.list /etc/apt/sources.list.d/ 2>/dev/null)
        cat > "$list_mysql" <<EOF
### Reescrito pelo flux_upgrade_debian12.sh (chaves/signed-by atualizados)
# Regeneravel via 'dpkg-reconfigure mysql-apt-config'; fallback de chave em
# /etc/apt/trusted.gpg.d/mysql-flux.gpg cobre listas sem signed-by.
deb [signed-by=${kr_mysql}] http://repo.mysql.com/apt/debian/ ${codename} mysql-apt-config
deb [signed-by=${kr_mysql}] http://repo.mysql.com/apt/debian/ ${codename} ${MYSQL_APT_COMPONENT}
deb [signed-by=${kr_mysql}] http://repo.mysql.com/apt/debian/ ${codename} mysql-tools
EOF
        log "Repo MySQL reescrito: ${list_mysql} (${codename})"
    else
        warn "Falha ao baixar chave do MySQL; repo pode continuar com EXPKEYSIG/NO_PUBKEY."
    fi
}

#################################
####  FASE: verificacao  ########
#################################
# Nomes dos perfis sofia ativos, um por linha (vazio se fs_cli indisponivel).
sofia_profiles() {
    command -v fs_cli >/dev/null 2>&1 || return 0
    fs_cli -x 'sofia status' 2>/dev/null | awk '$2 == "profile" {print $1}' | sort -u
}

# Grava a linha de base dos perfis sofia, uma unica vez (nao sobrescreve).
save_sofia_baseline() {
    local profiles
    [ -s "$SOFIA_BASELINE_FILE" ] && { log "Linha de base sofia ja gravada: $(paste -sd' ' "$SOFIA_BASELINE_FILE")"; return 0; }
    profiles="$(sofia_profiles)"
    if [ -z "$profiles" ]; then
        warn "Nenhum perfil sofia ativo agora; linha de base NAO gravada (use EXPECTED_SOFIA_PROFILES no config)."
        return 0
    fi
    if is_dry; then log "[DRY-RUN] gravar linha de base sofia: $(printf '%s\n' "$profiles" | paste -sd' ' -)"; return 0; fi
    mkdir -p "$(dirname "$SOFIA_BASELINE_FILE")"
    printf '%s\n' "$profiles" > "$SOFIA_BASELINE_FILE"
    log "Linha de base sofia gravada em ${SOFIA_BASELINE_FILE}: $(paste -sd' ' "$SOFIA_BASELINE_FILE")"
}

# 0 se /etc/fstab tem linha ativa montando "/". Sem ela, com "ro" na
# cmdline do kernel, a raiz fica somente leitura apos o reboot (CONTEL,
# reboot 1: linhas da raiz e do swap comentadas).
fstab_root_ok() {
    awk '$1 !~ /^#/ && NF >= 2 && $2 == "/" {found=1} END {exit !found}' /etc/fstab 2>/dev/null
}

phase_check() {
    log "=== FASE check: pre-requisitos ==="
    [ "$(id -u)" -eq 0 ] || die "execute como root."
    need_cmd apt-get; need_cmd dpkg; need_cmd tar; need_cmd gzip

    detect_os
    resolve_transition_target || return 1

    if ! fstab_root_ok; then
        run_sh "grep -nE '[[:space:]]/[[:space:]]|swap' /etc/fstab || true"
        die "/etc/fstab sem linha ativa para '/': o proximo reboot montaria a raiz somente leitura. Corrija o fstab antes de prosseguir." 7
    fi
    log "fstab: linha ativa para '/' presente."
    save_sofia_baseline

    if [ "$CURRENT_CODENAME" = "$TARGET_CODENAME" ]; then
        warn "SO ja esta em ${TARGET_CODENAME}. As fases de OS serao no-op."
    elif [ "$CURRENT_CODENAME" = "buster" ]; then
        log "Origem Buster: o primeiro salto sera para ${INTERMEDIATE_CODENAME}; nao sera feito upgrade direto para Bookworm."
    fi

    # Snapshot e backup: confirmacao explicita (bloqueante)
    confirm "Snapshot da VM foi criado e validado?" \
        || die "Crie o snapshot antes de prosseguir." 5

    if [ -n "$BACKUP_DIR" ] && [ -d "$BACKUP_DIR" ]; then
        log "Backup informado: $BACKUP_DIR"
        if [ -f "${BACKUP_DIR}/SHA256SUMS" ]; then
            run_sh "cd '$BACKUP_DIR' && sha256sum -c SHA256SUMS" \
                && log "Checksums do backup: OK" \
                || warn "Falha na verificacao de checksums do backup."
        fi
    else
        confirm "Backup local (flux_backup_pre_upgrade.sh) foi executado e validado?" \
            || die "Rode o backup antes de prosseguir." 5
    fi

    # Git limpo?
    if [ -d "${FLUX_SOURCE_DIR}/.git" ]; then
        local dirty
        dirty="$(git -C "$FLUX_SOURCE_DIR" status --porcelain 2>/dev/null | wc -l)"
        [ "$dirty" -eq 0 ] || warn "Ha ${dirty} alteracoes locais nao commitadas em ${FLUX_SOURCE_DIR}."
    fi
    log "Pre-requisitos verificados."
}

#################################
####  FASE: preparar release atual ###
#################################
phase_prepare() {
    # detect_os aqui torna a fase segura quando executada isoladamente
    # (--phase prepare), evitando codename vazio em fix_third_party_repos.
    [ -n "$CURRENT_CODENAME" ] || detect_os
    log "=== FASE prepare: atualizar ${CURRENT_CODENAME} por completo ==="
    resolve_transition_target || return 1
    if [ "$CURRENT_CODENAME" = "$TARGET_CODENAME" ]; then
        log "Ja em ${TARGET_CODENAME}; pulando prepare."; return 0
    fi
    export DEBIAN_FRONTEND=noninteractive
    # Em Buster, preserve as fontes de terceiros atuais durante a preparacao.
    # Elas serao migradas para Bullseye junto com as fontes Debian na fase sources.
    if [ "$CURRENT_CODENAME" != "buster" ]; then
        fix_third_party_repos "$CURRENT_CODENAME" || return 1
    else
        if [ "$REWRITE_SOURCES_LIST" = "true" ]; then
            log "Preparando fontes arquivadas do Buster em archive.debian.org."
            run_sh "cp -a /etc/apt /etc/apt.bak_${TIMESTAMP}" || return $?
            rewrite_debian_sources "buster" || return 1
        else
            warn "REWRITE_SOURCES_LIST=false: confirme que as fontes atuais do Buster apontam para archive.debian.org."
        fi
    fi
    apt_update_checked "$CURRENT_CODENAME" || return 1
    run apt-get -y upgrade "${apt_opts[@]}" || return $?
    run apt-get -y full-upgrade "${apt_opts[@]}" || return $?
    run apt-get -y --purge autoremove || return $?
    run apt-get -y autoclean || return $?
    # Sinaliza pacotes quebrados/held
    run_sh "dpkg --audit || true"
    run_sh "apt-mark showhold || true"
    log "Sistema ${CURRENT_CODENAME} atualizado. REBOOT recomendado antes do estagio 2."
}

#################################
####  FASE: migrar sources  #####
#################################
phase_sources() {
    detect_os
    resolve_transition_target || return 1
    log "=== FASE sources: migrar APT ${CURRENT_CODENAME} -> ${TRANSITION_TARGET} ==="
    if [ "$CURRENT_CODENAME" = "$TARGET_CODENAME" ]; then
        log "Sources ja em ${TARGET_CODENAME}; pulando."; return 0
    fi
    local src_old="$CURRENT_CODENAME" grep_rc

    # Backup dos sources antes de editar
    run_sh "cp -a /etc/apt /etc/apt.bak_${TIMESTAMP}" || return $?

    # sources.list base: REESCRITA COMPLETA (nao herda mirror invalido, como
    # archive.debian.org apontando para suite ainda suportada).
    if [ "$REWRITE_SOURCES_LIST" = "true" ]; then
        rewrite_debian_sources "$TRANSITION_TARGET" || return 1
    else
        warn "REWRITE_SOURCES_LIST=false: aplicando apenas substituicao de codename."
        run_sh "sed -i 's/${src_old}/${TRANSITION_TARGET}/g' /etc/apt/sources.list 2>/dev/null" || return $?
    fi

    # Demais listas (SignalWire etc.): apenas troca de codename.
    # sury e MySQL sao reescritos adiante por fix_third_party_repos.
    run_sh "grep -rlZ '${src_old}' /etc/apt/sources.list.d/ 2>/dev/null \
        | xargs -0 -r sed -i 's/${src_old}/${TRANSITION_TARGET}/g'" || return $?

    run_sh "grep -rlZ '${TRANSITION_TARGET}/updates' /etc/apt/sources.list.d/ 2>/dev/null \
        | xargs -0 -r sed -i 's#${TRANSITION_TARGET}/updates#${TRANSITION_TARGET}-security#g'" || return $?

    if [ "$TRANSITION_TARGET" = "bookworm" ]; then
        if [ -d /etc/apt/sources.list.d/ ]; then
            if grep -rqs 'non-free' /etc/apt/sources.list.d/; then
                run_sh "set -o pipefail
                    grep -rlZ 'non-free' /etc/apt/sources.list.d/ 2>/dev/null \
                    | xargs -0 -r sed -i -E '/non-free-firmware/! s/(non-free)([[:space:]]|\$)/\\1 non-free-firmware\\2/'" || return $?
            else
                grep_rc=$?
                [ "$grep_rc" -eq 1 ] || return "$grep_rc"
            fi
        fi
    fi

    log "Sources migrados para ${TRANSITION_TARGET}. Repos afetados incluem SignalWire, ondrej/php (sury) e Debian base."
    # Recria/normaliza sury e MySQL ja no codename alvo (cobre listas removidas
    # manualmente e chaves expiradas antes do apt update).
    fix_third_party_repos "$TRANSITION_TARGET" || return 1
    run_sh "grep -rhE '^[[:space:]]*deb ' /etc/apt/sources.list /etc/apt/sources.list.d/ 2>/dev/null || true" || return $?
    apt_update_checked "$TRANSITION_TARGET" || return 1
}

#################################
####  FASE: upgrade OS  #########
#################################
# Para o MTA da release antiga. Com o sendmail-mta antigo rodando, o postinst
# do sendmail-bin novo falha ("MTA is already running") e deixa desconfigurados
# os pacotes que dependem de mail-transport-agent (freeswitch-mod-voicemail,
# freeswitch-meta-all). pkill -x casa so o nome do processo; -f casaria a
# propria linha de comando do bash -c e mataria o shell.
stop_legacy_mta() {
    dpkg -l sendmail-bin 2>/dev/null | grep -q '^ii' || return 0
    log "Parando o sendmail antigo antes do full-upgrade."
    run_sh "systemctl stop sendmail 2>/dev/null || true"
    run_sh "pkill -x sendmail-mta 2>/dev/null || true; pkill -x sendmail-msp 2>/dev/null || true"
    return 0
}

phase_upgrade() {
    detect_os
    resolve_transition_target || return 1
    log "=== FASE upgrade: ${CURRENT_CODENAME} -> ${TRANSITION_TARGET} ==="
    if [ "$CURRENT_CODENAME" = "$TARGET_CODENAME" ]; then
        log "Ja em ${TARGET_CODENAME}; pulando upgrade."; return 0
    fi
    export DEBIAN_FRONTEND=noninteractive
    confirm "Iniciar full-upgrade para ${TRANSITION_TARGET}? (operacao demorada e irreversivel sem snapshot)" \
        || die "Upgrade cancelado pelo operador." 6
    log "Parando servicos do FluxSBC antes do upgrade (janela de manutencao)..."
    run_sh "systemctl stop freeswitch php${PHP_VER}-fpm nginx event_guard json_cdr 2>/dev/null || true"
    stop_legacy_mta
    apt_update_checked "$TRANSITION_TARGET" || return 1
    run apt-get -y upgrade --without-new-pkgs "${apt_opts[@]}" || return $?
    if ! run apt-get -y full-upgrade "${apt_opts[@]}"; then
        # Postinst que falha por servico antigo ainda rodando (caso do
        # sendmail-bin no CONTEL) deixa pacotes desconfigurados. Uma tentativa
        # de concluir com dpkg --configure -a antes de abortar.
        warn "full-upgrade falhou; parando o MTA antigo e tentando 'dpkg --configure -a' uma vez."
        stop_legacy_mta
        run dpkg --configure -a || { err "dpkg --configure -a falhou; corrija e repita a fase com --force."; return 1; }
        run apt-get -y -f install "${apt_opts[@]}" || return $?
        run apt-get -y full-upgrade "${apt_opts[@]}" || return $?
        log "full-upgrade concluido apos 'dpkg --configure -a'."
    fi
    run apt-get -y --purge autoremove || return $?
    run_sh "dpkg --audit || true"
    # O mysql-apt-config atualizado no salto pode ter regravado o mysql.list.
    ensure_third_party_target "$TRANSITION_TARGET" || warn "Revise o mysql.list antes do proximo apt-get update."
    log "Upgrade para ${TRANSITION_TARGET} concluido. REBOOT obrigatorio antes de repetir --stage 2 ou executar --stage 3."
}

#################################
####  FASE: legacy (OpenSSL/Java)
#################################

# Insere "key = val" ao final da secao [sect], se a chave ainda nao existir,
# preservando TODAS as demais diretivas. No-op se a secao nao existir.
add_key_to_section() {
    local file="$1" sect="$2" key="$3" val="$4"
    awk -v sect="$sect" -v key="$key" -v val="$val" '
        BEGIN{insec=0; has=0}
        /^\[.*\]/{
            if(insec && !has){ print key" = "val }
            cur=$0; gsub(/^\[|\][[:space:]]*$/,"",cur)
            insec=(cur==sect); has=0
            print; next
        }
        {
            if(insec){ l=$0; sub(/^[[:space:]]+/,"",l); if(l ~ "^"key"[[:space:]]*="){has=1} }
            print
        }
        END{ if(insec && !has){ print key" = "val } }
    ' "$file" > "${file}.__tmp" && mv "${file}.__tmp" "$file"
}

install_libssl11() {
    [ "$INSTALL_LIBSSL11" = "true" ] || { log "libssl1.1 desabilitado (INSTALL_LIBSSL11=false)."; return 0; }
    if dpkg -l libssl1.1 2>/dev/null | grep -q '^ii'; then
        log "libssl1.1 ja instalada."; return 0
    fi
    local deb="libssl1.1_${LIBSSL11_VERSION}_${ARCH}.deb"
    local u1="http://deb.debian.org/debian/pool/main/o/openssl/${deb}"
    local u2="https://archive.debian.org/debian/pool/main/o/openssl/${deb}"
    log "Instalando libssl1.1 (compat ionCube PHP ${PHP_VER}) arch=${ARCH}..."
    if is_dry; then log "[DRY-RUN] baixar+instalar ${deb} (deb.debian.org/archive)"; return 0; fi
    if ( cd /usr/src && { wget -q "$u1" -O "$deb" || wget -q "$u2" -O "$deb"; } \
            && dpkg -i "$deb" >>"$LOG_FILE" 2>&1 && rm -f "$deb" ); then
        log "libssl1.1 instalada."
    else
        warn "Falha ao instalar libssl1.1. Ajuste LIBSSL11_VERSION; ionCube pode nao carregar."
    fi
}

# Configura o provider legado preservando diretivas existentes (merge seguro).
configure_openssl_legacy() {
    local cnf="/etc/ssl/openssl.cnf"
    local marker="# FLUX-OPENSSL-LEGACY-PROVIDER"
    [ -f "$cnf" ] || { warn "$cnf ausente."; return 0; }
    if grep -q "$marker" "$cnf" 2>/dev/null; then
        log "Legacy provider ja configurado em $cnf."; return 0
    fi
    log "Configurando OpenSSL legacy provider (merge seguro) em $cnf..."
    if is_dry; then log "[DRY-RUN] editar $cnf preservando engines/oid_section/ssl_conf existentes"; return 0; fi

    cp "$cnf" "${cnf}.bak_${TIMESTAMP}"

    local init_sect
    init_sect=$(awk -F= '/^[[:space:]]*openssl_conf[[:space:]]*=/{gsub(/[[:space:]]/,"",$2);print $2;exit}' "$cnf")
    if [ -z "$init_sect" ]; then
        init_sect="openssl_init"
        sed -i "1i openssl_conf = openssl_init" "$cnf"
        printf '\n[openssl_init]\n' >> "$cnf"
    fi

    add_key_to_section "$cnf" "$init_sect" "providers" "provider_sect"

    if grep -q '^\[provider_sect\]' "$cnf"; then
        add_key_to_section "$cnf" "provider_sect" "default" "default_sect"
        add_key_to_section "$cnf" "provider_sect" "legacy"  "legacy_sect"
    else
        printf '\n[provider_sect]\ndefault = default_sect\nlegacy = legacy_sect\n' >> "$cnf"
    fi

    grep -q '^\[default_sect\]' "$cnf" || printf '\n[default_sect]\nactivate = 1\n' >> "$cnf"
    grep -q '^\[legacy_sect\]'  "$cnf" || printf '\n[legacy_sect]\nactivate = 1\n'  >> "$cnf"

    printf '\n%s\n' "$marker" >> "$cnf"
    chmod 644 "$cnf"

    if openssl list -providers 2>/dev/null | grep -qi legacy; then
        log "Legacy provider ativo."
    else
        warn "Legacy provider nao confirmado. Verifique $cnf."
    fi
}

install_java11() {
    [ "$INSTALL_JAVA11" = "true" ] || { log "Java 11 desabilitado (INSTALL_JAVA11=false)."; return 0; }
    local jv
    jv=$(java -version 2>&1 | awk -F\" '/version/{print $2}' | cut -d. -f1)
    [ "$jv" = "11" ] && { log "Java 11 ja ativo."; return 0; }
    log "Instalando Java 11 (Temurin/Adoptium)..."
    if is_dry; then log "[DRY-RUN] adicionar repo Adoptium e instalar temurin-11-jdk"; return 0; fi
    if ! apt-get install -y wget gnupg >>"$LOG_FILE" 2>&1; then
        warn "Falha ao instalar wget/gnupg para configurar o repo Adoptium."
        return 1
    fi
    install -d -m 0755 /etc/apt/keyrings
    if wget -qO- https://packages.adoptium.net/artifactory/api/gpg/key/public \
            | gpg --dearmor > /etc/apt/keyrings/adoptium.gpg 2>>"$LOG_FILE"; then
        chmod 0644 /etc/apt/keyrings/adoptium.gpg
        echo "deb [signed-by=/etc/apt/keyrings/adoptium.gpg] https://packages.adoptium.net/artifactory/deb ${TARGET_CODENAME} main" \
            > /etc/apt/sources.list.d/adoptium.list
        if ! apt_update_checked "$TARGET_CODENAME"; then
            warn "apt-get update falhou apos adicionar o repo Adoptium (repositorio com erro listado acima)."
            return 1
        fi
        if apt-get install -y temurin-11-jdk >>"$LOG_FILE" 2>&1; then
            local jbin
            jbin=$(update-alternatives --list java 2>/dev/null | grep -E 'temurin-11|java-11' | head -1)
            [ -n "$jbin" ] && update-alternatives --set java "$jbin" >>"$LOG_FILE" 2>&1
            log "Java 11 instalado."
        else
            warn "Falha ao instalar temurin-11-jdk."
            return 1
        fi
    else
        warn "Falha ao obter chave GPG do Adoptium; Java 11 nao instalado."
    fi
}

phase_legacy() {
    log "=== FASE legacy: libssl1.1 + OpenSSL legacy provider + Java 11 ==="
    detect_os
    if [ "${VERSION_ID:-}" != "12" ] && [ "$CURRENT_CODENAME" != "$TARGET_CODENAME" ]; then
        warn "Fase legacy prevista para Debian 12 (atual=${CURRENT_CODENAME}). Prosseguindo com cautela."
    fi
    export DEBIAN_FRONTEND=noninteractive
    ensure_third_party_target "$CURRENT_CODENAME" || return 1
    install_libssl11
    configure_openssl_legacy
    install_java11
}

#################################
####  FASE: PHP 7.3  ############
#################################
phase_php() {
    log "=== FASE php: reinstalar PHP ${PHP_VER} via ondrej/${TARGET_CODENAME} ==="
    export DEBIAN_FRONTEND=noninteractive
    detect_os
    # Garante repo sury presente e com chave valida (pode ter sido removido
    # manualmente para contornar EXPKEYSIG durante o upgrade).
    fix_third_party_repos "${CURRENT_CODENAME:-$TARGET_CODENAME}"
    apt_update_checked || return 1

    # Conjunto minimo do FluxSBC (php7.3-json e bundled no 7.3; nao instalar)
    local pkgs="php${PHP_VER} php${PHP_VER}-common php${PHP_VER}-fpm php${PHP_VER}-mysql \
php${PHP_VER}-cli php${PHP_VER}-readline php${PHP_VER}-xml php${PHP_VER}-curl php${PHP_VER}-gd \
php${PHP_VER}-mbstring php${PHP_VER}-opcache php${PHP_VER}-imap php${PHP_VER}-geoip php${PHP_VER}-imagick"
    run_sh "apt-get install -y ${apt_opts[*]} ${pkgs}" || return $?

    # ionCube loader
    if [ -f "$IONCUBE_SO" ]; then
        log "ionCube ja presente: $IONCUBE_SO"
    elif [ -f /usr/src/ioncube/ioncube_loader_lin_${PHP_VER}.so ]; then
        run cp -f "/usr/src/ioncube/ioncube_loader_lin_${PHP_VER}.so" "/usr/lib/php/${PHP_API}/"
    else
        warn "ionCube ${PHP_VER} nao encontrado. Restaure de backup (php73-etc / /usr/src/ioncube)."
    fi
    run_sh "echo 'zend_extension = ${IONCUBE_SO}' | tee /etc/php/${PHP_VER}/fpm/conf.d/00-ioncube.ini /etc/php/${PHP_VER}/cli/conf.d/00-ioncube.ini >/dev/null"

    # Corrigir socket php-fpm no nginx (bookworm pode alterar caminho)
    local sock="/run/php/php${PHP_VER}-fpm.sock"
    if [ -f /etc/nginx/conf.d/flux.conf ]; then
        if grep -q 'fastcgi_pass' /etc/nginx/conf.d/flux.conf \
           && ! grep -q "$sock" /etc/nginx/conf.d/flux.conf; then
            warn "flux.conf nao referencia ${sock}. Ajustando fastcgi_pass."
            run_sh "sed -i -E 's#fastcgi_pass[[:space:]]+unix:[^;]+;#fastcgi_pass unix:${sock};#g' /etc/nginx/conf.d/flux.conf"
        fi
    fi

    # Desabilitar FPM de versoes indesejadas puxadas pelo upgrade
    run_sh "for s in \$(systemctl list-unit-files --no-legend 'php*-fpm.service' 2>/dev/null | awk '{print \$1}' | grep -v 'php${PHP_VER}-fpm'); do systemctl disable --now \"\$s\" 2>/dev/null || true; done"

    run systemctl enable "php${PHP_VER}-fpm"
    apply_php_fpm_override
    run systemctl restart "php${PHP_VER}-fpm"
    run_sh "php${PHP_VER} -v | tee -a '$LOG_FILE'"
}

# Override systemd: permite ao PHP-FPM escrever em /etc/freeswitch (hardening D12).
apply_php_fpm_override() {
    local svc="php${PHP_VER}-fpm"
    systemctl list-unit-files --no-legend "${svc}.service" 2>/dev/null | grep -q "^${svc}.service" \
        || { warn "[${svc}] unit ausente; override nao aplicado."; return 0; }
    local dir="/etc/systemd/system/${svc}.service.d"
    local file="${dir}/flux-freeswitch-rw.conf"
    if is_dry; then log "[DRY-RUN] criar ${file} (ReadWritePaths=/etc/freeswitch)"; return 0; fi
    mkdir -p "$dir"
    if ! grep -qs 'ReadWritePaths=/etc/freeswitch' "$file" 2>/dev/null; then
        printf '[Service]\nReadWritePaths=/etc/freeswitch\n' > "$file"
        chmod 0644 "$file"
        systemctl daemon-reload
        log "[${svc}] override ReadWritePaths=/etc/freeswitch aplicado."
    else
        log "[${svc}] override ja presente."
    fi
}

#################################
####  FASE: ODBC  ###############
#################################
phase_odbc() {
    log "=== FASE odbc: verificar unixODBC + driver MySQL ==="
    export DEBIAN_FRONTEND=noninteractive
    run_sh "apt-get install -y ${apt_opts[*]} unixodbc unixodbc-dev odbcinst" || return $?

    run mkdir -p "$ODBC_DRIVER_DIR"
    # Reinstala driver libmyodbc8 do pacote misc do FluxSBC, se ausente
    if ! ls "$ODBC_DRIVER_DIR"/libmyodbc8* >/dev/null 2>&1; then
        if [ -f "${FLUX_SOURCE_DIR}/misc/odbc.tar.gz" ]; then
            log "Reinstalando driver libmyodbc8 a partir do misc do FluxSBC."
            run_sh "cd '${FLUX_SOURCE_DIR}/misc' && tar -xzf odbc.tar.gz && \
                cp -rf libmyodbc8* '${ODBC_DRIVER_DIR}/' 2>/dev/null || \
                cp -rf odbc_conf/libmyodbc8* '${ODBC_DRIVER_DIR}/' 2>/dev/null || true"
        else
            warn "Driver libmyodbc8 ausente e misc/odbc.tar.gz nao encontrado."
        fi
    fi

    # Diagnostico
    log "Diretorio do driver ODBC: ${ODBC_DRIVER_DIR}"
    run_sh "odbcinst -q -d 2>/dev/null || true"
    run_sh "cat /etc/odbcinst.ini 2>/dev/null || true"
    # Driver= do odbcinst.ini apontando para arquivo inexistente quebra o
    # mod_odbc/CDR do FreeSWITCH sem erro visivel aqui.
    if ! is_dry && [ -r /etc/odbcinst.ini ]; then
        local drv
        while IFS= read -r drv; do
            drv="${drv%%[[:space:]]*}"
            case "$drv" in /*) ;; *) continue ;; esac
            if [ -e "$drv" ]; then
                log "odbcinst.ini: driver presente: ${drv}"
            else
                warn "odbcinst.ini aponta para driver inexistente: ${drv}"
            fi
        done < <(sed -n -E 's/^[[:space:]]*(Driver|Setup)[[:space:]]*=[[:space:]]*//p' /etc/odbcinst.ini)
    fi
    if command -v isql >/dev/null 2>&1; then
        run_sh "isql -v ${DB_NAME} 2>&1 <<<'quit' | tail -5 || true"
    fi
}

#################################
####  FASE: modulos .so  ########
#################################
phase_modules() {
    log "=== FASE modules: recompilar .so customizados contra novos headers ==="
    [ -d "$FS_MOD_DIR" ] || { warn "Dir de modulos ${FS_MOD_DIR} ausente; pulando."; return 0; }
    export DEBIAN_FRONTEND=noninteractive
    run_sh "apt-get install -y ${apt_opts[*]} git build-essential cmake automake autoconf \
libtool pkg-config libssl-dev libncurses5-dev libfreeswitch-dev" || return $?

    if [ ! -e /usr/include/freeswitch/switch.h ]; then
        warn "Headers do FreeSWITCH (libfreeswitch-dev) nao encontrados. Verifique o repo SignalWire."
    fi

    local entry name url build
    build="/tmp/flux_modbuild_${TIMESTAMP}"
    run mkdir -p "$build"
    for entry in "${CUSTOM_MODULES[@]}"; do
        name="${entry%%|*}"; url="${entry##*|}"
        log "Recompilando ${name} de ${url}"
        run_sh "cd '$build' && rm -rf '$name' && git clone --depth 1 '$url' '$name'"
        run_sh "cd '$build/$name' && sed -i 's|^FS_DIR=.*|FS_DIR=${FS_MOD_DIR}|' Makefile 2>/dev/null || true"
        run_sh "cd '$build/$name' && make -j\$(nproc) && make install"
        if [ -f "${FS_MOD_DIR}/${name}.so" ]; then
            log "${name}.so instalado."
        else
            warn "${name}.so nao encontrado apos build. Verifique o log."
        fi
    done
}

#################################
####  FASE: finalizacao  ########
#################################
phase_finalize() {
    log "=== FASE finalize: migracao Git (clone) + symlinks + permissoes + migrations ==="

    # 1) Migracao Git por CLONE novo (historias independentes)
    migrate_git_repo || { err "Migracao Git falhou; finalize interrompido antes de symlinks e migrations."; return 1; }

    # 2) Symlinks para a nova arvore (webroot + scripts Lua)
    refresh_symlinks

    # 3) Migrations de banco (falha nao impede permissoes/restart, mas deixa
    #    a fase sem marcar como concluida)
    local mig_rc=0
    if [ "$SKIP_MIGRATIONS" != "true" ]; then
        run_migrations || mig_rc=$?
    else
        log "Migrations puladas (--skip-migrations)."
    fi

    # 4) Permissoes (alinhado ao normalize_flux)
    if id www-data >/dev/null 2>&1; then
        run_sh "chown -Rf www-data:www-data '${WWWDIR}/flux' 2>/dev/null || true"
        run_sh "chown -Rf www-data:www-data '${FLUX_SOURCE_DIR}/web_interface/flux' 2>/dev/null || true"
        run_sh "chmod -Rf 755 '${WWWDIR}/flux' 2>/dev/null || true"
        run_sh "chmod -Rf 755 '${FLUX_SOURCE_DIR}' 2>/dev/null || true"
    fi

    # 5) Recarregar servicos
    run systemctl daemon-reload
    run_sh "nginx -t && systemctl restart nginx || warn 'nginx -t falhou'"
    run systemctl restart "php${PHP_VER}-fpm"
    run systemctl restart freeswitch
    local fs_rc=$?

    if [ "$mig_rc" -ne 0 ]; then
        warn "Migrations nao concluidas; fase finalize NAO marcada. Repita com --phase finalize --force."
        return "$mig_rc"
    fi
    return "$fs_rc"
}

# Normaliza URL Git para comparacao: minusculas, sem credencial, sem barra
# final e sem sufixo .git (ex.: "https://github.com/fluxtelecom/fluxv6/" do
# CONTEL era tratado como diferente de "https://github.com/fluxtelecom/fluxv6").
norm_git_url() {
    printf '%s\n' "$1" | tr '[:upper:]' '[:lower:]' \
        | sed -E 's#^(https?://)[^/@]+@#\1#; s#/+$##; s#\.git$##; s#/+$##'
}

# Guarda o que o clone novo descarta: commits locais que nao estao no
# remoto antigo (format-patch) e alteracoes nao commitadas (diff binario).
save_local_changes() {
    local dir="$1" out="$2" ahead dirty upstream
    upstream="$(git -C "$dir" rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null || true)"
    if [ -n "$upstream" ]; then
        ahead="$(git -C "$dir" rev-list --count "${upstream}..HEAD" 2>/dev/null || echo 0)"
    else
        ahead=0
        warn "Branch atual de ${dir} sem upstream; commits locais nao verificados."
    fi
    dirty="$(git -C "$dir" status --porcelain 2>/dev/null | wc -l | tr -d ' ')"
    log "Arvore atual: ${ahead} commit(s) a frente de '${upstream:-<sem upstream>}', ${dirty} alteracao(oes) nao commitada(s)."
    [ "${ahead:-0}" -gt 0 ] || [ "${dirty:-0}" -gt 0 ] || return 0
    run mkdir -p "$out" || return 1
    if [ "${ahead:-0}" -gt 0 ]; then
        run git -C "$dir" format-patch -q "${upstream}..HEAD" -o "$out/commits_locais" \
            || { err "format-patch dos commits locais falhou."; return 1; }
        run_sh "git -C '$dir' log --oneline '${upstream}..HEAD' > '$out/commits_locais.txt'" || return 1
    fi
    if [ "${dirty:-0}" -gt 0 ]; then
        run_sh "git -C '$dir' diff --binary HEAD > '$out/alteracoes_nao_commitadas.patch' && \
            git -C '$dir' status --porcelain > '$out/status_porcelain.txt'" || return 1
    fi
    log "Alteracoes locais guardadas em ${out}."
}

# Migracao entre repositorios de historia INDEPENDENTE: clone novo, preservando
# a arvore atual em ${FLUX_SOURCE_DIR}_legado_<timestamp> (nao deleta nada).
migrate_git_repo() {
    [ -d "$FLUX_SOURCE_DIR" ] || { warn "Dir ${FLUX_SOURCE_DIR} ausente."; return 0; }
    local cur cur_n legado po
    cur="$(git -C "$FLUX_SOURCE_DIR" remote get-url "$GIT_REMOTE" 2>/dev/null || echo '')"
    cur_n="$(norm_git_url "$cur")"
    log "Origem Git atual: ${cur:-<nenhuma>}"

    if [ -n "$cur" ] && [ "$cur_n" != "$(norm_git_url "$GIT_URL_NEW")" ] \
            && [ "$cur_n" != "$(norm_git_url "$GIT_URL_OLD")" ]; then
        warn "Origem atual diferente de GIT_URL_OLD (${GIT_URL_OLD}) e de GIT_URL_NEW; confira o config do servidor."
    fi

    if [ -n "$cur" ] && [ "$cur_n" = "$(norm_git_url "$GIT_URL_NEW")" ]; then
        log "Repositorio ja e o novo; pull incremental."
        run git -C "$FLUX_SOURCE_DIR" fetch "$GIT_REMOTE"
        run_sh "git -C '$FLUX_SOURCE_DIR' checkout '$GIT_BRANCH' 2>/dev/null || true"
        run git -C "$FLUX_SOURCE_DIR" pull --ff-only "$GIT_REMOTE" "$GIT_BRANCH" \
            || warn "pull --ff-only falhou; resolva manualmente."
        return 0
    fi

    confirm "Migrar de '${cur:-<nenhuma>}' para '${GIT_URL_NEW}' via CLONE novo (historias independentes)?" \
        || { warn "Migracao Git pulada pelo operador."; return 0; }

    legado="${FLUX_SOURCE_DIR}_legado_${TIMESTAMP}"
    if [ -d "${FLUX_SOURCE_DIR}/.git" ]; then
        save_local_changes "$FLUX_SOURCE_DIR" "${FLUX_SOURCE_DIR}_alteracoes_locais_${TIMESTAMP}" \
            || { err "Falha ao guardar alteracoes locais; clone NAO executado."; return 1; }
    fi
    run mv "$FLUX_SOURCE_DIR" "$legado"
    if ! run git clone "$GIT_URL_NEW" "$FLUX_SOURCE_DIR"; then
        err "git clone falhou. Restaurando arvore legada."
        run mv "$legado" "$FLUX_SOURCE_DIR"
        return 1
    fi
    run_sh "git -C '$FLUX_SOURCE_DIR' checkout '$GIT_BRANCH' 2>/dev/null || true"
    log "Novo repositorio clonado. Legado preservado em: ${legado}"

    # Recompila catalogos gettext (.mo) na nova arvore, se houver .po
    if ! is_dry; then
        while IFS= read -r po; do
            [ -n "$po" ] || continue
            msgfmt "$po" -o "${po%.po}.mo" 2>>"$LOG_FILE" || true
        done < <(find "$FLUX_SOURCE_DIR" -type f -name 'messages.po' 2>/dev/null)
    fi

    warn "Conteudo NAO versionado da arvore antiga ficou em ${legado}."
    warn "Runtime (/var/lib/flux, /etc/freeswitch, /etc/nginx) foi preservado; revise diffs manuais se necessario."
}

# (Re)cria symlinks apontando para a nova arvore.
refresh_symlinks() {
    # Scripts Lua (frágil apos upgrade do pacote freeswitch)
    local link="${FS_DIR}/scripts"
    local target="${FLUX_SOURCE_DIR}/freeswitch/scripts"
    if [ -d "$target" ]; then
        if [ ! -L "$link" ] && [ -e "$link" ]; then
            run_sh "mv -f '$link' '/tmp/fs_scripts.old_${TIMESTAMP}'"
        fi
        run ln -sfn "$target" "$link"
        log "Symlink Lua: ${link} -> ${target}"
    else
        warn "Alvo do symlink Lua ausente: $target"
    fi

    # Webroot
    [ -d "${FLUX_SOURCE_DIR}/web_interface/flux" ] \
        && run ln -sfn "${FLUX_SOURCE_DIR}/web_interface/flux" "${WWWDIR}/flux" \
        || warn "web_interface/flux ausente na nova arvore."
    [ -d "${FLUX_SOURCE_DIR}/freeswitch/fs" ] \
        && run ln -sfn "${FLUX_SOURCE_DIR}/freeswitch/fs" "${WWWDIR}/fs" \
        || warn "freeswitch/fs ausente na nova arvore."
}

# Consulta escalar no banco (-N -B). Uso: db_scalar <cnf> <sql>
db_scalar() {
    mysql --defaults-extra-file="$1" "$DB_NAME" -N -B -e "$2" 2>>"$LOG_FILE"
}

# Remove NO_ZERO_DATE e NO_ZERO_IN_DATE de uma lista de sql_mode.
relax_sql_mode() {
    printf '%s\n' "$1" | tr ',' '\n' \
        | awk 'NF && $0 != "NO_ZERO_DATE" && $0 != "NO_ZERO_IN_DATE"' | paste -sd, -
}

# Aplica migrations pendentes de database/updates, registrando cada uma em
# sql_migration_history. Protecoes:
#   - lista as pendentes antes de aplicar (tambem em --dry-run, so leitura);
#   - historico ausente/vazio = TODAS seriam aplicadas: aborta, salvo
#     ALLOW_FULL_MIGRATIONS=true;
#   - pede confirmacao com a contagem;
#   - para na primeira migration com falha.
# Retorno: 0 = ok/nada a fazer/pulado pelo operador; 1 = abortado ou falha.
run_migrations() {
    local mdir="${FLUX_SOURCE_DIR}/database/updates"
    local log_table="sql_migration_history"
    [ -d "$mdir" ] || { warn "Dir de migrations ausente: $mdir"; return 0; }
    resolve_db_credentials
    [ -n "$DB_PASS" ] || { warn "Sem credencial de DB; pulando migrations."; return 0; }

    local -a files=() pending=()
    local f fn applied has_table applied_total=0
    while IFS= read -r f; do
        [ -n "$f" ] && files+=("$f")
    done < <(find "$mdir" -maxdepth 1 -type f -name '*.sql' 2>/dev/null | sort)
    [ "${#files[@]}" -gt 0 ] || { log "Nenhuma migration em $mdir."; return 0; }

    local cnf; cnf="$(mysql_cnf)"

    if ! has_table="$(db_scalar "$cnf" "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='${DB_NAME}' AND table_name='${log_table}';")"; then
        err "Falha ao consultar o banco '${DB_NAME}'; migrations NAO aplicadas."
        rm -f "$cnf"; TMP_MYCNF=""; return 1
    fi
    if [ "$has_table" = "1" ]; then
        applied_total="$(db_scalar "$cnf" "SELECT COUNT(*) FROM ${log_table};")"
        applied_total="${applied_total:-0}"
    fi

    for f in "${files[@]}"; do
        fn="$(basename "$f")"
        applied=0
        if [ "$has_table" = "1" ]; then
            applied="$(db_scalar "$cnf" "SELECT COUNT(*) FROM ${log_table} WHERE sql_file_name='${fn//\'/\'\'}';")"
        fi
        [ "${applied:-0}" -eq 0 ] && pending+=("$f")
    done

    log "Migrations: arquivos=${#files[@]} registradas=${applied_total} pendentes=${#pending[@]}"
    if [ "${#pending[@]}" -eq 0 ]; then
        log "Nenhuma migration pendente."
        rm -f "$cnf"; TMP_MYCNF=""; return 0
    fi
    for f in "${pending[@]}"; do log "  pendente: $(basename "$f")"; done

    if is_dry; then
        log "[DRY-RUN] nenhuma migration aplicada."
        rm -f "$cnf"; TMP_MYCNF=""; return 0
    fi

    if [ "$applied_total" -eq 0 ] && [ "${ALLOW_FULL_MIGRATIONS:-false}" != "true" ]; then
        err "Historico '${log_table}' ausente ou vazio: TODAS as ${#files[@]} migrations seriam aplicadas."
        err "Registre as ja aplicadas em ${log_table} ou aplique manualmente; para forcar: ALLOW_FULL_MIGRATIONS=true."
        rm -f "$cnf"; TMP_MYCNF=""; return 1
    fi

    if ! confirm "Aplicar ${#pending[@]} migration(s) pendente(s) em '${DB_NAME}'?"; then
        warn "Migrations puladas pelo operador."
        rm -f "$cnf"; TMP_MYCNF=""; return 0
    fi

    if [ "$has_table" != "1" ]; then
        db_scalar "$cnf" "CREATE TABLE IF NOT EXISTS ${log_table}(id INT AUTO_INCREMENT PRIMARY KEY, sql_file_name VARCHAR(255), applied_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP);" \
            || { err "Falha ao criar ${log_table}."; rm -f "$cnf"; TMP_MYCNF=""; return 1; }
    fi

    # MySQL 8 com NO_ZERO_DATE/NO_ZERO_IN_DATE recusa defaults de data zero
    # que varias migrations usam ou herdam (ERROR 1067 em cdrs.end_stamp no
    # CONTEL). O modo e relaxado so na sessao do cliente que aplica cada
    # arquivo; o sql_mode GLOBAL nao e alterado.
    local sql_mode_orig sql_mode_mig
    local -a init_opt=()
    sql_mode_orig="$(db_scalar "$cnf" "SELECT @@GLOBAL.sql_mode;" || true)"
    sql_mode_mig="$(relax_sql_mode "$sql_mode_orig")"
    if [ "$sql_mode_mig" != "$sql_mode_orig" ]; then
        init_opt=("--init-command=SET SESSION sql_mode='${sql_mode_mig}'")
        log "sql_mode das migrations (somente sessao): '${sql_mode_mig}' (global: '${sql_mode_orig}')"
    fi

    local rc=0
    for f in "${pending[@]}"; do
        fn="$(basename "$f")"
        log "Aplicando migration: $fn"
        if mysql --defaults-extra-file="$cnf" "${init_opt[@]}" "$DB_NAME" < "$f" >>"$LOG_FILE" 2>&1; then
            db_scalar "$cnf" "INSERT INTO ${log_table}(sql_file_name) VALUES('${fn//\'/\'\'}');" \
                || { err "Migration $fn aplicada, mas NAO registrada em ${log_table}."; rc=1; break; }
        else
            err "Falha na migration $fn. Demais pendentes NAO aplicadas; corrija e repita."
            rc=1; break
        fi
    done
    rm -f "$cnf"; TMP_MYCNF=""
    return "$rc"
}

#################################
####  FASE: smoke test  #########
#################################
#################################
####  FASE: ferramentas  ########
#################################
# Paridade com o flux_install.sh em hosts antigos: fail2ban + jails do Event
# Guard, logrotate e sudoers.d. Arquivo existente e diferente e copiado para
# ${TOOLS_BACKUP_DIR} antes de ser substituido; se a validacao de uma etapa
# falhar, os arquivos daquela etapa voltam ao estado anterior.

# Registro "destino|copia" (copia vazia = destino nao existia antes).
TOOLS_CHANGED=()

tools_backup() {
    local dst="$1" bkp
    if [ -e "$dst" ]; then
        bkp="${TOOLS_BACKUP_DIR}${dst}"
        run mkdir -p "$(dirname "$bkp")" || return 1
        run cp -a "$dst" "$bkp" || return 1
        TOOLS_CHANGED+=("${dst}|${bkp}")
    else
        TOOLS_CHANGED+=("${dst}|")
    fi
}

# Instala src em dst (root:root, modo informado). Conteudo igual: nao altera.
tools_install_file() {
    local src="$1" dst="$2" mode="$3"
    [ -f "$src" ] || { err "arquivo de origem ausente: ${src}"; return 1; }
    if [ -f "$dst" ] && cmp -s "$src" "$dst"; then
        log "${dst}: sem alteracao."
        return 0
    fi
    tools_backup "$dst" || return 1
    run install -D -m "$mode" -o root -g root "$src" "$dst" || return 1
    log "${dst}: instalado a partir de ${src}."
}

# Desfaz, do mais recente ao mais antigo, as alteracoes a partir do indice $1.
tools_restore_from() {
    local from="$1" i entry dst bkp
    for (( i=${#TOOLS_CHANGED[@]}-1; i>=from; i-- )); do
        entry="${TOOLS_CHANGED[$i]}"; dst="${entry%%|*}"; bkp="${entry#*|}"
        if [ -n "$bkp" ]; then
            run rm -f "$dst" && run cp -a "$bkp" "$dst" && warn "${dst}: restaurado de ${bkp}."
        else
            run rm -f "$dst" && warn "${dst}: removido (nao existia antes)."
        fi
    done
}

# Instala apenas os pacotes ausentes.
tools_apt_install() {
    local p missing=()
    for p in "$@"; do
        dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q 'install ok installed' || missing+=("$p")
    done
    if [ "${#missing[@]}" -eq 0 ]; then
        log "pacotes ja instalados: $*"
        return 0
    fi
    export DEBIAN_FRONTEND=noninteractive
    if [ "$TOOLS_APT_UPDATED" != "true" ]; then
        apt_update_checked || return 1
        TOOLS_APT_UPDATED="true"
    fi
    run apt-get install -y "${apt_opts[@]}" "${missing[@]}"
}
TOOLS_APT_UPDATED="false"

tools_fail2ban() {
    local src="${FLUX_CONFIG_SRC}/fail2ban" f jail start rc=0
    local jails=(sip-auth-fail sip-auth-ip)
    for f in "${jails[@]}" event_guard; do
        [ -f "${src}/${f}.conf" ] || { err "fail2ban: ${src}/${f}.conf ausente; etapa pulada."; return 1; }
    done
    tools_apt_install fail2ban || { err "fail2ban: instalacao falhou."; return 1; }
    tools_apt_install geoip-bin geoip-database \
        || warn "geoip-bin/geoip-database nao instalados; Event Guard fica sem geolocalizacao."

    start=${#TOOLS_CHANGED[@]}
    # jail.local so e criado quando nao existe (preserva customizacoes).
    if [ -f /etc/fail2ban/jail.local ]; then
        log "/etc/fail2ban/jail.local ja existe; mantido."
    else
        tools_backup /etc/fail2ban/jail.local || return 1
        run cp /etc/fail2ban/jail.conf /etc/fail2ban/jail.local || { tools_restore_from "$start"; return 1; }
        log "/etc/fail2ban/jail.local criado a partir de jail.conf."
    fi
    for f in "${jails[@]}"; do
        tools_install_file "${src}/${f}.conf" "/etc/fail2ban/filter.d/${f}.conf" 0644 || rc=1
    done
    tools_install_file "${src}/event_guard.conf" /etc/fail2ban/jail.d/event_guard.conf 0644 || rc=1
    if [ "$rc" -ne 0 ]; then
        tools_restore_from "$start"
        return 1
    fi

    if is_dry; then
        log "[DRY-RUN] fail2ban-client --test; enable + reload/start; status dos jails ${jails[*]}"
        return 0
    fi
    if ! fail2ban-client --test >>"$LOG_FILE" 2>&1; then
        err "fail2ban: configuracao invalida (detalhes no log); revertendo os arquivos."
        tools_restore_from "$start"
        return 1
    fi
    run systemctl enable fail2ban || warn "fail2ban: systemctl enable falhou."
    if systemctl is-active --quiet fail2ban; then
        run systemctl reload fail2ban
    else
        run systemctl start fail2ban
    fi || { err "fail2ban: reload/start falhou (journalctl -u fail2ban)."; return 1; }
    sleep 2
    for jail in "${jails[@]}"; do
        if fail2ban-client status "$jail" >/dev/null 2>&1; then
            log "fail2ban: jail ${jail} ativo."
        else
            err "fail2ban: jail ${jail} nao iniciou (ver /var/log/fail2ban.log)."
            rc=1
        fi
    done
    return "$rc"
}

tools_logrotate() {
    local src="${FLUX_CONFIG_SRC}/logrotate.d" f start rc=0
    [ -d "$src" ] || { err "logrotate: ${src} ausente; etapa pulada."; return 1; }
    tools_apt_install logrotate || { err "logrotate: instalacao falhou."; return 1; }

    start=${#TOOLS_CHANGED[@]}
    for f in "$src"/*; do
        [ -f "$f" ] || continue
        tools_install_file "$f" "/etc/logrotate.d/$(basename "$f")" 0644 || rc=1
    done
    # Limites do rsyslog como no flux_install.sh (size 30M, rotate 5).
    if [ -f /etc/logrotate.d/rsyslog ] && grep -qwE 'daily|weekly|rotate 7' /etc/logrotate.d/rsyslog; then
        tools_backup /etc/logrotate.d/rsyslog || rc=1
        run sed -i -e 's/daily/size 30M/g' -e 's/weekly/size 30M/g' -e 's/rotate 7/rotate 5/g' \
            /etc/logrotate.d/rsyslog || rc=1
    fi
    if [ "$rc" -ne 0 ]; then
        tools_restore_from "$start"
        return 1
    fi
    # Valida sem rotacionar (o instalador usa -f; no upgrade nao forca rotacao).
    if ! is_dry && ! logrotate -d /etc/logrotate.conf >>"$LOG_FILE" 2>&1; then
        err "logrotate: configuracao invalida (logrotate -d, detalhes no log); revertendo os arquivos."
        tools_restore_from "$start"
        return 1
    fi
    log "logrotate: configuracao validada."
}

tools_sudoers() {
    local src="${FLUX_CONFIG_SRC}/sudoers.d" name start rc=0
    [ -d "$src" ] || { err "sudoers: ${src} ausente; etapa pulada."; return 1; }
    [ "${#SUDOERS_FILES[@]}" -gt 0 ] || { log "sudoers: SUDOERS_FILES vazio; nada a instalar."; return 0; }
    tools_apt_install sudo || { err "sudoers: instalacao do sudo falhou."; return 1; }

    for name in "${SUDOERS_FILES[@]}"; do
        case "$name" in
            ''|*/*|*.*|*~) err "sudoers: nome invalido '${name}' (sudo ignora nomes com '.' ou '~')."; rc=1; continue ;;
        esac
        if [ ! -f "${src}/${name}" ]; then
            err "sudoers: ${src}/${name} ausente; pulado."; rc=1; continue
        fi
        if command -v visudo >/dev/null 2>&1 && ! visudo -c -f "${src}/${name}" >>"$LOG_FILE" 2>&1; then
            err "sudoers: sintaxe invalida em ${src}/${name}; nao instalado."; rc=1; continue
        fi
        start=${#TOOLS_CHANGED[@]}
        tools_install_file "${src}/${name}" "/etc/sudoers.d/${name}" 0440 || { rc=1; continue; }
        if ! is_dry && ! visudo -c >>"$LOG_FILE" 2>&1; then
            err "sudoers: visudo -c falhou apos instalar ${name}; revertendo."
            tools_restore_from "$start"
            rc=1
        fi
    done
    [ "$rc" -eq 0 ] && log "sudoers: ${SUDOERS_FILES[*]} validados."
    return "$rc"
}

phase_tools() {
    log "=== FASE tools: fail2ban (Event Guard) + logrotate + sudoers.d ==="
    if [ ! -d "$FLUX_CONFIG_SRC" ]; then
        err "${FLUX_CONFIG_SRC} ausente: rode o finalize (clone do repositorio novo) antes."
        return 1
    fi
    log "Origem: ${FLUX_CONFIG_SRC} | copia dos arquivos substituidos: ${TOOLS_BACKUP_DIR}"
    local rc=0
    if [ "$INSTALL_FAIL2BAN" = "true" ]; then tools_fail2ban || rc=1
    else log "fail2ban: desativado (INSTALL_FAIL2BAN=${INSTALL_FAIL2BAN})."; fi
    if [ "$CONFIGURE_LOGROTATE" = "true" ]; then tools_logrotate || rc=1
    else log "logrotate: desativado (CONFIGURE_LOGROTATE=${CONFIGURE_LOGROTATE})."; fi
    if [ "$CONFIGURE_SUDOERS" = "true" ]; then tools_sudoers || rc=1
    else log "sudoers: desativado (CONFIGURE_SUDOERS=${CONFIGURE_SUDOERS})."; fi
    [ "$rc" -eq 0 ] || warn "fase tools com falhas; corrija e repita com --phase tools --force."
    return "$rc"
}

phase_smoke() {
    log "=== FASE smoke: validacao pos-upgrade ==="
    local fail=0
    # 0 perfis sofia = SBC sem sinalizacao SIP (CONTEL: smoke SUCESSO com 0
    # perfis). Compara com EXPECTED_SOFIA_PROFILES ou com a linha de base.
    check_sofia_profiles() {
        local atuais esperados p
        atuais="$(sofia_profiles)"
        if [ -z "$atuais" ]; then
            err "sofia: nenhum perfil ativo"; fail=$((fail+1)); return
        fi
        log "sofia: perfis ativos: $(printf '%s\n' "$atuais" | paste -sd' ' -)"
        if [ -n "$EXPECTED_SOFIA_PROFILES" ]; then
            esperados="$(printf '%s\n' "$EXPECTED_SOFIA_PROFILES" | tr ',' ' ' | tr -s ' ' '\n' | sed '/^$/d')"
        elif [ -s "$SOFIA_BASELINE_FILE" ]; then
            esperados="$(cat "$SOFIA_BASELINE_FILE")"
        else
            warn "sofia: sem EXPECTED_SOFIA_PROFILES nem linha de base; so a contagem foi verificada."
            return
        fi
        while IFS= read -r p; do
            [ -n "$p" ] || continue
            if printf '%s\n' "$atuais" | grep -qxF "$p"; then
                log "sofia: perfil ${p}: ativo"
            else
                err "sofia: perfil ${p}: AUSENTE"; fail=$((fail+1))
            fi
        done <<<"$esperados"
    }
    check_active() {
        if systemctl is-active --quiet "$1"; then log "servico $1: ativo";
        else err "servico $1: INATIVO"; fail=$((fail+1)); fi
    }
    check_active "php${PHP_VER}-fpm"
    check_active nginx
    check_active freeswitch
    systemctl list-unit-files --no-legend 'mysql*.service' 2>/dev/null | grep -q . && check_active mysql
    if [ "$INSTALL_FAIL2BAN" = "true" ] \
        && systemctl list-unit-files --no-legend fail2ban.service 2>/dev/null | grep -q .; then
        check_active fail2ban
    fi

    run_sh "php${PHP_VER} -v | grep -i ioncube && echo 'ionCube: OK' || echo 'ionCube: AUSENTE'"
    run_sh "nginx -t 2>&1 | tail -2"

    if command -v fs_cli >/dev/null 2>&1; then
        run_sh "fs_cli -x 'version' 2>/dev/null | head -1 || true"
        run_sh "fs_cli -x 'sofia status' 2>/dev/null | head -20 || true"
        check_sofia_profiles
        local m
        for entry in "${CUSTOM_MODULES[@]}"; do
            m="${entry%%|*}"
            run_sh "fs_cli -x 'module_exists ${m}' 2>/dev/null | grep -qi true \
                && echo 'modulo ${m}: carregado' || echo 'modulo ${m}: NAO carregado'"
        done
    else
        warn "fs_cli indisponivel para checagem SIP."
    fi

    # Conectividade DB
    resolve_db_credentials
    if [ -n "$DB_PASS" ] && ! is_dry; then
        local cnf; cnf="$(mysql_cnf)"
        mysql --defaults-extra-file="$cnf" "$DB_NAME" -e "SELECT 1;" >/dev/null 2>&1 \
            && log "conexao MySQL (${DB_USER}@${DB_NAME}): OK" \
            || { err "conexao MySQL falhou"; fail=$((fail+1)); }
        rm -f "$cnf"; TMP_MYCNF=""
    fi

    # Web local
    run_sh "curl -k -s -o /dev/null -w 'HTTP %{http_code}\n' https://$NGINX_URL/ 2>/dev/null || true"

    if [ "$fail" -eq 0 ]; then log "Smoke test: SUCESSO."; else err "Smoke test: ${fail} falha(s)."; fi
    return "$fail"
}

#################################
####  ROLLBACK  #################
#################################
do_rollback() {
    log "=== ROLLBACK: restaurar camada FluxSBC de backup ==="
    warn "Rollback de S.O. (Bookworm->Bullseye) NAO e feito aqui: use o SNAPSHOT da VM."
    warn "Este rollback restaura app/config/DB para o caso de o SO estar OK e a camada FluxSBC ter quebrado."
    [ -n "$BACKUP_DIR" ] && [ -d "$BACKUP_DIR" ] || die "Informe --backup-dir valido." 7

    if [ -f "${BACKUP_DIR}/SHA256SUMS" ]; then
        run_sh "cd '$BACKUP_DIR' && sha256sum -c SHA256SUMS" \
            || confirm "Checksums do backup falharam. Continuar mesmo assim?" || exit 8
    fi
    confirm "Restaurar FluxSBC a partir de ${BACKUP_DIR}? Isso sobrescreve configs atuais." || exit 0

    local g
    for g in freeswitch-etc freeswitch-mods freeswitch-misc php73-etc nginx-etc \
             mysql-etc odbc cron sudoers systemd fail2ban chrony openssl flux-runtime flux-app; do
        if [ -f "${BACKUP_DIR}/${g}.tar.gz" ]; then
            log "Restaurando grupo: $g"
            run tar -xzpf "${BACKUP_DIR}/${g}.tar.gz" -C / --absolute-names
        fi
    done

    # Banco
    if [ -f "${BACKUP_DIR}/mysql-${DB_NAME}.sql.gz" ]; then
        resolve_db_credentials
        if [ -n "$DB_PASS" ]; then
            confirm "Restaurar o banco '${DB_NAME}' do dump? (sobrescreve dados atuais)" && {
                local cnf; cnf="$(mysql_cnf)"
                run_sh "zcat '${BACKUP_DIR}/mysql-${DB_NAME}.sql.gz' | mysql --defaults-extra-file='$cnf'"
                rm -f "$cnf"; TMP_MYCNF=""
            }
        else
            warn "Sem credencial de DB; dump nao restaurado."
        fi
    fi

    run systemctl daemon-reload
    run_sh "nginx -t && systemctl restart nginx || true"
    run_sh "systemctl restart php${PHP_VER}-fpm 2>/dev/null || true"
    run systemctl restart freeswitch
    log "Rollback da camada FluxSBC concluido. Valide com --phase smoke."
}

#################################
####  orquestracao  #############
#################################
run_phase() {
    local name="$1"
    local state_key="${2:-$name}" legacy_key="${3:-}"
    if [ "$#" -lt 2 ] && { [ "$name" = "sources" ] || [ "$name" = "upgrade" ]; }; then
        detect_os
        resolve_transition_target || return 1
        state_key="${name}-${TRANSITION_TARGET}"
        [ "$TRANSITION_TARGET" = "$TARGET_CODENAME" ] && legacy_key="$name"
    fi
    if [ "$FORCE" != "true" ] && { state_done "$state_key" || { [ -n "$legacy_key" ] && state_done "$legacy_key"; }; }; then
        log "Fase '${state_key}' ja concluida (use --force para repetir). Pulando."
        return 0
    fi
    case "$name" in
        check)    phase_check ;;
        prepare)  phase_prepare ;;
        sources)  phase_sources ;;
        upgrade)  phase_upgrade ;;
        legacy)   phase_legacy ;;
        php)      phase_php ;;
        odbc)     phase_odbc ;;
        modules)  phase_modules ;;
        finalize) phase_finalize ;;
        tools)    phase_tools ;;
        smoke)    phase_smoke ;;
        *) die "fase desconhecida: $name" ;;
    esac
    local rc=$?
    [ "$rc" -eq 0 ] && state_mark "$state_key"
    return "$rc"
}

run_stage() {
    case "$1" in
        1) for p in check prepare; do run_phase "$p" || die "estagio 1 abortado."; done
           log "ESTAGIO 1 OK. REBOOTE e execute: $0 --stage 2" ;;
        2)
           detect_os
           resolve_transition_target || die "origem/suite nao suportada."
           if [ "$CURRENT_CODENAME" = "bullseye" ]; then
               if state_done "sources-bullseye" || state_done "upgrade-bullseye"; then
                   run_phase check "check-${CURRENT_CODENAME}" || die "estagio 2 abortado."
               else
                   run_phase check "check-${CURRENT_CODENAME}" check || die "estagio 2 abortado."
               fi
           else
               run_phase check "check-${CURRENT_CODENAME}" || die "estagio 2 abortado."
           fi
           if [ "$TRANSITION_TARGET" = "$TARGET_CODENAME" ]; then
               for p in sources upgrade; do
                   run_phase "$p" "${p}-${TRANSITION_TARGET}" "$p" || die "estagio 2 abortado."
               done
           else
               for p in sources upgrade; do
                   run_phase "$p" "${p}-${TRANSITION_TARGET}" || die "estagio 2 abortado."
               done
           fi
           if [ "$TRANSITION_TARGET" = "$INTERMEDIATE_CODENAME" ]; then
               warn "Bullseye e uma etapa intermediaria e seu suporte LTS terminou em 31/08/2026."
               log "ESTAGIO BUSTER -> BULLSEYE OK. REBOOTE, execute novamente o precheck e repita: $0 --stage 2"
           else
               log "ESTAGIO -> ${TRANSITION_TARGET} OK. REBOOTE e execute: $0 --stage 3"
           fi
           ;;
        3)
           detect_os
           [ "$CURRENT_CODENAME" = "$TARGET_CODENAME" ] || die "estagio 3 requer ${TARGET_CODENAME}; SO atual: ${CURRENT_CODENAME}."
           local stage_rc=0
           save_sofia_baseline
           for p in legacy php odbc modules finalize tools smoke; do
               run_phase "$p" || { warn "fase '$p' com falha; revise o log."; stage_rc=1; }
           done
           [ "$stage_rc" -eq 0 ] && log "ESTAGIO 3 concluido. Revise o smoke test acima." \
               || err "ESTAGIO 3 terminou com falhas; fases afetadas nao foram marcadas como concluidas."
           return "$stage_rc"
           ;;
        *) die "estagio invalido: $1 (use 1, 2 ou 3)" ;;
    esac
}

#################################
####  menu interativo  ##########
#################################

# Fases oferecidas no menu. Se a sua versao do script tiver fases extras
# (ex: repos), basta acrescentar o nome aqui.
if [ -z "${MENU_PHASES+x}" ]; then
    MENU_PHASES=(check prepare sources upgrade legacy php odbc modules finalize tools smoke)
fi

menu_status() {
    local dr="NAO"; is_dry && dr="SIM"
    local done_list="nenhuma"
    if [ -f "$STATE_FILE" ]; then
        done_list="$(tr '\n' ' ' < "$STATE_FILE" | sed 's/[[:space:]]*$//')"
        [ -n "$done_list" ] || done_list="nenhuma"
    fi
    echo
    echo "==============================================================="
    echo " FluxSBC - Upgrade Debian -> ${TARGET_CODENAME}"
    echo "==============================================================="
    echo " Servidor : ${SERVER_LABEL}"
    echo " SO atual : ${CURRENT_CODENAME:-?}  |  Flux: ${FLUX_SOURCE_DIR}"
    echo " DRY-RUN  : ${dr}"
    echo " Backup   : ${BACKUP_DIR:-<nao informado>}"
    echo " Fases OK : ${done_list}"
    echo " Log      : ${LOG_FILE}"
    echo "---------------------------------------------------------------"
}

menu_pause() {
    echo
    read -r -p "Pressione ENTER para voltar ao menu... " _ || true
}

menu_phases() {
    local i=1 p choice
    echo
    echo " Fases disponiveis:"
    for p in "${MENU_PHASES[@]}"; do
        if state_done "$p"; then
            printf "  %2d) %-10s [ja concluida]\n" "$i" "$p"
        else
            printf "  %2d) %-10s\n" "$i" "$p"
        fi
        i=$((i + 1))
    done
    echo "   0) Voltar"
    echo
    read -r -p "Fase: " choice || return 0
    [ "$choice" = "0" ] && return 0
    case "$choice" in
        ''|*[!0-9]*) echo "Opcao invalida."; return 0 ;;
    esac
    if [ "$choice" -lt 1 ] || [ "$choice" -gt "${#MENU_PHASES[@]}" ]; then
        echo "Opcao invalida."; return 0
    fi
    local sel="${MENU_PHASES[$((choice - 1))]}"
    is_dry || confirm "Executar a fase '${sel}' AGORA neste servidor?" || return 0
    run_phase "$sel" || warn "fase '${sel}' retornou erro; revise o log."
}

menu_backup_dir() {
    local d
    echo
    read -r -p "Caminho do diretorio de backup (vazio = manter atual): " d || return 0
    [ -z "$d" ] && return 0
    if [ -d "$d" ]; then
        BACKUP_DIR="$d"; log "Backup dir definido: $BACKUP_DIR"
    else
        echo "Diretorio inexistente: $d"
    fi
}

main_menu() {
    detect_os
    local opt
    while true; do
        menu_status
        echo "  1) Estagio 1 - preparar (check + prepare)      -> depois REBOOT"
        echo "  2) Estagio 2 - proximo salto APT + upgrade     -> depois REBOOT"
        echo "     Em Buster, execute o estagio 2 novamente apos o primeiro reboot."
        echo "  3) Estagio 3 - legacy/PHP/ODBC/modulos/Git/smoke"
        echo "  4) Executar uma fase individual"
        echo "  5) Alternar DRY-RUN"
        echo "  6) Definir diretorio de backup"
        echo "  7) Rollback da camada FluxSBC (exige backup)"
        echo "  8) Ajuda (--help)"
        echo "  0) Sair"
        echo
        read -r -p "Opcao: " opt || { echo; return 0; }
        case "$opt" in
            1|2|3)
                if ! is_dry; then
                    confirm "Executar o ESTAGIO ${opt} AGORA em '${SERVER_LABEL}'?" || { menu_pause; continue; }
                fi
                run_stage "$opt" || warn "estagio ${opt} retornou erro; revise o log."
                menu_pause
                ;;
            4) menu_phases; menu_pause ;;
            5)
                if is_dry; then DRY_RUN="false"; log "DRY-RUN desativado (execucao REAL)."
                else DRY_RUN="true"; log "DRY-RUN ativado (nenhuma alteracao sera aplicada)."; fi
                ;;
            6) menu_backup_dir ;;
            7)
                if [ -z "$BACKUP_DIR" ]; then
                    echo "Informe primeiro o diretorio de backup (opcao 6)."
                else
                    do_rollback || warn "rollback retornou erro; revise o log."
                fi
                menu_pause
                ;;
            8) "$0" --help | ${PAGER:-less} 2>/dev/null || "$0" --help; menu_pause ;;
            0) log "Saindo do menu."; return 0 ;;
            *) echo "Opcao invalida." ;;
        esac
    done
}

#################################
####  parse de argumentos  ######
#################################
while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run) DRY_RUN="true" ;;
        --rollback) DO_ROLLBACK="true" ;;
        --yes|-y) ASSUME_YES="true" ;;
        --skip-migrations) SKIP_MIGRATIONS="true" ;;
        --force) FORCE="true" ;;
        --stage) STAGE="${2:-}"; shift ;;
        --phase) SINGLE_PHASE="${2:-}"; shift ;;
        --backup-dir) BACKUP_DIR="${2:-}"; shift ;;
        --config=*) : ;;  # ja carregado no topo
        -h|--help) usage 0 ;;
        *) die "argumento desconhecido: $1 (use --help)" ;;
    esac
    shift
done

mkdir -p "$LOG_DIR"; touch "$LOG_FILE"
log "FluxSBC upgrade | dry_run=${DRY_RUN} | alvo=${TARGET_CODENAME} | log=${LOG_FILE}"
is_dry && log "MODO DRY-RUN: nenhuma alteracao sera aplicada."

if [ "$DO_ROLLBACK" = "true" ]; then
    do_rollback
    exit $?
fi

if [ -n "$SINGLE_PHASE" ]; then
    run_phase "$SINGLE_PHASE"; exit $?
fi

if [ -n "$STAGE" ]; then
    run_stage "$STAGE"; exit $?
fi

# Sem stage/phase: menu interativo (apenas em terminal). Em execucao nao
# interativa (cron, pipe, redirecionamento) mantem o aviso e sai sem agir.
if [ -t 0 ] && [ -t 1 ] && [ "$ASSUME_YES" != "true" ]; then
    main_menu
    exit $?
fi

log "Nenhum --stage/--phase informado (execucao nao interativa)."
log "Sequencia: --stage 1 (reboot) -> --stage 2 (Buster pode exigir repeticao apos reboot) -> --stage 3"
log "Simulacao: adicione --dry-run a qualquer chamada."
exit 0
