# Deploy Platform

Plataforma de deploy **blue-green**, health-gated, com rollback, observabilidade
e supply chain verificável para **um servidor Ubuntu**, sem Kubernetes e sem
serviço pago obrigatório.

O foco é operação real: uma imagem imutável só recebe tráfego depois de passar
no healthcheck; a rota do Traefik troca atomicamente; se a validação pública
falhar, a versão saudável continua no ar. O ledger registra quem implantou o
quê, com qual commit e configuração.

> **Status:** o fluxo de deploy está implementado e testado localmente (Docker
> Desktop com Swarm, incluindo um teste com aplicação real). A instalação
> guiada (`ops-deploy init`) está implementada e coberta por testes com dublês.
> A execução no host Ubuntu 24.04 real (incluindo o `init`, SSH, DNS/ACME, GHCR,
> runner e aceite) ainda é pendente. Veja [`docs/producao.md`](docs/producao.md),
> [`docs/aceite.md`](docs/aceite.md) e [`runbooks/homologacao.md`](runbooks/homologacao.md).

## O que entrega

- **Blue-green com health gate**: dois slots, validação profunda, troca de rota
  e restauração automática da rota quando a validação pública falha.
- **CLI operacional**: `deploy`, `bootstrap`, `rollback`, `recover`, `verify`,
  `status`, `doctor` e `reconcile`, com lock e ledger JSONL.
- **Instalação guiada (`init`)**: um único comando no clone do repositório
  executa em sequência o hardening, firewall, Docker, Swarm, instalação do
  pacote, `.env`, Docker Secrets, bootstrap da stack `platform` e o runner
  opcional. É idempotente e retomável, valida rede/DNS/porta 80 antes de mutar
  o host e gera as credenciais direto como Docker Secrets.
- **Edge seguro**: Traefik com ACME, TLS 1.2+, HSTS, headers, rate limit e
  dashboard com basic auth.
- **Observabilidade**: Loki + Alloy + Grafana para logs estruturados e Uptime
  Kuma para disponibilidade, independentes do ciclo de deploy.
- **Hardening**: slots read-only com `cap-drop ALL` e limites de recursos;
  plataforma read-only onde suportado, com limites e cap-drop no edge/socket
  proxy; host com SSH por chave, UFW, auditd, fail2ban e atualizações.
- **Supply chain**: imagens por digest, actions por SHA, Gitleaks/Trivy/CodeQL,
  SBOM/proveniência e assinatura Cosign no fluxo de publicação.
- **Documentação operacional**: runbooks de deploy, rollback, alertas, incidentes,
  recuperação, reconstrução, homologação e runner, além dos critérios de aceite.

## Arquitetura

```mermaid
flowchart LR
  Dev -->|push/tag| GH[GitHub]
  GH --> Runner[Self-hosted runner]
  Runner -->|build + SBOM + assinatura| GHCR[(GHCR)]
  Runner -->|ops-deploy| Swarm[Swarm 1 nó]
  User -->|HTTPS| Traefik
  Traefik --> Blue[slot blue]
  Traefik --> Green[slot green]
  Traefik --> Grafana
  Traefik --> Uptime[Uptime Kuma]
  Alloy -->|API read-only| Proxy[docker-socket-proxy]
  Proxy --> Docker[Docker daemon]
  Alloy --> Loki
  Grafana --> Loki
```

Detalhes, fronteiras de confiança e decisões: [`docs/arquitetura.md`](docs/arquitetura.md)
e [`docs/adr/`](docs/adr/).

## Quickstart local

Requisitos: Docker Desktop com Linux containers, Git Bash/WSL, `bash`, `curl`,
`openssl`, acesso à internet (resolução de `nip.io`) e portas 80, 443 e 5000
livres.

```bash
bash local-demo/scripts/up.sh
bash local-demo/scripts/demo.sh
```

No Windows, execute os comandos no Git Bash ou WSL.

O `up.sh` gera credenciais aleatórias em `local-demo/state/credentials.env`
(ignorado pelo Git), sobe a stack e faz o bootstrap do `demo-app`. O `demo.sh`
mostra deploy saudável, deploy recusado por dependência quebrada e rollback.
Para desligar sem apagar dados:

```bash
bash local-demo/scripts/down.sh
```

Detalhes e URLs: [`local-demo/README.md`](local-demo/README.md).

## Verificação

```bash
make check          # shellcheck, yamllint, actionlint, hadolint, Bats e Python
make security       # Trivy filesystem via Docker
make build          # imagem local do demo-app
```

O CI repete esses controles, faz smoke test da imagem e roda Gitleaks, Trivy,
CodeQL e Scorecard.

## Implantação no servidor

### Caminho guiado (recomendado)

Em um clone do repositório em um host Ubuntu 24.04 limpo, com os registros DNS
de `traefik`, `monitor`, `grafana` e da aplicação já apontando para o host:

```bash
sudo ./scripts/ops-deploy init
```

O `init` é idempotente e retomável: confere root, Ubuntu 24.04, memória/disco,
comandos obrigatórios e portas 80/443 livres; coleta domínio, e-mail ACME,
usuários administrativos, porta SSH e endereço do Swarm (com override);
valida IP público, DNS de `traefik`/`monitor`/`grafana`, CGNAT e proxy
Cloudflare; e testa a sonda externa da porta 80 (`OPS_DEPLOY_INIT_PORT80_PROBE_URL`).
Avisos de rede exigem confirmação explícita, ou `--yes` em automação. Depois
executa, na ordem, as etapas `harden-system`, `harden-ssh`, `firewall`,
`install-docker`, `init-swarm`, `install-package`, `write-env`,
`create-secrets`, `bootstrap-platform` e `install-runner` (opcional).

Os segredos `traefik_dashboard_users` e `grafana_admin_password` são gerados
com `openssl rand` e criados diretamente como Docker Secrets via stdin, sem
argumento de linha de comando; segredos existentes são preservados e as
credenciais novas aparecem uma única vez no terminal. O `.env` (modo 600)
recebe apenas `DOMAIN`, `ACME_EMAIL`, `DEPLOY_ROOT`, `GRAFANA_ADMIN_USER` e
`TRAEFIK_ADMIN_USER` (chaves extras preservadas, senhas legadas removidas). O
estado retomável fica em `$OPS_DEPLOY_STATE_DIR/init.state` (padrão
`/var/lib/ops-deploy/init.state`), com lock em `init.lock`; em caso de falha,
corrija o problema e rode o mesmo comando novamente para retomar da primeira
etapa pendente. O `harden-ssh` pede confirmação própria por risco de lockout,
e o reboot recomendado após o hardening não é feito automaticamente.

Flags: `--domain`, `--acme-email`, `--grafana-admin-user`,
`--traefik-admin-user`, `--swarm-addr`, `--ssh-port`, `--runner-url`,
`--non-interactive`, `--yes` e `--help`; veja
`./scripts/ops-deploy init --help`. Em `--non-interactive`, os valores
obrigatórios devem vir de flags ou variáveis `OPS_DEPLOY_INIT_*`. Para a sonda
externa use `OPS_DEPLOY_INIT_PORT80_PROBE_URL`. O token do runner é lido sem
eco; sem `--runner-url`/token, a etapa é pulada e o comando para instalar
depois aparece no resumo final.

### Caminho manual (alternativa e diagnóstico)

1. Inventário e acessos: [`docs/inventario.md`](docs/inventario.md),
   [`docs/acessos.md`](docs/acessos.md).
2. Base do host: `scripts/server/harden-system.sh`, `harden-ssh.sh`,
   `firewall.sh`, `install-docker.sh`, `init-swarm.sh`; runbook em
   [`runbooks/reconstrucao-servidor.md`](runbooks/reconstrucao-servidor.md).
3. Pacote e `.env`: `scripts/install.sh`; copie `.env.example` para
   `/opt/deploy-platform/.env`, ajuste os valores e proteja com `chmod 600`.
   No caminho manual, os usuários/senhas administrativos do `.env` alimentam a
   criação dos Docker Secrets na etapa seguinte.
4. Plataforma e segredos: `sudo /opt/deploy-platform/scripts/bootstrap-platform.sh`.
5. Runner: `scripts/server/install-runner.sh`; runbook em
   [`runbooks/runner.md`](runbooks/runner.md).
6. Piloto: `sudo -u deployer ops-deploy bootstrap demo-app 1.0.0 --digest sha256:<hash>`; depois deploy pelo pipeline.
7. Observabilidade, segurança, drills e aceite: `docs/observabilidade.md`,
   `docs/seguranca.md`, `docs/aceite.md`.
8. Homologação em Ubuntu 24.04 e execução do aceite:
   [`runbooks/homologacao.md`](runbooks/homologacao.md).

## Estrutura

```text
scripts/ops-deploy             CLI de deploy/bootstrap/rollback/recover/verify/status/doctor/reconcile/init
scripts/install.sh             instala o pacote em /opt/deploy-platform
scripts/bootstrap-platform.sh  sobe proxy, monitoramento e logs
scripts/ci/log-exec.sh         registra execuções do pipeline em JSONL
scripts/server/                hardening, firewall, Docker, Swarm, runner, backup/restore e disk-check
deploy/apps/<app>/             app.conf por aplicação
deploy/traefik/                configuração estática e template de rotas
deploy/logging/                Loki, Alloy e datasource do Grafana
deploy/docker-compose.yml      stack Swarm da plataforma
dynamic/                       rotas geradas (não versionadas)
apps/demo-app/                 aplicação piloto de referência
tests/                         testes Bats do CLI com dublês
runbooks/                      procedimentos operacionais
docs/                          arquitetura, ameaças, segurança, produção e aceite
local-demo/                    demonstração local do fluxo completo
openspec/                      propostas e especificações de mudanças
```

## Segurança

- Nenhum valor real de senha/token no repositório; o demo gera credenciais
  aleatórias em `local-demo/state/` (ignorado pelo Git) e o CI bloqueia
  segredos com Gitleaks.
- O `init` grava apenas metadados não sensíveis no estado, mantém `.env` sem
  senhas e cria os Docker Secrets via stdin, exibindo as credenciais geradas
  uma única vez; o token do runner é lido sem eco e passado apenas por ambiente.
- Alloy não monta o socket bruto do Docker; usa um proxy somente leitura em rede
  interna.
- Imagens de plataforma são fixadas por digest; ações do GitHub por SHA.
- O runner tem acesso equivalente a root via grupo `docker`. É um risco
  compensado por revisão, environment protegido e token efêmero, não eliminado.
- Relate vulnerabilidades em privado conforme [`SECURITY.md`](SECURITY.md).

## Limitações

- Um host: não há HA real de hardware/rede.
- Sem orquestração de migração de banco; rollback de aplicação pressupõe
  compatibilidade de dados.
- O demo local usa TLS self-signed e registry local; não é produção.
- O pipeline gera assinatura Cosign, mas o deploy não executa `cosign verify`;
  a garantia atual vem do digest e da revisão do workflow.
- O Traefik não gera `X-Request-ID`; sem cabeçalho de entrada, a correlação usa
  serviço + janela de tempo.
- A validação em host Ubuntu 24.04 real ainda está pendente, incluindo o
  `init` guiado, DNS/ACME, credenciais, runner e aceite.

## Documentação

Índice completo em [`docs/index.md`](docs/index.md). Comece por:

- [`docs/producao.md`](docs/producao.md) — o que falta para go-live.
- [`docs/arquitetura.md`](docs/arquitetura.md) — desenho e fluxos.
- [`docs/ameacas.md`](docs/ameacas.md) — modelo de ameaças e riscos aceitos.
- [`docs/seguranca.md`](docs/seguranca.md) — controles e operação segura.
- [`docs/observabilidade.md`](docs/observabilidade.md) — logs, dashboards, monitores e alertas.
- [`docs/ops-deploy.md`](docs/ops-deploy.md) — CLI (incluindo `init`) e `app.conf`.
- [`runbooks/`](runbooks/) — procedimentos do dia a dia.
- [`runbooks/homologacao.md`](runbooks/homologacao.md) — validação em Ubuntu 24.04, caminho guiado e manual.

## Licença

MIT. Veja [`LICENSE`](LICENSE).
