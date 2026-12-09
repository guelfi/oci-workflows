#!/usr/bin/env bash
# Wrapper restrito para deploy via SSH authorized_keys (restrict,command=).
# Exemplo no ~ubuntu/.ssh/authorized_keys da OCI:
#   restrict,command="/usr/local/sbin/oci-deploy-wrapper my-app" ssh-ed25519 AAAA... oci-my-app
#
# Regras de segurança:
# - O projeto ($1) é fixado no authorized_keys; o cliente SSH não escolhe projeto nem diretório.
# - Aceita apenas: "status", "rollback" ou "deploy IMAGE_VAR=ghcr.io/owner/repo@sha256:<64hex> [...]".
# - Variáveis e repositórios de imagem devem constar nas whitelists de /etc/oci-deploy/projects/<projeto>.conf.
# - Opcional no .conf: IMAGE_REPO_MAP (fixa cada IMAGE_VAR a um único repo) e MIGRATE_CMD
#   (comando "docker compose <ctx> exec ..." executado após o up e antes do health check).
# - No "deploy", a PRIMEIRA linha do stdin pode trazer um token GHCR efêmero: se presente,
#   o pull usa um DOCKER_CONFIG temporário (nada persiste); se ausente, usa a credencial ambiente.
# - Nunca executa build, volume prune, system prune nem restart do nginx-proxy.
# - Faz pull antes de recriar containers, usa --no-build --no-deps e executa rollback automático em falha.

set -euo pipefail
umask 077

CONFIG_DIR="${OCI_WRAPPER_CONFIG_DIR:-/etc/oci-deploy/projects}"
STATE_ROOT="${OCI_WRAPPER_STATE_ROOT:-/var/lib/oci-deploy}"
DOCKER_BIN="${OCI_WRAPPER_DOCKER_BIN:-sudo -n docker}"
TEST_MODE="${OCI_WRAPPER_TEST_MODE:-0}"

log() {
  printf '[oci-deploy %s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"
}

die() {
  printf '[oci-deploy ERRO] %s\n' "$*" >&2
  exit 1
}

docker_run() {
  # shellcheck disable=SC2086
  $DOCKER_BIN "$@"
}

contains_word() {
  local needle="$1"
  local haystack="$2"
  local item
  for item in $haystack; do
    if [[ "$item" == "$needle" ]]; then
      return 0
    fi
  done
  return 1
}

# 1. Validar nome do projeto recebido do authorized_keys
PROJECT="${1:-}"
if [[ ! "$PROJECT" =~ ^[a-z0-9][a-z0-9_-]{0,40}$ ]]; then
  die "Nome de projeto inválido."
fi

CONF_FILE="${CONFIG_DIR}/${PROJECT}.conf"
if [[ ! -f "$CONF_FILE" || -L "$CONF_FILE" ]]; then
  die "Configuração do projeto não encontrada ou inválida: ${CONF_FILE}"
fi

if [[ "$TEST_MODE" != "1" ]]; then
  owner_uid="$(stat -c '%u' "$CONF_FILE")"
  perms="$(stat -c '%a' "$CONF_FILE")"
  if [[ "$owner_uid" != "0" ]]; then
    die "Arquivo de configuração deve pertencer ao root: ${CONF_FILE}"
  fi
  if [[ "$perms" =~ [2367]$ ]]; then
    die "Arquivo de configuração não pode ter escrita para outros: ${CONF_FILE} (${perms})"
  fi
fi

# Variáveis esperadas no <projeto>.conf
COMPOSE_DIR=""
COMPOSE_PROJECT=""
COMPOSE_FILES=""
ENV_FILES=""
SERVICES=""
ALLOWED_IMAGE_VARS=""
ALLOWED_IMAGE_REPOS=""
REQUIRED_NETWORKS=""
HEALTH_CONTAINERS=""
HEALTH_TIMEOUT_SECONDS="60"
RETAIN_IMAGES="3"
MIGRATE_CMD=""
IMAGE_REPO_MAP=""

# Parser seguro chave=valor (sem executar shell arbitrário do arquivo .conf)
while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
  line="${raw_line%$'\r'}"
  [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
  if [[ ! "$line" =~ ^([A-Z_]+)=(.*)$ ]]; then
    die "Linha inválida em ${CONF_FILE}: ${line}"
  fi
  key="${BASH_REMATCH[1]}"
  val="${BASH_REMATCH[2]}"
  # Remove aspas externas opcionais
  if [[ "$val" =~ ^\"(.*)\"$ || "$val" =~ ^\'(.*)\'$ ]]; then
    val="${BASH_REMATCH[1]}"
  fi
  case "$key" in
    COMPOSE_DIR|COMPOSE_PROJECT|COMPOSE_FILES|ENV_FILES|SERVICES|\
    ALLOWED_IMAGE_VARS|ALLOWED_IMAGE_REPOS|REQUIRED_NETWORKS|\
    HEALTH_CONTAINERS|HEALTH_TIMEOUT_SECONDS|RETAIN_IMAGES|\
    MIGRATE_CMD|IMAGE_REPO_MAP)
      printf -v "$key" '%s' "$val"
      ;;
    *)
      die "Chave não permitida em ${CONF_FILE}: ${key}"
      ;;
  esac
done < "$CONF_FILE"

[[ -n "$COMPOSE_DIR" && -d "$COMPOSE_DIR" ]] || die "COMPOSE_DIR inválido: ${COMPOSE_DIR}"
[[ -n "$COMPOSE_PROJECT" ]] || die "COMPOSE_PROJECT obrigatório."
[[ -n "$COMPOSE_FILES" ]] || die "COMPOSE_FILES obrigatório."
[[ -n "$SERVICES" ]] || die "SERVICES obrigatório."
[[ -n "$ALLOWED_IMAGE_VARS" ]] || die "ALLOWED_IMAGE_VARS obrigatório."
[[ -n "$ALLOWED_IMAGE_REPOS" ]] || die "ALLOWED_IMAGE_REPOS obrigatório."
[[ "$HEALTH_TIMEOUT_SECONDS" =~ ^[0-9]+$ ]] || die "HEALTH_TIMEOUT_SECONDS inválido."
[[ "$RETAIN_IMAGES" =~ ^[0-9]+$ ]] || die "RETAIN_IMAGES inválido."

# MIGRATE_CMD vira argumentos de "docker compose" após word-split — charset restrito, sem metacaracteres.
if [[ -n "$MIGRATE_CMD" && ! "$MIGRATE_CMD" =~ ^[a-zA-Z0-9_\ /.,:=-]+$ ]]; then
  die "MIGRATE_CMD contém caracteres não permitidos."
fi

# IMAGE_REPO_MAP fixa IMAGE_VAR a exatamente um repo ("IMAGE_WEB=ghcr.io/o/r IMAGE_API=ghcr.io/o/r2").
declare -A PINNED_REPOS=()
if [[ -n "$IMAGE_REPO_MAP" ]]; then
  for pair in $IMAGE_REPO_MAP; do
    if [[ ! "$pair" =~ ^(IMAGE_[A-Z0-9_]{1,40})=(ghcr\.io/[a-z0-9._-]+/[a-z0-9._/-]+)$ ]]; then
      die "Entrada inválida em IMAGE_REPO_MAP: ${pair}"
    fi
    contains_check="${BASH_REMATCH[1]}"
    contains_word "$contains_check" "$ALLOWED_IMAGE_VARS" \
      || die "IMAGE_REPO_MAP referencia variável fora de ALLOWED_IMAGE_VARS: ${contains_check}"
    PINNED_REPOS["$contains_check"]="${BASH_REMATCH[2]}"
  done
fi

# 2. Validar SSH_ORIGINAL_COMMAND (sem metacaracteres de shell)
ORIG_CMD="${SSH_ORIGINAL_COMMAND:-}"
if [[ -z "$ORIG_CMD" ]]; then
  die "Comando ausente. Permitidos: status | rollback | deploy IMAGE_VAR=ghcr.io/owner/repo@sha256:<digest>"
fi

if [[ "$ORIG_CMD" =~ [[:cntrl:]\;\|\&\`\$\(\)\<\>\\\'\"\*?] ]]; then
  die "Caracteres proibidos detectados no comando SSH."
fi

# Quebra segura por espaço simples
read -r -a CMD_PARTS <<< "$ORIG_CMD"
ACTION="${CMD_PARTS[0]:-}"

STATE_DIR="${STATE_ROOT}/${PROJECT}"
mkdir -p "$STATE_DIR"
RELEASE_FILE="${STATE_DIR}/release.env"
RELEASE_PREV_FILE="${STATE_DIR}/release.prev.env"

# Monta argumentos fixos do docker compose
COMPOSE_ARGS=(-p "$COMPOSE_PROJECT")
read -r -a CFILES <<< "$COMPOSE_FILES"
for cf in "${CFILES[@]}"; do
  full_cf="${COMPOSE_DIR}/${cf}"
  [[ -f "$full_cf" ]] || die "Arquivo compose ausente: ${full_cf}"
  COMPOSE_ARGS+=(-f "$full_cf")
done

if [[ -n "$ENV_FILES" ]]; then
  read -r -a EFILES <<< "$ENV_FILES"
  for ef in "${EFILES[@]}"; do
    full_ef="${COMPOSE_DIR}/${ef}"
    [[ -f "$full_ef" ]] || die "Arquivo env obrigatório ausente: ${full_ef}"
    COMPOSE_ARGS+=(--env-file "$full_ef")
  done
fi

read -r -a SERVICE_LIST <<< "$SERVICES"

check_required_networks() {
  local net
  for net in $REQUIRED_NETWORKS; do
    docker_run network inspect "$net" >/dev/null 2>&1 || die "Rede obrigatória ausente na OCI: ${net}"
  done
}

wait_containers_healthy() {
  local timeout="$HEALTH_TIMEOUT_SECONDS"
  local deadline=$(( $(date +%s) + timeout ))
  local containers="$HEALTH_CONTAINERS"
  [[ -z "$containers" ]] && return 0

  while true; do
    local all_ok=1
    local c state health
    for c in $containers; do
      state="$(docker_run inspect --format '{{.State.Status}}' "$c" 2>/dev/null || echo 'missing')"
      health="$(docker_run inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$c" 2>/dev/null || echo 'missing')"
      if [[ "$state" != "running" ]]; then
        all_ok=0
        break
      fi
      if [[ "$health" != "none" && "$health" != "healthy" ]]; then
        all_ok=0
        break
      fi
    done

    if [[ "$all_ok" -eq 1 ]]; then
      log "Todos os containers saudáveis: ${containers}"
      return 0
    fi

    if [[ "$(date +%s)" -ge "$deadline" ]]; then
      log "Timeout (${timeout}s) aguardando saúde dos containers."
      for c in $containers; do
        log "Status de ${c}: $(docker_run inspect --format '{{.State.Status}} / {{if .State.Health}}{{.State.Health.Status}}{{else}}no-healthcheck{{end}}' "$c" 2>/dev/null || echo 'missing')"
      done
      return 1
    fi
    sleep 3
  done
}

apply_release_file() {
  local rel_file="$1"
  [[ -f "$rel_file" ]] || die "Arquivo de release ausente: ${rel_file}"
  cd "$COMPOSE_DIR"
  docker_run compose "${COMPOSE_ARGS[@]}" --env-file "$rel_file" \
    up -d --no-build --no-deps "${SERVICE_LIST[@]}"
}

prune_old_images() {
  local retain="$RETAIN_IMAGES"
  [[ "$retain" -le 0 ]] && return 0

  local in_use
  in_use="$(docker_run ps -a --format '{{.ImageID}}' 2>/dev/null || true)"

  local repo
  for repo in $ALLOWED_IMAGE_REPOS; do
    # Lista IDs únicos daquele repositório ordenados do mais recente para o mais antigo
    mapfile -t img_ids < <(docker_run images --no-trunc --format '{{.ID}}' "$repo" 2>/dev/null | awk '!seen[$0]++')
    local count="${#img_ids[@]}"
    if [[ "$count" -le "$retain" ]]; then
      continue
    fi
    local idx
    for (( idx=retain; idx<count; idx++ )); do
      local id="${img_ids[$idx]}"
      if printf '%s\n' "$in_use" | grep -Fqx "$id"; then
        continue
      fi
      log "Removendo imagem excedente (${repo}): ${id}"
      docker_run rmi "$id" >/dev/null 2>&1 || true
    done
  done
}

do_rollback() {
  [[ -f "$RELEASE_PREV_FILE" ]] || die "Nenhum release anterior disponível para rollback em ${RELEASE_PREV_FILE}."
  log "Iniciando rollback de ${PROJECT} usando ${RELEASE_PREV_FILE}..."
  check_required_networks
  cp "$RELEASE_PREV_FILE" "${RELEASE_FILE}.tmp"
  chmod 600 "${RELEASE_FILE}.tmp"
  mv "${RELEASE_FILE}.tmp" "$RELEASE_FILE"
  apply_release_file "$RELEASE_FILE"
  wait_containers_healthy || die "Rollback aplicado, mas containers não ficaram saudáveis!"
  log "Rollback concluído com sucesso para ${PROJECT}."
}

case "$ACTION" in
  status)
    [[ "${#CMD_PARTS[@]}" -eq 1 ]] || die "Subcomando status não aceita argumentos extras."
    cd "$COMPOSE_DIR"
    if [[ -f "$RELEASE_FILE" ]]; then
      docker_run compose "${COMPOSE_ARGS[@]}" --env-file "$RELEASE_FILE" ps
    else
      docker_run compose "${COMPOSE_ARGS[@]}" ps
    fi
    ;;

  rollback)
    [[ "${#CMD_PARTS[@]}" -eq 1 ]] || die "Subcomando rollback não aceita argumentos extras."
    do_rollback
    ;;

  deploy)
    [[ "${#CMD_PARTS[@]}" -ge 2 ]] || die "Subcomando deploy requer ao menos um par IMAGE_VAR=ghcr.io/...@sha256:..."

    declare -A NEW_REFS=()
    for (( i=1; i<${#CMD_PARTS[@]}; i++ )); do
      arg="${CMD_PARTS[$i]}"
      if [[ ! "$arg" =~ ^(IMAGE_[A-Z0-9_]{1,40})=(ghcr\.io/[a-z0-9._-]+/[a-z0-9._/-]+)@(sha256:[a-f0-9]{64})$ ]]; then
        die "Referência de imagem fora do formato obrigatório por digest: ${arg}"
      fi
      var_name="${BASH_REMATCH[1]}"
      img_repo="${BASH_REMATCH[2]}"
      img_digest="${BASH_REMATCH[3]}"

      contains_word "$var_name" "$ALLOWED_IMAGE_VARS" || die "Variável de imagem não autorizada para ${PROJECT}: ${var_name}"
      if [[ -n "${PINNED_REPOS[$var_name]:-}" ]]; then
        [[ "$img_repo" == "${PINNED_REPOS[$var_name]}" ]] \
          || die "Repositório diverge do fixado em IMAGE_REPO_MAP para ${var_name}: ${img_repo}"
      else
        contains_word "$img_repo" "$ALLOWED_IMAGE_REPOS" || die "Repositório de imagem não autorizado para ${PROJECT}: ${img_repo}"
      fi

      NEW_REFS["$var_name"]="${img_repo}@${img_digest}"
    done

    # Garante que todas as variáveis obrigatórias do projeto foram informadas
    for req_var in $ALLOWED_IMAGE_VARS; do
      [[ -n "${NEW_REFS[$req_var]:-}" ]] || die "Variável obrigatória ausente no deploy de ${PROJECT}: ${req_var}"
    done

    check_required_networks

    # Credencial GHCR: se a primeira linha do stdin trouxer um token (workflow v2+),
    # o pull usa um DOCKER_CONFIG temporário e nada persiste em ~/.docker.
    # Se stdin estiver vazio (terminal interativo ou workflow antigo), mantém a credencial ambiente.
    GHCR_TOKEN=""
    if [[ ! -t 0 ]]; then
      IFS= read -r -t 5 GHCR_TOKEN || GHCR_TOKEN=""
    fi
    DCFG=""
    PULL_PREFIX=()
    if [[ -n "$GHCR_TOKEN" ]]; then
      printf '%s' "$GHCR_TOKEN" | grep -Eq '^[A-Za-z0-9_.=-]{20,2048}$' \
        || die "Token do GHCR inválido recebido no stdin."
      DCFG="$(mktemp -d)"
      printf '%s' "$GHCR_TOKEN" | docker_run --config "$DCFG" login ghcr.io -u github-actions --password-stdin >/dev/null \
        || { rm -rf "$DCFG"; die "Login efêmero no GHCR falhou."; }
      GHCR_TOKEN=""
      [[ -s "$DCFG/config.json" ]] || { rm -rf "$DCFG"; die "Config temporária do GHCR não foi gerada."; }
      PULL_PREFIX=(--config "$DCFG")
      log "Usando credencial GHCR efêmera recebida via stdin (nada persiste em disco)."
    fi

    # 1. Pull de todas as imagens por digest ANTES de alterar qualquer container
    for req_var in $ALLOWED_IMAGE_VARS; do
      ref="${NEW_REFS[$req_var]}"
      log "Baixando imagem fixada por digest (${req_var}): ${ref}"
      if ! docker_run "${PULL_PREFIX[@]}" pull "$ref"; then
        [[ -n "$DCFG" ]] && rm -rf "$DCFG"
        die "Falha ao baixar imagem: ${ref}"
      fi
    done
    [[ -n "$DCFG" ]] && rm -rf "$DCFG"

    # 2. Preservar release anterior para rollback
    if [[ -f "$RELEASE_FILE" ]]; then
      cp "$RELEASE_FILE" "$RELEASE_PREV_FILE"
      chmod 600 "$RELEASE_PREV_FILE"
    fi

    # 3. Gravar novo release atomicamente
    tmp_release="${RELEASE_FILE}.tmp"
    : > "$tmp_release"
    chmod 600 "$tmp_release"
    for req_var in $ALLOWED_IMAGE_VARS; do
      printf '%s=%s\n' "$req_var" "${NEW_REFS[$req_var]}" >> "$tmp_release"
    done
    mv "$tmp_release" "$RELEASE_FILE"

    # 4. Aplicar sem build e sem recriar dependências (bancos/redis)
    log "Aplicando compose de ${PROJECT} (${SERVICES})..."
    run_migrations() {
      [[ -z "$MIGRATE_CMD" ]] && return 0
      log "Executando migração do deploy (${MIGRATE_CMD})..."
      # shellcheck disable=SC2086
      (cd "$COMPOSE_DIR" && docker_run compose "${COMPOSE_ARGS[@]}" --env-file "$RELEASE_FILE" $MIGRATE_CMD)
    }
    if ! apply_release_file "$RELEASE_FILE" || ! run_migrations || ! wait_containers_healthy; then
      log "FALHA no deploy de ${PROJECT}."
      if [[ -f "$RELEASE_PREV_FILE" ]]; then
        log "Acionando rollback automático para o release anterior..."
        do_rollback
      fi
      die "Deploy de ${PROJECT} falhou e foi revertido."
    fi

    # 5. Retenção seletiva das 3 últimas imagens do projeto
    prune_old_images
    log "Deploy de ${PROJECT} concluído com sucesso."
    ;;

  *)
    die "Ação não permitida: ${ACTION}. Permitidas: status | rollback | deploy"
    ;;
esac
