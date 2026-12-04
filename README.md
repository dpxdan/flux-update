# flux-update — Documentação das opções de configuração (config.example.conf)

Descrição
--------
Este documento explica detalhadamente todas as opções de configuração definidas no arquivo `config.example.conf` do repositório `flux-update`. O script principal (`flux_upgrade_debian12.sh`) carrega um arquivo de configuração por servidor (passado via `--config=FILE`) para sobrepor valores padrão e ajustar o comportamento do upgrade do FluxSBC de Debian 10 → 12, passando obrigatoriamente por Debian 11, ou de Debian 11 → 12.

Aviso de segurança
------------------
- NUNCA comite arquivos `config_<label>.conf` que contenham segredos (senhas, chaves) em repositórios públicos ou com acesso amplo.
- O arquivo `config.example.conf` serve como template; variáveis sensíveis devem ser passadas via variáveis de ambiente no momento da execução (ex.: `FLUX_DB_PASS`).
- Antes de qualquer upgrade: crie snapshot da VM e backup da camada FluxSBC; valide checksums.

Como usar o arquivo de config
-----------------------------
1. Copie o template:
   cp config.example.conf config_<label>.conf
2. Edite `config_<label>.conf` com valores apropriados para o servidor.
3. Execute o script passando o arquivo:
   ./flux_upgrade_debian12.sh --config=config_<label>.conf --stage 1

Sequência do upgrade
--------------------
O Debian documenta o upgrade apenas entre releases consecutivas ([Buster → Bullseye](https://www.debian.org/releases/bullseye/amd64/release-notes/), [Bullseye → Bookworm](https://www.debian.org/releases/bookworm/amd64/release-notes/)). Em hosts Buster, faça dois saltos:

1. Execute o precheck e --stage 1; reinicie.
2. Execute novamente o precheck e --stage 2 para atualizar Buster → Bullseye; reinicie.
3. Execute novamente o precheck e repita --stage 2 para atualizar Bullseye → Bookworm; reinicie.
4. Execute --stage 3 para finalizar as fases FluxSBC.

Como Buster e Bullseye estão no arquivo Debian, o script usa `archive.debian.org` ao preparar Buster e ao configurar Bullseye como destino do primeiro salto. Nesse salto, usa `bullseye`, `bullseye-updates` e `bullseye-security` arquivados. O precheck verifica essas três suites antes de continuar. A verificação `Valid-Until` é desativada somente nos `apt-get update` das suites arquivadas Buster e Bullseye; ao configurar Bookworm, o script volta aos mirrors Debian ativos. Se o `apt-get update` falhar por repositório de terceiros, corrija ou desative esse repositório antes de continuar.

Em hosts Bullseye, mantenha o fluxo existente: precheck, --stage 1, reboot, precheck, --stage 2, reboot e --stage 3. O estágio 2 escolhe o próximo codename pelo SO detectado e não permite pular Buster diretamente para Bookworm.

O suporte LTS do Bullseye terminou em 31/08/2026. Trate Bullseye somente como etapa intermediária e continue para Bookworm após o reboot e o precheck.

Variáveis extraídas de config.example.conf
------------------------------------------
A seguir, cada variável do template com explicação, valor padrão no template e observações.

- SERVER_LABEL
  - Valor padrão no template: "<label>"
  - Descrição: Identificador curto do servidor, usado em logs e nomes de arquivo (ex.: gvn, zetanet).
  - Exemplo: SERVER_LABEL="gvn"
  - Observação: auxilia identificação nos logs e nos nomes de backups/estados gerados pelo script.

- FLUX_SOURCE_DIR
  - Valor padrão no template: "/opt/flux"
  - Descrição: Diretório raiz da instalação FluxSBC (a árvore de código/artefatos).
  - Exemplo: FLUX_SOURCE_DIR="/opt/flux"
  - Observação: se o script migrar o repositório Git, ele usa esse caminho para mover a árvore legada e clonar a nova.

- DB_NAME
  - Valor padrão no template: "flux"
  - Descrição: Nome do banco de dados da aplicação FluxSBC.
  - Exemplo: DB_NAME="flux"
  - Observação: usado pelas rotinas de migration para conectar e aplicar scripts SQL.

- FLUX_DB_USER
  - Valor padrão no template: ""
  - Descrição: Usuário do banco (normalmente `fluxuser`). Se vazio, o script usa um default interno ("fluxuser").
  - Exemplo: FLUX_DB_USER="fluxuser"
  - Observação: o script também pode extrair credenciais de `/var/lib/flux/flux-config.conf` se não fornecidas.

- FLUX_DB_PASS
  - Valor padrão no template: ""
  - Descrição: Senha do banco de dados. O template explicitamente instrui a NÃO preencher esse campo no arquivo.
  - Uso correto: passar no ambiente no momento da execução:
    FLUX_DB_PASS='minha_senha' ./flux_upgrade_debian12.sh --config=config_<label>.conf --stage 3
  - Observação: por segurança NUNCA gravar essa senha em um arquivo versionado.

- TARGET_CODENAME
  - Valor padrão no template: "bookworm"
  - Descrição: Codename Debian de destino do upgrade.
  - Exemplo: TARGET_CODENAME="bookworm"
  - Observação: manter como "bookworm". Para Buster, o script usa Bullseye como etapa intermediária automaticamente.

- NGINX_URL
  - Valor padrão no template: "<fqdn.exemplo.com.br>"
  - Descrição: FQDN do servidor usado para configurações de nginx/certbot e validação HTTP/HTTPS.
  - Exemplo: NGINX_URL="sbc.exemplo.com.br"
  - Observação: usado durante checks e smoke tests (ex.: curl -k https://$NGINX_URL/).

- PHP_VER
  - Valor padrão no template: "7.3"
  - Descrição: Versão do PHP que deve ser preservada (requisito do CodeIgniter 2).
  - Exemplo: PHP_VER="7.3"
  - Observação: alterar somente se tiver plena compatibilidade da aplicação; o script instala pacotes específicos (php7.3-*) via repo ondrej/sury.

- GIT_URL_NEW
  - Valor padrão no template: "https://github.com/Amax-Software/sbc"
  - Descrição: URL do novo repositório Git (alvo da migração).
  - Exemplo: GIT_URL_NEW="https://github.com/Amax-Software/sbc"
  - Observação: se o repositório atual já tiver essa origem, o script apenas fará pull; caso contrário, fará clone novo preservando a árvore antiga.

- GIT_URL_OLD
  - Valor padrão no template: "https://github.com/Flux-Tecnologia/sbc-fluxv6"
  - Descrição: URL do repositório antigo (valor informativo/comparação).
  - Exemplo: GIT_URL_OLD="https://github.com/Flux-Tecnologia/sbc-fluxv6"
  - Observação: usado apenas para referência ao decidir se a migração precisa ser por clone novo.

- GIT_BRANCH
  - Valor padrão no template: "master"
  - Descrição: Branch a ser checada/atualizada no repositório (usado em pull/checkout após clone).
  - Exemplo: GIT_BRANCH="master" ou "main"
  - Observação: ajuste conforme convenções do novo repositório.

- MYSQL_APT_COMPONENT
  - Valor padrão no template: "mysql-8.0"
  - Descrição: Série do MySQL gravada em `/etc/apt/sources.list.d/mysql.list` (repo.mysql.com).
  - Valores: "mysql-8.0" | "mysql-8.4-lts"
  - Observação: deve ser a mesma série já instalada (`dpkg -l mysql-community-server`). Trocar a série aqui equivale a fazer upgrade do MySQL durante o upgrade do SO.

- MANAGE_MYSQL_REPO
  - Valor padrão no template: "auto"
  - Descrição: Controla se o script reescreve chave e lista do repo.mysql.com.
  - Valores: "auto" (só quando o host já usa repo.mysql.com ou mysql-community-server) | "true" | "false"
  - Observação: com "auto", hosts com MariaDB/MySQL do Debian não recebem o repo da Oracle (evita troca do `mysql-common`).

- BACKUP_ROOT
  - Valor padrão no template: "/var/backups/flux"
  - Descrição: Diretório raiz onde ficam os backups pré-upgrade (gerados por flux_backup_pre_upgrade.sh).
  - Exemplo: BACKUP_ROOT="/var/backups/flux"
  - Observação: o script usa `--backup-dir` para especificar o backup a restaurar em rollback; BACKUP_ROOT é uma raiz padrão.

- INSTALL_LIBSSL11
  - Valor padrão no template: "true"
  - Descrição: Controla se o script tenta instalar `libssl1.1` para compatibilidade com ionCube/PHP 7.3.
  - Valores: "true" | "false"
  - Observação: instalar libssl1.1 é necessário em ambientes que dependem de bibliotecas ligadas a OpenSSL 1.1 (ionCube legacy).

- LIBSSL11_VERSION
  - Valor padrão no template: "1.1.1w-0+deb11u1"
  - Descrição: Versão alvo do pacote `libssl1.1` a baixar (usado para construir a URL no pool Debian/archive).
  - Exemplo: LIBSSL11_VERSION="1.1.1w-0+deb11u1"
  - Observação: ajuste se a versão desejada difere; o script tenta baixar do deb.debian.org e fallback ao archive.debian.org.

- INSTALL_JAVA11
  - Valor padrão no template: "true"
  - Descrição: Controla se o script instala Java 11 (Temurin/Adoptium) como compatibilidade de runtime.
  - Valores: "true" | "false"
  - Observação: o script adiciona o repo Adoptium e instala `temurin-11-jdk` quando habilitado.

- CUSTOM_MODULES
  - Valor padrão no template: (comentado) array de exemplo
  - Descrição: Lista de módulos nativos (.so) a serem recompilados após o upgrade. Cada entrada no formato "nome|git_url".
  - Exemplo:
    CUSTOM_MODULES=(
        "mod_bcg729|https://github.com/xadhoom/mod_bcg729.git"
    )
  - Observação: o script clona cada URL em `/tmp/flux_modbuild_*` e executa `make && make install`. Ajuste conforme necessidade de build.

Observações adicionais e variáveis relacionadas no script
-------------------------------------------------------
Além das variáveis do template, o script suporta/usa outras variáveis (com valores padrão definidos internamente). Algumas relevantes que podem ser sobrescritas por ambiente ou arquivo de config:
- FLUXDIR (default /var/lib/flux) — runtime/data do Flux.
- FS_DIR (default /usr/share/freeswitch) — diretório FreeSWITCH.
- FS_MOD_DIR (default /usr/lib/freeswitch/mod) — onde os .so do FreeSWITCH residem.
- WWWDIR (default /var/www/html) — webroot.
- DB_HOST (default localhost) — host do MySQL. (No template, DB_HOST não está listado; pode ser passado por ambiente.)
- PHP_API — string do diretório de extensões (usada para ionCube path); normalmente definida no script conforme PHP_VER.
- DEBIAN_MIRROR, SECURITY_MIRROR, DEBIAN_COMPONENTS — controle de repositórios APT.
- ENABLE_DEB_SRC, REWRITE_SOURCES_LIST — controle da reescrita de /etc/apt/sources.list.

Pré-check (somente leitura)
---------------------------
`flux_precheck.sh` coleta, sem alterar o sistema, os dados que decidem se o próximo salto pode rodar: SO/arquitetura/disco, repositórios APT para o codename seguinte (token SignalWire, sury, MySQL), MySQL e `sql_migration_history`, FreeSWITCH e módulos fora do dpkg, PHP/ionCube, ODBC, nginx/TLS, Git em `FLUX_SOURCE_DIR` (inclui acesso ao repositório novo), `STATE_FILE` e backups. Em Buster, o primeiro precheck verifica Bullseye; após o primeiro reboot, execute-o novamente para verificar Bookworm.
```bash
sudo ./flux_precheck.sh --config=config_<label>.conf | tee /root/precheck_<label>.txt
```
Saída: `0` sem itens ERRO, `4` com itens ERRO (bloqueantes), `1` uso/permissão.

Itens que também entram: linha ativa de `/` e do swap no `/etc/fstab`, views inválidas no banco (quebram o dump do backup), `sql_mode` com datas zero, perfis sofia ativos (linha de base do smoke) e a lista dos commits locais à frente do upstream.

Migrations (fase finalize)
--------------------------
- Lista as pendentes antes de aplicar; em `--dry-run` apenas lista (consultas SELECT).
- Histórico `sql_migration_history` ausente ou vazio: aborta (todas seriam reaplicadas). Para forçar: `ALLOW_FULL_MIGRATIONS=true`.
- Pede confirmação com a contagem e para na primeira migration com falha.
- Falha nas migrations deixa a fase `finalize` sem marcar como concluída; repetir com `--phase finalize --force`.
- Cada arquivo roda com o `sql_mode` da sessão sem `NO_ZERO_DATE`/`NO_ZERO_IN_DATE` (várias migrations usam ou herdam default de data zero; no MySQL 8 isso dá ERROR 1067). O `sql_mode` global não muda. O `githooks/post-merge` do repositório novo não faz esse ajuste.

Migração Git (fase finalize)
----------------------------
- A comparação do origin com `GIT_URL_NEW` ignora maiúsculas, credencial na URL, barra final e sufixo `.git`. Origin diferente de `GIT_URL_OLD` e de `GIT_URL_NEW` gera aviso.
- Antes do clone, commits locais à frente do upstream (format-patch) e alterações não commitadas (diff binário) vão para `${FLUX_SOURCE_DIR}_alteracoes_locais_<timestamp>/`. Se essa cópia falhar, o clone não roda.
- Falha na migração Git interrompe o `finalize` antes dos symlinks e das migrations.

Salvaguardas dos saltos de SO
-----------------------------
- `check`: aborta (código 7) se `/etc/fstab` não tiver linha ativa para `/` (o reboot montaria a raiz somente leitura). Também grava a linha de base dos perfis sofia em `SOFIA_BASELINE_FILE` (padrão `${FLUXDIR}/.sofia_profiles_pre_upgrade`), uma única vez.
- `upgrade`: para o sendmail antigo antes do `full-upgrade`; se o `full-upgrade` falhar, tenta uma vez `dpkg --configure -a`, `apt-get -f install` e de novo o `full-upgrade`.
- No codename alvo, antes de cada `apt-get update` e no fim do salto: se o `mysql.list` estiver em outra suite ou com keyring ausente (o `mysql-apt-config` atualizado regrava a lista), as listas sury/MySQL são refeitas.
- ODBC: diretório do driver resolvido pela tripla multiarch real (`x86_64-linux-gnu` em amd64), mesmo sem `dpkg-dev`; a fase avisa quando o `odbcinst.ini` aponta para driver inexistente.

Smoke
-----
- 0 perfis sofia ativos = falha.
- Perfis esperados: `EXPECTED_SOFIA_PROFILES` (config) ou a linha de base gravada antes do upgrade; perfil ausente = falha.

Ferramentas (fase tools)
------------------------
Roda no `--stage 3` depois do `finalize`, porque usa os arquivos de `config/` do repositório novo (`FLUX_CONFIG_SRC`, padrão `${FLUX_SOURCE_DIR}/config`). Instala em hosts antigos o que o `flux_install.sh` já configura em instalações novas:

- fail2ban, geoip-bin e geoip-database (só os pacotes ausentes); `jail.local` criado a partir de `jail.conf` só quando não existe; filtros `sip-auth-fail` e `sip-auth-ip` e o jail `event_guard.conf` do Event Guard. Valida com `fail2ban-client --test`, recarrega e confere os dois jails.
- logrotate: arquivos de `config/logrotate.d/` e limites do rsyslog (`size 30M`, `rotate 5`). Valida com `logrotate -d`, sem forçar rotação.
- sudoers.d: arquivos de `SUDOERS_FILES` (padrão `fluxsbc-event-guard` e `fluxsbc-translations`), com `visudo -c` antes e depois de instalar, dono `root:root` e modo `0440`.

Regras:

- Arquivo igual ao do repositório não é tocado. Arquivo diferente é copiado para `TOOLS_BACKUP_DIR` (padrão `${BACKUP_ROOT}/tools_<timestamp>`, mesmo caminho absoluto) antes de ser substituído.
- Se a validação de uma etapa falhar, os arquivos daquela etapa voltam ao estado anterior e a fase não é marcada como concluída. Corrigir e repetir com `--phase tools --force`.
- Cada etapa pode ser desligada no config: `INSTALL_FAIL2BAN`, `CONFIGURE_LOGROTATE`, `CONFIGURE_SUDOERS`.
- O `jsoncdr` do `flux_install.sh` (`www-data ALL=(ALL) NOPASSWD: /bin/systemctl`) fica fora do padrão: dá ao www-data controle total do systemctl como root. Para instalar, incluir em `SUDOERS_FILES` no config.
- Host que já passou pelo `--stage 3`: `--phase tools` aplica só esta fase.
- O smoke passa a conferir o serviço `fail2ban` quando `INSTALL_FAIL2BAN=true`.

Scripts auxiliares
------------------
Ferramentas avulsas, fora do fluxo de estágios. Rodam como root no servidor, a partir de `/root/flux-update`. Credenciais só pelo ambiente ou pelo `flux-config.conf`, nunca por argumento.

### Banco em uso diferente de `flux`

O `flux_backup_pre_upgrade.sh` faz o dump de `DB_NAME` (padrão `flux`), lido do ambiente. Quando o `dbname` do `/var/lib/flux/flux-config.conf` for outro (ex.: `flux6`), passe-o na chamada, senão o dump sai do banco errado:

```bash
DB_NAME=flux6 ./flux_backup_pre_upgrade.sh -l <label>
```

### backup_extra.sh

Complementa um backup já feito pelo `flux_backup_pre_upgrade.sh`, no mesmo diretório:

- dump de bancos adicionais (`-b`, repetível), com `--single-transaction`;
- `sistema-extra.tar.gz`: fstab, rede, hosts, resolv, firewalld, monit, cron do sistema e grub;
- `firewall_runtime.txt`: `iptables-save`, `ip6tables-save`, `firewall-cmd`, endereços, rotas e `findmnt /`;
- `artefatos-locais.tar.gz`: arquivos informados com `-a` (repetível), como patches e schemas.

No fim regera o `SHA256SUMS` e confere todos os arquivos. Não sobrescreve arquivo existente e não para serviços.

```bash
./backup_extra.sh -l <label> -b flux -a /root/<label>_customizacoes.patch
```

- Diretório: o mais recente `BACKUP_ROOT/<label>_*` com `SHA256SUMS` (ou `-d DIR`).
- Credenciais: `FLUX_DB_USER` (padrão `fluxuser`) e `FLUX_DB_PASS`; sem `FLUX_DB_PASS`, lê o `dbpass` do `flux-config.conf`. A senha vai para um arquivo temporário 600, removido na saída.
- Saída: `0` OK, `1` uso, `2` pré-condição, `4` concluído com erro.

### mover_banco.sh

Renomeia um banco MySQL no mesmo servidor sem copiar dados (ex.: `flux6` para `flux`). As tabelas vão por `RENAME TABLE`, que só altera metadados; views, triggers, procedures, functions e eventos são recriados no destino a partir de `mysqldump`, com o nome do banco trocado. Antes de alterar, grava os dumps, o plano e um `rollback.sh` em `WORKROOT` (padrão `/root/mover_banco/<origem>_para_<destino>_<timestamp>`).

```bash
read -r DBU && read -rs DBP && export DBU DBP
./mover_banco.sh --from <origem> --to <destino> --dry-run
./mover_banco.sh --from <origem> --to <destino> [--disable-events]
unset DBU DBP
```

- Pré-requisitos: serviços parados (nenhuma conexão no banco de origem); destino ausente ou vazio; nenhuma FK entre bancos; o definer das views com `SELECT` no destino (senão o MySQL recusa a view, erro 1143).
- Triggers não atravessam bancos no `RENAME TABLE`: o script os remove antes e recria depois.
- `RENAME_LOCK_TIMEOUT` (padrão 30 s) limita a espera por metadata lock em cada DDL; sem ele a espera seria indefinida.
- `--disable-events` cria os eventos do destino desligados (útil ao arquivar um banco antigo).
- Depois da troca, apontar `dbname` no `flux-config.conf` e `DATABASE` no DSN do `/etc/odbc.ini` para o banco novo.
- Saída: `0` OK, `1` uso, `2` pré-condição, `3` falha antes do `RENAME` (origem restaurada), `4` falha depois do `RENAME` (rodar o `rollback.sh` gerado).

Exemplo de config_<label>.conf
------------------------------
Exemplo mínimo (NUNCA colocar senhas neste arquivo):
```bash
# config_gvn.conf
SERVER_LABEL="gvn"
FLUX_SOURCE_DIR="/opt/flux"
DB_NAME="flux"
FLUX_DB_USER="fluxuser"
# FLUX_DB_PASS deixado vazio: passar via ambiente no estagio 3
TARGET_CODENAME="bookworm"
NGINX_URL="sbc.exemplo.com.br"
PHP_VER="7.3"
GIT_URL_NEW="https://github.com/Amax-Software/sbc"
GIT_URL_OLD="https://github.com/Flux-Tecnologia/sbc-fluxv6"
GIT_BRANCH="master"
BACKUP_ROOT="/var/backups/flux"
INSTALL_LIBSSL11="true"
LIBSSL11_VERSION="1.1.1w-0+deb11u1"
INSTALL_JAVA11="true"
CUSTOM_MODULES=(
    "mod_bcg729|https://github.com/xadhoom/mod_bcg729.git"
)
```

Execução segura (exemplo com senha do DB via variável de ambiente)
------------------------------------------------------------------
```bash
# Dry-run do estagio 1
sudo ./flux_upgrade_debian12.sh --config=config_gvn.conf --dry-run --stage 1

# Em Buster: apos reiniciar, --stage 2 leva a Bullseye; reinicie e repita
# --stage 2 para chegar a Bookworm. Execute o precheck antes de cada salto.

# Execução real do estagio 3 com senha fornecida via ambiente (não gravar em arquivo)
export FLUX_DB_PASS='SENHA_AQUI'
sudo ./flux_upgrade_debian12.sh --config=config_gvn.conf --stage 3
```

Checklist de validação das opções de config
-------------------------------------------
- SERVER_LABEL: legível, curto e único.
- FLUX_SOURCE_DIR: caminho existente ou plano para migração/clone.
- DB_NAME / FLUX_DB_USER: correspondem ao banco real; FLUX_DB_PASS não deve estar no arquivo.
- TARGET_CODENAME: confirmar que é a suite alvo desejada.
- NGINX_URL: domínio válido e resolvível no host.
- PHP_VER: confirmar compatibilidade do aplicativo antes de alterar.
- GIT_URL_NEW / GIT_BRANCH: confirmar permissões de acesso (SSH/HTTPS) e branch.
- CUSTOM_MODULES: URLs Git válidas e scripts de build compatíveis com a versão de headers do FreeSWITCH.
