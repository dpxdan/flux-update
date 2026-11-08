#!/bin/bash
###############################################################################
# FluxSBC - Backup pre-upgrade Debian 10/11 -> Debian 12
#
# Backup local estruturado com validacao para a camada FluxSBC.
# Diretorios/arquivos derivados de flux_install.sh (FluxSBC 6.3).
#
# Uso:
#   ./flux_backup_pre_upgrade.sh [-r BACKUP_ROOT] [-l LABEL] [-n]
#
#   -r BACKUP_ROOT   Diretorio raiz dos backups. Default: /var/backups/flux
#   -l LABEL         Rotulo do servidor (ex: gvn, zetanet). Default: hostname
#   -n               No-DB. Pula o dump do MySQL (apenas arquivos).
#
# Requisitos: root, tar, gzip, sha256sum, mysqldump, df, du.
#
# Nao remove nem altera nada do sistema. Somente leitura + escrita em BACKUP_ROOT.
###############################################################################

set -uo pipefail

#################################
##########  variaveis ###########
#################################

BACKUP_ROOT="/var/backups/flux"
SERVER_LABEL="$(hostname -s 2>/dev/null || hostname)"
SKIP_DB="false"

# Origens (alinhadas ao flux_install.sh)
FLUX_SOURCE_DIR="/opt/flux"
FLUXDIR="/var/lib/flux"
FLUXEXECDIR="/usr/local/flux"
FS_DIR="/usr/share/freeswitch"
FS_MOD_DIR="/usr/lib/freeswitch/mod"
IONCUBE_SO="/usr/lib/php/20180731/ioncube_loader_lin_7.3.so"
ODBC_DRIVER_DIR="/usr/lib/x86_64-linux-gnu/odbc"
SIGNALWIRE_KEYRING="/usr/share/keyrings/signalwire-freeswitch-repo.gpg"

# Banco de dados
DB_NAME="${DB_NAME:-flux}"
DB_USER="${FLUX_DB_USER:-}"
DB_PASS="${FLUX_DB_PASS:-}"
DB_HOST="${FLUX_DB_HOST:-127.0.0.1}"
FLUX_CONFIG="${FLUXDIR}/flux-config.conf"

TIMESTAMP="$(date '+%Y%m%d_%H%M%S')"
ERRORS=0
TMP_MYCNF=""

#################################
####  funcoes auxiliares  #######
#################################

usage()
{
    grep '^#' "$0" | sed 's/^#//; s/^!.*//'
    exit 1
}

log_message()
{
    echo "$(date '+%Y-%m-%d %H:%M:%S') - $1" | tee -a "$LOG_FILE"
}

err_message()
{
    echo "$(date '+%Y-%m-%d %H:%M:%S') - ERRO: $1" | tee -a "$LOG_FILE" >&2
    ERRORS=$((ERRORS + 1))
}

need_cmd()
{
    if ! command -v "$1" >/dev/null 2>&1; then
        echo "ERRO: comando obrigatorio ausente: $1" >&2
        exit 2
    fi
}

cleanup()
{
    if [ -n "$TMP_MYCNF" ] && [ -f "$TMP_MYCNF" ]; then
        rm -f "$TMP_MYCNF"
    fi
}
trap cleanup EXIT INT TERM

# Empacota caminhos existentes em tar.gz e valida a integridade.
# Argumentos: <nome_do_grupo> <path> [path ...]
backup_group()
{
    local group="$1"; shift
    local archive="${BACKUP_DIR}/${group}.tar.gz"
    local -a existing=()
    local p

    for p in "$@"; do
        if [ -e "$p" ] || [ -L "$p" ]; then
            existing+=("$p")
        else
            log_message "AVISO: [${group}] caminho inexistente, ignorado: $p"
        fi
    done

    if [ "${#existing[@]}" -eq 0 ]; then
        log_message "AVISO: [${group}] nenhum caminho existente. Grupo ignorado."
        return 0
    fi

    log_message "[${group}] empacotando: ${existing[*]}"
    if tar -czpf "$archive" --absolute-names --ignore-failed-read "${existing[@]}" 2>>"$LOG_FILE"; then
        if gzip -t "$archive" 2>>"$LOG_FILE" && tar -tzf "$archive" >/dev/null 2>>"$LOG_FILE"; then
            log_message "[${group}] OK ($(du -h "$archive" | cut -f1))"
        else
            err_message "[${group}] validacao do arquivo falhou: $archive"
        fi
    else
        err_message "[${group}] falha ao criar arquivo: $archive"
    fi
}

# Descobre a senha do banco a partir do flux-config.conf, se nao informada.
resolve_db_credentials()
{
    if [ -z "$DB_USER" ]; then
        DB_USER="fluxuser"
    fi
    if [ -z "$DB_PASS" ] && [ -f "$FLUX_CONFIG" ]; then
        DB_PASS="$(grep -E '^[[:space:]]*dbpass[[:space:]]*=' "$FLUX_CONFIG" \
            | head -1 | cut -d'=' -f2- | tr -d ' "' )"
    fi
}

dump_mysql()
{
    if [ "$SKIP_DB" = "true" ]; then
        log_message "Dump do MySQL pulado (-n)."
        return 0
    fi

    resolve_db_credentials

    if [ -z "$DB_PASS" ]; then
        err_message "Senha do MySQL nao encontrada. Informe via FLUX_DB_PASS ou verifique $FLUX_CONFIG."
        return 1
    fi

    TMP_MYCNF="$(mktemp)"
    chmod 600 "$TMP_MYCNF"
    cat > "$TMP_MYCNF" <<EOF
[client]
user=${DB_USER}
password=${DB_PASS}
host=${DB_HOST}
EOF

    local dump="${BACKUP_DIR}/mysql-${DB_NAME}.sql.gz"
    log_message "Dump do banco '${DB_NAME}' (usuario ${DB_USER}@${DB_HOST})..."

    # --no-tablespaces: MySQL >= 8.0.21 exige PROCESS para exportar
    # tablespaces; o banco do FluxSBC nao usa tablespaces gerais e o
    # usuario da aplicacao nao tem (nem deve ter) esse privilegio global.
    if mysqldump --defaults-extra-file="$TMP_MYCNF" \
        --single-transaction --quick --routines --triggers --events \
        --no-tablespaces \
        --databases "$DB_NAME" 2>>"$LOG_FILE" | gzip -c > "$dump"; then
        if [ -s "$dump" ] && gzip -t "$dump" 2>>"$LOG_FILE"; then
            log_message "[mysql] OK ($(du -h "$dump" | cut -f1))"
        else
            err_message "[mysql] dump vazio ou corrompido: $dump"
        fi
    else
        err_message "[mysql] mysqldump falhou."
    fi

    rm -f "$TMP_MYCNF"
    TMP_MYCNF=""
}

collect_inventory()
{
    local inv="${BACKUP_DIR}/inventario-pre-upgrade.txt"
    log_message "Coletando inventario do ambiente..."
    {
        echo "=== Inventario $(date '+%Y-%m-%d %H:%M:%S') - ${SERVER_LABEL} ==="
        echo "--- Sistema ---"
        cat /etc/debian_version 2>/dev/null | sed 's/^/Debian: /'
        . /etc/os-release 2>/dev/null && echo "os-release: ${PRETTY_NAME:-N/A} (VERSION_ID=${VERSION_ID:-N/A})"
        echo "Kernel: $(uname -r)"
        echo "Hostname: $(hostname -f 2>/dev/null || hostname)"
        echo "IPs: $(hostname -I 2>/dev/null)"
        echo
        echo "--- Versoes ---"
        echo "FreeSWITCH: $(dpkg -l freeswitch 2>/dev/null | awk '/^ii/{print $3}')"
        echo "PHP: $(php -v 2>/dev/null | head -1)"
        echo "nginx: $(nginx -v 2>&1)"
        echo "MySQL: $(mysql --version 2>/dev/null)"
        echo
        echo "--- Modulos FreeSWITCH fora do apt (custom .so) ---"
        if [ -d "$FS_MOD_DIR" ]; then
            for so in "$FS_MOD_DIR"/*.so; do
                [ -e "$so" ] || continue
                if ! dpkg -S "$so" >/dev/null 2>&1; then
                    echo "CUSTOM: $so"
                fi
            done
        fi
        echo
        echo "--- Symlink de scripts Lua ---"
        ls -l "${FS_DIR}/scripts" 2>/dev/null
        echo
        echo "--- Repositorios APT ---"
        grep -rhE '^[[:space:]]*deb ' /etc/apt/sources.list /etc/apt/sources.list.d/ 2>/dev/null
        echo
        echo "--- Portas em escuta ---"
        (ss -tulpn 2>/dev/null || netstat -tulpn 2>/dev/null)
        echo
        echo "--- Estado do Git em ${FLUX_SOURCE_DIR} ---"
        if [ -d "${FLUX_SOURCE_DIR}/.git" ]; then
            git -C "$FLUX_SOURCE_DIR" remote -v 2>/dev/null
            git -C "$FLUX_SOURCE_DIR" log --oneline -5 2>/dev/null
            git -C "$FLUX_SOURCE_DIR" status --short 2>/dev/null
        fi
        echo
        echo "--- Pacotes instalados (dpkg) ---"
        dpkg -l | awk '/^ii/{print $2"\t"$3}'
    } > "$inv" 2>>"$LOG_FILE"
    log_message "[inventario] OK ($(du -h "$inv" | cut -f1))"
}

check_disk_space()
{
    local need_kb avail_kb
    need_kb=$( { du -sk "$FLUX_SOURCE_DIR" /etc 2>/dev/null | awk '{s+=$1} END{print s}'; } )
    need_kb=$(( ${need_kb:-0} * 2 ))
    avail_kb=$(df -Pk "$BACKUP_ROOT" | awk 'NR==2{print $4}')
    log_message "Espaco necessario estimado: $((need_kb/1024)) MB | disponivel: $((avail_kb/1024)) MB"
    if [ "${avail_kb:-0}" -lt "${need_kb:-0}" ]; then
        err_message "Espaco insuficiente em ${BACKUP_ROOT}. Abortando."
        exit 3
    fi
}

#################################
####  processamento args  #######
#################################

while getopts ":r:l:nh" opt; do
    case "$opt" in
        r) BACKUP_ROOT="$OPTARG" ;;
        l) SERVER_LABEL="$OPTARG" ;;
        n) SKIP_DB="true" ;;
        h) usage ;;
        *) usage ;;
    esac
done

if [ "$(id -u)" -ne 0 ]; then
    echo "ERRO: execute como root." >&2
    exit 1
fi

need_cmd tar
need_cmd gzip
need_cmd sha256sum
[ "$SKIP_DB" = "true" ] || need_cmd mysqldump

BACKUP_DIR="${BACKUP_ROOT}/${SERVER_LABEL}_${TIMESTAMP}"
mkdir -p "$BACKUP_DIR"
chmod 700 "$BACKUP_ROOT" "$BACKUP_DIR"
LOG_FILE="${BACKUP_DIR}/backup.log"
touch "$LOG_FILE"

#################################
####  execucao do backup  #######
#################################

log_message "=== Backup FluxSBC pre-upgrade | label=${SERVER_LABEL} ==="
log_message "Destino: ${BACKUP_DIR}"

check_disk_space
collect_inventory

# Banco de dados
dump_mysql

# Aplicacao e runtime
backup_group "flux-app"        "$FLUX_SOURCE_DIR"
backup_group "flux-runtime"    "$FLUXDIR" "$FLUXEXECDIR"

# FreeSWITCH: configs, modulos custom, sounds e alvo do symlink de scripts
backup_group "freeswitch-etc"  "/etc/freeswitch"
backup_group "freeswitch-mods" "$FS_MOD_DIR"
backup_group "freeswitch-misc" "${FS_DIR}/sounds/pt/BR/karina" \
                               "$(readlink -f "${FS_DIR}/scripts" 2>/dev/null || echo "${FS_DIR}/scripts")"

# PHP 7.3 e ioncube
backup_group "php73-etc"       "/etc/php/7.3" "$IONCUBE_SO"

# nginx (inclui conf.d/flux.conf, fs.conf, ssl/)
backup_group "nginx-etc"       "/etc/nginx"

# MySQL config e ODBC
backup_group "mysql-etc"       "/etc/mysql"
backup_group "odbc"            "/etc/odbc.ini" "/etc/odbcinst.ini" "$ODBC_DRIVER_DIR"

# Cron, sudoers, systemd, fail2ban (Event Guard), chrony, openssl
backup_group "cron"            "/var/spool/cron/crontabs"
backup_group "sudoers"         "/etc/sudoers.d"
backup_group "systemd"         "/etc/systemd/system"
backup_group "fail2ban"        "/etc/fail2ban"
backup_group "chrony"          "/etc/chrony"
backup_group "openssl"         "/etc/ssl/openssl.cnf"

# APT (repos + token SignalWire) e keyrings - critico para restaurar acesso
backup_group "apt"             "/etc/apt" "$SIGNALWIRE_KEYRING"

# TLS Let's Encrypt (se existir)
backup_group "letsencrypt"     "/etc/letsencrypt"

#################################
####  checksums e resumo  #######
#################################

log_message "Gerando manifesto SHA-256..."
( cd "$BACKUP_DIR" && sha256sum ./*.tar.gz ./*.sql.gz ./*.txt 2>/dev/null > SHA256SUMS ) \
    && log_message "Manifesto gerado: ${BACKUP_DIR}/SHA256SUMS" \
    || err_message "Falha ao gerar manifesto SHA-256."

echo
log_message "=== Resumo ==="
log_message "Diretorio: ${BACKUP_DIR}"
log_message "Tamanho total: $(du -sh "$BACKUP_DIR" | cut -f1)"
log_message "Arquivos: $(ls -1 "$BACKUP_DIR" | wc -l)"

if [ "$ERRORS" -eq 0 ]; then
    log_message "Status: SUCESSO (0 erros). Backup pronto para prosseguir com o upgrade."
    exit 0
else
    err_message "Status: CONCLUIDO COM ${ERRORS} ERRO(S). NAO prossiga com o upgrade ate resolver."
    exit 4
fi
