# Tasks

## 1. Subcomando e preflight

- [x] 1.1 Adicionar `init` ao `usage()`, à validação de argumentos e ao dispatch de `scripts/ops-deploy`, com as flags `--domain`, `--acme-email`, `--grafana-admin-user`, `--traefik-admin-user`, `--swarm-addr`, `--ssh-port`, `--runner-url`, `--non-interactive` e `--yes`; verificar com `make lint` (ShellCheck + `bash -n`) e `./scripts/ops-deploy help` exibindo o novo subcomando.
- [x] 1.2 Implementar o `preflight` (root, Ubuntu 24.04 via `/etc/os-release`, memória/disco mínimos, comandos obrigatórios e portas 80/443 livres) antes de qualquer mutação; verificar com testes em `tests/ops-deploy.bats` que host não-root, SO incompatível e porta ocupada encerram com erro sem chamar nenhum script de instalação.
- [x] 1.3 Implementar a coleta de dados no modo interativo (prompts com `read -r`/`read -rs`) e no modo não interativo (flags/variáveis de ambiente), com validação de domínio, e-mail, usuários e porta SSH, resumo das ações e confirmação explícita antes de mutar; verificar com testes de entrada válida, entrada inválida, confirmação negada e execução não interativa completa.

## 2. Estado, lock e orquestração

- [x] 2.1 Implementar leitura/gravação de `$STATE_DIR/init.state` (etapas concluídas e metadados não sensíveis, sem segredos) e lock exclusivo em `$STATE_DIR/init.lock` com `flock` e fallback `mkdir`; verificar com testes de execução concorrente recusada e de persistência/releitura do estado.
- [x] 2.2 Implementar a orquestração sequencial das etapas (`harden-system`, `harden-ssh`, `firewall`, `install-docker`, `init-swarm`, `install-package`, `write-env`, `create-secrets`, `bootstrap-platform`, `install-runner`) chamando os scripts existentes com os parâmetros corretos (`SSH_PORT`, `SWARM_CIDR`, endereço do Swarm) e parando na primeira falha; verificar com testes de stub que registram a ordem das chamadas, interrompem em uma etapa e confirmam que a reexecução pula as etapas concluídas e retoma na falha.
- [x] 2.3 Adicionar confirmação específica e aviso de lockout antes de `harden-ssh`, e registrar no estado/resumo que o reboot é recomendado após o hardening sem reiniciar o host automaticamente; verificar com teste que a recusa pula a etapa sem executar `harden-ssh.sh` e que o resumo menciona o reboot.

## 3. Validação de rede

- [x] 3.1 Implementar consulta de IP público (serviços de eco com timeout), resolução DNS de `traefik.<domain>`, `monitor.<domain>` e `grafana.<domain>` com `getent`/`dig`, detecção de CGNAT (IP de interface vs público, faixa `100.64.0.0/10`) e de proxy Cloudflare, exigindo confirmação em divergência; verificar com shims/testes para DNS correto, DNS divergente, Cloudflare/CGNAT e serviço de IP indisponível.
- [x] 3.2 Implementar a sonda externa da porta 80 configurável por `OPS_DEPLOY_INIT_PORT80_PROBE_URL`, com timeout, e a exigência de confirmação explícita quando indisponível ou reprovada, registrando o resultado no resumo; verificar com testes para sonda aprovada, reprovada e não configurada.
- [x] 3.3 Implementar a detecção do endereço de anúncio do Swarm (rota padrão, com override `--swarm-addr`) e passá-lo a `init-swarm.sh`; verificar com shim de `ip` e com teste de override válido/inválido.

## 4. Segredos e configuração

- [x] 4.1 Implementar a etapa `create-secrets`: gerar senhas com `openssl rand -base64 24`, criar `traefik_dashboard_users` (usuário + hash `openssl passwd -apr1`) e `grafana_admin_password` via stdin, pular segredos existentes sem recriá-los, exibir as credenciais geradas uma única vez e não gravá-las em `.env`, estado, log ou argumentos; verificar com shims de `docker`/`openssl` em testes de primeira execução, reexecução com segredos existentes e ausência dos valores em arquivos e logs.
- [x] 4.2 Implementar a etapa `write-env` gravando `.env` com `chmod 600` e apenas `DOMAIN`, `ACME_EMAIL`, `DEPLOY_ROOT`, `GRAFANA_ADMIN_USER` (e `TRAEFIK_ADMIN_USER` quando aplicável), preservando chaves extras não gerenciadas; verificar com testes que o arquivo gerado não contém senhas e tem permissão restrita.
- [x] 4.3 Ajustar `scripts/bootstrap-platform.sh` e `.env.example` para o fluxo guiado (segredos já criados, `.env` sem senhas), mantendo o caminho manual compatível; verificar com teste de bootstrap usando stub de `docker` e `.env` sem credenciais confirmando sucesso quando os segredos existem.

## 5. Runner opcional

- [x] 5.1 Implementar a etapa opcional `install-runner` com prompt de URL e token lido sem eco, chamada a `scripts/server/install-runner.sh` com valores apenas por ambiente, limpeza das variáveis após o uso e caminho de recusa/skip que exibe o comando para instalar depois; verificar com testes de instalação com stub, recusa e ausência de token no terminal, estado, `.env` e linhas de log.

## 6. Handover e documentação

- [x] 6.1 Implementar o resumo final com URLs (`traefik`, `monitor`, `grafana`), usuários administrativos, verificações pós-instalação e o comando `ops-deploy bootstrap`, sem repetir senhas; verificar com teste de saída do fluxo completo e de reexecução idempotente.
- [x] 6.2 Atualizar `README.md`, `docs/ops-deploy.md`, `runbooks/homologacao.md` e `docs/aceite.md` com o caminho guiado, flags do `init` e o caminho manual como alternativa; verificar executando os comandos documentados (`./scripts/ops-deploy init --help`) e comparando os nomes de flags/variáveis com a implementação.

## 7. Integração e validação

- [ ] 7.1 Executar `make check` (ShellCheck, `bash -n`, yamllint, actionlint, hadolint e Bats) e confirmar que todos os testes novos e existentes passam.
  - Parcial neste ambiente: `make lint`, `make lint-yaml`, `tests/ops-deploy.bats` (87/87), `tests/restore-config.bats` (8/8 pulados por exigir root/sudo) e testes Python (10/10) passaram; `actionlint` e `hadolint`/Docker indisponíveis aqui.
- [ ] 7.2 Executar o `init` em host Ubuntu 24.04 de homologação (VPS ou Multipass) a partir de um clone limpo, confirmar o handover, o estado retomável e os serviços da stack `platform` em `1/1`, e registrar o resultado/limitações no runbook de homologação (ajustando o que divergir).

## Workflow follow-up

- Arquivar a mudança após revisão dos artefatos e conclusão das tarefas.
- Validar a mudança arquivada com `openspec validate`/`openspec status`.
