#!/usr/bin/env bash
#
# backup_extra.sh - complemento do flux_backup_pre_upgrade.sh
#
# Grava no diretorio de um backup ja feito pelo flux_backup_pre_upgrade.sh
# o que ele nao cobre:
#   - dump de bancos adicionais (ex.: banco antigo "flux" quando o banco em
#     uso e outro);
#   - configuracao de sistema: fstab, rede, hosts, resolv, firewalld, monit,
#     cron do sistema, e o estado em execucao do firewall (iptables-save,
#     firewall-cmd);
#   - artefatos locais informados com -a (patches, schemas, listas).
# Depois regera o SHA256SUMS do diretorio e confere todos os arquivos.
#
# Uso:
#   ./backup_extra.sh -l LABEL [-r BACKUP_ROOT] [-d BACKUP_DIR] [-b BANCO]... [-a CAMINHO]...
#
#   -l LABEL        Label usado no flux_backup_pre_upgrade.sh (ex.: cliente).
#   -r BACKUP_ROOT  Raiz dos backups. Default: /var/backups/flux
#   -d BACKUP_DIR   Diretorio do backup. Default: o mais recente
#                   BACKUP_ROOT/LABEL_* que tenha SHA256SUMS.
#   -b BANCO        Banco adicional para dump (repetivel).
#   -a CAMINHO      Arquivo ou diretorio local a copiar (repetivel).
#
# Credenciais do MySQL: FLUX_DB_USER (default fluxuser) e FLUX_DB_PASS; sem
# FLUX_DB_PASS, le o dbpass de /var/lib/flux/flux-config.conf. A senha vai
# para um arquivo temporario 600, removido na saida, e nunca e exibida.
#
# Codigos de saida: 0 OK | 1 uso | 2 pre-condicao | 4 concluido com erro.
#
# Nao para servicos e nao altera nada fora do diretorio do backup.

set -Eeuo pipefail

BACKUP_ROOT="/var/backups/flux"
BACKUP_DIR=""
LABEL=""
declare -a EXTRA_DBS=()
declare -a ARTIFACTS=()

DB_USER="${FLUX_DB_USER:-fluxuser}"
DB_PASS="${FLUX_DB_PASS:-}"
DB_HOST="${FLUX_DB_HOST:-127.0.0.1}"
FLUX_CONFIG="/var/lib/flux/flux-config.conf"

ERRORS=0
TMP_MYCNF=""
LOG_FILE=""

usage()
{
    sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'
    exit 1
}

log_message()
{
    local line
    line="$(date '+%Y-%m-%d %H:%M:%S') - $1"
    if [ -n "$LOG_FILE" ]; then
        printf '%s\n' "$line" | tee -a "$LOG_FILE"
    else
        printf '%s\n' "$line"
    fi
}

err_message()
{
    local line
    line="$(date '+%Y-%m-%d %H:%M:%S') - ERRO: $1"
    if [ -n "$LOG_FILE" ]; then
        printf '%s\n' "$line" | tee -a "$LOG_FILE" >&2
    else
        printf '%s\n' "$line" >&2
    fi
    ERRORS=$((ERRORS + 1))
}

die()
{
    err_message "$1"
    exit "${2:-2}"
}

need_cmd()
{
    command -v "$1" >/dev/null 2>&1 || die "comando obrigatorio ausente: $1" 2
}

# shellcheck disable=SC2329  # chamada pelo trap
cleanup()
{
    if [ -n "$TMP_MYCNF" ] && [ -f "$TMP_MYCNF" ]; then
        rm -f "$TMP_MYCNF"
    fi
}
trap cleanup EXIT INT TERM

# Nome de banco seguro para usar em nome de arquivo e no mysqldump.
valid_db_name()
{
    [[ "$1" =~ ^[A-Za-z0-9_]+$ ]]
}

prepare_mycnf()
{
    local esc

    if [ -z "$DB_PASS" ] && [ -f "$FLUX_CONFIG" ]; then
        DB_PASS="$(grep -E '^[[:space:]]*dbpass[[:space:]]*=' "$FLUX_CONFIG" \
            | head -1 | cut -d'=' -f2- | tr -d ' "' )" || true
    fi
    [ -n "$DB_PASS" ] || die "senha do MySQL nao encontrada (FLUX_DB_PASS ou dbpass em $FLUX_CONFIG)" 2

    TMP_MYCNF="$(mktemp)"
    chmod 600 "$TMP_MYCNF"
    # Valor entre aspas: \ e " escapados, como o cliente MySQL espera.
    esc="${DB_PASS//\\/\\\\}"
    esc="${esc//\"/\\\"}"
    printf '[client]\nuser=%s\npassword="%s"\nhost=%s\n' "$DB_USER" "$esc" "$DB_HOST" > "$TMP_MYCNF"
}

dump_db()
{
    local db="$1"
    local dump="${BACKUP_DIR}/mysql-${db}.sql.gz"

    if [ -e "$dump" ]; then
        err_message "[mysql] $dump ja existe; nao sobrescrevo (use outro -d ou remova manualmente)."
        return 0
    fi

    log_message "[mysql] dump do banco '${db}' (usuario ${DB_USER}@${DB_HOST})..."
    if mysqldump --defaults-extra-file="$TMP_MYCNF" \
        --single-transaction --quick --routines --triggers --events \
        --no-tablespaces --databases "$db" 2>>"$LOG_FILE" | gzip -c > "$dump"; then
        if [ -s "$dump" ] && gzip -t "$dump" 2>>"$LOG_FILE"; then
            log_message "[mysql] ${db} OK ($(du -h "$dump" | cut -f1))"
        else
            err_message "[mysql] dump de ${db} vazio ou corrompido: $dump"
        fi
    else
        err_message "[mysql] mysqldump de ${db} falhou (detalhes em $LOG_FILE)."
    fi
}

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

    if [ -e "$archive" ]; then
        err_message "[${group}] $archive ja existe; nao sobrescrevo."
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

firewall_runtime()
{
    local out="${BACKUP_DIR}/firewall_runtime.txt"

    log_message "[firewall] gravando estado em execucao..."
    {
        echo "=== iptables-save ==="
        iptables-save 2>&1 || echo "(iptables-save indisponivel)"
        echo
        echo "=== ip6tables-save ==="
        ip6tables-save 2>&1 || echo "(ip6tables-save indisponivel)"
        echo
        echo "=== firewall-cmd --state ==="
        firewall-cmd --state 2>&1 || echo "(firewall-cmd indisponivel)"
        echo
        echo "=== firewall-cmd --list-all-zones ==="
        firewall-cmd --list-all-zones 2>&1 || echo "(firewall-cmd indisponivel)"
        echo
        echo "=== firewall-cmd --direct --get-all-rules ==="
        firewall-cmd --direct --get-all-rules 2>&1 || echo "(firewall-cmd indisponivel)"
        echo
        echo "=== ip -br addr / ip route ==="
        ip -br addr 2>&1 || true
        ip route 2>&1 || true
        echo
        echo "=== findmnt (raiz) e blkid ==="
        findmnt / 2>&1 || true
        blkid 2>&1 || true
    } > "$out" 2>>"$LOG_FILE"
    log_message "[firewall] OK ($(du -h "$out" | cut -f1))"
}

#################################
####  argumentos  ###############
#################################

while getopts ":l:r:d:b:a:h" opt; do
    case "$opt" in
        l) LABEL="$OPTARG" ;;
        r) BACKUP_ROOT="$OPTARG" ;;
        d) BACKUP_DIR="$OPTARG" ;;
        b) EXTRA_DBS+=("$OPTARG") ;;
        a) ARTIFACTS+=("$OPTARG") ;;
        h) usage ;;
        :) echo "ERRO: -$OPTARG exige argumento." >&2; usage ;;
        *) echo "ERRO: opcao invalida -$OPTARG." >&2; usage ;;
    esac
done

[ "$(id -u)" -eq 0 ] || die "execute como root." 1
[ -n "$LABEL" ] || [ -n "$BACKUP_DIR" ] || { echo "ERRO: informe -l LABEL ou -d BACKUP_DIR." >&2; usage; }

need_cmd tar
need_cmd gzip
need_cmd sha256sum
[ "${#EXTRA_DBS[@]}" -eq 0 ] || need_cmd mysqldump

for db in "${EXTRA_DBS[@]}"; do
    valid_db_name "$db" || die "nome de banco invalido: $db" 1
done

if [ -z "$BACKUP_DIR" ]; then
    # Nomes LABEL_AAAAMMDD_HHMMSS: a ordem do glob e cronologica; percorre do fim.
    shopt -s nullglob
    cands=("${BACKUP_ROOT}/${LABEL}"_*)
    shopt -u nullglob
    for (( i=${#cands[@]}-1; i>=0; i-- )); do
        if [ -d "${cands[$i]}" ] && [ -f "${cands[$i]}/SHA256SUMS" ]; then
            BACKUP_DIR="${cands[$i]}"
            break
        fi
    done
fi

[ -n "$BACKUP_DIR" ] || die "nenhum backup com SHA256SUMS em ${BACKUP_ROOT}/${LABEL}_*; rode antes o flux_backup_pre_upgrade.sh." 2
[ -d "$BACKUP_DIR" ] || die "diretorio inexistente: $BACKUP_DIR" 2
[ -f "$BACKUP_DIR/SHA256SUMS" ] || die "$BACKUP_DIR sem SHA256SUMS; nao parece um backup completo do flux_backup_pre_upgrade.sh." 2

LOG_FILE="${BACKUP_DIR}/backup_extra.log"
touch "$LOG_FILE"
chmod 600 "$LOG_FILE"

#################################
####  execucao  #################
#################################

log_message "=== backup_extra | diretorio=${BACKUP_DIR} ==="

if [ "${#EXTRA_DBS[@]}" -gt 0 ]; then
    prepare_mycnf
    for db in "${EXTRA_DBS[@]}"; do
        dump_db "$db"
    done
fi

backup_group "sistema-extra" \
    /etc/fstab /etc/network /etc/hosts /etc/hostname /etc/resolv.conf \
    /etc/firewalld /etc/monit /etc/cron.d /etc/crontab /etc/default/grub

firewall_runtime

if [ "${#ARTIFACTS[@]}" -gt 0 ]; then
    backup_group "artefatos-locais" "${ARTIFACTS[@]}"
fi

log_message "Regerando o manifesto SHA-256..."
if ( cd "$BACKUP_DIR" && sha256sum ./*.tar.gz ./*.sql.gz ./*.txt 2>/dev/null > SHA256SUMS.new && mv SHA256SUMS.new SHA256SUMS ); then
    if ( cd "$BACKUP_DIR" && sha256sum -c --quiet SHA256SUMS ) >>"$LOG_FILE" 2>&1; then
        log_message "Manifesto OK: $(wc -l < "$BACKUP_DIR/SHA256SUMS") arquivos conferidos."
    else
        err_message "sha256sum -c falhou (detalhes em $LOG_FILE)."
    fi
else
    err_message "falha ao regerar o SHA256SUMS."
fi

log_message "Tamanho total: $(du -sh "$BACKUP_DIR" | cut -f1)"

if [ "$ERRORS" -eq 0 ]; then
    log_message "Status: SUCESSO (0 erros)."
    exit 0
fi
err_message "Status: CONCLUIDO COM ${ERRORS} ERRO(S)."
exit 4
