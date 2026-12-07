# serverScripts.INFRA: operação

Como instalar, manter e consertar a plataforma. Os passos 1 a 3 da instalação e o reboot foram
feitos de verdade em 2026-11-25; o restante é o desenho do que os próximos scripts vão fazer.

Quem opera precisa de: acesso SSH ao servidor e à VM (pelo Tailscale), a frase do LUKS, o acesso de
admin no authentik e no Pangolin. **Root na VM é separado do papel de admin da plataforma** e cada
acesso a ele fica registrado (plano, decisão 12.18).

---

## 1. Instalação do zero

O código chega ao servidor e à VM sempre pelo repositório: `git clone` na primeira vez, `git pull`
nas seguintes. Nada é construído no servidor.

1. **No servidor físico:** trazer o repositório e criar a VM.
   ```bash
   git clone https://github.com/DidiProjects/serverScripts.INFRA.git ~/projects/serverScripts.INFRA
   sudo virsh net-list --all       # a rede "default" precisa estar ativa
   sudo SSH_PUBKEY_FILE=~/.ssh/id_ed25519.pub ~/projects/serverScripts.INFRA/infra/create-vm.sh
   sudo virsh domifaddr server-scripts --source lease
   ```
   - `create-vm.sh` baixa a imagem do Ubuntu 24.04 e confere o SHA256, cria o disco de sistema
     (60 GB, SSD) e o de dados (300 GB, HDD) e liga a VM. Tamanhos e caminhos vêm do ambiente
     (`VM_VCPUS`, `VM_MEMORY_MB`, `DATA_DISK_GB`...; padrões da decisão 12.20).
   - Não recria nada: se a VM existe, sai; se sobrou um disco de uma instalação anterior, para.
   - **O primeiro reboot de dentro da VM a desliga** (configuração de instalação do
     `virt-install`). Basta `sudo virsh start server-scripts`; daí em diante reinicia normalmente.
   - Até 2026-12-06 a VM se chamava `exec`. Para renomear uma assim, com ela desligada:
     `sudo virsh shutdown exec`, `sudo virsh domrename exec server-scripts`,
     `sudo virsh start server-scripts` e, na VM, `unlock.sh`. Os discos mantêm os nomes de
     arquivo; a reserva de DHCP é pelo MAC.
2. **Levar os scripts para a VM**, a partir do clone do servidor (a VM não tem acesso ao GitHub):
   ```bash
   ssh ops@<ip> mkdir -p exec-infra
   scp -r ~/projects/serverScripts.INFRA/{infra,deploy} ops@<ip>:~/exec-infra/
   ```
3. **Na VM:**
   ```bash
   cloud-init status --wait            # o primeiro boot ainda instala pacotes
   sudo ~/exec-infra/infra/bootstrap.sh
   df -h /srv/exec && ls /srv/exec
   ```
   - instala swap, Docker e Tailscale;
   - formata o disco de dados com LUKS2: digitar **`YES` em maiúsculas**, depois a frase duas vezes
     e mais uma para abrir. A frase é criada nesse momento: gerar no gerenciador de senhas e salvar
     **antes** de usar; sem ela os dados não se recuperam;
   - cria o XFS com cotas de projeto e a estrutura de `/srv/exec`;
   - deixa o Docker desligado no boot: ele só sobe pelo `unlock.sh`.
   Pode ser rodado de novo: cada passo confere antes de agir, e um disco que já tenha qualquer
   assinatura nunca é formatado.
4. **authentik** (antes dos segredos: três deles nascem aqui). As pessoas usam o token do provider
   `trem` (o mesmo login do trem.FRONT; a scripts-api confere `AUTHENTIK_ISSUER` e
   `SCRIPTS_AUDIENCE=trem` e decide pelos grupos do token, como a trem.API). O resto vem do
   blueprint `blueprints/serverscripts.yaml` do trem.AUTH, aplicado no deploy dele:
   - no trem.AUTH, segredos do GitHub `SERVERSCRIPTS_LDAP_BIND_PASSWORD`,
     `SERVERSCRIPTS_HUB_OIDC_SECRET` e `SERVERSCRIPTS_API_TOKEN` (cada um
     `openssl rand -hex 32`) e a variável `SERVERSCRIPTS_PUBLIC_URL`
     (`https://<PUBLIC_HOST>:<PUBLIC_PORT>`); o deploy do trem.AUTH cria grupo
     `serverscripts:admin`, provider LDAP + aplicação + outpost com a conta de bind `exec-sssd`
     (*uidStartNumber* `10000`, *gidStartNumber* `20000`: pessoas acima de 10000, a faixa do
     firewall das sessões, e os mesmos números que a scripts-api calcula), o cliente OIDC
     `serverscripts-hub` do JupyterHub, o grupo de acesso `serverscripts:user` e a conta
     `scripts-api` com o token da API (lê pessoas e mantém os grupos-espelho dos projetos);
   - à mão: entrar no grupo `serverscripts:admin` (as telas de admin pedem também MFA) e, em
     *Outposts*, abrir o outpost **serverScripts LDAP** → *View Deployment Info* e copiar o token;
   - quem usa o Servidor entra no grupo `serverscripts:user`. Projetos são criados pelas pessoas na
     plataforma, com convite por e-mail (decisão de 2026-12-03); a scripts-api mantém sozinha um
     grupo-espelho `exec-proj-<slug>` por projeto para o `sssd`: não editar à mão.
5. **Segredos**, em `/srv/exec/secrets/` (com o disco destravado), como root. Nenhum é colado em
   chat, issue ou commit. Dono e modo não importam: o `unlock.sh` deixa todos
   `root:exec-secrets 0440` a cada subida.
   ```bash
   cd /srv/exec/secrets
   for f in scripts_db_owner.password scripts_db_app.password mariadb.password git_gateway.token; do
     printf %s "$(openssl rand -hex 24)" > "$f"; done
   printf %s "$(openssl rand -hex 32)" > internal_hmac.key
   printf %s "$(openssl rand -hex 32)" > hub_api.token
   dd if=/dev/urandom of=munge.key bs=1024 count=1
   dd if=/dev/urandom of=jwt_hs256.key bs=32 count=1
   : > smtp.password     # vazio sem SMTP
   ```
   Os que vêm de fora, cada um com `nano <arquivo>`:
   - `ldap_bind.password`, `hub_oidc.secret` e `authentik_api.token`: os mesmos valores de
     `SERVERSCRIPTS_LDAP_BIND_PASSWORD`, `SERVERSCRIPTS_HUB_OIDC_SECRET` e
     `SERVERSCRIPTS_API_TOKEN` do passo 4; `ldap_outpost.token`: o token do outpost;
   - `cloudflare_dns.token` (passo 7) e `pangolin_site.secret` (passo 6);
   - `git_upstream.credential`: a chave privada do **GitHub App do `git-gateway`** (permissões de
     repositório *Contents* leitura e escrita, *Metadata* leitura; sem webhook; instalado nas contas
     ou organizações cujos repositórios os projetos vão vincular); o *App ID* vai em
     `GITHUB_APP_ID` no `deploy/.env`.
   - `openbao_secret_id` não é criado à mão: o `openbao-setup.sh` grava (passo 8).
   - **Lotes de IA** (depois): conta de serviço `scripts-llm` no authentik (entra no LDAP com
     uid ≥ 10000, então o firewall das sessões vale para ela); o gid do grupo dela vai em `LLM_GID`
     no `deploy/.env`. Pasta dos lotes: `install -d -o 10001 -g <LLM_GID> -m 2770 /srv/exec/llm`
     (10001 é o usuário da imagem da API). Modelo em `/srv/exec/models/model.gguf` e imagem
     `llm.sif` (com `llama-server`) em `/srv/exec/images`. No Slurm, cada serviço externo tem a
     sua conta (`slurm_account` no cadastro do admin) com `scripts-llm` associado a ela.
   - **Sessões de serviço** (plano 5.10): conta de serviço `scripts-svc` no authentik (uid ≥ 10000,
     o firewall das sessões vale para ela), associada no Slurm à conta de cada cliente que abre
     sessões de serviço. Cada imagem que o admin cadastra para um cliente vira `.sif` com
     `sudo ~/exec-infra/infra/service-image.sh ghcr.io/didiprojects/<nome>@sha256:<digest>` (só
     pelo digest; o arquivo fica em `/srv/exec/images/services/<digest>.sif`). Modelos em
     `/srv/exec/models/<nome>`, root, `0644`, com o hash conferido ao copiar.
   - **GPU** (quando houver placa): passar a placa à VM (VFIO), driver NVIDIA na VM, os
     `/dev/nvidia*` para o `slurmd` e `NODE_GPUS` no `deploy/.env`; até lá fica `0` e as sessões
     de serviço vão para a opção de núcleos.
6. **Pangolin:** um site para esta VM (id em `PANGOLIN_SITE_ID` e o endereço do servidor em
   `PANGOLIN_ENDPOINT`, no `deploy/.env`; o segredo em `secrets/pangolin_site.secret`) e um
   Resource **TCP** em `PUBLIC_HOST:PUBLIC_PORT` com alvo `edge:8443`. TCP, não HTTP: o TLS
   termina no `edge`, dentro da VM, e o Pangolin não vê o tráfego.
7. **Cloudflare:** registro DNS de `PUBLIC_HOST` apontando para a VPS do Pangolin (sem proxy da
   Cloudflare) e um token só com *Zone → DNS → Edit* na zona, em
   `secrets/cloudflare_dns.token`: o `edge` tira o certificado por DNS-01.
7.1 **Entrada local** (plano 5.10), para serviços do servidor físico (trem.API):
   - endereço fixo da VM na rede do libvirt, por reserva de DHCP no servidor físico:
     `virsh net-update default add ip-dhcp-host "<host mac='<MAC da VM>' ip='192.168.122.84'/>" --live --config`
     (o MAC sai de `sudo virsh domiflist server-scripts`). Esse endereço vai em `LOCAL_ENTRY_ADDR`; se a VM
     mudar de endereço sem ele, o `edge` não sobe, e a entrada pública cai junto;
   - `LOCAL_HOST` no `deploy/.env`: um nome da zona sem registro público (o certificado vem por
     DNS-01 como o do `PUBLIC_HOST`). O container do serviço resolve o nome por `extra_hosts`
     (`<LOCAL_HOST>:192.168.122.84`) e fala com `https://<LOCAL_HOST>:8444/v1/services`;
   - a rede NAT do libvirt só aceita, rumo à VM, conexões iniciadas pelo próprio servidor físico.
     Um container do Docker no servidor é tráfego encaminhado e é recusado (cadeia `LIBVIRT_FWI`;
     conferir com `sudo iptables -S LIBVIRT_FWI`). Liberar **só a rede Docker do serviço** e só a
     porta: `sudo iptables -I LIBVIRT_FWI -s <sub-rede da rede do serviço> -d 192.168.122.84 -p tcp --dport 8444 -j ACCEPT`,
     Os outros containers do servidor continuam sem caminho até a VM. O libvirt refaz a
     `LIBVIRT_FWI` sempre que a rede `default` sobe, apagando a regra: ela vive no gancho
     `/etc/libvirt/hooks/network` (executável), que a insere quando chega `default started`;
   - testar pelo nome (`curl --resolve <LOCAL_HOST>:8444:192.168.122.84 https://<LOCAL_HOST>:8444/`
     responde 404): pelo IP, o `edge` não acha certificado e encerra o TLS com *internal error*.
8. **Subir:** na VM, `cp ~/exec-infra/deploy/.env.example ~/exec-infra/deploy/.env`, ajustar
   endereço, `AUTHENTIK_URL`, tamanhos e versões das imagens, e `sudo ~/exec-infra/infra/unlock.sh`,
   que sobe os perfis de `COMPOSE_PROFILES`.
   - As imagens do ghcr são públicas (desde 2026-12-02): a VM baixa sem login. Um pacote novo
     nasce privado; torná-lo público em *Package settings → Change visibility*.
   - Na primeira vez, `sudo ~/exec-infra/infra/openbao-setup.sh`: guardar a chave de *unseal* que
     ele mostra no gerenciador de senhas, pôr `OPENBAO_ROLE_ID` no `deploy/.env` e rodar o
     `unlock.sh` de novo.
   - **Imagens dos IDEs:** `sudo ~/exec-infra/infra/ide-images.sh <sha>`, com o SHA das imagens
     do INFRA no `.env`. Baixa cada `serverscripts-ide-<nome>:<sha>` do ghcr e só converte para
     `/srv/exec/images/ide-<nome>.sif` com o Apptainer da imagem do Slurm (nada é compilado na
     VM; uns 10 a 20 minutos). Sem os `.sif`, o hub aceita a sessão mas o IDE não abre.
9. **Conferir:** `sudo ~/exec-infra/infra/check.sh <seu usuário do authentik>`: serviços sem
   `unhealthy` e nenhum parado, a pessoa e os grupos `exec-proj-*` dela no `sssd`, o hub e a API
   respondendo pela borda e `https://PUBLIC_HOST:PUBLIC_PORT/healthz` com certificado válido.

## 2. Depois de um reboot

1. Do servidor, `ssh ops@<ip>` (ou pelo Tailscale, depois de `sudo tailscale up` na VM), e
   `sudo ~/exec-infra/infra/unlock.sh`: pede a frase, monta `/srv/exec`, sobe o Docker e os
   perfis de `COMPOSE_PROFILES`, e pede a chave de *unseal* do OpenBao (até 3 tentativas).
   Antes disso, `/srv/exec` aparece vazio e `systemctl is-active docker` diz `inactive`: é o
   esperado.
   O script só termina bem com `unlock: platform up: every service running and healthy`. Qualquer
   outro fim é um erro que diz o que falta. O mais importante: com o OpenBao selado, nenhum
   arquivo de projeto abre (a tela de arquivos mostra "Algo deu errado no servidor"). Rodar o
   `unlock.sh` de novo é sempre seguro: pula o que já está feito e pede só o que falta.
   Até 2026-12-04 o script morria em silêncio logo depois de "services up", sem pedir a chave do
   OpenBao, e o sistema ficava sem arquivos até alguém perceber.
2. Sessões que estavam abertas foram encerradas pelo reboot; a API as marca como `failed` e avisa as
   pessoas. Sessões agendadas cujo horário passou durante a parada também são avisadas.

## 3. Deploy de uma versão nova

Três caminhos, e só um constrói e publica imagens:

| O quê | Quando | O que faz | Tempo |
|---|---|---|---|
| PR para a `develop` (`lint.yml`, `queue.yml`) | todo PR | lint; com `deploy/compose.yml`, `deploy/config/` ou `tests/` no PR, também o teste de fila com as imagens publicadas `:current`. Sem build, nada publicado | ~1 min; ~15 min com o teste de fila |
| Merge na `main` (`deploy.yml`) | todo merge (PR não exige aprovação: código com falha pode chegar à `main`) | lint; teste de fila com `:current` quando o merge mexe no que ele cobre; só se passarem, `deploy-vm.sh config <sha>`, com as imagens que já estão no ar | ~1 min; ~15 min com o teste de fila |
| Imagens (`images.yml`, **manual**) | quando o admin roda (*Actions → Images → Run workflow*, na `main`) | build das 12 imagens, smoke, teste de fila e scan com elas, publicação com a tag do commit e `:current`, e `deploy-vm.sh infra <sha>` (imagens, configuração da mesma versão e IDEs que mudaram) | ~30 min |

O teste de fila automático usa as imagens da última execução manual: uma mudança em `services/` ou
`images/` só é testada com o código novo pelo workflow de imagens. Se um teste novo depende de
imagem nova, ele falha no PR até o workflow de imagens rodar. A primeira vez, antes de existir
`:current`, o teste de fila automático falha pedindo esse run.

A API continua automática: cada merge na `main` da serverScripts.API publica a imagem dela e roda
`deploy-vm.sh api <sha>`. O FRONT tem o seu `deploy.yml`, direto ao servidor.

**Mudança em `services/` ou `images/` só chega à produção quando o workflow de imagens roda.** O
merge leva só a configuração. Uma configuração que depende de imagem nova vai junto com o workflow
de imagens, que aplica a configuração da mesma versão.

Por dentro:

1. O job entra no servidor físico pelo Tailscale (mesmas credenciais do deploy do FRONT). No
   `config`, primeiro avança o clone do servidor até a `main`, para rodar o `deploy-vm.sh` desta
   versão.
2. `deploy-vm.sh` acha a VM pelo DHCP do libvirt (`virsh domifaddr server-scripts`). Para `infra` e `config`,
   confere que o commit está na `main` e copia `infra/` e `deploy/` daquele commit para
   `~/exec-infra` na VM (`git archive`; o `.env` e os segredos não estão no repositório e não são
   tocados). No `config`, antes de copiar, guarda na VM os arquivos que vão ser substituídos.
3. Na VM, como root, `infra/deploy.sh`:
   - recusa se o disco de dados estiver trancado (depois de um reboot, alguém roda `unlock.sh`;
     o deploy nunca abre o disco);
   - um deploy por vez (`flock`), e um deploy novo não cancela o que está em andamento: espera;
   - `api` e `infra` mudam **só as tags** no `deploy/.env`, puxam e sobem; para a API, as migrações
     rodam antes (`scripts-migrate`). Se não ficar tudo saudável em 5 min, **voltam as tags
     anteriores** e o job falha;
   - `config` não muda tag: recria o que mudou no `compose.yml` e reinicia os serviços que montam
     um arquivo de `deploy/config/` que mudou (o compose não percebe mudança em arquivo montado).
     Se não ficar saudável, **voltam os arquivos anteriores**. Mudança em `deploy/config/slurm`
     reinicia o `slurmd`, e as sessões abertas caem;
   - em `infra`, converte **só as imagens dos IDEs que mudaram**: `deploy-vm.sh` compara cada IDE
     com a versão de que o `.sif` dele veio, registrada em `IDE_IMAGES` só quando a conversão
     termina. Converte quando o IDE não tem entrada, quando a versão é desconhecida, ou quando
     `images/ide-<nome>/`, `images/ide-common/` ou `images/shared/` mudaram desde ela. Valem só para
     sessões novas; as abertas continuam na versão em que começaram;
   - apaga as imagens que nenhum container usa mais.

**Ordem quando uma mudança atravessa repositórios:** a API antes do FRONT (o portal novo chamando
uma rota que a API no ar ainda não tem responde 404; foi o que aconteceu com `/v1/ides`).

**Preparação, uma vez:**
- no servidor físico, o clone `~/projects/serverScripts.INFRA` na `main`, e o usuário do deploy
  (`diego`) no grupo `libvirt`, para ler o endereço da VM: `virsh -c qemu:///system domifaddr
  server-scripts --source lease` precisa responder sem `sudo`;
- esse usuário entra na VM como `ops` com a própria chave, sem senha na chave (`ssh -o
  BatchMode=yes ops@<ip> true`);
- nos repositórios serverScripts.API e serverScripts.INFRA, os mesmos `TAILSCALE_CLIENT_SECRET`,
  `SSH_PRIVATE_KEY` (secrets) e `TAILSCALE_IP` (variable) do serverScripts.FRONT;
- a primeira vez, copiar `infra/deploy.sh` para a VM à mão (os seguintes chegam pelo próprio
  deploy de `infra`).

**À mão**, se o CI não alcançar o servidor: `~/projects/serverScripts.INFRA/infra/deploy-vm.sh
api|config|infra <sha>` no servidor, ou `sudo ~/exec-infra/infra/deploy.sh api <sha>` na VM.

**Rollback:** rodar o deploy com o sha anterior. Migrações de banco da API são sempre compatíveis
com a versão anterior por uma versão.

## 4. Manutenção planejada

1. Na tela de admin: **Pausar novas sessões**. As abertas continuam até o fim do tempo.
2. Avisar as pessoas com sessão agendada no período (a tela de admin lista).
3. Esperar as sessões abertas terminarem, ou encerrá-las pela tela de admin com antecedência
   avisada.
4. Fazer a manutenção. **Liberar novas sessões** ao terminar.

## 5. Backup e restauração

- **Diário:** o perfil `backup` roda `pg_dump`, `mariadb-dump` e o `restic` para o destino externo.
- **Teste de restauração:** mensal, numa VM descartável: restaurar o último backup, subir com a
  mesma versão, abrir uma sessão num projeto restaurado. Registrar o resultado.
- **Projetos encerrados:** a chave no OpenBao é destruída, então o conteúdo nos backups antigos
  fica ilegível mesmo antes de expirar.

## 6. Rotação de segredos

| Segredo | Como rodar | Impacto |
|---|---|---|
| chave JWT do Slurm | novo arquivo, reiniciar `slurmctld`, `slurmrestd`, `scripts-api` | nenhum para sessões abertas |
| chave `munge` | parar fila, trocar em todos os `slurm*`, subir | pausar sessões antes |
| HMAC interno | trocar e reiniciar API, `slurmctld`, gateways | nenhum |
| token do hub | gerar no hub, trocar na API | nenhum |
| GitHub App do `git-gateway` | nova chave no GitHub, trocar `git_upstream.credential`, reiniciar `git-gateway` (no OpenBao a partir da fase 4.3) | nenhum |
| token da Cloudflare | novo token, reiniciar `edge` | nenhum até a renovação do certificado |
| frase do LUKS | `cryptsetup luksAddKey` + `luksRemoveKey` | nenhum |

## 7. Problemas comuns

| Sintoma | Onde olhar | O que fazer |
|---|---|---|
| sessões paradas em "na fila" com servidor vazio | `scontrol show node`; tela Servidor | nó em `drain`? `scontrol update nodename=<n> state=resume` (ou "Liberar novas sessões") |
| "Preparando pacotes" falha para todos | `/srv/exec/prep-logs/<projeto>/<sessão>.log` e `.json`; `pkg-proxy` | proxy/espelho fora ou sem internet |
| IDE não abre depois de "pronta" | logs do `jupyterhub` e do job (`/srv/exec/slurm-logs`) | porta do IDE não registrada; ver o prólogo |
| pessoa nova não vê o projeto | `getent group exec-proj-<slug>` dentro do `slurmd` | cache do `sssd` (`sss_cache -G`); a tarefa `reconcile_projects` da API recoloca o grupo-espelho em até 5 min |
| disco de dados cheio | tela Projetos e retenção; `df -h /srv/exec` | projetos grandes, `pkg-cache`, espelhos do `git-gateway` |
| alerta de saída | tela Auditoria › Saída | conferir com a pessoa; se for o caso, suspender o domínio |
| plataforma fora depois de reboot | o disco não foi destravado | seção 2 |
