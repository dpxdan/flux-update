#!/usr/bin/env bash
# mover_banco.sh - Move um banco MySQL para outro nome no mesmo servidor sem
# copiar dados. As tabelas base vao por RENAME TABLE (so metadados); views,
# triggers, procedures, functions e eventos sao recriados no destino a partir
# de mysqldump, com o nome do banco trocado. Gera rollback.sh antes de mexer.
#
# Uso (credenciais so pelo ambiente, digitadas no servidor):
#   read -r DBU && read -rs DBP && export DBU DBP
#   ./mover_banco.sh --from ORIGEM --to DESTINO [--dry-run] [--disable-events] [--yes]
#
# Opcoes:
#   --from NOME        banco de origem (precisa existir)
#   --to NOME          banco de destino (nao pode existir ou precisa estar vazio)
#   --dry-run          so checa e gera os arquivos; nao altera nada
#   --disable-events   cria os eventos do destino desligados
#   --yes              nao pede confirmacao
#   Ambiente: DBU, DBP (obrigatorios), DB_HOST (padrao 127.0.0.1),
#             WORKROOT (padrao /root/mover_banco),
#             RENAME_LOCK_TIMEOUT (segundos de espera por metadata lock em cada
#             DDL do script; padrao 30)
#
# Pre-requisito: nenhuma conexao usando o banco de origem (servicos parados);
# o RENAME TABLE espera os metadata locks.
#
# Saida: 0 OK | 1 uso/dependencia | 2 pre-condicao nao atendida |
#        3 falha antes do RENAME (estado da origem restaurado) |
#        4 falha depois do RENAME (usar o rollback.sh gerado)

set -Eeuo pipefail

FROM=""
TO=""
DRY=false
DISABLE_EVENTS=false
YES=false
HOST="${DB_HOST:-127.0.0.1}"
LOCK_TIMEOUT="${RENAME_LOCK_TIMEOUT:-30}"
WORKROOT="${WORKROOT:-/root/mover_banco}"
TS="$(date +%Y%m%d_%H%M%S)"

CNF=""
WORKDIR=""
LOG=""
STAGE="inicio"
TRIGGERS_DROPPED=false
EVENTS_DISABLED=false
MOVED=false

log() { printf '%s %s\n' "$(date '+%F %T')" "$*" | tee -a "${LOG:-/dev/null}"; }
err() { printf '%s ERRO: %s\n' "$(date '+%F %T')" "$*" | tee -a "${LOG:-/dev/null}" >&2; }
die() { err "$1"; exit "${2:-1}"; }

usage() {
    sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'
    exit 1
}

# shellcheck disable=SC2329  # chamada pelo trap EXIT
cleanup() { [ -n "$CNF" ] && rm -f "$CNF"; return 0; }
trap cleanup EXIT

# ---------- argumentos ----------
while [ $# -gt 0 ]; do
    case "$1" in
        --from) FROM="${2:-}"; shift 2 || usage ;;
        --from=*) FROM="${1#*=}"; shift ;;
        --to) TO="${2:-}"; shift 2 || usage ;;
        --to=*) TO="${1#*=}"; shift ;;
        --dry-run) DRY=true; shift ;;
        --disable-events) DISABLE_EVENTS=true; shift ;;
        --yes) YES=true; shift ;;
        -h|--help) usage ;;
        *) err "opcao desconhecida: $1"; usage ;;
    esac
done

valid_name() { [[ "$1" =~ ^[A-Za-z0-9_]+$ ]]; }
join_by() { local sep="$1"; shift; local out="" x; for x in "$@"; do out+="${out:+$sep}$x"; done; printf '%s' "$out"; }

[ -n "$FROM" ] && [ -n "$TO" ] || usage
valid_name "$FROM" || die "nome de origem invalido: '$FROM' (use [A-Za-z0-9_])" 1
valid_name "$TO" || die "nome de destino invalido: '$TO' (use [A-Za-z0-9_])" 1
[ "$FROM" != "$TO" ] || die "origem e destino iguais" 1
[[ "$LOCK_TIMEOUT" =~ ^[0-9]+$ ]] && [ "$LOCK_TIMEOUT" -gt 0 ] || die "RENAME_LOCK_TIMEOUT invalido: $LOCK_TIMEOUT" 1
[ -n "${DBU:-}" ] || die "DBU nao definido (read -r DBU && export DBU)" 1
[ -n "${DBP:-}" ] || die "DBP nao definido (read -rs DBP && export DBP)" 1
for c in mysql mysqldump sed grep mktemp; do
    command -v "$c" >/dev/null 2>&1 || die "comando ausente: $c" 1
done

# ---------- credenciais em arquivo temporario 600 ----------
CNF="$(umask 077; mktemp)"
esc_pass="${DBP//\\/\\\\}"
esc_pass="${esc_pass//\"/\\\"}"
printf '[client]\nuser=%s\npassword="%s"\nhost=%s\n[mysql]\ninit-command="SET SESSION lock_wait_timeout=%s"\n' \
    "$DBU" "$esc_pass" "$HOST" "$LOCK_TIMEOUT" > "$CNF"
unset esc_pass

q() { mysql --defaults-extra-file="$CNF" -N -B -e "$1"; }
apply_file() { mysql --defaults-extra-file="$CNF" "$1" < "$2"; }
dump() { mysqldump --defaults-extra-file="$CNF" --no-tablespaces --skip-comments "$@"; }

q "SELECT 1" >/dev/null 2>&1 || die "falha ao conectar no MySQL (${DBU}@${HOST})" 1

WORKDIR="${WORKROOT}/${FROM}_para_${TO}_${TS}"
( umask 077; mkdir -p "$WORKDIR" ) || die "nao foi possivel criar $WORKDIR" 1
LOG="${WORKDIR}/mover_banco.log"
log "mover_banco: ${FROM} -> ${TO} (dry-run=${DRY}, disable-events=${DISABLE_EVENTS}); arquivos em ${WORKDIR}"

count_objs() {
    q "SELECT
        (SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='$1' AND table_type='BASE TABLE'),
        (SELECT COUNT(*) FROM information_schema.views WHERE table_schema='$1'),
        (SELECT COUNT(*) FROM information_schema.triggers WHERE trigger_schema='$1'),
        (SELECT COUNT(*) FROM information_schema.routines WHERE routine_schema='$1' AND routine_type='PROCEDURE'),
        (SELECT COUNT(*) FROM information_schema.routines WHERE routine_schema='$1' AND routine_type='FUNCTION'),
        (SELECT COUNT(*) FROM information_schema.events WHERE event_schema='$1')"
}

# ---------- pre-condicoes ----------
STAGE="pre-condicoes"
[ "$(q "SELECT COUNT(*) FROM information_schema.schemata WHERE schema_name='${FROM}'")" = "1" ] \
    || die "banco de origem '${FROM}' nao existe" 2

DEST_EXISTS="$(q "SELECT COUNT(*) FROM information_schema.schemata WHERE schema_name='${TO}'")"
if [ "$DEST_EXISTS" = "1" ]; then
    dest_counts="$(count_objs "$TO")"
    dest_any="$(q "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='${TO}'")"
    [ "$dest_any" = "0" ] && [ "$dest_counts" = "$(printf '0\t0\t0\t0\t0\t0')" ] \
        || die "banco de destino '${TO}' existe e nao esta vazio (${dest_counts// /})" 2
    log "destino '${TO}' existe e esta vazio"
fi

fk_cross="$(q "SELECT COUNT(*) FROM information_schema.referential_constraints
    WHERE (constraint_schema='${FROM}' AND unique_constraint_schema<>'${FROM}')
       OR (unique_constraint_schema='${FROM}' AND constraint_schema<>'${FROM}')")"
[ "$fk_cross" = "0" ] || die "${fk_cross} foreign key(s) entre '${FROM}' e outro banco; mover manualmente" 2

ext_views="$(q "SELECT CONCAT(table_schema,'.',table_name) FROM information_schema.views
    WHERE table_schema<>'${FROM}' AND view_definition LIKE '%\`${FROM}\`.%'")"
[ -z "$ext_views" ] || log "AVISO: views de outros bancos citam '${FROM}' e vao quebrar: $(tr '\n' ' ' <<<"$ext_views")"

# Definer de view precisa de SELECT no destino: o MySQL confere ao criar a view
# (erro 1143). Grant em banco ainda inexistente vale.
mapfile -t VIEW_DEFINERS < <(q "SELECT DISTINCT definer FROM information_schema.views WHERE table_schema='${FROM}'")
missing=""
for d in "${VIEW_DEFINERS[@]}"; do
    [ -n "$d" ] || continue
    u="${d%@*}"
    h="${d##*@}"
    [[ "$u" =~ ^[A-Za-z0-9_.%-]+$ && "$h" =~ ^[A-Za-z0-9_.%:-]+$ ]] || die "definer com caracteres nao suportados: $d" 2
    grantee="'${u}'@'${h}'"
    has="$(q "SELECT (SELECT COUNT(*) FROM information_schema.schema_privileges WHERE grantee=\"${grantee}\" AND table_schema='${TO}' AND privilege_type='SELECT')
            + (SELECT COUNT(*) FROM information_schema.user_privileges WHERE grantee=\"${grantee}\" AND privilege_type='SELECT')")"
    [ "$has" != "0" ] || missing+=" ${grantee}"
done
[ -z "$missing" ] || die "definer(s) das views sem SELECT em '${TO}':${missing}. Conceder antes, ex.: GRANT SELECT ON \`${TO}\`.* TO <definer>;" 2
[ "${#VIEW_DEFINERS[@]}" -eq 0 ] || log "definers das views com SELECT em '${TO}': $(join_by ' ' "${VIEW_DEFINERS[@]}")"

in_use="$(q "SELECT COUNT(*) FROM information_schema.processlist WHERE db='${FROM}' AND id<>CONNECTION_ID()")"
if [ "$in_use" != "0" ]; then
    if $DRY; then
        log "AVISO: ${in_use} conexao(oes) usando '${FROM}' agora (na execucao real, pare os servicos antes)"
    else
        die "${in_use} conexao(oes) usando '${FROM}'; pare os servicos antes (SHOW PROCESSLIST)" 2
    fi
fi

read -r N_TAB N_VIEW N_TRG N_PROC N_FUNC N_EVT <<<"$(count_objs "$FROM")"
log "origem '${FROM}': tabelas=${N_TAB} views=${N_VIEW} triggers=${N_TRG} procedures=${N_PROC} functions=${N_FUNC} eventos=${N_EVT}"
[ "$N_TAB" -gt 0 ] || die "origem sem tabelas base" 2

read -r CHARSET COLLATION <<<"$(q "SELECT default_character_set_name, default_collation_name
    FROM information_schema.schemata WHERE schema_name='${FROM}'")"

mapfile -t TABLES < <(q "SELECT table_name FROM information_schema.tables WHERE table_schema='${FROM}' AND table_type='BASE TABLE' ORDER BY table_name")
mapfile -t VIEWS < <(q "SELECT table_name FROM information_schema.views WHERE table_schema='${FROM}' ORDER BY table_name")
mapfile -t TRIGGERS < <(q "SELECT trigger_name FROM information_schema.triggers WHERE trigger_schema='${FROM}' ORDER BY trigger_name")
mapfile -t PROCS < <(q "SELECT routine_name FROM information_schema.routines WHERE routine_schema='${FROM}' AND routine_type='PROCEDURE' ORDER BY routine_name")
mapfile -t FUNCS < <(q "SELECT routine_name FROM information_schema.routines WHERE routine_schema='${FROM}' AND routine_type='FUNCTION' ORDER BY routine_name")
mapfile -t EVENTS < <(q "SELECT event_name FROM information_schema.events WHERE event_schema='${FROM}' ORDER BY event_name")
mapfile -t EVENTS_ON < <(q "SELECT event_name FROM information_schema.events WHERE event_schema='${FROM}' AND status='ENABLED' ORDER BY event_name")

for n in "${TABLES[@]}" "${VIEWS[@]}" "${TRIGGERS[@]}" "${PROCS[@]}" "${FUNCS[@]}" "${EVENTS[@]}"; do
    [[ "$n" != *'`'* ]] || die "nome de objeto com crase nao suportado: $n" 2
done
[ "${#TABLES[@]}" -eq "$N_TAB" ] || die "contagem de tabelas inconsistente" 2

# ---------- arquivos (somente leitura no banco) ----------
STAGE="dump dos objetos"
F_SCHEMA="${WORKDIR}/schema_completo_${FROM}.sql"
F_VIEWS="${WORKDIR}/views_${FROM}.sql"
F_TRG="${WORKDIR}/triggers_${FROM}.sql"
F_ROUT="${WORKDIR}/rotinas_eventos_${FROM}.sql"

dump --no-data --routines --triggers --events "$FROM" > "$F_SCHEMA"
if [ "$N_VIEW" -gt 0 ]; then
    dump --no-data --skip-triggers "$FROM" "${VIEWS[@]}" > "$F_VIEWS"
else
    : > "$F_VIEWS"
fi
dump --no-create-info --no-data --no-create-db --triggers --add-drop-trigger --skip-routines --skip-events "$FROM" > "$F_TRG"
dump --no-create-info --no-data --no-create-db --skip-triggers --routines --events "$FROM" > "$F_ROUT"

c_view="$(grep -c '^/\*!50001 VIEW `' "$F_VIEWS" || true)"
c_trg="$(grep -cE '/\*!50003 TRIGGER `' "$F_TRG" || true)"
c_proc="$(grep -cE '^CREATE .*PROCEDURE `' "$F_ROUT" || true)"
c_func="$(grep -cE '^CREATE .*FUNCTION `' "$F_ROUT" || true)"
c_evt="$(grep -cE '/\*!50106 EVENT `' "$F_ROUT" || true)"
log "objetos nos dumps: views=${c_view} triggers=${c_trg} procedures=${c_proc} functions=${c_func} eventos=${c_evt}"
[ "$c_view" = "$N_VIEW" ] && [ "$c_trg" = "$N_TRG" ] && [ "$c_proc" = "$N_PROC" ] \
    && [ "$c_func" = "$N_FUNC" ] && [ "$c_evt" = "$N_EVT" ] \
    || die "dumps nao batem com o banco; nada alterado" 2

to_dest() {
    if $DISABLE_EVENTS; then
        sed -e "s/\`${FROM}\`/\`${TO}\`/g" -E -e 's/(ON COMPLETION (NOT )?PRESERVE) ENABLE/\1 DISABLE/' "$1" > "$2"
    else
        sed -e "s/\`${FROM}\`/\`${TO}\`/g" "$1" > "$2"
    fi
}
D_VIEWS="${WORKDIR}/views_${TO}.sql"
D_TRG="${WORKDIR}/triggers_${TO}.sql"
D_ROUT="${WORKDIR}/rotinas_eventos_${TO}.sql"
to_dest "$F_VIEWS" "$D_VIEWS"
to_dest "$F_TRG" "$D_TRG"
to_dest "$F_ROUT" "$D_ROUT"
left="$({ grep -c "\`${FROM}\`\." "$D_VIEWS" "$D_TRG" "$D_ROUT" || true; } | awk -F: '{s+=$NF} END {print s+0}')"
[ "$left" = "0" ] || die "sobrou referencia a \`${FROM}\`. nos arquivos do destino; nada alterado" 2

# ---------- SQL das etapas e do rollback ----------

rename_parts=(); back_parts=()
for t in "${TABLES[@]}"; do
    rename_parts+=("\`${FROM}\`.\`${t}\` TO \`${TO}\`.\`${t}\`")
    back_parts+=("\`${TO}\`.\`${t}\` TO \`${FROM}\`.\`${t}\`")
done
SQL_RENAME="RENAME TABLE $(join_by ', ' "${rename_parts[@]}");"

SQL_DROP_TRG_FROM=""
for x in "${TRIGGERS[@]}"; do SQL_DROP_TRG_FROM+="DROP TRIGGER \`${FROM}\`.\`${x}\`; "; done
SQL_DISABLE_EVT_FROM=""
for x in "${EVENTS_ON[@]}"; do SQL_DISABLE_EVT_FROM+="ALTER EVENT \`${FROM}\`.\`${x}\` DISABLE; "; done
SQL_ENABLE_EVT_FROM=""
for x in "${EVENTS_ON[@]}"; do SQL_ENABLE_EVT_FROM+="ALTER EVENT \`${FROM}\`.\`${x}\` ENABLE; "; done
SQL_DROP_REST_FROM=""
for x in "${EVENTS[@]}"; do SQL_DROP_REST_FROM+="DROP EVENT IF EXISTS \`${FROM}\`.\`${x}\`; "; done
for x in "${VIEWS[@]}"; do SQL_DROP_REST_FROM+="DROP VIEW IF EXISTS \`${FROM}\`.\`${x}\`; "; done
for x in "${PROCS[@]}"; do SQL_DROP_REST_FROM+="DROP PROCEDURE IF EXISTS \`${FROM}\`.\`${x}\`; "; done
for x in "${FUNCS[@]}"; do SQL_DROP_REST_FROM+="DROP FUNCTION IF EXISTS \`${FROM}\`.\`${x}\`; "; done

F_RB_SQL="${WORKDIR}/rollback.sql"
{
    echo "-- Rollback de ${FROM} -> ${TO} (${TS}): devolve as tabelas para ${FROM}"
    for x in "${TRIGGERS[@]}"; do echo "DROP TRIGGER IF EXISTS \`${TO}\`.\`${x}\`;"; done
    for x in "${EVENTS[@]}"; do echo "DROP EVENT IF EXISTS \`${TO}\`.\`${x}\`;"; done
    for x in "${VIEWS[@]}"; do echo "DROP VIEW IF EXISTS \`${TO}\`.\`${x}\`;"; done
    for x in "${PROCS[@]}"; do echo "DROP PROCEDURE IF EXISTS \`${TO}\`.\`${x}\`;"; done
    for x in "${FUNCS[@]}"; do echo "DROP FUNCTION IF EXISTS \`${TO}\`.\`${x}\`;"; done
    echo "RENAME TABLE $(join_by ', ' "${back_parts[@]}");"
} > "$F_RB_SQL"

F_RB_SH="${WORKDIR}/rollback.sh"
cat > "$F_RB_SH" <<EOF_RB
#!/usr/bin/env bash
# Rollback gerado por mover_banco.sh em ${TS}: devolve ${TO} -> ${FROM}.
# Uso: com DBU/DBP exportados e servicos parados: ./rollback.sh
set -Eeuo pipefail
: "\${DBU:?DBU nao definido}" "\${DBP:?DBP nao definido}"
cd "\$(dirname "\$0")"
cnf="\$(umask 077; mktemp)"; trap 'rm -f "\$cnf"' EXIT
p="\${DBP//\\\\/\\\\\\\\}"; p="\${p//\\"/\\\\\\"}"
printf '[client]\\nuser=%s\\npassword="%s"\\nhost=%s\\n' "\$DBU" "\$p" "${HOST}" > "\$cnf"; unset p
m() { mysql --defaults-extra-file="\$cnf" "\$@"; }
echo "1/4 removendo objetos de ${TO} e devolvendo tabelas"; m < rollback.sql
echo "2/4 rotinas e eventos em ${FROM}"; m ${FROM} < $(basename "$F_ROUT")
echo "3/4 views em ${FROM}"; m ${FROM} < $(basename "$F_VIEWS")
echo "4/4 triggers em ${FROM}"; m ${FROM} < $(basename "$F_TRG")
m -N -B -e "SELECT 'tabelas', COUNT(*) FROM information_schema.tables WHERE table_schema='${FROM}' AND table_type='BASE TABLE'"
echo "rollback concluido; esperado ${N_TAB} tabelas em ${FROM}"
EOF_RB
chmod 700 "$F_RB_SH"

{
    echo "-- Plano ${FROM} -> ${TO}"
    $DISABLE_EVENTS && echo "-- eventos do destino serao criados DESLIGADOS"
    [ "$DEST_EXISTS" = "1" ] || echo "CREATE DATABASE \`${TO}\` CHARACTER SET ${CHARSET} COLLATE ${COLLATION};"
    [ -n "$SQL_DISABLE_EVT_FROM" ] && echo "$SQL_DISABLE_EVT_FROM"
    [ -n "$SQL_DROP_TRG_FROM" ] && echo "$SQL_DROP_TRG_FROM"
    echo "$SQL_RENAME"
    echo "-- mysql ${TO} < $(basename "$D_ROUT")"
    echo "-- mysql ${TO} < $(basename "$D_VIEWS")"
    echo "-- mysql ${TO} < $(basename "$D_TRG")"
    [ -n "$SQL_DROP_REST_FROM" ] && echo "$SQL_DROP_REST_FROM"
} > "${WORKDIR}/plano.sql"

log "plano: ${WORKDIR}/plano.sql | rollback: ${F_RB_SH}"

if $DRY; then
    log "DRY-RUN concluido: nada alterado."
    exit 0
fi

if ! $YES; then
    printf 'Mover %s tabelas de %s para %s? Digite MOVER para continuar: ' "$N_TAB" "$FROM" "$TO"
    read -r ans
    [ "$ans" = "MOVER" ] || die "cancelado pelo usuario; nada alterado" 3
fi

# ---------- execucao ----------
# shellcheck disable=SC2329  # chamada pelo trap ERR
on_err() {
    local rc=$? line="$1"
    trap - ERR
    err "falha na etapa '${STAGE}' (linha ${line}, rc=${rc})"
    if $MOVED; then
        err "as tabelas JA estao em '${TO}'. Para desfazer: ${F_RB_SH}"
        exit 4
    fi
    if $TRIGGERS_DROPPED; then
        cur_trg="$(q "SELECT COUNT(*) FROM information_schema.triggers WHERE trigger_schema='${FROM}'" || echo "?")"
        if [ "$cur_trg" = "$N_TRG" ]; then
            log "triggers de '${FROM}' intactos (${cur_trg})"
        else
            log "restaurando triggers em '${FROM}' (${cur_trg} de ${N_TRG})..."
            apply_file "$FROM" "$F_TRG" || err "falha ao restaurar triggers: aplicar ${F_TRG} em ${FROM} quando o lock sair"
        fi
    fi
    if $EVENTS_DISABLED && [ -n "$SQL_ENABLE_EVT_FROM" ]; then
        log "religando eventos em '${FROM}'..."
        q "$SQL_ENABLE_EVT_FROM" || err "falha ao religar eventos: ${SQL_ENABLE_EVT_FROM}"
    fi
    exit 3
}
trap 'on_err $LINENO' ERR

T0=$SECONDS
if [ "$DEST_EXISTS" != "1" ]; then
    STAGE="create database"
    q "CREATE DATABASE \`${TO}\` CHARACTER SET ${CHARSET} COLLATE ${COLLATION}"
    log "banco '${TO}' criado (${CHARSET}/${COLLATION})"
fi

if [ -n "$SQL_DISABLE_EVT_FROM" ]; then
    STAGE="desligar eventos da origem"
    EVENTS_DISABLED=true
    q "$SQL_DISABLE_EVT_FROM"
    log "eventos de '${FROM}' desligados: ${#EVENTS_ON[@]}"
fi

if [ -n "$SQL_DROP_TRG_FROM" ]; then
    STAGE="remover triggers da origem"
    TRIGGERS_DROPPED=true
    q "$SQL_DROP_TRG_FROM"
    log "triggers de '${FROM}' removidos: ${#TRIGGERS[@]} (definicoes em ${F_TRG})"
fi

STAGE="rename table"
q "$SQL_RENAME"
MOVED=true
log "RENAME TABLE OK: ${N_TAB} tabelas em '${TO}'"

STAGE="rotinas e eventos no destino"
apply_file "$TO" "$D_ROUT"
STAGE="views no destino"
apply_file "$TO" "$D_VIEWS"
STAGE="triggers no destino"
apply_file "$TO" "$D_TRG"
log "objetos recriados em '${TO}'"

if [ -n "$SQL_DROP_REST_FROM" ]; then
    STAGE="limpar origem"
    q "$SQL_DROP_REST_FROM"
    log "views, rotinas e eventos removidos de '${FROM}' (definicoes nos arquivos de ${WORKDIR})"
fi

# ---------- conferencia ----------
STAGE="conferencia"
trap - ERR
rc_final=0
expected="$(printf '%s\t%s\t%s\t%s\t%s\t%s' "$N_TAB" "$N_VIEW" "$N_TRG" "$N_PROC" "$N_FUNC" "$N_EVT")"
got_to="$(count_objs "$TO")"
got_from="$(count_objs "$FROM")"
log "destino '${TO}': $(tr '\t' ' ' <<<"$got_to") (esperado $(tr '\t' ' ' <<<"$expected"))"
log "origem '${FROM}': $(tr '\t' ' ' <<<"$got_from") (esperado 0 0 0 0 0 0)"
[ "$got_to" = "$expected" ] || { err "contagem no destino diferente da origem"; rc_final=4; }
[ "$got_from" = "$(printf '0\t0\t0\t0\t0\t0')" ] || { err "sobraram objetos na origem"; rc_final=4; }

bad=""
for v in "${VIEWS[@]}"; do
    q "SELECT 1 FROM \`${TO}\`.\`${v}\` LIMIT 0" >/dev/null 2>&1 || bad+=" ${v}"
done
[ -z "$bad" ] || { err "views invalidas em '${TO}':${bad}"; rc_final=4; }
ref="$(q "SELECT COUNT(*) FROM information_schema.views WHERE table_schema='${TO}' AND view_definition LIKE '%\`${FROM}\`.%'")"
[ "$ref" = "0" ] || { err "${ref} view(s) em '${TO}' ainda citam '${FROM}'"; rc_final=4; }
log "eventos em '${TO}': $(q "SELECT GROUP_CONCAT(CONCAT(event_name,'=',status)) FROM information_schema.events WHERE event_schema='${TO}'")"

if [ "$rc_final" -eq 0 ]; then
    log "CONCLUIDO em $((SECONDS - T0)) s: '${FROM}' -> '${TO}'. '${FROM}' ficou vazio (DROP DATABASE e decisao separada)."
else
    err "concluido com divergencias; revisar ${LOG}. Para desfazer: ${F_RB_SH}"
fi
exit "$rc_final"
