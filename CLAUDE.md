# serverScripts.INFRA

Infraestrutura da serverScripts v3: VM, Compose, Slurm, JupyterHub, imagens dos IDEs,
`storage-gateway`, `git-gateway`, camada de saída, backups e testes de ponta a ponta. O plano geral
do produto está em `docs/plano/`.

Regras gerais (autonomia, commits, testes, comentários) vivem em `~/.claude/`. Aqui só o que é
regra **deste** repositório.

## Regras que não se negociam

- **Sem regra de negócio aqui.** Quem pode o quê, horários, tranca e inatividade são da
  serverScripts.API. Se uma configuração começar a decidir isso, está no repositório errado.
- **O `storage-gateway` não lê conteúdo.** Não existe, e não pode ser criada, operação que devolva
  bytes de um arquivo de projeto.
- **Sessão sem rota direta para a internet.** Toda saída passa por `pkg-proxy`, `git-gateway` ou
  `egress-proxy`. Mudança de rede ou de firewall exige rodar `tests/e2e/test_egress.py`.
- **Sessão não vê o servidor.** Nada de montar `/run/munge`, binários do Slurm, socket do Docker ou
  pastas de outros projetos dentro de uma sessão. O teste de terminal (`tests/e2e/test_terminal.py`)
  cobre isso.
- **Segredo nunca em imagem, Compose ou repositório.** Só em arquivos de *secret* no disco
  criptografado da VM. `.env.example` só tem nomes e valores de exemplo.
- **Nada é construído no servidor.** Imagens saem do CI com tag pelo SHA; o servidor só puxa.
- **Nenhum log com nome de arquivo de projeto.** Configuração de log dos serviços (Caddy, Squid,
  gateways) registra método, destino, tamanho e status, nunca caminhos dentro dos projetos.

## Testes

`tests/e2e/` sobe o `deploy/compose.yml` inteiro (com LDAP e OIDC de teste e a imagem da API) e
roda os cenários com pytest. Os serviços próprios (`services/*`) têm testes unitários na própria
pasta. Teste pulado não conta como verde.
