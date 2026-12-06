# serverScripts.INFRA: roteiro de desenvolvimento

Cada item é um PR para `develop`, com o critério de aceite verificado. As fases seguem as do plano
([`plano/ARQUITETURA.md`](plano/ARQUITETURA.md), seção 11). As fases 1 a 3 são o maior risco técnico
da v3 e vêm antes de qualquer tela.

---

## Fase 0: fundação

| PR | Entrega | Aceite |
|---|---|---|
| 0.1 | estrutura do repositório, CI básico (lint de shell, YAML, Dockerfiles), `.env.example` | CI verde |
| 0.2 | `infra/cloud-init.yaml` + `infra/bootstrap.sh` + `infra/unlock.sh` | VM criada do zero; disco de dados com LUKS; reboot + `unlock.sh` volta tudo |
| 0.3 | `sssd` + `ldap-outpost`; provedor LDAP no authentik | `getent passwd <pessoa>` dentro de um container |
| 0.4 | `edge` (Caddy com DNS-01) + `edge-tunnel`; Resource TCP no Pangolin | `https://$PUBLIC_HOST:$PUBLIC_PORT/healthz` responde pelo Pangolin com certificado válido |

Decisões da fase (plano, decisão 12.19): disco de dados de 300 GB no HDD, Resource TCP com
endereço e porta em variáveis de ambiente, destravamento manual e *unseal* do OpenBao no
mesmo `unlock.sh`.

## Fase 1: fila em containers

| PR | Entrega | Aceite |
|---|---|---|
| 1.1 | `images/slurm` (Slurm 26.05 + Apptainer) e CI de imagens com Trivy | imagem publicada |
| 1.2 | `slurmctld`, `slurmd`, `munge`, `slurm.conf` gerado no boot, cgroups | `sbatch` como pessoa do authentik roda; limite de memória aplicado |
| 1.3 | `slurmdbd` + MariaDB, contas, fair-share | `sacct` mostra o job |
| 1.4 | `slurmrestd` com `auth/jwt` | `GET /slurm/v0.0.45/ping/` com JWT gerado |
| 1.5 | partições `ide`, `prep`, `llm`; QoS `alta`/`normal`/`fundo`; preempção | `test_preemption.py` verde |
| 1.6 | reservas por pessoa | `test_schedule.py` (com submissão manual) verde |
| 1.7 | `tests/e2e` base: Compose completo no runner com `lldap` + `dex` | pipeline e2e roda |

## Fase 2: sessões

| PR | Entrega | Aceite |
|---|---|---|
| 2.1 | `images/jupyterhub` + `jupyterhub_config.py` (OIDC, named servers, `user_options`, sem culler) | servidor criado pela API do hub vira job do Slurm |
| 2.2 | `images/ide-rstudio` | RStudio abre como job; script segue com navegador desconectado |
| 2.3 | `images/ide-jupyter`, `images/ide-vscode` | idem |
| 2.4 | prólogo/epílogo: Apptainer com a pasta do projeto como home, sem `/srv`, `/run/munge`, Slurm | `test_terminal.py` verde |
| 2.5 | download desligado nos IDEs onde possível; aviso de fim | lista do que cada IDE permite, documentada |
| 2.6 | `PrologSlurmctld`/`EpilogSlurmctld` chamando a API (HMAC) | eventos chegam à API de teste |

## Fase 3: saída controlada

| PR | Entrega | Aceite |
|---|---|---|
| 3.1 | redes Docker (`internal`) + nftables do `slurmd` por uid + resolvedor das sessões | sessão não alcança `slurmctld` nem a internet direto |
| 3.2 | `pkg-proxy`: espelhos devpi, verdaccio e cache nginx do CRAN (decisão 12.24) | `install.packages`, `pip install`, `npm install` funcionam; publicar falha |
| 3.3 | `services/git-gateway` (espelho local, pre-receive, GitHub App; token por sessão) | push para repositório não vinculado e push com `.csv` falham; push permitido chega ao GitHub |
| 3.4 | `egress-proxy` para projetos com internet liberada pelo admin (decisão 12.24) | sessão de projeto sem internet não sai; com internet sai, e cada domínio fica registrado |
| 3.5 | registros de saída para `/internal/egress/events` (`egress-log`; proxy identifica o job por token) | eventos aparecem na API de teste |
| 3.6 | job de preparação (`prep.sh`) e biblioteca do projeto (`~/.libs`) | lista padrão instalada antes de o IDE abrir |

## Fase 4: arquivos e criptografia

| PR | Entrega | Aceite |
|---|---|---|
| 4.1 | `services/storage-gateway` (operações, `setpriv`, `O_NOFOLLOW`, sem `read`) | testes unitários; `test_cross_access.py` pelo gateway |
| 4.2 | gocryptfs: montagem no prólogo e no gateway, `-sharedstorage`, chave pela API (o nó pede por rota interna assinada; o gateway recebe no pedido) | projeto ilegível em disco; sessão e gateway ao mesmo tempo funcionam |
| 4.3 | `openbao` com AppRole da API | chave criada, entregue e destruída |
| 4.4 | cotas XFS de projeto | sessão não passa da cota |

## Fase 5: integração com API e front

| PR | Entrega | Aceite |
|---|---|---|
| 5.1 | `scripts-api`, `scripts-worker`, `scripts-db` no Compose com a imagem publicada | e2e completo pela API |
| 5.2 | `serverscripts.front` publicado (fora da VM, pelo túnel da Cloudflare) | portal abre dentro do trem.FRONT |

## Fase 7: operação

| PR | Entrega | Aceite |
|---|---|---|
| 7.1 | `restic` + dumps, destino externo | restauração testada numa VM descartável |
| 7.2 | monitoramento opcional (Prometheus + Grafana ou alertas simples por e-mail) | alerta de disco e de serviço fora |
| 7.3 | revisão de segurança (configurações, privilégios, testes) | relatório e correções |
| 7.4 | migração dos usuários da v2 | usuários trabalhando na v3 |

## Fase 8: IA em lotes

| PR | Entrega | Aceite |
|---|---|---|
| 8.1 | `images/llm`, partição `llm`, gravação de progresso no `SIGTERM` | lote interrompido retoma pelos pendentes |
| 8.2 | desligar o `trem-llm` (no trem.IA) depois que linkedinho e trem.API migrarem | — |

## Fase 9: sessões de serviço

Plano: seção 5.10 e decisão 12.25. A parte da `scripts-api` (cadastro, `/v1/services`, repasse)
fica no serverScripts.API; aqui, o que roda e o que entra na VM.

| PR | Entrega | Aceite |
|---|---|---|
| 9.1 | partição `svc` na classe `normal`; job que roda um `.sif` cadastrado em Apptainer com `$PORT` pelo período pedido, sem projeto e sem saída; `/srv/exec/models` montado só leitura | imagem de teste responde na porta pedida; não alcança a camada de saída; não escreve nos pesos; o job acaba no fim do período |
| 9.2 | firewall: faixa de serviços recusada para pessoas também no loopback; entrada no nó só da `scripts-api` | `test_egress.py` verde; teste novo: sessão de pessoa não alcança o serviço, `scripts-api` alcança |
| 9.3 | `edge` com o endereço local no IP da VM na rede do libvirt, só `/v1/services/*`, TLS por DNS-01 | do servidor físico, `/v1/services` responde e `/v1/me`, `/hub` e o portal dão 404; pela entrada pública nada muda |
| 9.3b | GPU como GRES no Slurm (`NODE_GPUS`, 0 sem placa); opções do serviço por recurso, com a primeira de GPU livre ou a de núcleos; sessão de pessoa recusa GPU | sem placa, a sessão de serviço vai para a opção de núcleos e o Slurm recusa job que pede GPU; a de pessoa com `gpus > 0` dá `422` |
| 9.4 | trem.API migrada da `trem-llm` para a sessão de serviço (no trem.API, com a imagem da trem.ia publicada no ghcr e convertida pelo digest) | conversa com *streaming* pela entrada local; sessão de 1 h fecha antes se ociosa; a trem trata espera e fim |

---

## Primeiros passos amanhã

1. Criar o repositório `serverScripts.INFRA` no GitHub (privado) e subir a branch de documentação.
2. Criar `main` e `develop` e abrir o PR de documentação.
3. Fechar o PR #15 do serverScripts sem merge, com link para este repositório (o plano passou a
   morar aqui).
4. Fechar as decisões da fase 0 e começar o PR 0.1.
