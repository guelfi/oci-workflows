#!/usr/bin/env bash
# Testes unitários locais para scripts/oci-deploy-wrapper.sh (sem tocar na OCI nem no Docker real).

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WRAPPER="${ROOT_DIR}/scripts/oci-deploy-wrapper.sh"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

mkdir -p "${TMP_DIR}/conf" "${TMP_DIR}/state" "${TMP_DIR}/app" "${TMP_DIR}/bin"

# Compose mínimo fictício
cat > "${TMP_DIR}/app/docker-compose.yml" << 'EOF'
services:
  demo-web:
    image: ${IMAGE_WEBSITE:?digest obrigatorio}
EOF

# Config do projeto de teste
cat > "${TMP_DIR}/conf/demo.conf" << EOF
COMPOSE_DIR=${TMP_DIR}/app
COMPOSE_PROJECT=demo
COMPOSE_FILES=docker-compose.yml
ENV_FILES=
SERVICES=demo-web
ALLOWED_IMAGE_VARS=IMAGE_WEBSITE
ALLOWED_IMAGE_REPOS=ghcr.io/guelfi/demo-web
REQUIRED_NETWORKS=www_projetos-net
HEALTH_CONTAINERS=demo-web
HEALTH_TIMEOUT_SECONDS=5
RETAIN_IMAGES=3
EOF

# Mock do comando docker
DOCKER_LOG="${TMP_DIR}/docker.log"
DOCKER_FAIL_HEALTH="${TMP_DIR}/fail-health"

cat > "${TMP_DIR}/bin/mock-docker" << EOF
#!/usr/bin/env bash
echo "\$*" >> "${DOCKER_LOG}"
case "\$1" in
  network)
    exit 0
    ;;
  pull)
    exit 0
    ;;
  compose)
    exit 0
    ;;
  inspect)
    if [[ -f "${DOCKER_FAIL_HEALTH}" ]]; then
      if [[ "\$*" == *".State.Status"* ]]; then
        echo "running"
      else
        echo "unhealthy"
      fi
      exit 0
    fi
    if [[ "\$*" == *".State.Status"* ]]; then
      echo "running"
    else
      echo "healthy"
    fi
    exit 0
    ;;
  ps)
    echo "sha256:active1"
    exit 0
    ;;
  images)
    printf 'sha256:active1\nsha256:img2\nsha256:img3\nsha256:img4\n'
    exit 0
    ;;
  rmi)
    exit 0
    ;;
  *)
    exit 0
    ;;
esac
EOF
chmod +x "${TMP_DIR}/bin/mock-docker"

run_wrapper() {
  local cmd="$1"
  OCI_WRAPPER_CONFIG_DIR="${TMP_DIR}/conf" \
  OCI_WRAPPER_STATE_ROOT="${TMP_DIR}/state" \
  OCI_WRAPPER_DOCKER_BIN="${TMP_DIR}/bin/mock-docker" \
  OCI_WRAPPER_TEST_MODE="1" \
  SSH_ORIGINAL_COMMAND="$cmd" \
  bash "$WRAPPER" "demo"
}

pass() { printf 'PASS: %s\n' "$1"; }
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }

DIGEST1="sha256:1111111111111111111111111111111111111111111111111111111111111111"
DIGEST2="sha256:2222222222222222222222222222222222222222222222222222222222222222"

# Teste 1: Deploy válido por digest
run_wrapper "deploy IMAGE_WEBSITE=ghcr.io/guelfi/demo-web@${DIGEST1}" >/dev/null
grep -Fq "IMAGE_WEBSITE=ghcr.io/guelfi/demo-web@${DIGEST1}" "${TMP_DIR}/state/demo/release.env" || fail "release.env não gravado"
grep -Fq "rmi sha256:img4" "${DOCKER_LOG}" || fail "retenção não removeu a 4ª imagem excedente"
! grep -Fq "rmi sha256:active1" "${DOCKER_LOG}" || fail "tentou remover imagem em uso"
pass "deploy válido grava digest e aplica retenção seletiva (mantém 3)"

# Teste 2: Rejeitar shell injection / metacaracteres
if run_wrapper "deploy IMAGE_WEBSITE=ghcr.io/guelfi/demo-web@${DIGEST1}; id" >/dev/null 2>&1; then
  fail "aceitou metacaractere ;"
fi
pass "rejeita tentativa de command injection"

# Teste 3: Rejeitar imagem sem digest (tag mutável)
if run_wrapper "deploy IMAGE_WEBSITE=ghcr.io/guelfi/demo-web:latest" >/dev/null 2>&1; then
  fail "aceitou tag mutável sem digest"
fi
pass "rejeita tag mutável sem @sha256"

# Teste 4: Rejeitar repositório fora da whitelist
if run_wrapper "deploy IMAGE_WEBSITE=ghcr.io/atacante/malicious@${DIGEST1}" >/dev/null 2>&1; then
  fail "aceitou repositório fora da whitelist"
fi
pass "rejeita repositório fora da whitelist do projeto"

# Teste 5: Rejeitar comando arbitrário fora da lista (status|deploy|rollback)
if run_wrapper "bash" >/dev/null 2>&1; then
  fail "aceitou subcomando não permitido"
fi
pass "rejeita comando fora de status|deploy|rollback"

# Teste 6: Rollback automático quando container fica unhealthy
touch "${DOCKER_FAIL_HEALTH}"
# Simula falha no novo deploy e saúde OK ao reverter (remove flag no 2º up)
cat > "${TMP_DIR}/bin/mock-docker" << EOF
#!/usr/bin/env bash
echo "\$*" >> "${DOCKER_LOG}"
case "\$1" in
  compose)
    if [[ "\$*" == *"up -d"* ]]; then
      if [[ -f "${TMP_DIR}/first-up-done" ]]; then
        rm -f "${DOCKER_FAIL_HEALTH}"
      else
        touch "${TMP_DIR}/first-up-done"
      fi
    fi
    exit 0
    ;;
  inspect)
    if [[ -f "${DOCKER_FAIL_HEALTH}" ]]; then
      if [[ "\$*" == *".State.Status"* ]]; then echo "running"; else echo "unhealthy"; fi
    else
      if [[ "\$*" == *".State.Status"* ]]; then echo "running"; else echo "healthy"; fi
    fi
    exit 0
    ;;
  *) exit 0 ;;
esac
EOF
chmod +x "${TMP_DIR}/bin/mock-docker"

if run_wrapper "deploy IMAGE_WEBSITE=ghcr.io/guelfi/demo-web@${DIGEST2}" >/dev/null 2>&1; then
  fail "deploy unhealthy deveria retornar erro após rollback"
fi
grep -Fq "IMAGE_WEBSITE=ghcr.io/guelfi/demo-web@${DIGEST1}" "${TMP_DIR}/state/demo/release.env" || fail "rollback automático não restaurou DIGEST1"
pass "rollback automático restaura DIGEST1 quando container fica unhealthy"

# Teste 7: Status somente leitura
run_wrapper "status" >/dev/null
pass "status somente leitura funciona"

echo "TODOS OS 7 TESTES DO WRAPPER PASSARAM."
