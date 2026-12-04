#!/usr/bin/env bash
###############################################################################
# FluxSBC - Pre-check SOMENTE LEITURA antes do upgrade Debian 11 -> 12
#
# Coleta os dados que decidem se flux_upgrade_debian12.sh pode rodar como esta:
# SO/arquitetura/disco, repos APT (token SignalWire, sury, MySQL), MySQL e
# historico de migrations, FreeSWITCH, PHP/ionCube, ODBC, nginx/TLS, Git em
# FLUX_SOURCE_DIR, estado de execucoes anteriores e backups.
#
# Uso:
#   ./flux_precheck.sh [--config=FILE]
#   ./flux_precheck.sh --config=config_<label>.conf | tee /root/precheck_<label>.txt
#
# Nao altera pacotes, servicos, banco ou arquivos. Unica escrita: arquivo
# temporario (mktemp, 0600) com a credencial do MySQL, removido na saida.
# Credenciais embutidas em URLs sao mascaradas na saida.
#
# Saida: 0 = sem ERRO | 1 = uso/permissao | 4 = ha itens ERRO (bloqueantes)
###############################################################################

# Sem -e: o pre-check deve continuar mesmo quando um item falha.
set -uo pipefail

for __a in "$@"; do
    case "$__a" in
        --config=*)
            __cfg="${__a#*=}"
            [ -f "$__cfg" ] || { echo "ERRO: config inexistente: $__cfg" >&2; exit 1; }
            # shellcheck disable=SC1090
            . "$__cfg"
            ;;
        -h|--help)
            awk 'NR==1{next} /^set -/{exit} /^#/{l=$0; sub(/^#[[:space:]]?/,"",l); if(l !~ /^#+$/) print l}' "$0"
            exit 0
            ;;
        *) echo "ERRO: argumento desconhecido: $__a (use --help)" >&2; exit 1 ;;
    esac
done

#################################
##########  variaveis ###########
#################################

FLUX_SOURCE_DIR="${FLUX_SOURCE_DIR:-/opt/flux}"
FLUXDIR="${FLUXDIR:-/var/lib/flux}"
FS_DIR="${FS_DIR:-/usr/share/freeswitch}"
FS_MOD_DIR="${FS_MOD_DIR:-/usr/lib/freeswitch/mod}"
DB_NAME="${DB_NAME:-flux}"
DB_USER="${FLUX_DB_USER:-}"
DB_PASS="${FLUX_DB_PASS:-}"
DB_HOST="${FLUX_DB_HOST:-localhost}"
NGINX_URL="${NGINX_URL:-}"
PHP_VER="${PHP_VER:-7.3}"
PHP_API="${PHP_API:-20180731}"
TARGET_CODENAME="${TARGET_CODENAME:-bookworm}"
NEXT_CODENAME=""
GIT_URL_NEW="${GIT_URL_NEW:-https://github.com/Amax-Software/sbc}"
GIT_BRANCH="${GIT_BRANCH:-master}"
BACKUP_ROOT="${BACKUP_ROOT:-/var/backups/flux}"
STATE_FILE="${STATE_FILE:-${FLUXDIR}/.upgrade_state}"
MYSQL_APT_COMPONENT="${MYSQL_APT_COMPONENT:-mysql-8.0}"
SERVER_LABEL="${SERVER_LABEL:-$(hostname -s 2>/dev/null || hostname)}"

# Espaco minimo livre recomendado em / e /var (MB) para o full-upgrade
MIN_FREE_MB="${MIN_FREE_MB:-4096}"

N_OK=0; N_WARN=0; N_ERR=0
TMP_MYCNF=""

#################################
####  funcoes utilitarias  ######
#################################

section() { printf '\n=== %s ===\n' "$1"; }
info()    { printf '  %s\n' "$1"; }
ok()      { printf '  [OK]    %s\n' "$1"; N_OK=$((N_OK + 1)); }
warn()    { printf '  [AVISO] %s\n' "$1"; N_WARN=$((N_WARN + 1)); }
fail()    { printf '  [ERRO]  %s\n' "$1"; N_ERR=$((N_ERR + 1)); }
have()    { command -v "$1" >/dev/null 2>&1; }

# Remove usuario:senha@ de URLs (tokens SignalWire, bitbucket, PAT GitHub)
mask() { sed -E 's#(://)[^/@[:space:]]+@#\1***@#g'; }

http_code() {
    curl -s -o /dev/null -m 15 -w '%{http_code}' -I "$@" 2>/dev/null || echo "000"
}

cleanup() { [ -n "$TMP_MYCNF" ] && [ -f "$TMP_MYCNF" ] && rm -f "$TMP_MYCNF"; }
trap cleanup EXIT INT TERM

resolve_db_credentials() {
    [ -z "$DB_USER" ] && DB_USER="fluxuser"
    if [ -z "$DB_PASS" ] && [ -f "${FLUXDIR}/flux-config.conf" ]; then
        DB_PASS="$(grep -E '^[[:space:]]*dbpass[[:space:]]*=' "${FLUXDIR}/flux-config.conf" \
            | head -1 | cut -d'=' -f2- | tr -d ' "')"
    fi
}

db_q() {
    mysql --defaults-extra-file="$TMP_MYCNF" "$DB_NAME" -N -B -e "$1" 2>/dev/null
}

#################################
####  verificacoes  #############
#################################

check_system() {
    section "Sistema"
    local pretty="" vid="" codename="" arch
    if [ -r /etc/os-release ]; then
        # shellcheck disable=SC1091
        . /etc/os-release
        pretty="${PRETTY_NAME:-}"; vid="${VERSION_ID:-}"; codename="${VERSION_CODENAME:-}"
    fi
    arch="$(dpkg --print-architecture 2>/dev/null || uname -m)"
    info "Servidor: ${SERVER_LABEL} | Hostname: $(hostname -f 2>/dev/null || hostname)"
    info "SO: ${pretty:-?} (VERSION_ID=${vid:-?}, codename=${codename:-?})"
    info "Kernel: $(uname -r) | Arch: ${arch} | Uptime: $(uptime -p 2>/dev/null || true)"
    info "IPs: $(hostname -I 2>/dev/null)"

    if [ "$TARGET_CODENAME" != "bookworm" ]; then
        fail "TARGET_CODENAME='${TARGET_CODENAME}' nao suportado; este fluxo termina em bookworm."
    fi
    case "$codename" in
        buster)
            NEXT_CODENAME="bullseye"
            ok "Origem Debian 10 (buster); proximo salto: ${NEXT_CODENAME}, depois ${TARGET_CODENAME}."
            ;;
        bullseye)
            NEXT_CODENAME="$TARGET_CODENAME"
            ok "Origem Debian 11 (bullseye); proximo salto: ${NEXT_CODENAME}."
            warn "Suporte LTS do Bullseye terminou em 31/08/2026; mantenha esta etapa intermediaria pelo menor tempo possivel."
            ;;
        "$TARGET_CODENAME")
            NEXT_CODENAME="$TARGET_CODENAME"
            warn "SO ja em ${TARGET_CODENAME}; fases de upgrade do SO serao no-op."
            ;;
        *) fail "Codename '${codename}' nao suportado (esperado buster, bullseye ou ${TARGET_CODENAME})." ;;
    esac

    if [ "$arch" = "amd64" ]; then
        ok "Arquitetura amd64."
    else
        warn "Arquitetura ${arch}: flux_backup_pre_upgrade.sh usa caminho ODBC x86_64 fixo; ionCube/ODBC precisam de binarios ${arch}."
    fi

    local mp avail_mb
    for mp in / /var /opt "$BACKUP_ROOT"; do
        [ -e "$mp" ] || continue
        avail_mb="$(df -Pm "$mp" 2>/dev/null | awk 'NR==2{print $4}')"
        [ -n "$avail_mb" ] || continue
        if [ "$avail_mb" -ge "$MIN_FREE_MB" ]; then
            ok "Livre em ${mp}: ${avail_mb} MB"
        else
            warn "Livre em ${mp}: ${avail_mb} MB (< ${MIN_FREE_MB} MB recomendado para backup + full-upgrade)"
        fi
    done
    info "Memoria: $(LC_ALL=C free -m 2>/dev/null | awk '/^Mem:/{print $2" MB total, "$7" MB disponivel"}')"

    # Sem linha ativa para "/" no fstab, com "ro" na cmdline, a raiz fica
    # somente leitura apos o reboot (CONTEL, reboot 1).
    if awk '$1 !~ /^#/ && NF >= 2 && $2 == "/" {f=1} END {exit !f}' /etc/fstab 2>/dev/null; then
        ok "fstab: linha ativa para '/'."
    else
        fail "fstab sem linha ativa para '/': o reboot montaria a raiz somente leitura. Corrigir antes do estagio 1."
        grep -nE '[[:space:]]/[[:space:]]|swap' /etc/fstab 2>/dev/null | sed 's/^/          /'
    fi
    if awk '$1 !~ /^#/ && $3 == "swap" {f=1} END {exit !f}' /etc/fstab 2>/dev/null; then
        ok "fstab: swap ativo."
    elif [ "$(awk 'NR>1' /proc/swaps 2>/dev/null | wc -l)" -gt 0 ]; then
        warn "Swap em uso, mas sem linha ativa no fstab: nao volta apos o reboot."
    fi
    if dpkg -l sendmail-bin 2>/dev/null | grep -q '^ii'; then
        info "sendmail-bin instalado: o estagio 2 para o MTA antes do full-upgrade (postinst do sendmail-bin novo)."
    fi

    if have cloud-init; then
        warn "cloud-init presente: confirme que nao regenera /etc/apt/sources.list nem rede no reboot."
        grep -rhsE 'preserve_sources_list|manage_etc_hosts' /etc/cloud/cloud.cfg /etc/cloud/cloud.cfg.d/ 2>/dev/null \
            | sed 's/^/          /'
    fi

    if [ -n "${TMUX:-}" ] || [ -n "${STY:-}" ]; then
        ok "Sessao atual dentro de tmux/screen."
    elif have tmux || have screen; then
        warn "Nao esta em tmux/screen: execute os estagios dentro de um (queda de SSH no full-upgrade quebra o dpkg)."
    else
        warn "tmux/screen ausentes: instale antes da janela."
    fi
}

check_apt() {
    section "APT / repositorios"
    local current_codename=""
    if [ -r /etc/os-release ]; then
        # shellcheck disable=SC1091
        . /etc/os-release
        current_codename="${VERSION_CODENAME:-}"
    fi
    info "Linhas deb ativas:"
    grep -rhE '^[[:space:]]*deb ' /etc/apt/sources.list /etc/apt/sources.list.d/ 2>/dev/null \
        | mask | sed 's/^/          /'

    if grep -rqsE 'archive\.debian\.org' /etc/apt/sources.list /etc/apt/sources.list.d/; then
        warn "archive.debian.org em uso; o estagio atual normaliza as fontes Debian para o proximo salto."
    fi

    if [ "$current_codename" = "buster" ] && have curl; then
        local u c
        for u in \
            "http://archive.debian.org/debian/dists/buster/Release" \
            "http://archive.debian.org/debian-security/dists/buster/updates/Release"; do
            c="$(http_code "$u")"
            [ "$c" = "200" ] && ok "Acessivel: $u" || fail "Inacessivel (HTTP ${c}): $u"
        done
    fi

    local held
    held="$(apt-mark showhold 2>/dev/null)"
    if [ -n "$held" ]; then
        warn "Pacotes em hold (podem travar o full-upgrade): $(echo "$held" | tr '\n' ' ')"
    else
        ok "Nenhum pacote em hold."
    fi
    if [ -n "$(dpkg --audit 2>/dev/null)" ]; then
        fail "dpkg --audit reporta pacotes inconsistentes; corrigir antes do estagio 1."
    else
        ok "dpkg --audit limpo."
    fi

    # SignalWire (FreeSWITCH) - token valido para o proximo salto?
    local sw_url auth
    sw_url="$(grep -rhoE 'https?://[^[:space:]]*signalwire[^[:space:]]*' /etc/apt/sources.list.d/ 2>/dev/null | head -1)"
    if [ -z "$sw_url" ]; then
        warn "Repo SignalWire nao encontrado em sources.list.d (FreeSWITCH via apt?)."
    elif [ -z "$NEXT_CODENAME" ]; then
        warn "Codename de destino nao definido; token SignalWire nao testado."
    else
        sw_url="${sw_url%/}/"
        info "Repo SignalWire: $(echo "$sw_url" | mask)"
        auth="$(grep -rlsE 'signalwire' /etc/apt/auth.conf /etc/apt/auth.conf.d/ 2>/dev/null | head -1)"
        if [ -z "$auth" ]; then
            fail "Credencial SignalWire nao encontrada em /etc/apt/auth.conf(.d)."
        elif ! have curl; then
            warn "curl ausente; token SignalWire nao testado."
        else
            local c
            c="$(http_code --netrc-file "$auth" "${sw_url}dists/${NEXT_CODENAME}/Release")"
            if [ "$c" = "200" ]; then
                ok "Token SignalWire valido para ${NEXT_CODENAME} (HTTP 200, ${auth})."
            else
                fail "Token SignalWire falhou para ${NEXT_CODENAME} (HTTP ${c}); renovar o PAT antes do estagio 2."
            fi
        fi
    fi

    if [ -n "$NEXT_CODENAME" ] && have curl; then
        local u c
        if [ "$NEXT_CODENAME" = "bullseye" ]; then
            for u in \
                "http://archive.debian.org/debian/dists/bullseye/Release" \
                "http://archive.debian.org/debian/dists/bullseye-updates/Release" \
                "http://archive.debian.org/debian-security/dists/bullseye-security/Release"; do
                c="$(http_code "$u")"
                [ "$c" = "200" ] && ok "Acessivel: $u" || fail "Inacessivel (HTTP ${c}): $u"
            done
        else
            u="http://deb.debian.org/debian/dists/${NEXT_CODENAME}/Release"
            c="$(http_code "$u")"
            [ "$c" = "200" ] && ok "Acessivel: $u" || fail "Inacessivel (HTTP ${c}): $u"
        fi
        for u in \
            "https://packages.sury.org/php/dists/${NEXT_CODENAME}/Release" \
            "http://repo.mysql.com/apt/debian/dists/${NEXT_CODENAME}/Release"; do
            c="$(http_code "$u")"
            [ "$c" = "200" ] && ok "Acessivel: $u" || fail "Inacessivel (HTTP ${c}): $u"
        done
    fi
}

check_mysql() {
    section "MySQL"
    local ver pkg series csrv
    ver="$(mysql --version 2>/dev/null)"
    info "Cliente: ${ver:-ausente}"
    # Pode haver mais de um pacote (mysql-community-server + metapacote mysql-server)
    pkg="$(dpkg -l 'mysql-community-server' 'mysql-server' 'mariadb-server' 2>/dev/null \
        | awk '/^ii/{printf "%s%s %s", (n++ ? "; " : ""), $2, $3}')"
    info "Pacote servidor: ${pkg:-nenhum encontrado}"
    csrv="$(dpkg-query -W -f='${Status} ${Version}\n' mysql-community-server 2>/dev/null \
        | awk '$3=="installed"{print $4; exit}')"

    if [ -n "$csrv" ]; then
        series="$(echo "$csrv" | cut -d. -f1,2)"
        ok "MySQL Community ${csrv} (serie ${series}, repo.mysql.com)."
        case "$MYSQL_APT_COMPONENT" in
            mysql-"${series}"|mysql-"${series}"-lts) ok "MYSQL_APT_COMPONENT=${MYSQL_APT_COMPONENT} compativel com a serie instalada." ;;
            *) fail "MYSQL_APT_COMPONENT=${MYSQL_APT_COMPONENT} difere da serie instalada (${series}); ajustar no config." ;;
        esac
    else
        case "$pkg" in
            *mariadb-server*)
                warn "MariaDB do Debian: o script NAO cria repo.mysql.com (MANAGE_MYSQL_REPO=auto); upgrade MariaDB 10.5 -> 10.11." ;;
            "")
                warn "Servidor MySQL local nao encontrado (banco remoto?)." ;;
            *)
                warn "Pacote MySQL nao previsto: ${pkg}" ;;
        esac
    fi
    grep -rhsE '^[[:space:]]*deb .*repo\.mysql\.com' /etc/apt/sources.list /etc/apt/sources.list.d/ \
        | sed 's/^/          /'

    have mysql || { warn "cliente mysql ausente; checagens de banco puladas."; return 0; }
    resolve_db_credentials
    if [ -z "$DB_PASS" ]; then
        warn "Senha do banco nao encontrada (FLUX_DB_PASS ou ${FLUXDIR}/flux-config.conf); checagens de banco puladas."
        return 0
    fi
    TMP_MYCNF="$(mktemp)"; chmod 600 "$TMP_MYCNF"
    printf '[client]\nuser=%s\npassword=%s\nhost=%s\n' "$DB_USER" "$DB_PASS" "$DB_HOST" > "$TMP_MYCNF"

    if ! db_q "SELECT 1;" >/dev/null; then
        fail "Conexao MySQL falhou (${DB_USER}@${DB_HOST}/${DB_NAME})."
        return 0
    fi
    ok "Conexao MySQL OK (${DB_USER}@${DB_HOST}/${DB_NAME}), versao $(db_q 'SELECT VERSION();')."
    info "Databases: $(db_q 'SHOW DATABASES;' | tr '\n' ' ')"
    info "Tamanho ${DB_NAME}: $(db_q "SELECT ROUND(SUM(data_length+index_length)/1024/1024) FROM information_schema.tables WHERE table_schema='${DB_NAME}';") MB"

    # sql_mode com datas zero: migrations com default '0000-00-00' falham
    # (ERROR 1067); o script relaxa so a sessao das migrations.
    local mode
    mode="$(db_q 'SELECT @@GLOBAL.sql_mode;')"
    info "sql_mode global: ${mode:-?}"
    case ",${mode}," in
        *,NO_ZERO_DATE,*|*,NO_ZERO_IN_DATE,*)
            warn "sql_mode com NO_ZERO_DATE/NO_ZERO_IN_DATE: migrations com data zero dependem do sql_mode de sessao do script (post-merge do repo novo NAO relaxa)." ;;
    esac

    # Views invalidas quebram o mysqldump do backup (CONTEL: view_invoices).
    local v bad=""
    while IFS= read -r v; do
        [ -n "$v" ] || continue
        db_q "SELECT 1 FROM \`${v//\`/\`\`}\` LIMIT 0;" >/dev/null 2>&1 || bad="${bad} ${v}"
    done < <(db_q "SELECT table_name FROM information_schema.views WHERE table_schema='${DB_NAME}';")
    if [ -n "$bad" ]; then
        fail "View(s) invalida(s) em ${DB_NAME}:${bad} - o dump do backup vai falhar; corrigir ou remover antes do backup."
    else
        ok "Nenhuma view invalida em ${DB_NAME}."
    fi

    local has total files_local unreg=0 f fn
    has="$(db_q "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='${DB_NAME}' AND table_name='sql_migration_history';")"
    if [ "$has" != "1" ]; then
        fail "sql_migration_history AUSENTE: o finalize abortara as migrations (use --skip-migrations ou registre o historico)."
        return 0
    fi
    total="$(db_q 'SELECT COUNT(*) FROM sql_migration_history;')"
    info "sql_migration_history: ${total} registro(s); ultimo: $(db_q 'SELECT CONCAT(sql_file_name," @ ",applied_at) FROM sql_migration_history ORDER BY id DESC LIMIT 1;')"
    if [ "${total:-0}" -eq 0 ]; then
        fail "sql_migration_history VAZIA: o finalize abortara as migrations."
        return 0
    fi

    files_local=0
    if [ -d "${FLUX_SOURCE_DIR}/database/updates" ]; then
        while IFS= read -r f; do
            [ -n "$f" ] || continue
            files_local=$((files_local + 1))
            fn="$(basename "$f")"
            [ "$(db_q "SELECT COUNT(*) FROM sql_migration_history WHERE sql_file_name='${fn//\'/\'\'}';")" = "0" ] \
                && { unreg=$((unreg + 1)); info "  nao registrada (arvore atual): ${fn}"; }
        done < <(find "${FLUX_SOURCE_DIR}/database/updates" -maxdepth 1 -type f -name '*.sql' 2>/dev/null | sort)
    fi
    info "Arvore atual: ${files_local} arquivo(s) .sql, ${unreg} nao registrado(s)."
    [ "$unreg" -eq 0 ] && ok "Historico cobre a arvore atual." \
        || warn "${unreg} migration(s) da arvore atual sem registro; avaliar antes do finalize."
    info "Pendentes do repo novo: clone temporario + --dry-run --phase finalize com FLUX_SOURCE_DIR apontando para ele (o dry-run nao clona)."
}

check_freeswitch() {
    section "FreeSWITCH"
    local ver
    ver="$(dpkg -l freeswitch 2>/dev/null | awk '/^ii/{print $3}')"
    if [ -n "$ver" ]; then
        ok "Pacote freeswitch ${ver} (apt)."
    elif [ -x /usr/local/freeswitch/bin/freeswitch ] || have freeswitch; then
        fail "FreeSWITCH fora do dpkg (compilado do fonte): o upgrade de libs quebra o binario; o script nao recompila."
    else
        fail "FreeSWITCH nao encontrado."
    fi
    systemctl is-active --quiet freeswitch && ok "Servico freeswitch ativo." || warn "Servico freeswitch inativo."

    if have fs_cli; then
        info "Versao: $(fs_cli -x 'version' 2>/dev/null | head -1)"
        info "Chamadas ativas: $(fs_cli -x 'show calls count' 2>/dev/null | grep -Eo '[0-9]+ total' | head -1)"
        info "Sofia:"
        fs_cli -x 'sofia status' 2>/dev/null | grep -E 'profile|gateway' | head -30 | sed 's/^/          /'
        local profiles
        profiles="$(fs_cli -x 'sofia status' 2>/dev/null | awk '$2 == "profile" {print $1}' | sort -u | paste -sd' ' -)"
        if [ -n "$profiles" ]; then
            ok "Perfis sofia ativos (linha de base do smoke): ${profiles}"
        else
            warn "Nenhum perfil sofia ativo: o smoke nao tera linha de base (definir EXPECTED_SOFIA_PROFILES no config)."
        fi
    else
        warn "fs_cli indisponivel."
    fi

    local so custom=""
    if [ -d "$FS_MOD_DIR" ]; then
        for so in "$FS_MOD_DIR"/*.so; do
            [ -e "$so" ] || continue
            dpkg -S "$so" >/dev/null 2>&1 || custom="${custom} $(basename "$so" .so)"
        done
    fi
    if [ -n "$custom" ]; then
        warn "Modulos fora do dpkg (incluir em CUSTOM_MODULES):${custom}"
    else
        ok "Nenhum modulo .so fora do dpkg."
    fi
    info "Symlink Lua: $(ls -ld "${FS_DIR}/scripts" 2>/dev/null | awk '{$1=$2=$3=$4=$5=$6=$7=$8=""; print}' | sed 's/^ *//')"
}

check_php() {
    section "PHP / ionCube"
    if have "php${PHP_VER}"; then
        info "$("php${PHP_VER}" -v 2>/dev/null | head -1)"
        "php${PHP_VER}" -v 2>/dev/null | grep -qi ioncube && ok "ionCube carregado no CLI ${PHP_VER}." \
            || fail "ionCube NAO carregado no CLI ${PHP_VER}."
    else
        fail "php${PHP_VER} ausente."
    fi
    local so="/usr/lib/php/${PHP_API}/ioncube_loader_lin_${PHP_VER}.so"
    [ -f "$so" ] && ok "Loader presente: $so" || warn "Loader ausente em $so (fase php tentara /usr/src/ioncube)."

    local n
    n="$(grep -rlsE '^[[:space:]]*zend_extension.*ioncube' "/etc/php/${PHP_VER}/fpm" 2>/dev/null | wc -l)"
    info "INIs com ionCube (fpm): ${n}"
    grep -rlsE '^[[:space:]]*zend_extension.*ioncube' "/etc/php/${PHP_VER}/fpm" 2>/dev/null | sed 's/^/          /'
    if [ "$n" -gt 0 ] && ! grep -rlsE '^[[:space:]]*zend_extension.*ioncube' "/etc/php/${PHP_VER}/fpm" 2>/dev/null \
            | grep -q '00-ioncube.ini$'; then
        warn "ionCube carregado por outro ini; a fase php cria 00-ioncube.ini (carga duplicada). Remover o antigo apos o upgrade."
    fi
    systemctl is-active --quiet "php${PHP_VER}-fpm" && ok "php${PHP_VER}-fpm ativo." || warn "php${PHP_VER}-fpm inativo."
}

check_odbc() {
    section "ODBC"
    local multi
    multi="$(dpkg-architecture -qDEB_HOST_MULTIARCH 2>/dev/null || gcc -print-multiarch 2>/dev/null || echo "$(uname -m)-linux-gnu")"
    if ls "/usr/lib/${multi}/odbc"/libmyodbc8* >/dev/null 2>&1; then
        ok "Driver libmyodbc8 em /usr/lib/${multi}/odbc."
    else
        warn "libmyodbc8 ausente em /usr/lib/${multi}/odbc."
    fi
    have odbcinst && info "Drivers: $(odbcinst -q -d 2>/dev/null | tr '\n' ' ')"
    have odbcinst && info "DSNs: $(odbcinst -q -s 2>/dev/null | tr '\n' ' ')"
}

check_web() {
    section "nginx / TLS"
    have nginx && info "$(nginx -v 2>&1)"
    if have nginx && nginx -t >/dev/null 2>&1; then ok "nginx -t OK."; else warn "nginx -t falhou ou nginx ausente."; fi
    if [ -f /etc/nginx/conf.d/flux.conf ]; then
        info "fastcgi_pass: $(grep -hoE 'fastcgi_pass[^;]+' /etc/nginx/conf.d/flux.conf | sort -u | tr '\n' ' ')"
    fi
    if [ -z "$NGINX_URL" ] || [ "$NGINX_URL" = "localhost" ]; then
        warn "NGINX_URL nao definido no config."
        return 0
    fi
    local crt="/etc/letsencrypt/live/${NGINX_URL}/fullchain.pem" end
    if [ -f "$crt" ]; then
        end="$(openssl x509 -enddate -noout -in "$crt" 2>/dev/null | cut -d= -f2)"
        if openssl x509 -checkend $((15 * 86400)) -noout -in "$crt" >/dev/null 2>&1; then
            ok "Certificado ${NGINX_URL} valido ate ${end}."
        else
            warn "Certificado ${NGINX_URL} expira em menos de 15 dias (${end})."
        fi
    else
        warn "Certificado Let's Encrypt nao encontrado em ${crt}."
    fi
}

check_git() {
    section "Git em ${FLUX_SOURCE_DIR}"
    if [ ! -d "${FLUX_SOURCE_DIR}/.git" ]; then
        warn "${FLUX_SOURCE_DIR} nao e repositorio Git."
        return 0
    fi
    local g=(git -C "$FLUX_SOURCE_DIR")
    info "Remote: $("${g[@]}" remote get-url origin 2>/dev/null | mask)"
    info "Branch: $("${g[@]}" rev-parse --abbrev-ref HEAD 2>/dev/null) | HEAD: $("${g[@]}" log -1 --format='%h %ci %s' 2>/dev/null)"

    local dirty ignored ahead
    dirty="$("${g[@]}" status --porcelain 2>/dev/null | wc -l)"
    ignored="$("${g[@]}" status --porcelain --ignored 2>/dev/null | grep -c '^!!')"
    if [ "$dirty" -eq 0 ]; then
        ok "Sem alteracoes locais."
    else
        local tracked untracked
        tracked="$("${g[@]}" status --porcelain 2>/dev/null | grep -v '^??')"
        untracked="$("${g[@]}" status --porcelain --untracked-files=all 2>/dev/null | grep '^??' | sed 's/^?? //; s/^"//')"
        warn "${dirty} alteracao(oes) local(is) nao commitadas (nao irao para o clone novo)."
        if [ -n "$tracked" ]; then
            warn "Arquivos VERSIONADOS alterados localmente ($(echo "$tracked" | wc -l)) - possiveis customizacoes:"
            echo "$tracked" | head -100 | sed 's/^/          /'
        fi
        if [ -n "$untracked" ]; then
            info "Nao versionados por diretorio (arquivos) - dados a copiar do legado:"
            echo "$untracked" | awk -F/ '{d=$1; for(i=2;i<NF;i++) d=d"/"$i; c[d]++} END{for(k in c) printf "          %5d  %s/\n", c[k], k}' | sort -k2
        fi
    fi
    if [ "$ignored" -gt 0 ]; then
        warn "${ignored} caminho(s) ignorado(s) pelo Git (uploads/configs locais ficam so no legado):"
        "${g[@]}" status --porcelain --ignored 2>/dev/null | grep '^!!' | head -30 | sed 's/^/          /'
    fi
    ahead="$("${g[@]}" rev-list --count '@{u}..HEAD' 2>/dev/null || echo '?')"
    if [ "$ahead" = "0" ]; then
        ok "Sem commits locais a frente do upstream."
    else
        warn "Commits locais a frente do upstream: ${ahead} (nao irao para o clone novo; o finalize grava format-patch em ${FLUX_SOURCE_DIR}_alteracoes_locais_<timestamp>):"
        "${g[@]}" log --format='%h %ci %an %s' '@{u}..HEAD' 2>/dev/null | head -40 | sed 's/^/          /'
    fi

    if GIT_TERMINAL_PROMPT=0 timeout 20 git ls-remote --heads "$GIT_URL_NEW" "$GIT_BRANCH" >/dev/null 2>&1; then
        ok "Acesso nao interativo a ${GIT_URL_NEW} (${GIT_BRANCH}) OK."
    else
        fail "Sem acesso nao interativo a ${GIT_URL_NEW} (repo privado): configurar credencial antes do estagio 3."
    fi
}

check_state() {
    section "Estado / backups / servicos"
    if [ -s "$STATE_FILE" ]; then
        warn "STATE_FILE com fases ja marcadas (serao puladas sem --force): $(tr '\n' ' ' < "$STATE_FILE")"
    else
        ok "Sem estado de execucao anterior (${STATE_FILE})."
    fi

    local last
    last="$(ls -1dt "${BACKUP_ROOT}"/*/ 2>/dev/null | head -1)"
    if [ -n "$last" ]; then
        info "Ultimo backup: ${last} ($(du -sh "$last" 2>/dev/null | cut -f1))"
        [ -f "${last}SHA256SUMS" ] && ok "SHA256SUMS presente no ultimo backup." \
            || warn "Ultimo backup sem SHA256SUMS."
    else
        warn "Nenhum backup em ${BACKUP_ROOT} (rodar flux_backup_pre_upgrade.sh e copiar para fora do host)."
    fi

    local s
    for s in freeswitch "php${PHP_VER}-fpm" nginx mysql event_guard json_cdr fail2ban; do
        systemctl list-unit-files --no-legend "${s}.service" 2>/dev/null | grep -q . || continue
        info "servico ${s}: $(systemctl is-active "$s" 2>/dev/null) / $(systemctl is-enabled "$s" 2>/dev/null)"
    done
}

#################################
####  execucao  #################
#################################

if [ "$(id -u)" -ne 0 ]; then
    echo "ERRO: execute como root (leitura de flux-config.conf, fs_cli, auth.conf)." >&2
    exit 1
fi

echo "FluxSBC pre-check | ${SERVER_LABEL} | $(date '+%Y-%m-%d %H:%M:%S')"
check_system
check_apt
check_mysql
check_freeswitch
check_php
check_odbc
check_web
check_git
check_state

section "Resumo"
info "OK=${N_OK} AVISO=${N_WARN} ERRO=${N_ERR}"
if [ "$N_ERR" -gt 0 ]; then
    info "Ha itens ERRO: resolver antes do estagio 1."
    exit 4
fi
info "Sem itens bloqueantes. Revise os AVISOs."
exit 0
