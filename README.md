# oci-workflows

Workflows reutilizáveis de GitHub Actions, wrapper SSH restrito e presets de segurança para build `linux/arm64` no CI, distribuição por digest via GHCR e deploy seguro em hosts ARM64 (Oracle Cloud Infrastructure — OCI).

> **Segurança e escopo:** este repositório é público e contém **apenas** componentes genéricos de CI/CD e segurança. Nenhum segredo, chave, token, IP, domínio privado ou inventário de infraestrutura reside aqui.

## Componentes

| Arquivo | Finalidade |
|---|---|
| [`.github/workflows/deploy-compose.yml`](.github/workflows/deploy-compose.yml) | Workflow reutilizável (`workflow_call`): build `linux/arm64` via Buildx + QEMU, scan Trivy bloqueando `HIGH`/`CRITICAL` **antes** do push no GHCR, publicação por digest `@sha256:...`, deploy SSH sem TOFU (`SSH_HOST_KEY`) chamando o wrapper restrito, smoke check HTTP e rollback automático. |
| [`.github/workflows/scheduled-cve-scan.yml`](.github/workflows/scheduled-cve-scan.yml) | Workflow reutilizável para rebuild semanal sem cache (`--no-cache`) + Trivy sem deploy, abrindo/atualizando Issue de alerta em caso de vulnerabilidades bloqueantes. |
| [`.github/workflows/ci.yml`](.github/workflows/ci.yml) | CI do próprio repositório: validação de sintaxe Bash, testes unitários do wrapper, validação YAML e verificação de que todas as Actions estão fixadas por SHA completo (40 hex). |
| [`scripts/oci-deploy-wrapper.sh`](scripts/oci-deploy-wrapper.sh) | Wrapper SSH para uso em `authorized_keys` com `restrict,command="/usr/local/sbin/oci-deploy-wrapper <projeto>"`. Elimina acesso shell amplo no host de deploy, valida digests `@sha256:...`, aplica whitelist de repositórios/variáveis, faz rollback automático e retém as últimas N imagens do projeto. |
| [`tests/test_wrapper.sh`](tests/test_wrapper.sh) | Suíte local de 7 testes unitários para o wrapper (deploy válido + retenção, bloqueio de command injection, tag mutável, repositório fora da whitelist, comando arbitrário, rollback automático e status). |
| [`renovate-preset.json`](renovate-preset.json) | Preset compartilhado do Renovate com `pinDigests: true` para Dockerfiles, Docker Compose e GitHub Actions. |
| [`templates/`](templates/) | Modelos prontos de workflow chamador (`caller-deploy-oci.yml`, `caller-cve-scan.yml`), `docker-compose.oci.yml` sem `build:`, `project.conf.example` e `trivyignore.yaml.example`. |

## Controles de segurança embutidos

- **Sem build no servidor de produção:** toda compilação ocorre nos runners do GitHub Actions (`linux/arm64`).
- **Imagens imutáveis por digest:** o wrapper rejeita tags mutáveis (`:latest`, `:main`) e aceita exclusivamente `ghcr.io/<owner>/<repo>@sha256:<64hex>`.
- **Gate Trivy pré-push:** imagens com vulnerabilidades `HIGH` ou `CRITICAL` (ou segredos embutidos) nunca chegam ao GHCR.
- **Princípio do menor privilégio:** `permissions` mínimas em cada job, Actions 100% fixadas por SHA completo, zero `pull_request_target` com secrets, sem TOFU (`SSH_HOST_KEY` verificado).
- **Zero shell interativo no deploy:** chave `ed25519` exclusiva por projeto, prefixada com `restrict,command=` no `authorized_keys`.
- **Operações destrutivas proibidas:** o wrapper nunca executa `docker volume prune`, `docker system prune -a --volumes` ou reinicia o proxy reverso.

## Validação local

```bash
bash -n scripts/oci-deploy-wrapper.sh tests/test_wrapper.sh
./tests/test_wrapper.sh
```
