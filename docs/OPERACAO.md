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
   sudo virsh domifaddr exec --source lease
   ```
   - `create-vm.sh` baixa a imagem do Ubuntu 24.04 e confere o SHA256, cria o disco de sistema
     (60 GB, SSD) e o de dados (300 GB, HDD) e liga a VM. Tamanhos e caminhos vêm do ambiente
     (`VM_VCPUS`, `VM_MEMORY_MB`, `DATA_DISK_GB`...; padrões da decisão 12.20).
   - Não recria nada: se a VM existe, sai; se sobrou um disco de uma instalação anterior, para.
   - **O primeiro reboot de dentro da VM a desliga** (configuração de instalação do
     `virt-install`). Basta `sudo virsh start exec`; daí em diante reinicia normalmente.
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
4. **Segredos:** criar cada arquivo listado no `ARQUITETURA.md`, seção 6, em
   `/srv/exec/secrets/`. Nenhum é colado em chat, issue ou commit.
   - **GitHub App do `git-gateway`:** criar um App (permissões de repositório *Contents* leitura e
     escrita, *Metadata* leitura; sem webhook), instalá-lo nas contas ou organizações cujos
     repositórios os projetos vão vincular, gerar a chave privada e salvá-la como
     `git_upstream.credential`; o *App ID* vai em `GITHUB_APP_ID` no `deploy/.env`.
     `git_gateway.token`: `openssl rand -hex 24`, o mesmo arquivo para a API.
   - **Lotes de IA:** conta de serviço `scripts-llm` no authentik (entra no LDAP com uid ≥ 10000,
     então o firewall das sessões vale para ela); o gid do grupo dela vai em `LLM_GID` no
     `deploy/.env`. Pasta dos lotes: `install -d -o 10001 -g <LLM_GID> -m 2770 /srv/exec/llm`
     (10001 é o usuário da imagem da API). Modelo em `/srv/exec/models/model.gguf` e imagem
     `llm.sif` (com `llama-server`) em `/srv/exec/images`. No Slurm, cada serviço externo tem a
     sua conta (`slurm_account` no cadastro do admin) com `scripts-llm` associado a ela.
   - **Banco da `scripts-api`:** `scripts_db_owner.password` e `scripts_db_app.password`, cada um
     `openssl rand -hex 24` (hexadecimal: entram na URL do banco como estão). O papel
     `scripts_app` é criado no primeiro start do `scripts-db`; as migrações rodam a cada subida
     (`scripts-migrate`) antes da API e do worker.
5. **authentik:** as pessoas usam o token do provider `trem` (o mesmo login do trem.FRONT; a
   scripts-api confere `AUTHENTIK_ISSUER` e `SCRIPTS_AUDIENCE=trem` e decide pelos grupos do token,
   como a trem.API); provider próprio do JupyterHub (cliente confidencial, entra pelo mesmo login),
   provedor de serviços (client credentials), provedor LDAP + outpost, grupo `serverscripts:admin`.
   - No provedor LDAP, *uidStartNumber* `10000` e *gidStartNumber* `20000`: pessoas ficam acima
     de 10000, a faixa a que o firewall das sessões se aplica, e a scripts-api calcula os mesmos
     números (`AUTHENTIK_UID_START_NUMBER`, `AUTHENTIK_GID_START_NUMBER`).
   - Cada projeto é um grupo `exec-proj-<slug>`, com os atributos opcionais `name` (nome exibido)
     e `kind` (`individual` ou `team`); a scripts-api o descobre sozinha (`sync_members`).
   - Token de API **só leitura** para a scripts-api (grupos e membros).
6. **Pangolin:** um site para esta VM (id em `PANGOLIN_SITE_ID` e o endereço do servidor em
   `PANGOLIN_ENDPOINT`, no `deploy/.env`; o segredo em `secrets/pangolin_site.secret`) e um
   Resource **TCP** em `PUBLIC_HOST:PUBLIC_PORT` com alvo `edge:8443`. TCP, não HTTP: o TLS
   termina no `edge`, dentro da VM, e o Pangolin não vê o tráfego.
7. **Cloudflare:** registro DNS de `PUBLIC_HOST` apontando para a VPS do Pangolin (sem proxy da
   Cloudflare) e um token só com *Zone → DNS → Edit* na zona, em
   `secrets/cloudflare_dns.token`: o `edge` tira o certificado por DNS-01.
8. **Subir:** na VM, `cp ~/exec-infra/deploy/.env.example ~/exec-infra/deploy/.env`, ajustar
   endereço, tamanhos e versões das imagens, e `sudo ~/exec-infra/infra/unlock.sh`, que sobe os
   perfis de `COMPOSE_PROFILES`.
   - Na primeira vez, `sudo ~/exec-infra/infra/openbao-setup.sh`: guardar a chave de *unseal* que
     ele mostra no gerenciador de senhas e pôr `OPENBAO_ROLE_ID` no `deploy/.env`.
9. **Conferir:** `docker compose ps` sem `unhealthy`; `tests/e2e/smoke.sh` contra o próprio
   servidor (abre e encerra uma sessão de teste).

## 2. Depois de um reboot

1. Do servidor, `ssh ops@<ip>` (ou pelo Tailscale, depois de `sudo tailscale up` na VM), e
   `sudo ~/exec-infra/infra/unlock.sh`: pede a frase, monta `/srv/exec`, sobe o Docker e os
   perfis de `COMPOSE_PROFILES`, e pede a chave de *unseal* do OpenBao.
   Antes disso, `/srv/exec` aparece vazio e `systemctl is-active docker` diz `inactive`: é o
   esperado.
2. Sessões que estavam abertas foram encerradas pelo reboot; a API as marca como `failed` e avisa as
   pessoas. Sessões agendadas cujo horário passou durante a parada também são avisadas.

## 3. Deploy de uma versão nova

1. A versão nova da imagem (API, front ou alguma deste repositório) é publicada pelo CI.
2. PR neste repositório mudando a versão no `deploy/.env.example` e no `.env` do servidor.
3. No servidor: `docker compose pull && docker compose up -d`.
4. **Imagens dos IDEs:** valem só para sessões novas; sessões abertas continuam na versão em que
   começaram.
5. **Rollback:** voltar a versão no `.env` e `up -d`. Migrações de banco da API são sempre
   compatíveis com a versão anterior por uma versão.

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
| pessoa nova não vê o projeto | `getent group exec-proj-<slug>` dentro do `slurmd` | cache do `sssd` (`sss_cache -G`); grupo no authentik |
| disco de dados cheio | tela Projetos e retenção; `df -h /srv/exec` | projetos grandes, `pkg-cache`, espelhos do `git-gateway` |
| alerta de saída | tela Auditoria › Saída | conferir com a pessoa; se for o caso, suspender o domínio |
| plataforma fora depois de reboot | o disco não foi destravado | seção 2 |
