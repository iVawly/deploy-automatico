# Spec Delta

## Purpose

Conduzir a instalação da plataforma em um host Ubuntu 24.04 de forma guiada, idempotente e segura, reduzindo erro humano e mantendo os segredos fora de arquivos de configuração versionados ou persistentes.

## ADDED Requirements

### Requirement: Instalação guiada com pré-requisitos verificados
O CLI SHALL oferecer o subcomando `ops-deploy init`, executável como root em Ubuntu 24.04, que verifica pré-requisitos (sistema operacional, recursos mínimos, comandos necessários e portas 80/443 livres) antes de qualquer alteração no host e conduz um questionário com domínio, e-mail ACME e nomes de usuário administrativos.

#### Scenario: Pré-requisito ausente interrompe antes de mutar o host
- **WHEN** o `init` é executado em host que não é Ubuntu 24.04 ou sem recurso mínimo
- **THEN** o comando encerra com erro indicando o requisito não atendido
- **AND** nenhum script de instalação ou alteração de configuração é executado

#### Scenario: Execução sem privilégio é recusada
- **WHEN** o `init` é executado por usuário sem root
- **THEN** o comando encerra com orientação para executar via `sudo`
- **AND** nenhuma alteração é feita no host

#### Scenario: Resumo e confirmação antes das mutações
- **WHEN** o operador informa os dados solicitados no modo interativo
- **THEN** o comando exibe um resumo das ações e configurações que serão aplicadas
- **AND** só prossegue após confirmação explícita

#### Scenario: Entrada não interativa para automação
- **WHEN** os valores obrigatórios são fornecidos por flags ou variáveis de ambiente com confirmação automática habilitada
- **THEN** o comando executa o mesmo fluxo sem prompts interativos

### Requirement: Validação de rede antes do certificado
O `init` SHALL validar o IP público real do host contra os registros DNS A/AAAA do domínio base e dos subdomínios esperados, sinalizar proxy Cloudflare e CGNAT, e testar o alcance externo da porta 80 quando houver sonda disponível, exigindo confirmação explícita antes de prosseguir em caso de divergência.

#### Scenario: DNS aponta para outro endereço
- **WHEN** um registro A/AAAA esperado não corresponde ao IP público do host
- **THEN** o comando informa o nome, o esperado e o encontrado
- **AND** não prossegue sem confirmação explícita do operador

#### Scenario: Proxy ou CGNAT detectado
- **WHEN** o DNS resolve para endereço de proxy (como Cloudflare) ou o host está atrás de CGNAT
- **THEN** o comando alerta sobre o risco ao desafio ACME HTTP-01
- **AND** registra o alerta no resumo da execução

#### Scenario: Sonda externa da porta 80 indisponível ou reprovada
- **WHEN** não é possível confirmar o acesso externo à porta 80 a partir de uma sonda externa
- **THEN** o comando informa a limitação e o risco de falha na emissão do certificado
- **AND** exige confirmação explícita para continuar

### Requirement: Segredos criados diretamente como Docker Secrets
O `init` SHALL gerar as credenciais administrativas e criá-las diretamente como Docker Secrets, usando hash `htpasswd` para o dashboard do Traefik, sem passar valores como argumento de linha de comando e sem gravá-los em `.env`, estado do `init` ou logs.

#### Scenario: Primeira execução cria os segredos
- **WHEN** os segredos `traefik_dashboard_users` e `grafana_admin_password` ainda não existem
- **THEN** o `init` gera as credenciais e cria ambos os segredos no Swarm
- **AND** o segredo do Traefik contém usuário e hash `htpasswd`, não a senha em texto plano
- **AND** as credenciais geradas são exibidas uma única vez no terminal logo após a criação dos segredos

#### Scenario: Segredos existentes são preservados
- **WHEN** um segredo já existe no Swarm durante uma nova execução do `init`
- **THEN** o comando não recria nem rotaciona o segredo
- **AND** informa que o segredo existente foi mantido

#### Scenario: Credenciais não persistem em arquivos ou saída de log
- **WHEN** o `init` conclui ou falha durante a execução
- **THEN** nenhum valor de senha aparece em `.env`, no arquivo de estado, em linhas de log ou na saída de erro

### Requirement: `.env` contém apenas configuração não sensível
O `init` SHALL gravar `.env` com permissão restrita contendo apenas configuração não sensível (domínio, e-mail ACME, usuário administrativo do Grafana e raiz de instalação) e SHALL manter o bootstrap da plataforma funcional quando os Docker Secrets já foram criados.

#### Scenario: `.env` gerado sem senhas
- **WHEN** o `init` grava o arquivo `.env`
- **THEN** o arquivo tem permissão `600` e contém apenas variáveis de configuração não sensível
- **AND** não contém senhas ou tokens

#### Scenario: Bootstrap com segredos pré-criados
- **WHEN** `scripts/bootstrap-platform.sh` é executado com `.env` sem senhas e com os Docker Secrets já existentes
- **THEN** o bootstrap conclui a criação das redes e a implantação da stack sem exigir senhas no `.env`

### Requirement: Execução orquestrada, idempotente e retomável
O `init` SHALL executar as etapas de instalação na ordem suportada, registrar cada etapa concluída em `/var/lib/ops-deploy/init.state` sem segredos, impedir execuções concorrentes com lock e retomar a partir da primeira etapa não concluída.

#### Scenario: Falha interrompe e retomada continua do ponto certo
- **WHEN** uma etapa falha durante a execução
- **THEN** o comando encerra com erro e mantém registradas apenas as etapas concluídas
- **AND** uma nova execução pula as etapas concluídas e retoma na etapa que falhou

#### Scenario: Reexecução não repete etapas concluídas
- **WHEN** o `init` é executado novamente após concluir todas as etapas
- **THEN** o comando não reexecuta os scripts já concluídos
- **AND** valida o estado atual e apresenta o resumo final

#### Scenario: Execução concorrente é bloqueada
- **WHEN** outra execução do `init` está em andamento no mesmo host
- **THEN** a nova execução é recusada com mensagem de operação em andamento

#### Scenario: Ordem das etapas respeita as dependências
- **WHEN** o `init` executa o fluxo completo
- **THEN** as etapas de hardening, firewall, instalação do Docker, inicialização do Swarm, instalação do pacote, criação dos segredos e bootstrap da plataforma são executadas nessa ordem

### Requirement: Instalação opcional do runner
O `init` SHALL oferecer a instalação opcional do runner self-hosted reutilizando o script existente, lendo o token de registro sem exibir o valor na tela e sem persistí-lo, e SHALL apenas informar o comando correspondente quando a instalação não for realizada.

#### Scenario: Token do runner não é ecoado
- **WHEN** o operador opta por instalar o runner e informa o token de registro
- **THEN** o token não é exibido no terminal, nos logs ou no arquivo de estado

#### Scenario: Runner não instalado no init
- **WHEN** o operador recusa a instalação do runner ou não informa os dados necessários
- **THEN** o `init` conclui as demais etapas sem falhar
- **AND** o resumo final mostra o comando para instalar o runner depois

### Requirement: Entrega final orienta o próximo passo
Ao concluir, o `init` SHALL apresentar um resumo com URLs da plataforma, usuários administrativos, verificações pós-instalação e o comando exato para publicar a primeira aplicação.

#### Scenario: Resumo final contém os acessos e próximos passos
- **WHEN** todas as etapas obrigatórias são concluídas
- **THEN** a saída final lista as URLs de Traefik, monitoramento e Grafana, os usuários administrativos, as verificações recomendadas e o comando `ops-deploy bootstrap`
- **AND** as senhas geradas não aparecem novamente nem são gravadas em arquivo
