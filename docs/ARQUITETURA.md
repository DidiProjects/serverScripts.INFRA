# serverScripts.INFRA: arquitetura da infraestrutura

Como a plataforma é montada dentro da VM. O porquê das escolhas de produto está em
[`plano/ARQUITETURA.md`](plano/ARQUITETURA.md); cada container está detalhado em
[`COMPONENTES.md`](COMPONENTES.md).

---

## 1. Host e VM

| Camada | Hoje | Observação |
|---|---|---|
| Servidor físico | Dell PowerEdge T630, 1× Xeon E5-2680 v4 (14 núcleos / 28 threads), 128 GB, SSD 480 GB, HDD 1,8 TB (PERC H730) | o mesmo que roda mídia, torrent e serviços do trem |
| Hipervisor | KVM/libvirt no Linux do servidor | a VM é a fronteira de confiança (não divide kernel com o resto) |
| VM `server-scripts` | Ubuntu Server 24.04 LTS, **24 vCPUs, 108 GB** desde 2026-12-04; o Slurm dá 22 núcleos e 103334 MB às sessões (4697 MB por núcleo), o resto fica com os serviços da VM | o servidor fica com mídia e trem (~10 GB); o `trem-llm` saiu do servidor e vira lote dentro da VM (fase 8; plano, decisão 12.20) |
| Disco de sistema da VM | 60 GB no SSD | SO, Docker, imagens, cache de `.sif` |
| Disco de dados da VM | 300 GB em `qcow2` no HDD (cresce conforme o uso), **LUKS** | `/srv/exec`: projetos, bancos, OpenBao, logs |
| Swap da VM | 8 GB no disco de sistema | evita OOM do host; não substitui memória |

A VM é criada por `infra/cloud-init.yaml` e preparada por `infra/bootstrap.sh`, os dois
idempotentes. Em outro servidor, só mudam os tamanhos no `.env`.

**Destravar o disco depois de um reboot:** a chave LUKS **não fica no servidor**. Depois de um
reboot, o admin roda `infra/unlock.sh` por SSH (pelo Tailscale), digita a frase e os serviços
sobem. Enquanto isso, a plataforma fica fora do ar, e é o preço de a chave não morar no disco.
O mesmo script faz o *unseal* do OpenBao, com a chave guardada no disco cifrado (plano, decisão 12.19).
Clevis + Tang (destravamento automático por um segundo equipamento da rede) foi descartado por ora.

---

## 2. Visão por dentro

```
                         internet
                            │  (só saída: proxies; só entrada: túnel do Pangolin)
 ┌──────────────────────────┼──────────────────────────────────────────────────────────┐
 │ VM server-scripts        │                                                          │
 │                          │                                                          │
 │  edge_net   [edge-tunnel]──[edge (Caddy)]                                           │
 │                                  │                                                  │
 │  front_net             [scripts-api]  [jupyterhub: proxy + hub]                     │
 │                             │   │              │                                   │
 │  control_net  [scripts-worker] [scripts-db] [openbao] [slurmctld] [slurmrestd]      │
 │               [slurmdbd]──[mariadb]  [ldap-outpost]   [storage-gateway]            │
 │                                              │                 │                   │
 │  compute_net  [slurmd + Apptainer] ──────────┘ (slurm)         │ /srv/exec          │
 │                 │  sessões de IDE, preparação, IA              │                   │
 │                 │  (só alcançam hub e camada de saída)         │                   │
 │  egress_net   [pkg-proxy] [git-gateway] [egress-proxy] ──► internet                │
 │                                                                                    │
 │  sssd: socket compartilhado (nss/pam) com slurm*, jupyterhub, storage-gateway      │
 │  /srv/exec (LUKS): projetos (gocryptfs), bancos, OpenBao, cache, logs              │
 └────────────────────────────────────────────────────────────────────────────────────┘
```

Do servidor físico há uma segunda entrada, só para serviços dele: o `edge` publica
`LOCAL_HOST:8444` no endereço da VM na rede do libvirt e atende ali apenas `/v1/services*`
(plano 5.10; COMPONENTES, `edge`).

---

## 3. Redes

Cada rede é uma rede Docker própria. Um container só entra nas redes de que precisa.

| Rede | Quem está | Para quê |
|---|---|---|
| `edge_net` (interna) | `edge-tunnel`, `edge` | o túnel do Pangolin só enxerga o Caddy |
| `front_net` (interna) | `edge`, `scripts-api`, `jupyterhub` | o Caddy só alcança a API e o hub |
| `control_net` (interna) | `scripts-api`, `scripts-worker`, `scripts-db`, `openbao`, `slurmctld`, `slurmrestd`, `slurmdbd`, `mariadb`, `ldap-outpost`, `jupyterhub`, `egress-log`, `git-gateway` | serviços de controle entre si (o `storage-gateway` não tem rede: só o socket unix, no volume `storage_gw`) |
| `compute_net` (interna) | `slurmd`, `slurmctld`, `jupyterhub`, `pkg-proxy`, `git-gateway`, `egress-proxy`, `scripts-api`, `scripts-worker` | o nó de execução fala com o controlador, o hub alcança os IDEs, as sessões alcançam a camada de saída; o prólogo do nó pede à API a chave do projeto (as sessões não alcançam a API: firewall por uid, seção 3.1) |
| `egress_net` (com saída) | `pkg-proxy`, `git-gateway`, `egress-proxy`, `ldap-outpost`, `edge-tunnel`, `edge` (DNS-01), `scripts-api`, `scripts-worker`, `jupyterhub` | os únicos containers com rota para a internet; a API, o worker, o outpost e o hub (troca do código OIDC) falam com o authentik, e a API com o SMTP, que ficam fora da VM |

"Interna" = rede Docker `internal: true`, sem rota para fora.

### 3.1 Firewall das sessões

As sessões rodam como processos do usuário dentro do container `slurmd`. A rede `compute_net` tem
também o `slurmctld`, que as sessões **não** podem alcançar. Por isso o `slurmd` aplica nftables no
próprio namespace de rede (`images/slurm/session-firewall.nft`, carregado pelo `entrypoint.sh`
antes do `slurmd`; sem as regras, o nó não sobe), filtrando pelo **uid de quem abre a conexão**:

| Origem | Destino permitido |
|---|---|
| uids de sistema (`slurmd`, root, `munge`) | tudo (`slurmctld`, API do hub) |
| uids de pessoas e de serviço (≥ 10000) | loopback (kernels do próprio IDE, resolvedor do Docker), exceto as portas do Slurm e as das sessões de serviço (`21000-21999`); API do hub (`8081`, registro do servidor do IDE); `pkg-proxy` (`pacotes:8080`); `git-gateway` (`8082`); `egress-proxy` (`3128`) só do cgroup de um job da partição `ide-net` (projeto com internet) |
| qualquer outro destino | recusado na hora (TCP reset) |

Na entrada, as portas das sessões de serviço (`21000-21999`, plano 5.10) só aceitam a `scripts-api`,
que faz o repasse, e a `scripts-worker`, que confere a saúde da sessão para marcá-la pronta: o
`entrypoint.sh` põe os endereços delas no conjunto `service_callers` a cada 30 s. Sem resolver os
nomes, o conjunto fica vazio e ninguém entra. Assim nem a sessão de uma pessoa, nem outro serviço,
nem outro container da `compute_net` falam com um serviço sem passar pela API.

O IP do próprio nó também fica fechado: medido no PR 3.1, o tráfego para ele sai pela interface
`lo`, então liberar "a interface de loopback" abriria o `slurmd`; só os endereços `127.0.0.0/8` e
`::1` contam. O teste de dentro da sessão confere `slurmctld`, `slurmd` por nome e por
`127.0.0.1`, e o proxy público do hub.

Efeito colateral medido no CI (PR 3.4): passos `srun` de um job de pessoa não funcionam, porque o
`slurmstepd` liga a saída do passo de volta ao `srun` com o uid da pessoa. Sessões e lotes não usam
`srun`; se um dia precisarem, a porta de retorno do `srun` entra no firewall.

Pela mesma regra, a pessoa nunca fala com o Slurm: o aviso de fim e de inatividade (decisão 12.23
do plano) é escrito como root no nó, numa pasta por job criada pelo `Prolog` do nó.

DNS: hoje as sessões usam o resolvedor do Docker, que conhece só os nomes das redes internas.
O resolvedor próprio, que só conhece os nomes dos proxies, entra com os proxies da fase 3.

---

## 4. Perfis do Compose

| Perfil | Serviços | Quando subir |
|---|---|---|
| `control` | `scripts-api`, `scripts-worker`, `scripts-db`, `openbao`, `slurmctld`, `slurmdbd`, `mariadb`, `slurmrestd`, `ldap-outpost`, `sssd`, `storage-gateway` | sempre |
| `compute` | `slurmd`, `sssd` | sempre (e em cada nó extra, no futuro) |
| `ide` | `jupyterhub` | sempre |
| `egress` | `pkg-proxy`, `git-gateway`, `egress-proxy`, `egress-log` | sempre |
| `edge` | `edge`, `edge-tunnel` | sempre, depois de destravar o disco |
| `backup` | `restic` (tarefa agendada) | sempre |

Em outro servidor que só execute (futuro), sobe só `compute`.

---

## 5. Armazenamento

```
/srv/exec/                         disco de dados, LUKS
├── projects/<slug>/               texto cifrado do gocryptfs (nunca aberto em disco)
├── mnt/                           pontos de montagem decifrados, só durante sessão ou operação
├── prep-logs/<projeto>/           status (<sessão>.json) e log (<sessão>.log) da preparação
├── activity/<job>.json            tempo de CPU de cada job de sessão (root, a cada 30 s), para a inatividade da API
├── slurm-logs/                    logs dos jobs (saída do IDE e do prólogo, sem dados)
├── images/                        cache dos .sif
│   └── services/<digest>.sif      imagens das sessões de serviço, pelo digest
├── models/                        modelos da IA, só leitura
├── llm/<lote>/                    entradas e respostas dos lotes de IA
├── db/postgres/, db/mariadb/      bancos
├── openbao/                       armazenamento do OpenBao
├── git-gateway/                   vínculos, limites e espelhos (mirrors/<projeto>/) do git-gateway
└── pkg-cache/                     cache de pacotes
```

**gocryptfs:** cada projeto é um diretório cifrado. Ele é montado em `mnt/` **só** enquanto uma
sessão está aberta (pelo prólogo do job, no `slurmd`) ou durante uma operação do
`storage-gateway`, com `-sharedstorage` porque os dois podem montar o mesmo projeto ao mesmo
tempo. A chave chega pela API, que a busca no OpenBao, e nunca é gravada em disco.

**Cotas:** o tamanho de cada projeto é medido pelo `storage-gateway` e a API recusa envios acima da
cota. Dentro da sessão, a cota é aplicada por `project quota` do sistema de arquivos (XFS no disco de
dados) sobre o diretório cifrado.

---

## 6. Segredos

- Ficam em `/srv/exec/secrets/` (no disco criptografado), `root:exec-secrets` (gid 9990), modo
  `0440`, e entram nos containers como *Docker secrets* (`/run/secrets/<nome>`). O Compose mantém
  dono e modo do arquivo: quem roda como root lê direto; quem não roda (`scripts-api`, worker e
  migrações, `scripts-db`, `edge`, `ldap-outpost`) recebe o grupo e só enxerga os segredos que
  monta. O `unlock.sh` acerta dono e modo de todos a cada subida.
- Lista: chave do JWT do Slurm, chave `munge`, senha do MariaDB, senhas do Postgres da
  `scripts-api` (`scripts_db_owner.password` para as migrações e `scripts_db_app.password` para os
  processos, em hexadecimal: `openssl rand -hex 24`), chave HMAC
  interna (`internal_hmac.key`, 32 bytes em hexadecimal: `openssl rand -hex 32`), token da API
  do JupyterHub, credenciais do OpenBao (AppRole: `openbao_secret_id`), token de leitura do
  authentik (`authentik_api.token`), token do outpost LDAP (`ldap_outpost.token`), segredo do
  cliente OIDC do hub (`hub_oidc.secret`), token da API do `git-gateway` (`git_gateway.token`), credencial do `git-gateway` (`git_upstream.credential`: chave privada do GitHub App), token da Cloudflare (DNS-01, `cloudflare_dns.token`), segredo do
  site do Pangolin (`pangolin_site.secret`), senha do SMTP (`smtp.password`; vazio se não houver), chave do restic.
- `deploy/.env` só tem valores não secretos (domínios, versões, tamanhos).
- Rotação documentada em [`OPERACAO.md`](OPERACAO.md).

---

## 7. Uma sessão por dentro

1. A API cria o servidor no JupyterHub com os `user_options` (IDE, CPUs, memória, tempo, reserva,
   início).
2. O batchspawner gera o script do job e submete ao `slurmctld` na partição `ide`, como a pessoa.
3. O `slurmctld` aloca CPUs e memória no `slurmd`; o `PrologSlurmctld` avisa a API.
4. O **prólogo** no `slurmd` (root):
   - pede à API a chave do projeto (rota interna, assinada; a API confere que o job é de uma
     sessão em `starting`);
   - monta o gocryptfs do projeto em `mnt/<sessão>`, como a pessoa;
   - prepara o resolvedor e confere as regras de nftables.
5. O job inicia o IDE com Apptainer:
   ```
   apptainer exec --containall --cleanenv --no-mount tmp \
     --bind /srv/exec/mnt/<sessão>:/home/<projeto> --home /home/<projeto> \
     --env HTTPS_PROXY=... --env PIP_INDEX_URL=... \
     /srv/exec/images/ide-rstudio-<versão>.sif  <comando do IDE>
   ```
   O cgroup do job limita CPUs e memória; o Apptainer não vê `/srv`, `/run/munge`, binários do
   Slurm nem o socket do Docker.
6. O IDE registra a porta no hub; o proxy do hub passa a encaminhar
   `/user/<pessoa>/<projeto>/` até ele.
7. No fim (tempo, encerrar, inatividade), o **epílogo** fecha o IDE, desmonta o gocryptfs e o
   `EpilogSlurmctld` avisa a API.

---

## 8. Imagens e versões

- Todas as imagens próprias são construídas no CI deste repositório e publicadas em
  `ghcr.io/didiprojects/serverscripts-<nome>:<sha>` só quando o admin roda o workflow de imagens à
  mão; o merge na `main` leva só a configuração (OPERACAO, seção 3). As de terceiros são fixadas
  por *digest*.
- O `deploy/.env` fixa a versão de cada uma, inclusive `serverscripts.api` e
  `serverscripts.front`.
- As imagens dos IDEs também são convertidas em `.sif` (Apptainer) no primeiro uso e guardadas em
  `/srv/exec/images/`.
- Trivy varre todas as imagens no CI; vulnerabilidade crítica sem correção bloqueia a publicação.

---

## 9. Testes de ponta a ponta

`tests/e2e/` sobe tudo num runner do GitHub Actions (aceita containers privilegiados), com:
- **LDAP e OIDC de teste** no lugar do authentik (por exemplo, `lldap` + `dex`), com pessoas e
  grupos de projeto fixos;
- a imagem da API na versão do `.env`;
- um projeto de teste por pessoa.

| Arquivo | Prova |
|---|---|
| `test_session.py` | cada IDE abre como job; script continua com o navegador desconectado; sessão termina no tempo |
| `test_cross_access.py` | pessoa A não lista, não envia, não monta o projeto de B (API, gateway e de dentro da sessão) |
| `test_terminal.py` | de dentro da sessão: `/srv`, `/run/munge`, `sbatch`, socket do Docker e outros projetos inacessíveis |
| `test_egress.py` | `curl` fora da lista falha; `twine upload` e `npm publish` falham; push para repositório não vinculado e push com `.csv` falham; push permitido é registrado |
| `test_schedule.py` | sessão marcada começa no horário com a fila cheia |
| `test_idle.py` | sessão sem navegador e sem CPU é encerrada; com script rodando, não |
| `test_limits.py` | sessão que passa da memória é contida |
| `test_preemption.py` | sessão `normal` interrompe e devolve à fila um job `fundo` |
