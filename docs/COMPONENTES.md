# serverScripts.INFRA: componentes

Uma seção por container ou imagem. Para cada um: o que é, imagem, configuração, privilégios,
volumes, saúde e como é testado. Redes e perfis estão em [`ARQUITETURA.md`](ARQUITETURA.md).

Legenda de privilégios: **nenhum** = usuário não root, sistema de arquivos somente leitura,
`cap_drop: ALL`, `no-new-privileges`. Exceções estão justificadas.

---

## Entrada

### `edge` (Caddy)
- **Imagem:** `caddy` oficial com o módulo DNS da Cloudflare (build próprio em `images/caddy/`).
- **Faz:** termina o HTTPS dentro da VM, na porta 8443 (sem root); roteia `/v1/*` para
  `scripts-api:8000` e `/hub/*`, `/user/*` para o proxy do `jupyterhub:8000`. O resto, inclusive
  `/internal/*` da API, responde 404.
- **Entrada local** (plano 5.10): `LOCAL_HOST:8444`, publicada só em `LOCAL_ENTRY_ADDR` (o
  endereço da VM na rede do libvirt), para serviços do servidor físico. Atende só
  `/v1/services` e `/v1/services/*` (repassados sem buffer: respostas em *streaming*); todo o
  resto responde 404. Mesmos cabeçalhos, TLS e filtros de log da entrada pública.
- **Config:** `deploy/config/Caddyfile`. Certificado por DNS-01 com token restrito à zona.
  Cabeçalhos: HSTS, `X-Content-Type-Options`, `Referrer-Policy`, sem `Server`. Os logs (acesso e
  erro) guardam de `/user/*` só `/user/<nome>/` e cortam a query de toda URL
  (`files?path=...`): nenhum nome de arquivo de projeto.
- **Privilégios:** nenhum (`cap_drop: ALL`, sistema de arquivos só leitura; o binário oficial
  perde o `cap_net_bind_service`). **Volumes:** dados de certificado (`/srv/exec/caddy`, dono 996).
- **Saúde:** `/healthz` no site público e em `http://127.0.0.1:8080` (healthcheck do Docker).
  **Testes:** `images/caddy/smoke.sh` (CA própria do Caddy no lugar do DNS-01); e2e acessa API e
  hub por ele.

### `edge-tunnel` (Newt do Pangolin)
- **Imagem:** `fosrl/pangolin-cli` (fixada por digest), em modo site.
- **Faz:** abre o túnel até a VPS e entrega a conexão TCP do Resource ao `edge:8443`.
- **Rede:** só `edge_net` e `egress_net`. Não alcança nenhum outro serviço.
- **Segredo:** id e segredo do site do Pangolin.

---

## Controle

### `scripts-api` e `scripts-worker`
- **Imagem:** `ghcr.io/didiprojects/serverscripts.api` (repositório serverScripts.API), versão
  fixada no `.env`. Mesma imagem, comandos diferentes.
- **Config:** variáveis em `deploy/.env` e segredos em `/run/secrets` (ver o `ARQUITETURA.md` da
  API, seção 11).
- **Privilégios:** nenhum. Precisa do socket do `storage-gateway` montado.

### `scripts-db` (Postgres 16)
- **Imagem:** `postgres:16` oficial.
- **Config:** `btree_gist` e `pgcrypto` criados pela primeira migração da API; papéis
  `scripts_owner` (migrações) e `scripts_app` (aplicação).
- **Volumes:** `/srv/exec/db/postgres`. **Backup:** `pg_dump` antes do restic.

### `openbao`
- **Imagem:** `openbao/openbao:2.7.3` oficial (fixada por *digest*), só na `control_net`.
- **Faz:** guarda as chaves gocryptfs dos projetos (KV v2 em `exec-keys/projects/<slug>`), lidas e
  escritas só pela scripts-api (decisão de 2026-11-27).
- **Config (`deploy/config/openbao/`):** armazenamento integrado (raft, um nó; o OpenBao 2 não tem
  mais o backend em arquivo) em `/srv/exec/openbao`, no disco cifrado. Política `scripts-api.hcl`:
  criar, ler e destruir chaves de projeto; nunca listar.
- **Inicialização (uma vez):** `infra/openbao-setup.sh` inicializa, habilita o KV e o AppRole,
  grava o *secret id* em `secrets/openbao_secret_id`, mostra o *role id* para o `.env` e a chave
  de *unseal* para o gerenciador de senhas (nunca gravada no servidor), e revoga o token root.
- **Depois de cada boot:** o `unlock.sh` pede a chave de *unseal*. O `bao` só aceita a chave por
  terminal ou argumento: um shell dentro do container a lê do stdin e a passa ali, onde nenhum job
  ou sessão enxerga.

### `storage-gateway` (próprio, `services/storage-gateway/`)
- **Linguagem:** Python (biblioteca padrão), HTTP sobre socket unix (`/run/storage-gateway/gw.sock`,
  volume `storage_gw`, montado só pela `scripts-api`). Sem rede (`network_mode: none`).
- **Operações** (`POST /v1/<op>`, JSON com `project`, `person` e os campos da operação):
  `list` (`path`), `mkdir` (`path`), `rename` (`path`, `new_name`, mesma pasta), `move` (`paths`,
  `to`), `delete` (`paths`), `upload_open` (`upload_id`, e `dest` + `length`: guardados junto do
  envio, dentro do projeto, porque a scripts-api não guarda nomes de arquivo e o tus só manda o nome
  na criação; o destino ocupado falha já aqui), `upload_status` (quanto chegou), `upload_append`
  (`?project=&person=&upload_id=&offset=`, o corpo são os bytes), `upload_commit` (`upload_id`;
  `sha256` opcional; responde o tamanho e o `sha256` calculado; nunca sobrescreve),
  `upload_abort`, `usage`, `destroy` (`confirm` = o slug; projeto sem pasta: `404 not_found`). **Não existe** `read`. Respostas `{"ok": true, ...}` ou
  `{"ok": false, "error": "<código>"}`, nunca com caminho.
- **Como age como a pessoa:** confere por NSS (`sssd`) que a pessoa está no grupo
  `exec-proj-<slug>` e que a pasta do projeto é desse grupo; então a operação roda num processo
  filho com `setpriv --reuid --regid --groups=<gid do projeto> --no-new-privs` (`ops.py`): o kernel decide o que
  ela pode tocar, como numa sessão. Só o `destroy` roda como root.
- **Caminhos:** relativos ao projeto, percorridos componente a componente com `O_NOFOLLOW`: um link
  simbólico criado numa sessão (`ln -s / x`) nunca é seguido. Recusa absolutos, `..`, `.`,
  componentes vazios, caracteres de controle, nomes acima de 255 bytes e a pasta interna
  `.uploads` (onde ficam os envios em andamento, fora da listagem).
- **Capacidades:** `cap_drop: ALL` e só `SETUID`, `SETGID` (o `setpriv`), `DAC_OVERRIDE` e `FOWNER`
  (o `destroy`, que apaga arquivos de todos os membros), `CHOWN` (o `create`) e `SYS_ADMIN` com
  `/dev/fuse` (o gocryptfs), com o perfil AppArmor padrão desligado só neste container (ele recusa
  montagens). `/srv/exec/projects` precisa deixar todos atravessarem (`0755`); cada pasta de
  projeto (`2770 root:exec-proj-<slug>`) decide o resto.
- **gocryptfs (4.2):** cada projeto em `/srv/exec/projects/<slug>` é texto cifrado (nomes e
  conteúdo). Para cada operação, o gateway o abre num ponto do próprio tmpfs (`/run/gw-mnt`, nunca
  no volume do socket) com a chave que a scripts-api manda no cabeçalho `X-Project-Key` daquela
  chamada, e fecha ao terminar; `-sharedstorage`, porque uma sessão pode estar com ele aberto.
  Chave errada: `403 bad_key`; projeto cifrado sem chave: `422 key_required`. `usage` e `destroy`
  trabalham no texto cifrado, sem chave. `create` (como root) cria a pasta do grupo, cifrada com a
  chave, com a raiz em texto claro `2770 root:exec-proj-<slug>`. Sem rede, o gateway não pede a
  chave a ninguém: ela chega com o pedido da API, que é quem fala com o OpenBao.
- **Cotas (4.4):** `create` recebe `quota_bytes` (obrigatório) e, antes de o gocryptfs escrever
  qualquer coisa, marca a pasta com o *project id* do XFS igual ao gid do grupo, com herança, e
  aplica o limite rígido (`quotactl_fd` na própria pasta: sem dispositivo de bloco no container,
  sem `xfs_quota`). Tudo o que entra no projeto, por envio ou por sessão (o gocryptfs do nó grava
  na mesma pasta), conta no mesmo limite; a escrita que passa dele falha com `ENOSPC`, que o
  gateway devolve como `507 no_space`. `quota` (como root; `project` e, opcional, `quota_bytes`)
  devolve `used` e `limit` como o XFS conta e, com `quota_bytes`, troca o limite antes (o admin
  mudando a cota); o que já passou de um limite reduzido fica, só as escritas novas falham.
  `PROJECT_QUOTAS=off` só onde a pasta não é XFS com `prjquota` (pilha do teste da fila): em
  produção, um projeto sem cota ficaria sem limite, então o `create` falha (`500 io_error`).
  Sem `CAP_FSETID`, a ordem importa: o XFS apaga o setgid ao receber o *project id*, e o `chmod`
  do root também, quando a pasta já é de um grupo que não é o dele; por isso `create` marca o
  projeto, aplica `2770` e só então troca o grupo (o `chown` de diretório mantém o setgid).
- **Privilégios (exceção):** precisa de `SETUID`, `SETGID` e `/dev/fuse` com `SYS_ADMIN` para o
  gocryptfs. Sem rede: só o socket unix.
- **Logs:** operação, projeto, uid, resultado, tamanho, `sha256("<slug>/<caminho>")`; nunca o nome.
- **Testes:** `services/storage-gateway/test_gateway.py`, como root na imagem com pessoas e grupos
  de verdade (`setpriv` e permissões do kernel reais), com as capacidades do Compose e os projetos
  num XFS com `prjquota` de verdade (o `smoke.sh` monta um arquivo em loop por um container
  auxiliar privilegiado): organizar e enviar como a pessoa, envios
  com offset e checksum, quem não é membro, caminhos, links simbólicos, a pasta `0700`, nenhuma
  leitura e logs sem nomes, `destroy`, escrita parando na cota e a troca do limite. Passo 17 do teste da fila, com as pessoas do LDAP pelo
  `sssd`. O gocryptfs entra no 4.2.

### `ldap-outpost`
- **Imagem:** outpost LDAP oficial do authentik (`ghcr.io/goauthentik/ldap`), fixada por digest e
  na mesma versão do authentik (trem.AUTH, `compose.yml`).
- **Faz:** expõe os usuários e grupos do authentik por LDAP dentro da VM (`ldap-outpost:3389`, só
  na `control_net`). Fala com `AUTHENTIK_URL` pela `egress_net`.
- **No authentik:** provider, aplicação, outpost e conta de bind `exec-sssd` vêm do blueprint
  `blueprints/serverscripts.yaml` do trem.AUTH.
- **Segredo:** token do outpost (`ldap_outpost.token`, copiado da tela *Outposts* do authentik), lido
  pelo próprio processo; nunca no `.env`.

### `sssd`
- **Imagem:** própria (`images/sssd/`), Ubuntu + `sssd-ldap`.
- **Faz:** lê o LDAP do outpost e serve `nss`/`pam` pelo socket em `/var/lib/sss/pipes`,
  compartilhado com `slurm*`, `jupyterhub` e `storage-gateway`.
- **Config:** `deploy/config/sssd.conf.tmpl` com filtro de grupos `exec-proj-*` e cache curto (60 s)
  para membros novos aparecerem rápido.

---

## Fila (Slurm)

Uma imagem só (`images/slurm/`), Ubuntu + Slurm 26.05 compilado + Apptainer, usada em quatro
papéis.

| Container | Papel | Notas |
|---|---|---|
| `slurmctld` | controlador | `slurm.conf` gerado no boot com CPUs e memória da VM; `PrologSlurmctld`/`EpilogSlurmctld` (`job-event.sh`, na imagem) avisam a API do início e do fim de cada job, assinados com a chave HMAC interna; nunca falham (prólogo com erro devolveria o job à fila) |
| `slurmdbd` + `mariadb` | contabilidade | fair-share, histórico de uso; MariaDB oficial |
| `slurmrestd` | API REST | `auth/jwt`; só na `control_net`; usado só pela API |
| `slurmd` | nó de execução | roda sessões, preparações e lotes de IA |

**Configuração principal (`deploy/config/slurm/`):**
- partições: `ide` (sessões), `prep` (preparação de pacotes), `llm` (IA), `svc` (sessões de
  serviço, só `normal`, até 12 h);
- QoS: `alta`, `normal`, `fundo`; `PreemptType=preempt/qos`, `PreemptMode=REQUEUE`, `fundo`
  preemptável por `alta` e `normal`, `GraceTime` para o lote salvar o progresso;
- limites por sessão e por pessoa via QoS (valores da decisão 12.15), editados pela API;
- memória presa aos núcleos nas partições `ide` e `prep` (`DefMemPerCPU` = `MaxMemPerCPU` =
  `NODE_MEMORY_MB / NODE_CPUS`, decisão 12.22), para a reserva garantir também a memória;
- `SelectType=select/cons_tres`, `cgroup.conf` com `ConstrainCores`, `ConstrainRAMSpace`;
- GPU como GRES (`GresTypes=gpu`, `gres/gpu` na contabilidade): o nó só ganha `Gres` e
  `gres.conf` com `NODE_GPUS` acima de 0, aplicado pelo `entrypoint.sh` depois de renderizar o
  template. Com 0 (hoje), o Slurm recusa job que pede GPU;
- `AuthAltTypes=auth/jwt` com a chave em segredo; `munge` para o tráfego interno.

**`slurmd` (exceção de privilégios): container `privileged`.** É o nó de execução, que num
cluster comum roda como root direto na máquina: precisa de cgroups v2 delegados, nftables por
usuário, o iniciador setuid do Apptainer (namespaces de montagem e dispositivos `loop` para o
`.sif`) e `/dev/fuse` (gocryptfs). Medido no CI (PR 2.2): com só `SYS_ADMIN`/`NET_ADMIN`, o
Apptainer não cria o container da sessão. Compensações: não tem portas expostas, fica numa rede
interna, as sessões rodam isoladas pelo Apptainer como a pessoa, e a VM isola do resto do
servidor.
O prólogo e o epílogo (`images/slurm/session-prolog.sh`, `session-epilog.sh`) são os únicos
scripts que rodam como root por sessão. Para um job (sessão ou preparação) de projeto cifrado, o
prólogo pede a chave à scripts-api (`project-key.py`: `POST /internal/projects/<slug>/key` com
`{"job_id"}`, assinado com a chave HMAC interna; a API só responde para um job vivo daquele
projeto) e a passa ao gocryptfs por um pipe, nunca por arquivo, ambiente ou linha de comando,
que os processos dos jobs no nó conseguem ler. O projeto aberto fica em `/srv/exec/mnt/<job>`,
a home da sessão; o epílogo fecha. Sem chave, o prólogo não falha (drenaria o nó): o job encontra
o projeto fechado e para sozinho.

**Testes:** e2e de sessão, limites e preempção.

---

## Sessões

### `jupyterhub`
- **Imagem:** própria (`images/jupyterhub/`): JupyterHub + `batchspawner` +
  `configurable-http-proxy`.
- **Config (`deploy/config/jupyterhub_config.py`):**
  - login OIDC pelo authentik (mesmo provedor da API);
  - `named_servers` ligado; nome do servidor = slug do projeto;
  - spawner lê `user_options` (IDE, núcleos, tempo, reserva, início, QoS, conta; a memória vem da
    partição, decisão 12.22) e monta o script do job;
  - **encerramento por ociosidade do hub desligado** (a regra de inatividade é da API);
  - token de serviço da API com escopos `servers`, `read:users`, `read:servers`, `admin:servers`.
- **Privilégios:** nenhum.
- **Testes:** e2e de sessão.

### Imagens dos IDEs (`images/ide-*`)

| Imagem | Contém |
|---|---|
| `ide-rstudio` | R 4.5, RStudio Server (open source), `jupyter-rsession-proxy`, Quarto, `pak`, Git, gcc/gfortran/make, GDAL/PROJ/GEOS, libs de sistema comuns do CRAN |
| `ide-jupyter` | Python 3.12, JupyterLab, IRkernel (R), `uv`, Git, gcc, Quarto |
| `ide-vscode` | `code-server` (pelo `jupyter-server-proxy`), R, Python, Node 24, Git, gcc, Quarto |
| `ide-terminal` | só a linha de comando: `ttyd` 1.7.7 (pelo `jupyter-server-proxy`) com `tmux`, R 4.6.2, Python, Git, gcc |

Feito na fase 2, sempre na versão mais nova: R 4.6.2 com RStudio 2026.11.0 (rocker, Ubuntu 26.04,
fixado por *digest*), JupyterLab 4.6.6 sobre Ubuntu 24.04, code-server 4.146.0 sobre R 4.6.2. Quarto,
Node, IRkernel, `uv` e as libs do CRAN entram com a fase 3, junto com a origem dos pacotes.

Todas:
- com o lado do servidor do JupyterHub em `images/ide-common` (versão igual à do hub);
- RStudio, VS Code e o terminal atrás do servidor do JupyterHub, **em socket Unix, nunca em porta
  TCP**: as sessões dividem a rede do nó e esses IDEs não têm login próprio (quem autentica é o
  hub). O `ttyd` só usa socket Unix com caminho terminado em `.sock`, então a imagem dá o próprio
  caminho, num diretório privado (0700), em vez do do proxy;
- no terminal, o shell roda dentro do `tmux`: fechar a aba não para o que está rodando, e abrir de
  novo volta à mesma tela;
- configuração só da imagem (`JUPYTER_CONFIG_DIR=/etc/jupyter`, `PYTHONNOUSERSITE=1`): um
  `~/.jupyter` na pasta do projeto não desfaz as travas;
- configuradas para o espelho ou proxy de pacotes (`.Rprofile`, `pip.conf`, `.npmrc`);
- com git direto para o remoto (desde 2026-12-03): repositórios públicos pela internet da sessão,
  quando a pessoa a liga; privados com a credencial da própria pessoa (token do GitHub), guardada
  só em memória durante a sessão (`credential.helper=cache`), nunca na `.ide`, que todo membro do
  projeto vê; endereços SSH viram HTTPS. Sem internet, nenhum remoto é alcançado;
- com o que é de uma pessoa só fora da home compartilhada (`.ide`): a pasta de execução do Jupyter
  (`JUPYTER_RUNTIME_DIR`) e o socket do cache de credenciais do git ficam no `/tmp` da sessão,
  privado do job; o histórico do bash é um arquivo por pessoa (`.bash_history.<usuário>`). Em
  2026-12-03, a pasta de execução do Jupyter (0700) do primeiro membro derrubava a sessão de todos
  os outros, em qualquer IDE;
- com aviso de fim de sessão e de inatividade (decisão 12.23 do plano): o job escreve o aviso em
  `/run/exec/notice` e cada IDE o mostra (extensão no JupyterLab e no VS Code, `Rprofile.site` no
  RStudio, linha em todo terminal);
- com o tempo de CPU medido de fora: a cada 30 s o `slurmd`, como root, grava o `usage_usec` do
  cgroup de cada job em `/srv/exec/activity/<job>.json` (`session-activity.sh`), que a
  `scripts-api` lê só leitura para a inatividade; a sessão não alcança essa pasta;
- bibliotecas instaladas em `~/.libs/<runtime>` (na pasta `.ide` do projeto), não na imagem;
- com os arquivos do próprio IDE fora da vista: a home da sessão é a pasta `.ide` do projeto
  (`/home/<projeto>/.ide`), e o IDE abre na raiz do projeto (`EXEC_PROJECT_DIR`). Caches,
  configurações, extensões, histórico do terminal, a biblioteca `.libs` e as cópias de segurança
  dos notebooks (`exec_checkpoints`, em vez de um `.ipynb_checkpoints` em cada pasta) ficam em
  `.ide`: criptografados com o projeto, guardados entre sessões, e o portal não mostra a pasta.
  Na raiz fica só o que a pessoa fez (antes, cada IDE espalhava `.cache`, `.config`, `.jupyter`,
  `.local`, `.vscode-oss-shared`... ali).

**Download desligado (roadmap 2.5).** O que cada IDE permite fechar, e o que fica:

| Onde | Fechado | Como |
|---|---|---|
| Servidor do JupyterHub (todos os IDEs) | `/files/`, `/nbconvert/`, `/view/`; `/proxy/` (serviria qualquer coisa iniciada no terminal) | extensão `exec_guard` |
| JupyterLab | comandos "Download" do menu e do navegador de arquivos | `labconfig/page_config.json` |
| RStudio | download no painel Files; publicar (RPubs, Connect) | `rsession.conf`: `allow-file-downloads=0`, `allow-publish=0`, `allow-external-publish=0` |
| VS Code | "Download..." no explorador | `code-server --disable-file-downloads` |
| Terminal | transferência pelo navegador (trzsz, zmodem) | desligada por padrão no `ttyd`; nenhuma opção a liga |

Fica aberto, por natureza: o que aparece na tela (copiar, imprimir, *print screen*) e a API de
conteúdo do Jupyter, pela qual os editores leem os arquivos. Por isso só membros do projeto abrem
sessões. Envio de arquivos (upload) continua liberado.

### Biblioteca do projeto (`~/.libs`, em `.ide/.libs`)
O que um projeto instala fica nele, para as próximas sessões, nunca na imagem (só leitura):
- **Python:** venv em `~/.libs/python/<versão>`, criado no primeiro uso (`project-venv`); o
  terminal o ativa (`libs.bashrc`) e o JupyterLab só oferece o kernel "Python (projeto)", que
  roda dele. O ambiente do servidor (`/opt/ide`) continua fora do alcance do projeto.
- **R:** `R_LIBS_USER=~/.libs/r/<versão>` (`Renviron.site`), primeiro no `.libPaths()`.
- **npm:** instalações globais em `~/.libs/node` (`NPM_CONFIG_PREFIX`). Todas as imagens
  trazem o Node LTS em `/opt/node`, com versão e checksum fixados no `ide-common/install.sh`.

### Preparação de pacotes (`images/slurm/prep.sh`)
- **O que é:** o script do job que a scripts-api submete como a pessoa, na partição `prep`, antes
  de a sessão abrir. Não é um container: roda a **mesma imagem do IDE** pedido, com uma home vazia
  só com `.libs/` do projeto montado (nenhum dado), e o firewall das sessões deixa só os espelhos.
- **Entrada (ambiente do job):** `PREP_PROJECT`, `PREP_SESSION`, `PREP_IDE`, e as listas
  `PREP_R`, `PREP_PYTHON`, `PREP_NODE` (separadas por espaço). Nomes inválidos (ou que um
  instalador leria como opção) viram falha do pacote, nunca argumento.
- **Instalação:** `exec_prep.py`, na imagem: um pacote por vez (`install.packages`, `pip` no
  venv, `npm --global`), o que já está instalado fica. No JupyterLab, `ipykernel` entra sempre.
- **Saída:** em `/srv/exec/prep-logs/<projeto>/`, pasta do grupo do projeto, criada pela
  plataforma com a pasta do projeto: `<sessão>.json`, reescrito a cada pacote
  (`{"state": "running" | "done" | "partial" | "failed", "total", "installed", "failed":
  [{"runtime", "package", "reason"}]}`), e `<sessão>.log` (a saída do job, que a API indica no
  `--output`): nomes de pacotes e mensagens dos instaladores.
- Diferença do plano: R usa `install.packages` (binários do P3M pelo espelho), sem `pak`; versão
  fixa só em Python (`==`) e npm (`@`).

---

## Saída para a internet

### `pkg-proxy`
- **Espelhos internos** (decisão 12.24 do plano), em toda sessão, com ou sem internet:
  - `devpi` para o PyPI;
  - `verdaccio` para o npm;
  - cache `nginx` para CRAN / Posit Package Manager (arquivos estáticos).
- Por construção não aceitam envio: publicar um pacote com os dados é impossível, sem inspeção TLS
  nem CA interna nas imagens.
- Os IDEs já vêm apontados para eles (`pip.conf`, `.npmrc`, `Rprofile.site`).
- **Registro:** cada requisição aos espelhos vira registro para `POST /internal/egress/events`,
  pelo `egress-log`: origem pública (`pypi.org`, `registry.npmjs.org`, `p3m.dev`), método, bytes e
  decisão (tentativa de publicar = `blocked`, motivo `method`). Nunca o caminho nem o pacote, e
  sem sessão: todas chegam a `pacotes` pelo mesmo endereço do nó.

### `git-gateway` (próprio, `services/git-gateway/`)

> **Fora de uso desde 2026-12-03:** as sessões não são mais desviadas para ele (git direto, acima),
> e a gerência de repositórios vinculados por projeto foi abandonada por ora. O serviço continua
> no Compose até ser retirado.

- **Faz:** Git por HTTP inteligente para as sessões (`http://git-gateway:8082/github.com/<dono>/
  <repo>.git`, porta liberada no firewall do nó), só com os repositórios vinculados ao projeto.
  Nas imagens, `/etc/gitconfig` reescreve `https://github.com/` (e `git@github.com:`) para o
  gateway: a pessoa clona o endereço de sempre.
- **Que sessão é:** o token por job do `Prolog` (volume `session_tokens`, com o projeto da conta
  `proj-<slug>`), que o helper de credencial da imagem (`git-credential-exec`) lê de `/run/exec`.
  O gateway lê os tokens como grupo 13, o mesmo do `egress-proxy`.
- **Como:**
  - cada pedido atualiza antes o espelho do projeto (`/srv/exec/git-gateway/mirrors/<projeto>/
    <dono>/<repo>.git`, no disco criptografado) a partir do GitHub, e o `git http-backend` serve
    dele; vínculo `read` não aceita push;
  - `push`: o *pre-receive* (`hooks/pre-receive`) olha só o que o push traz e recusa arquivo com
    extensão de dados, arquivo acima de 2 MB e push acima de 10 MB (padrões; o admin muda pela
    API); aprovado, envia ao GitHub de dentro do hook (`--atomic`, `--force-with-lease` com o que o
    espelho viu), e só então o espelho aceita: nada que o GitHub recusou fica no espelho. A pessoa
    vê o motivo no terminal, com os nomes dos arquivos dela; o registro não tem nomes.
  - credencial: GitHub App (`GIT_UPSTREAM_MODE=github-app`, `GITHUB_APP_ID`, chave privada no
    *secret* `git_upstream.credential`): um token de instalação por dono, guardado até perto de
    vencer; ou um token fixo (`token`, usado nos testes). Vai ao Git só como cabeçalho, por
    `GIT_CONFIG_*`, nunca em linha de comando ou URL.
- **Registro:** job, repositório, `fetch`/`push`, bytes, arquivos e commits do push, decisão e
  motivo (`not linked`, `read only`, `data file`, `file size`, `push size`, `upstream`), pelo
  `egress-log` (`git.sock`).
- **API própria** (para a scripts-api, `control_net`, porta 8083, `Authorization: Bearer` com o
  *secret* `git_gateway.token`): `PUT /v1/links/<projeto>/<dono>/<repo>` (`{"mode": "read" |
  "read_write"}`; confere antes que a credencial da plataforma alcança o repositório, senão
  `422`), `GET /v1/links/<projeto>`, `DELETE` (apaga o espelho), `GET`/`PUT /v1/limits`.
- **Fora, por enquanto:** repositórios públicos não vinculados só para leitura; credencial no
  OpenBao (fase 4.3).
- **Testes:** `services/git-gateway/test_gateway.py` (GitHub falso local), rodado na imagem pelo
  `smoke.sh`; passo 16 do teste da fila.

### `egress-proxy`
- **Faz:** internet livre para as sessões de projetos que o admin liberou (decisão 12.24 do
  plano), só por `CONNECT` e HTTP comum, sem abrir o HTTPS.
- **Quem passa:** só o cgroup do job de uma sessão de projeto liberado. A API manda
  `user_options.internet`; o hub põe o job na partição `ide-net` (mesmos limites da `ide`) e
  passa `HTTPS_PROXY` à sessão; o loop do `slurmd` reconstrói a cada 30 s a cadeia `internet` do
  `session-firewall.nft`, com uma regra `socket cgroupv2` por job dessa partição. Outro job da
  mesma pessoa, sem internet, não alcança o proxy. A pessoa não tem como se marcar: só a API
  submete sessões.
- **Que job é:** o `Prolog` do nó gera um token aleatório por sessão (partições `ide` e
  `ide-net`) e o deixa em `/run/exec-notice/<job>/token` (o hub monta
  `http://job<id>:<token>@egress-proxy:3128`) e no volume `session_tokens`, que o proxy e o
  `git-gateway` leem. O `job-auth.pl` (helper de autenticação do Squid)
  confere; o `Epilog` apaga. Token errado é recusado (`407`) e registrado sem job. O firewall
  continua sendo quem decide quem alcança o proxy; o token só diz qual job é.
- **Imagem:** `ubuntu/squid` (Squid 7.2, fixado por *digest*), rodando o `squid-gnutls` direto,
  sem o pebble da imagem, para o registro chegar ao `docker logs`; como o usuário `proxy`
  (13:13), o grupo que lê os tokens.
- **Registro:** job, domínio, método, bytes enviados e recebidos, decisão; nunca o caminho. Vai ao
  `docker logs` e, pelo `log-forward.pl` (`logfile_daemon`), ao `egress-log`.

### `egress-log` (próprio, `images/egress-log/`)
- **Faz:** leva os registros da camada de saída à API (roadmap 3.5). `pkg-proxy` (syslog do
  nginx) e `egress-proxy` mandam um datagrama por requisição aos sockets Unix do volume
  `egress_log`; ele manda lotes assinados (HMAC, `internal_hmac.key`) a cada 5 s para
  `EGRESS_EVENTS_URL`.
- **API fora:** o lote fica na fila e volta na rodada seguinte; a fila tem limite (20 000
  registros), e o que sai dela é contado no log. Coletor parado perde os registros desse tempo; os
  proxies nunca esperam por ele.
- **Rede:** só `control_net` (a API). Sem internet, sem `compute_net`.
- **Testes:** unitários em `images/egress-log/test_egress_log.py`, rodados na própria imagem pelo
  `smoke.sh`.

---

## IA em lotes

### `images/llm`
- `llama-server` (llama.cpp) com o modelo montado só leitura de `/srv/exec/models`.
- Roda como job na partição `llm`, QoS `fundo`, sem projeto montado e **sem rede** (nem a camada de
  saída). Entrada e saída por `/srv/exec/llm/<lote>/`.
- Ao receber `SIGTERM` (preempção), grava o progresso e sai dentro do `GraceTime`.

### Sessões de serviço (`images/slurm/service-run.sh`)
- Job que a `scripts-api` submete como `scripts-svc` na partição `svc`, classe `normal`, com o
  período pedido como limite de tempo (plano 5.10).
- Roda `/srv/exec/images/services/<digest>.sif` com `apptainer run --containall`, sem projeto e
  sem saída, com `HOST`, `PORT` (`21000-21999`, escolhida pela API) e os modelos pedidos de
  `/srv/exec/models` em `/models/<nome>`, só leitura. Com um só modelo (a opção do admin nomeia
  um), a imagem recebe o nome em `MODEL_FILE`, por cima do que veio nela: trocar o modelo é mudar
  a opção, sem reconstruir a imagem. Confere cada variável antes de chamar o Apptainer.
- Com `SERVICE_GPUS` acima de 0 (a opção com GPU que a API escolheu), roda com `--nv`: o driver
  NVIDIA do nó, limitado pelo Slurm às GPUs do job.
- O `.sif` vem de `infra/service-image.sh`, que baixa a imagem do `ghcr.io/didiprojects` pelo
  digest e só converte (como os IDEs).
- Só a `scripts-api` alcança a porta (firewall do nó, ARQUITETURA 3.1).

---

## Operação

### `restic` (perfil `backup`)
- **Imagem:** `restic/restic` oficial, com agendamento diário.
- **O quê:** `pg_dump` do Postgres, `mariadb-dump` do MariaDB, `/srv/exec/projects` (já cifrado
  pelo gocryptfs), `/srv/exec/openbao`, configurações.
- **Para onde:** destino fora do servidor (a definir: disco externo, outro equipamento, nuvem).
- **Retenção:** 30 dias, igual à dos projetos.
- **Chave:** guardada fora da VM.
