# serverScripts.INFRA: operação

Como instalar, manter e consertar a plataforma. Os comandos são o desenho do que os scripts vão
fazer; as versões finais saem junto com eles.

Quem opera precisa de: acesso SSH ao servidor e à VM (pelo Tailscale), a frase do LUKS, o acesso de
admin no authentik e no Pangolin. **Root na VM é separado do papel de admin da plataforma** e cada
acesso a ele fica registrado (plano, decisão 12.18).

---

## 1. Instalação do zero

1. **No servidor físico:** criar a VM com o `cloud-init`:
   ```bash
   virt-install --name exec --vcpus 24 --memory 112640 \
     --disk size=60,path=/var/lib/libvirt/images/exec-sys.qcow2 \
     --disk size=<dados>,path=/mnt/storage/exec-data.qcow2 \
     --cloud-init user-data=infra/cloud-init.yaml --os-variant ubuntu24.04 --import ...
   ```
2. **Na VM:** `sudo infra/bootstrap.sh`
   - formata o disco de dados com LUKS (pede a frase duas vezes) e XFS com cotas de projeto;
   - instala Docker e o plugin Compose, liga cgroups v2;
   - cria `/srv/exec` e `/srv/exec/secrets` (0700);
   - instala o Tailscale para acesso de administração.
3. **Segredos:** criar cada arquivo listado no `ARQUITETURA.md`, seção 6, em
   `/srv/exec/secrets/`. Nenhum é colado em chat, issue ou commit.
4. **authentik:** provedor OIDC `serverscripts` (pessoas), provedor de serviços (client
   credentials), provedor LDAP + outpost, grupo `serverscripts:admin`.
5. **Pangolin:** Resource TCP no subdomínio e na porta escolhidos, com o site desta VM.
6. **Cloudflare:** token restrito à zona, só permissão de DNS.
7. **Subir:**
   ```bash
   cd deploy && cp .env.example .env   # ajustar domínio e versões
   docker compose --profile control --profile compute --profile ide \
                  --profile egress --profile edge --profile backup up -d
   ```
8. **Conferir:** `docker compose ps` sem `unhealthy`; `tests/e2e/smoke.sh` contra o próprio
   servidor (abre e encerra uma sessão de teste).

## 2. Depois de um reboot

1. `ssh exec` (pelo Tailscale) e `sudo infra/unlock.sh`: destrava o LUKS, monta `/srv/exec`,
   faz o *unseal* do OpenBao (se não for automático) e sobe os perfis.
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
| GitHub App do `git-gateway` | nova chave no GitHub, trocar no OpenBao | nenhum |
| token da Cloudflare | novo token, reiniciar `edge` | nenhum até a renovação do certificado |
| frase do LUKS | `cryptsetup luksAddKey` + `luksRemoveKey` | nenhum |

## 7. Problemas comuns

| Sintoma | Onde olhar | O que fazer |
|---|---|---|
| sessões paradas em "na fila" com servidor vazio | `scontrol show node`; tela Servidor | nó em `drain`? `scontrol update nodename=<n> state=resume` (ou "Liberar novas sessões") |
| "Preparando pacotes" falha para todos | log de `prep` em `/srv/exec/prep-logs`; `pkg-proxy` | proxy/espelho fora ou sem internet |
| IDE não abre depois de "pronta" | logs do `jupyterhub` e do job (`/srv/exec/slurm-logs`) | porta do IDE não registrada; ver o prólogo |
| pessoa nova não vê o projeto | `getent group exec:proj:<slug>` dentro do `slurmd` | cache do `sssd` (`sss_cache -G`); grupo no authentik |
| disco de dados cheio | tela Projetos e retenção; `df -h /srv/exec` | projetos grandes, `pkg-cache`, `git-mirrors` |
| alerta de saída | tela Auditoria › Saída | conferir com a pessoa; se for o caso, suspender o domínio |
| plataforma fora depois de reboot | o disco não foi destravado | seção 2 |
