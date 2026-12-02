# serverScripts.INFRA

Infraestrutura da plataforma **serverScripts v3**: tudo o que precisa existir na VM para uma
sessão de IDE rodar com segurança. Não tem regra de negócio nem tela.

| Pergunta | Onde está a resposta |
|---|---|
| "Como isso roda com segurança no servidor?" | **aqui** |
| "Quem pode fazer isso?" | serverScripts.API |
| "Como a pessoa vê e pede isso?" | serverScripts.FRONT |
| "Quem é essa pessoa? Em que grupos está?" | trem.AUTH (authentik) |

> **Status:** proposta de arquitetura, sem código. O plano geral da v3 (produto, decisões, fases)
> mora aqui, em [`docs/plano/`](docs/plano/ARQUITETURA.md), com o
> [protótipo navegável](docs/plano/prototipo/index.html).

## Responsabilidades

1. **A VM e a instalação:** criar a VM, criptografar o disco de dados, instalar o Docker; subir tudo
   de novo em outro servidor.
2. **A fila:** Slurm em containers, com classes, limites, partições e os ganchos que avisam a API.
3. **As sessões:** JupyterHub com batchspawner e as imagens dos IDEs (RStudio, JupyterLab, VS Code e Terminal)
   com R, Python, Node, Quarto, Git e compiladores.
4. **O isolamento:** Apptainer prendendo a sessão à pasta do projeto; `sssd` transformando pessoas
   do authentik em usuários Linux.
5. **Os arquivos:** o `storage-gateway` (mexe nas pastas como a pessoa, sem operação de leitura) e
   a criptografia por projeto (gocryptfs).
6. **A saída para a internet:** firewall das sessões, `pkg-proxy`, `git-gateway`, `egress-proxy`.
7. **A entrada:** Caddy (HTTPS dentro da VM) e o túnel do Pangolin.
8. **Os serviços de apoio:** Postgres, MariaDB, OpenBao (configurados) e os backups.
9. **O Compose** que junta tudo, incluindo as imagens da API e do front, em versões fixadas.
10. **Os testes de ponta a ponta:** acesso cruzado, terminal preso à pasta, saída bloqueada,
    horário garantido, inatividade.

## Documentação

| Documento | Conteúdo |
|---|---|
| [docs/plano/ARQUITETURA.md](docs/plano/ARQUITETURA.md) | plano geral da v3: experiência, fluxos, segurança, fases e todas as decisões |
| [docs/plano/INTEGRACOES.md](docs/plano/INTEGRACOES.md) | o que cada serviço de terceiro oferece e o que a API constrói por cima |
| [docs/ARQUITETURA.md](docs/ARQUITETURA.md) | a infraestrutura: VM, redes, perfis do Compose, volumes, segredos, fluxo de uma sessão por dentro |
| [docs/COMPONENTES.md](docs/COMPONENTES.md) | uma seção por container e imagem: o que contém, configuração, privilégios, saúde e testes |
| [docs/OPERACAO.md](docs/OPERACAO.md) | instalar, destravar o disco, fazer deploy, atualizar, backup e restauração, manutenção e problemas comuns |
| [docs/ROADMAP.md](docs/ROADMAP.md) | ordem de desenvolvimento, PR por PR |

## Estrutura prevista

```
serverScripts.INFRA/
├── deploy/
│   ├── compose.yml              perfis: control, compute, ide, egress, edge
│   ├── .env.example             versões das imagens, domínio, caminhos
│   └── config/                  slurm, cgroup, sssd, jupyterhub, squid, nftables, Caddyfile, openbao
├── images/                      slurm, jupyterhub, sssd, ide-rstudio, ide-jupyter, ide-vscode, ide-terminal, llm
├── services/
│   ├── storage-gateway/         Python, socket unix, com testes
│   └── git-gateway/             Python, Git por projeto, com testes
├── infra/
│   ├── cloud-init.yaml          cria a VM em qualquer host KVM ou nuvem
│   ├── bootstrap.sh             prepara a VM: LUKS, Docker, usuários de serviço
│   └── unlock.sh                destrava o disco de dados depois de um reboot
├── tests/e2e/                   testes de ponta a ponta com a plataforma inteira
└── docs/
```

## Verificações do CI

Em todo PR para `develop` e `main` (`.github/workflows/lint.yml`):

| Verificação | Ferramenta |
|---|---|
| workflows | actionlint |
| YAML | yamllint (`.yamllint.yml`) |
| scripts | shellcheck, avisos reprovam |
| Dockerfiles | hadolint |
| Compose | `docker compose config` com todos os perfis e os valores do `.env.example` |

Para rodar localmente: `docker run --rm -v "$PWD:/repo" -w /repo rhysd/actionlint:1.7.7` e
`yamllint --strict .`.

## Relação com o repositório serverScripts

O **serverScripts** original continua sendo a v2 (execuções disparadas pelo GitHub Actions) até a
migração (fase 7 do plano). Nada da v3 vive lá.
