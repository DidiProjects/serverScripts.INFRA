# serverScripts v3: interfaces de integração e experiência possível no front

Complementa o [plano de arquitetura](ARQUITETURA.md). Lista **todas as interfaces** que a
`scripts-api` usa para falar com os serviços de terceiros e o que cada uma oferece de fato. O
objetivo é saber **que experiência o serverScripts.FRONT pode entregar** e o que precisa ser construído
por nós, porque nenhum serviço de terceiro oferece.

> Status: levantamento de 2026-11-24, revisado para o modelo de Arquivos + Sessões de IDE
> (decisão 12.8 do plano). Os endpoints do Slurm foram conferidos na referência oficial da API REST
> (versão `v0.0.45`, Slurm 26.05). Na fase 1, conferir no `openapi.json` servido pelo `slurmrestd`
> instalado (`GET /openapi/v3`), que é a fonte da verdade da versão em uso.

---

## 1. Camadas

```
serverScripts.FRONT ──HTTPS (REST + SSE + tus)──► scripts-api ─┬─► slurmrestd ──► slurmctld / slurmdbd   (fila, reservas, histórico)
  (MFE no trem.FRONT)        única porta do portal       ├─► JupyterHub REST API                    (abrir, acompanhar, encerrar sessões)
                                                         ├─► storage-gateway (socket unix)          (arquivos, sem leitura de conteúdo)
navegador ──HTTPS──► jupyterhub (proxy) ──► IDE da sessão├─► authentik API / OIDC                   (login, membros, clientes)
  (aba própria, login pelo authentik)                    ├─► OpenBao                                (chaves dos projetos, credenciais Git)
                                                         ├─► camada de saída (registros)            (egress_events, pushes)
serviços externos ──HTTPS (REST + webhooks)──►           ├─► SMTP                                   (e-mail)
  (client credentials)                                   └─◄ ganchos do Slurm (Prolog/Epilog)       (eventos de job, empurrados para a API)
```

Regras:
- **O portal só conhece a `scripts-api`.** Nenhum serviço de terceiro é exposto ao serverScripts.FRONT.
- **O IDE é a única exceção:** a sessão abre numa aba própria, servida pelo `jupyterhub`, porque o
  IDE precisa de conexão direta (WebSocket) com o servidor dele. A `scripts-api` decide quem pode
  abrir; o `jupyterhub` só encaminha.

---

## 2. Slurm: `slurmrestd`

**O que é:** API REST oficial do Slurm. JSON sobre HTTP, versionada no caminho
(`/slurm/v0.0.45/...` para o controlador, `/slurmdb/v0.0.45/...` para a contabilidade).

**Conexão:** só a `scripts-api` acessa, pela rede interna da VM, com `X-SLURM-USER-NAME` +
`X-SLURM-USER-TOKEN` (JWT de vida curta **para o usuário da requisição**). Operações de
administração (classes, reservas, visão da fila inteira) usam um usuário de serviço com papel de
operador.

### 2.1 O que existe e para que serve no produto

| Área | Endpoints | Uso |
|---|---|---|
| **Submeter** | `POST /slurm/v0.0.45/job/submit` | preparação de pacotes e lotes de IA. As sessões são submetidas pelo batchspawner, com os parâmetros que a API passa ao JupyterHub |
| **Consultar jobs** | `GET /slurm/v0.0.45/jobs/`, `GET /slurm/v0.0.45/job/{id}`, `GET .../jobs/state/` | estado da sessão, motivo da espera, **previsão de início** (`start_time` de um job pendente) |
| **Alterar job** | `POST /slurm/v0.0.45/job/{id}` | **mais tempo** (`time_limit`, só operador pode aumentar), classe (`qos`), segurar/liberar |
| **Cancelar** | `DELETE /slurm/v0.0.45/job/{id}` | encerrar sessão, desistir da fila, inatividade |
| **Devolver à fila** | `GET /slurm/v0.0.45/job/{id}/requeue` | lotes de IA interrompidos |
| **Reservas** | `GET .../reservations/`, `GET .../reservation/{nome}`, `POST .../reservation` (cria ou altera), `DELETE .../reservation/{nome}` | **horário garantido** de uma sessão (reserva só daquela pessoa), serviços externos, janela da IA |
| **Capacidade** | `GET /slurm/v0.0.45/nodes/`, `GET .../partitions/` | ocupação do servidor e base do cálculo de **períodos livres** |
| **Fair-share** | `GET /slurm/v0.0.45/shares` | quanto cada pessoa já usou da sua parte |
| **Histórico** | `GET /slurmdb/v0.0.45/jobs/`, `GET /slurmdb/v0.0.45/job/{id}` | uso real da sessão (CPU, memória máxima, duração) para o relatório "pediu 16 GB, usou 2" |
| **Classes e limites** | `GET/POST/DELETE /slurmdb/v0.0.45/qos/...` | prioridades e limites por sessão (admin) |
| **Contas** | `/slurmdb/v0.0.45/accounts/`, `/users/`, `/associations/` | conta Slurm do projeto, da pessoa e do serviço externo; classe padrão do projeto |
| **Nó** | `POST /slurm/v0.0.45/node/{nome}` | "pausar novas sessões" (drenar) para manutenção |
| **Saúde** | `GET .../ping/`, `GET .../diag/` | status do servidor e alertas |

Campos do pedido relevantes (`job_desc_msg`): `qos`, `partition`, `reservation`, `begin_time`
(horário marcado), `time_limit` (duração), `cpus_per_task`, memória, `name`, `comment`.
Campos da resposta (`job_info`): `job_state`, `state_reason`, `start_time`, `end_time`,
`time_limit`, `qos`, `resv_name`.

### 2.2 O que não existe e como a `scripts-api` resolve

| Falta | Solução |
|---|---|
| **Eventos e webhooks** (o Slurm não avisa mudanças) | ganchos `PrologSlurmctld` / `EpilogSlurmctld` chamam um endpoint interno da API no início e no fim de cada job; a API também consulta `GET /jobs/?update_time=` a cada poucos segundos para reconciliar |
| **Aviso de que a previsão adiantou** | a API guarda o último `start_time` de cada sessão pendente e compara a cada consulta. Adiantou além de um limiar: e-mail com o novo período |
| **Períodos livres para agendar** | a API calcula: capacidade (`nodes`) menos reservas (`reservations`), sessões agendadas e tranca do projeto (`scripts-db`) e a folga mínima. O Slurm só confirma no fim, ao criar a reserva |
| **Uso de CPU em tempo real** (necessário para a inatividade) | CLI `sstat` com o mesmo JWT (`SLURM_JWT`), amostrada pela API a cada poucos minutos. Alternativa: um agente no `slurmd` que lê o cgroup da sessão |
| **Posição na fila** | a API ordena os pendentes da partição por `priority` e devolve só o número |

---

## 3. JupyterHub REST API

**O que é:** API REST do JupyterHub (`/hub/api`), com tokens por escopo. É a peça central das
sessões. A `scripts-api` usa um token de serviço com escopos limitados
(`servers`, `read:users`, `read:servers`, `admin:servers` para encerrar sessões de outros).

| Endpoint | Uso |
|---|---|
| `POST /hub/api/users/{nome}/servers/{projeto}` | criar a sessão (um **servidor com nome** por projeto), passando em `user_options` o IDE, núcleos, duração, reserva e horário. O batchspawner transforma isso no job do Slurm |
| `GET /hub/api/users/{nome}/servers/{projeto}/progress` | **stream de eventos** (`data: {progress, message, ready}`) enquanto a sessão espera e sobe. A API repassa ao portal |
| `GET /hub/api/users/{nome}` | sessões da pessoa: `ready`, `pending` (`spawn`/`stop`), `url` e **`last_activity`** (última vez que um navegador usou a sessão) |
| `DELETE /hub/api/users/{nome}/servers/{projeto}` | encerrar (pela pessoa, por inatividade ou pelo admin) |

**Configuração necessária** (`jupyterhub_config.py`):
- encerramento por ociosidade do próprio hub **desligado** (a regra de inatividade é da API);
- `named_servers` ligado, com limite de um por projeto (a tranca real fica no `scripts-db`);
- batchspawner com o `time_limit`, a `reservation` e o `begin_time` vindos de `user_options`;
- servidores de IDE: `jupyter-rsession-proxy` (RStudio), JupyterLab e `jupyter-vscode-proxy`
  (`code-server`).

**Experiência que isso permite:** progresso real ("na fila", "iniciando", "pronta"), botão "Voltar
ao IDE" que leva direto à sessão, lista das sessões abertas com encerrar, e a regra de
inatividade que distingue "aba fechada com script rodando" de "abandonada".

---

## 4. `storage-gateway` (nosso)

**O que é:** o serviço mínimo do serverScripts que toca os arquivos dos projetos fora das sessões,
sempre como o uid do usuário (`setpriv`). Fala só com a `scripts-api`, por socket unix.

**Operações:** listar (nome, tamanho, data, dono), gravar em partes, criar pasta, renomear, mover,
apagar, calcular hash e informar o espaço usado. **Não lê conteúdo**: não há operação que devolva
os bytes de um arquivo.

**Experiência:** a tela de Arquivos completa (enviar, organizar, apagar) e o espaço usado do
projeto. Pré-visualização e download não existem, por decisão.

---

## 5. Envio de arquivos: protocolo tus

Protocolo aberto de envio retomável sobre HTTP. A `scripts-api` implementa o servidor e o front usa
o `tus-js-client` (ou o Uppy).

**Experiência:** arrastar e soltar, vários arquivos, pausar e retomar, continuar depois de cair a
conexão ou fechar a aba, progresso e velocidade. Cota de disco checada antes de começar.

---

## 6. authentik

| Interface | Quem usa | Para quê |
|---|---|---|
| **OIDC** (código + PKCE) | o shell do trem.FRONT e o `jupyterhub` | login com MFA no portal e no IDE |
| **JWKS** do provedor | a `scripts-api` | validar o token de cada requisição |
| **Client credentials** (OAuth2) | serviços externos | reservas e lotes de IA |
| **API de administração** (`/api/v3/core/groups/`, `/core/users/`) | a `scripts-api`, com token restrito | ler os membros do grupo `exec-proj-<slug>` e procurar pessoas. A gestão de pessoas e grupos continua **no authentik** |
| **LDAP** (outpost) | o `sssd` | transformar usuários e grupos em contas Linux |

Um membro novo só ganha acesso aos arquivos quando o `sssd` atualiza o cache; a API invalida o cache
na hora (`sss_cache -G`).

---

## 7. Camada de saída

Interna, mas é de onde vêm os dados de segurança que o admin vê.

| Peça | O que expõe para a `scripts-api` |
|---|---|
| `pkg-proxy` | registro de cada download de pacote (sessão, pacote, versão) e de cada tentativa bloqueada |
| `git-gateway` | API própria para vincular e desvincular repositórios de um projeto; registro de cada `pull` e `push` (pessoa, repositório, commits, arquivos, bytes) e de cada recusa (repositório não vinculado, arquivo de dados, tamanho) |
| `egress-proxy` | registro por conexão (sessão, domínio, bytes enviados e recebidos), só para projetos com internet liberada pelo admin (decisão 12.24) |

**Experiência:** na sessão, pacotes e Git funcionam sempre; a internet livre, só em projeto que o
admin liberou, e a tela de abrir sessão mostra se ela terá internet. No admin: internet por
projeto, repositórios vinculados por projeto, pushes e saídas na auditoria e alertas de volume.

---

## 8. OpenBao

Interno: chave gocryptfs de cada projeto e credenciais do `git-gateway`. A `scripts-api` pede a
chave para abrir o projeto (sessão ou operação de arquivos) e a destrói quando o projeto expira ou é
apagado. Sem tela; aparece só como texto na exclusão ("nem os backups poderão ser lidos").

---

## 9. Dentro da sessão: IDEs, Apptainer e `llama-server`

Não têm API para o portal. O que o portal sabe de uma sessão vem do Slurm (estado, tempo), do
JupyterHub (pronta, última atividade) e da amostragem de CPU. O que acontece dentro do IDE fica
dentro da sessão.

O `llama-server` tem API compatível com a da OpenAI, mas só é usado de dentro do próprio job de IA.

Exceção: as **sessões de serviço** (plano, seção 5.10). A imagem atende HTTP em `$PORT`, e o
serviço que a abriu fala com ela por `/v1/services/{id}/http/{caminho}`, repassado pela
`scripts-api` com *streaming* até o nó e a porta que ela reservou. O portal não mostra essas
sessões às pessoas.

---

## 10. Notificações

| Canal | Quando |
|---|---|
| **E-mail (SMTP)** | sessão pronta; previsão adiantou; 30 min para o fim; aviso de inatividade; sessão encerrada; falha na preparação de pacotes; aviso de retenção (7 dias); reserva confirmada (serviços) |
| **SSE do portal** | atualização ao vivo das telas abertas (seção 11.2) |
| **Dentro do IDE** | aviso de 30 e 5 minutos para o fim e de inatividade. O job lê do Slurm o fim e o comentário `exec-idle:<horário>` que a API grava no job, e cada IDE mostra (decisão 12.23) |
| **Webhooks para serviços externos** | opcional: `batch.finished`, `reservation.started`, assinados com HMAC |

---

## 11. Contrato da `scripts-api` para o front

### 11.1 Recursos (REST)

| Recurso | Operações |
|---|---|
| `/me` | quem sou, papéis, projetos, uso da minha parte justa |
| `/projects` | listar, espaço usado, dias até expirar, tranca atual, encerrar (qualquer membro ou admin; membros vêm do authentik) |
| `/projects/{p}/files` | listar, enviar (tus), criar pasta, renomear, mover, apagar |
| `/projects/{p}/packages` | lista padrão do projeto por IDE (qualquer membro edita) |
| `/projects/{p}/repos` | repositórios Git vinculados (qualquer membro) |
| `/sessions/availability` | períodos livres para um tamanho e um projeto |
| `/sessions` | pedir (marcado ou assim que possível), listar, detalhe com previsão e progresso, mais tempo, encerrar, histórico com uso real |
| `/reservations` | calendário, criar e cancelar (serviços e admin) |
| `/llm/batches` | criar, acompanhar, buscar respostas (serviços) |
| `/admin/...` | só metadados, nunca nomes ou conteúdo de arquivos: servidor, fila completa, classes e limites, listas padrão de pacotes, imagens dos IDEs, internet por projeto, retenção e cotas, auditoria e saída |

### 11.2 Eventos ao vivo (SSE)

`GET /events`, um stream por pessoa, filtrado pelas permissões dela:

| Evento | Origem | O que o front faz |
|---|---|---|
| `session.preparing` (pacote n de m), `session.queued` (posição, previsão), `session.starting`, `session.ready` | API + Slurm + JupyterHub | atualiza o cartão da sessão |
| `session.estimate_changed` | comparação do `start_time` | novo período no cartão (e e-mail se adiantou) |
| `session.ending` (30 e 5 min), `session.idle_warning`, `session.ended` (motivo) | API | avisos e histórico |
| `project.locked`, `project.unlocked` | `scripts-db` | trava ou libera ações na tela de Arquivos e no pedido de sessão |
| `upload.completed` | servidor tus | arquivo aparece na lista |
| `reservation.started`, `reservation.ended` | Slurm | faixa "servidor reservado até 16h" |

SSE e não WebSocket: o tráfego é só do servidor para o navegador, passa pelo Caddy e pelo Pangolin
sem configuração e reconecta sozinho.

---

## 12. Experiência possível, tela a tela

| Tela | O que dá para mostrar | Fonte | Ao vivo? |
|---|---|---|---|
| **Arquivos** | pasta do projeto, enviar com retomada, nova pasta, renomear, mover, apagar, espaço usado, aviso de retenção, "em uso por Fulano até 16h" | gateway + tus + `scripts-db` | progresso e tranca |
| **Nova sessão** | IDE, núcleos (com a memória que trazem, decisão 12.22), duração, lista de pacotes editável, **períodos livres** para marcar, ou previsão para "assim que possível" | API (disponibilidade) + Slurm | não |
| **Sessões** | preparando pacotes, na fila (posição, previsão, motivo), agendada, pronta (tempo restante), voltar ao IDE, mais tempo, encerrar, histórico com uso real e dica de tamanho | Slurm + JupyterHub + slurmdbd | sim |
| **Dentro do IDE** | tudo do IDE escolhido, terminal restrito, aviso de fim | a própria sessão | — |
| **Admin: Servidor** | ocupação por classe, linha do tempo do dia, pausar novas sessões, saúde | Slurm | sim |
| **Admin: Fila completa** | sessões, lotes e reservas, classe, motivo, mais tempo, encerrar | Slurm | sim |
| **Admin: Prioridades e limites** | classes, limites por sessão, inatividade, antecedência, janela da IA, projetos `alta` | QoS + `scripts-db` | não |
| **Admin: Reservas** | calendário, nova reserva com validações | Slurm + `scripts-db` | não |
| **Admin: Serviços externos** | cotas, classe, avisos | `scripts-db` + slurmdb | não |
| **Admin: IA em lotes** | lotes, itens, tempo, interrupções | `scripts-db` + Slurm | sim |
| **Admin: Projetos e retenção** | espaço, cota, prazo, estender | `scripts-db` + gateway | não |
| **Admin: Software e internet** | imagens dos IDEs, listas padrão de pacotes, projetos com internet liberada, repositórios vinculados | `scripts-db` + camada de saída | não |
| **Admin: Auditoria** | ações sobre arquivos (sem nomes), sessões, pushes (sem nomes de arquivo), saídas bloqueadas, mudanças de admin | `audit_events` + `egress_events` | não |

**Não dá para entregar:** ver ou baixar o conteúdo de uma base pelo portal (por decisão) e um
gráfico de consumo ao vivo de cada sessão (só a amostragem de CPU usada pela inatividade).

---

## 13. Pendências para as fases

1. **Fase 1:** baixar o `openapi.json` do `slurmrestd` instalado, gerar o cliente Python da
   `scripts-api` e conferir os campos usados aqui; configurar os ganchos `PrologSlurmctld` /
   `EpilogSlurmctld` com um segredo próprio; confirmar que uma reserva com `Users=<pessoa>` garante
   a sessão marcada.
2. **Fase 2:** confirmar `user_options` → batchspawner para reserva e `begin_time`; definir o aviso
   de fim dentro de cada IDE (feito: decisão 12.23); listar quais downloads cada IDE permite
   desligar (feito: COMPONENTES do serverScripts.INFRA).
3. **Fase 3:** espelhos no `pkg-proxy` (decidido: 12.24); protocolo do `git-gateway` (HTTP
   inteligente do Git, com checagem de `receive-pack`).
4. **Fase 4:** agente de cgroup ou `sstat` para a inatividade; limiar para o e-mail de previsão
   adiantada.
