# Proposal

## Why

Colocar a plataforma em produção hoje exige ler vários documentos e executar seis scripts manuais em ordem (`harden-system.sh`, `harden-ssh.sh`, `firewall.sh`, `install-docker.sh`, `init-swarm.sh`, `install.sh`, criação manual de Docker Secrets e `bootstrap-platform.sh`). Isso aumenta o erro humano, que é justamente uma das ameaças mais prováveis em `docs/ameacas.md`, e dificulta que outra pessoa além do autor instale a plataforma. Um fluxo guiado e idempotente reduz essa fricção sem afrouxar o modelo de segurança.

## What Changes

- Novo subcomando `sudo ops-deploy init` que conduz a instalação da plataforma em um host Ubuntu 24.04 já clonado: valida pré-requisitos, coleta domínio/e-mail/admin, verifica DNS e conectividade, gera credenciais e Docker Secrets, grava `.env` apenas com configuração não sensível e orquestra os scripts existentes na ordem correta.
- Instalação idempotente e retomável: cada etapa concluída é registrada em `/var/lib/ops-deploy/init.state` (sem segredos), com lock contra execuções concorrentes; reexecuções pulam etapas já feitas e nunca recriam segredos existentes.
- Validação de rede antes de mutar o host: compara IP público real com registros A/AAAA, detecta proxy Cloudflare/CGNAT e testa a porta 80 a partir de sonda externa quando disponível, avisando sobre riscos ao ACME HTTP-01.
- Segredos gerados e criados diretamente como Docker Secrets (`grafana_admin_password` e `traefik_dashboard_users` com hash `htpasswd`), exibidos uma única vez no terminal; `.env` deixa de ser o cofre de credenciais.
- Etapa opcional de instalação do runner self-hosted reutilizando `scripts/server/install-runner.sh`, com token lido sem eco; se recusada ou ausente, o init apenas mostra o comando para fazer depois.
- Cartão final de entrega com URLs, usuários, próxima etapa (`ops-deploy bootstrap`) e lembrete das verificações pós-instalação.
- Atualização de `.env.example`, README e runbook de homologação para o caminho guiado, mantendo o caminho manual documentado como alternativa.

Fora de escopo: instalador remoto `curl | sudo bash` com release assinada (fica para depois do aceite em VPS real), subcomando `add-app`, redução de privilégio do runner (risco aceito mantido) e alteração do desenho de roteamento/blue-green.

## Capabilities

### New Capabilities

- `operations/guided-install`: instalação guiada, idempotente e retomável da plataforma em um host Ubuntu 24.04, com validação de rede, geração de segredos em Docker Secrets, execução orquestrada dos scripts existentes e entrega final.

### Modified Capabilities

Nenhuma. O projeto ainda não possui specs principais em `openspec/specs/`.

## Impact

- **CLI**: novo subcomando `init` em `scripts/ops-deploy` (com flags não interativas para automação/testes), reutilizando `STATE_DIR`, lock e convenções de log existentes.
- **Scripts**: ajustes menores em `scripts/bootstrap-platform.sh` e `.env.example` para o fluxo em que os segredos já foram criados pelo `init`; `scripts/install.sh` continua sendo a instalação do pacote em `/opt/deploy-platform`.
- **Host**: executa os scripts já existentes (`harden-system.sh`, `harden-ssh.sh`, `firewall.sh`, `install-docker.sh`, `init-swarm.sh`, `install-runner.sh`) e grava estado em `/var/lib/ops-deploy`; exige root e Ubuntu 24.04.
- **Documentação**: `README.md`, `docs/ops-deploy.md`, `runbooks/homologacao.md` e `docs/aceite.md` passam a referenciar o caminho guiado.
- **Testes**: novos cenários em `tests/ops-deploy.bats` com shims de comandos externos (`docker`, `dig`, `curl`, `systemctl`, scripts stub) para validar idempotência, retomada, abortos e geração de segredos sem tocar no host.
- **Segurança**: não altera o modelo de ameaças; remove credenciais de `.env` e reduz erro de digitação/ordem errada na instalação.
