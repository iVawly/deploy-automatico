# Design

## Context

Ver `proposal.md` para motivação. Hoje o fluxo manual está documentado em `runbooks/homologacao.md` e `README.md`: hardening do host, firewall, Docker, Swarm, instalação do pacote, criação manual de segredos, edição do `.env`, bootstrap da stack e, opcionalmente, runner. Os scripts já são idempotentes na maioria dos casos (`install-docker.sh`, `init-swarm.sh`, `install.sh`, `bootstrap-platform.sh` preservam segredos existentes), e o CLI `ops-deploy` já concentra validações, `STATE_DIR=/var/lib/ops-deploy`, lock e log estruturado.

Restrições: o fluxo roda em Ubuntu 24.04 como root; o modelo de ameaças (`docs/ameacas.md`) trata segredos fora do Git e integridade como ativos; o aceite em VPS real ainda está pendente; não há dependências novas além das já usadas (`bash`, `docker`, `openssl`, `curl`, `flock`, utilitários padrão do Ubuntu).

## Goals / Non-Goals

**Goals:**

- Um único comando guiado para sair de um host limpo até a plataforma no ar, com estado retomável e seguro.
- Nenhum segredo persistido em `.env`, estado, logs ou linha de comando.
- Validação de rede antes de qualquer mutação que possa quebrar ACME/DNS.
- Reutilizar os scripts existentes e manter o caminho manual funcionando.

**Non-Goals:**

- Instalador remoto (`curl | sudo bash`) com release assinada.
- Subcomando `add-app` e onboarding de aplicações.
- Reduzir privilégios do runner (risco aceito).
- Reiniciar o host automaticamente no meio do `init`.
- Suporte a distribuições além do Ubuntu 24.04.

## Decisions

### 1. Subcomando no `scripts/ops-deploy` em vez de script separado

Implementar `init` dentro do CLI, executável a partir do clone (`sudo ./scripts/ops-deploy init`) e depois pela cópia instalada em `/usr/local/bin/ops-deploy`. Reaproveita `STATE_DIR`, log, validações e evita dois pontos de entrada divergentes.

**Alternativas consideradas:**
- **Script `scripts/init.sh` separado:** mais simples de isolar, porém fragmenta a UX e duplica lock/log/estado.
- **Apontar `install.sh` para um wizard embutido:** `install.sh` só instala o pacote e não tem acesso ao host antes do Docker; mantê-lo focado.

O `init` não carrega as validações de aplicação (`load_app`) nem exige Docker no início; faz seu próprio preflight.

### 2. Interativo por padrão com flags não interativas

Modo padrão faz perguntas com `read -r` e `read -rs` (senha/token sem eco), valida entradas com as mesmas regras do restante do projeto e mostra um resumo antes de confirmar. Para automação e testes: `--domain`, `--acme-email`, `--grafana-admin-user`, `--traefik-admin-user`, `--swarm-addr`, `--ssh-port`, `--runner-url`, `--non-interactive` e `--yes`. Em `--non-interactive`, valores obrigatórios ausentes encerram com erro de uso antes de qualquer mutação.

**Alternativas consideradas:**
- **Só interativo:** impossível testar de forma determinística.
- **Só variáveis de ambiente:** pior descoberta para o operador.

### 3. Etapas com estado e lock próprios

Etapas ordenadas:

1. `preflight` — SO, recursos, comandos, portas 80/443 livres, root; sem mutação.
2. `network-check` — IP público, DNS A/AAAA de `traefik.<domain>`, `monitor.<domain>` e `grafana.<domain>`, detecção de proxy/CGNAT, sonda externa da porta 80.
3. `harden-system` — `scripts/server/harden-system.sh`.
4. `harden-ssh` — `scripts/server/harden-ssh.sh` (com aviso de lockout e confirmação).
5. `firewall` — `scripts/server/firewall.sh` com `SSH_PORT` e `SWARM_CIDR`.
6. `install-docker` — `scripts/server/install-docker.sh`.
7. `init-swarm` — `scripts/server/init-swarm.sh "$SWARM_ADDR"`.
8. `install-package` — `scripts/install.sh`.
9. `write-env` — grava/atualiza `.env` não sensível com `chmod 600`.
10. `create-secrets` — cria `traefik_dashboard_users` e `grafana_admin_password` se faltarem; exibe credenciais geradas uma vez.
11. `bootstrap-platform` — `scripts/bootstrap-platform.sh`.
12. `install-runner` — opcional, `scripts/server/install-runner.sh`, pulado quando recusado/sem dados.

O estado fica em `$STATE_DIR/init.state` (default `/var/lib/ops-deploy/init.state`), formato texto `chave=valor` com uma linha por etapa concluída (`done:<etapa>`) e metadados não sensíveis (`domain`, `acme_email`, `grafana_admin_user`, `traefik_admin_user`, `deploy_root`). Lock próprio em `$STATE_DIR/init.lock` via `flock` (fallback `mkdir`) para não interferir no lock de deploy; execuções concorrentes do `init` são recusadas. Falha em uma etapa para o fluxo; a próxima execução pula etapas com `done:` e retoma na primeira pendente. Se o domínio informado divergir do estado, o comando avisa e re-renderiza a configuração nas etapas aplicáveis.

**Alternativas consideradas:**
- **Sem estado, confiando só na idempotência de cada script:** alguns passos não são baratos/seguros de repetir (hardening, firewall, bootstrap) e o operador não vê progresso retomável.
- **Reutilizar o lock de deploy:** mistura semântica e pode bloquear deploy durante um `init` interativo longo; lock separado é mais previsível.

### 4. Segredos: gerar, criar via stdin e exibir uma vez

Senhas geradas com `openssl rand -base64 24` (sem `\r\n`), passadas a `docker secret create` por stdin (`printf '%s' "$valor" | docker secret create ... -`). Segredo do Traefik: mesmo formato do `bootstrap-platform.sh` atual, `usuario:$(printf '%s' "$senha" | openssl passwd -apr1 -stdin)`, sem dependência de `htpasswd`. Antes de criar, `docker secret inspect` verifica existência; se existir, a etapa é registrada sem recriar nem rotacionar.

As credenciais recém-geradas são impressas imediatamente após a etapa `create-secrets`, em bloco destacado ("guarde agora"), porque Docker Secrets são imutáveis e não podem ser lidos depois. O resumo final repete URLs e usuários, não as senhas. `.env` recebe apenas `DOMAIN`, `ACME_EMAIL`, `DEPLOY_ROOT`, `GRAFANA_ADMIN_USER` (e `TRAEFIK_ADMIN_USER` opcional para referência), com permissão `600`.

**Alternativas consideradas:**
- **Manter senhas em `.env` como hoje:** conflita com o threat model e com backup/restore.
- **Gravar credenciais em arquivo temporário:** cria segredo em disco; exibir uma vez no terminal é o menor privilégio possível.
- **Exibir só no resumo final:** se o bootstrap falhar depois, a senha já criada no Swarm se perde sem como recuperá-la.

### 5. Ajuste mínimo no bootstrap e `.env.example`

`scripts/bootstrap-platform.sh` já cria segredos apenas quando não existem; o `init` garante que `GRAFANA_ADMIN_USER` esteja no `.env` porque a linha atual exige essa variável. O `.env.example` passa a documentar que o caminho guiado não grava senhas no `.env` (os campos de senha ficam apenas para o caminho manual legado), e o `install.sh` continua copiando `.env.example` quando não existe `.env`; o `init` sobrescreve com o conjunto não sensível na etapa `write-env`.

### 6. Validação de rede best-effort

- **IP público:** consulta a serviços externos de eco de IP (`https://api.ipify.org`, fallback `https://ifconfig.me/ip`) com timeout; se indisponível, avisa e pede confirmação.
- **DNS:** usa `getent ahostsv4`/`ahostsv6` e, quando disponível, `dig`; valida os três nomes roteados pelo Traefik. Divergência do IP público exige confirmação explícita. Se o DNS responder endereços diferentes e o host estiver atrás de NAT/CGNAT (IP público ≠ IP de interface, faixa `100.64.0.0/10` ou detecção de `server: cloudflare` via `curl -sI`), alerta sobre risco ao desafio HTTP-01.
- **Porta 80 externa:** não é possível confirmar inbound de dentro do próprio host; usa sonda HTTP externa configurável via `OPS_DEPLOY_INIT_PORT80_PROBE_URL` (com timeout curto). Se não configurada, indisponível ou reprovada, informa a limitação e exige confirmação explícita. O resumo registra o resultado.
- **Endereço do Swarm:** derivado do IP de origem da rota padrão (`ip -4 route get 1.1.1.1`), com override `--swarm-addr`; evita usar IP público em host atrás de NAT.

**Alternativas consideradas:**
- **Só `dig`:** falha em VPS sem `dnsutils`, ignora IPv6 e proxy.
- **Bloquear sempre que a sonda falhar:** gera falso negativo em redes que bloqueiam o serviço de sonda; confirmação explícita é mais adequada.

### 7. Runner opcional sem persistir token

Após o bootstrap da plataforma, o `init` pergunta se deseja instalar o runner. Se sim, lê `RUNNER_URL` (default `https://github.com/<org>` perguntado) e `RUNNER_TOKEN` com `read -rs`, e chama `scripts/server/install-runner.sh` passando os valores por ambiente (nunca por argumento). O token não é ecoado, não vai para o estado nem para o `.env`, e é limpo da memória após o uso. Em recusa ou modo não interativo sem dados, a etapa é marcada como pulada e o resumo mostra o comando com `RUNNER_URL=... RUNNER_TOKEN=... sudo -E ./scripts/server/install-runner.sh`.

### 8. Handover e documentação

Resumo final imprime URLs (`https://traefik.<domain>`, `https://monitor.<domain>`, `https://grafana.<domain>`), usuários administrativos, verificações pós-instalação (status dos serviços, login em Grafana, TLS) e o comando de bootstrap da primeira aplicação. README e `runbooks/homologacao.md` ganham o caminho guiado como opção principal; o passo a passo manual permanece como alternativa e para diagnóstico. `docs/ops-deploy.md` documenta `init`, flags e estado.

### 9. Testabilidade

`init` resolve scripts a partir de `OPS_DEPLOY_ROOT`/`ROOT` e comandos externos via `PATH`; permite override de `OPS_DEPLOY_STATE_DIR`, `OPS_DEPLOY_ROOT`, tempo de espera e URL de sonda por ambiente. Os testes em `tests/ops-deploy.bats` usam diretório temporário com scripts stub (que registram chamadas e podem falhar por etapa) e shims para `docker`, `curl`, `getent`/`dig`, `openssl`, `ip` e `ss`, exercitando: preflight, não-root, DNS divergente, sonda indisponível, criação/preservação de segredos, escrita do `.env`, falha + retomada, lock concorrente e resumo final.

## Risks / Trade-offs

- **[Lockout ao aplicar `harden-ssh`]** → o script já valida chave de break-glass; o `init` alerta para testar um novo login SSH antes de fechar a sessão e pede confirmação antes da etapa.
- **[Host sem reboot após hardening]** → `harden-system.sh` aplica sysctl em tempo real e inicia auditd/fail2ban; o `init` não reinicia automaticamente e registra no resumo que o reboot é recomendado antes do go-live.
- **[Sonda externa da porta 80 indisponível]** → vira aviso com confirmação explícita; a limitação fica documentada no runbook.
- **[Senha gerada perdida se o operador não copiar]** → exibição imediata após `create-secrets` com aviso; recuperação documentada (recriar segredos e reimplantar a stack) e secrets existentes nunca são rotacionados silenciosamente.
- **[Domínio alterado entre execuções]** → divergência com o estado gera aviso e re-renderização; rotas dinâmicas e certificados são revalidados pelo bootstrap/verify.
- **[Scripts existentes ainda não validados em VPS real]** → o `init` reutiliza exatamente os scripts do aceite; a validação do `init` em VPS/homologação faz parte das tarefas antes de considerar a entrega concluída.
- **[Dependência de serviços externos para IP/sonda]** → falhas são tratadas como aviso com confirmação, nunca como sucesso silencioso.

## Migration Plan

1. Implementar o subcomando e ajustes de bootstrap/`.env.example` sem alterar o caminho manual.
2. Validar em ambiente local com stubs (`make check`).
3. Executar em VPS Ubuntu 24.04 de homologação (smoke test), comparando com `runbooks/homologacao.md`.
4. Atualizar README/runbook para indicar o caminho guiado; manter o manual para diagnóstico.
5. Rollback da entrega: o caminho manual e os scripts originais continuam funcionando; basta parar de usar `init` (o estado em `/var/lib/ops-deploy/init.state` é inofensivo e pode ser removido).

## Open Questions

Nenhuma pendente que altere specs, abordagem ou tarefas; a URL padrão da sonda externa de porta 80 pode ser definida na implementação como configuração opcional.
