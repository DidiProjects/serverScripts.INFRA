# serverScripts v3: plano de arquitetura e desenvolvimento

Plataforma para os donos dos scripts (pessoas que escrevem R, Python, JavaScript, mas não operam
servidores) trabalharem com suas bases de dados num servidor: guardam os arquivos do projeto e
pedem um **computador do servidor com um IDE aberto** sobre eles, pelo tempo e com o tamanho de que
precisam. Fila justa, horários garantidos, reserva de janela para serviços externos e dados
sigilosos protegidos. Login pelo authentik (trem.AUTH), interface no trem.FRONT, tudo em containers
e reproduzível em outro servidor.

> Status: proposta. Decisões em 2026-11-24 (seção 12). Nada foi implementado.
>
> Interfaces com os serviços de terceiros e a experiência possível no front: [INTEGRACOES.md](INTEGRACOES.md).
> Protótipo navegável das telas: [prototipo/index.html](prototipo/index.html).

---

## 1. Objetivos e não objetivos

**A experiência (decisão 12.8)**

O usuário trabalha com quatro conceitos: **Projeto**, **Arquivos**, **Sessão** e **Fila**. São duas
interfaces:

1. **Arquivos**, sempre disponível e sem fila: ver a pasta do projeto, enviar, criar pastas,
   renomear, mover e apagar. Nunca abre, mostra ou baixa o conteúdo: **as bases não voltam pela
   rede** por essa interface.
2. **Sessões de IDE**, pedidas na fila: o usuário escolhe o IDE (RStudio, JupyterLab ou VS Code),
   núcleos (a memória vem junto), duração, quando quer e a lista de pacotes. Quando a sessão é liberada, o IDE abre
   sobre a mesma pasta, com tudo o que um IDE oferece: editar, executar, compilar, instalar
   bibliotecas e um **terminal restrito à pasta do projeto**. É, na prática, uma VM cuja única porta
   é o IDE, com Git, compiladores e as linguagens já instalados.

**A sessão vive o tempo pedido, não o tempo da aba.** Fechar o navegador não encerra nada: o que
estiver rodando continua, e ao voltar o usuário encontra tudo como deixou. A sessão termina no fim
do tempo, quando o usuário encerra, ou por inatividade (seção 5.5).

**Objetivos**

1. O usuário nunca vê Docker, Slurm, caminhos do servidor nem configuração de rede.
2. **Fila justa** entre usuários, **limites** de CPU, memória e tempo, **horário garantido** para
   quem agenda e **reserva de janela** para serviços externos.
3. **Dados sigilosos:** nenhuma sessão lê outro projeto; a saída para a internet é controlada e
   registrada (seção 7.1); os dados ficam criptografados em repouso; todo acesso é auditado.
4. **Portabilidade:** subir em outro servidor é provisionar uma VM, preencher um `.env` e rodar
   `docker compose up`.

**Não objetivos (v3)**

- GPU, multi-servidor e Kubernetes. A arquitetura deixa a porta aberta (seção 10).
- Editor próprio: os IDEs são os prontos (RStudio, JupyterLab, code-server).
- Execução sem sessão (um script disparado sozinho, por API ou por agenda recorrente). Fica para
  depois da v3; até lá, a v2 continua atendendo as automações que já existem.

---

## 2. Visão geral

```
                          authentik (trem.AUTH)
                OIDC + MFA            LDAP (contas POSIX: uid, gid, grupos)
                   │                              │
   ┌───────────────┼───────────────┐              │
 trem.FRONT     navegador        Serviços externos │       ═══ VM "exec" (zona sigilosa) ═══
 + serverScripts.FRONT (IDE da sessão)  (client credentials)
   │               │               │              ▼
   │      HTTPS    │               │        ┌────────────┐
   └──────────► edge (Caddy) ◄─────┘        │ sssd/nss   │ (usuários em todos os containers)
                   │                        └────────────┘
         ┌─────────┼───────────────────┐
         ▼         ▼                   ▼
   scripts-api   jupyterhub ──────► sessões (jobs do Slurm)
   (FastAPI)     + proxy                 │
    │  │   Postgres                      │
    │  └──► storage-gateway ──► /srv/exec/projects (LUKS + gocryptfs por projeto)
    │ slurmrestd (JWT por usuário)       ▲
    ▼                                    │ monta só a pasta do projeto
   slurmctld ◄── slurmdbd ◄── MariaDB    │
    │                                    │
    ▼                                    │
   slurmd ──► Apptainer: sessão de IDE ──┘
                 │  (rede só para a camada de saída)
                 ▼
          camada de saída: pkg-proxy (pacotes, só leitura) · git-gateway (repositórios do projeto)
                           · egress-proxy (projetos com internet liberada) ──► internet
```

**Fronteira de confiança.** Tudo acima, exceto o authentik, o trem.FRONT, o navegador e os
serviços externos, roda **dentro de uma VM dedicada** com disco criptografado. A VM é a fronteira.
Alguns containers precisam de privilégios (o `slurmd` e o `storage-gateway`); isso é aceitável
porque a VM não divide o kernel com o resto do servidor (mídia, torrent, LLM).

---

## 3. Componentes

Todos rodam como containers no `deploy/compose.yml`, organizados em perfis do Compose.

| Serviço | Imagem | Perfil | Papel |
|---|---|---|---|
| `edge` | Caddy | `edge` | Termina o HTTPS **dentro da VM** e roteia `scripts-api` e `jupyterhub` |
| `scripts-api` | do repositório **serverScripts.API** (FastAPI) | `control` | Regra de negócio: projetos, arquivos, sessões, horários, tranca, inatividade, prioridades, reservas, lotes de IA, auditoria |
| `scripts-db` | Postgres 16 | `control` | Estado do produto (seção 6) |
| `openbao` | OpenBao | `control` | Chaves de criptografia de cada projeto (gocryptfs), credenciais do `git-gateway`, segredos internos |
| `storage-gateway` | própria (Python) | `control` | Única peça fora das sessões que toca os arquivos, sempre **como o uid do usuário** |
| `slurmctld` | própria (Slurm) | `control` | Fila, prioridades, limites, reservas |
| `slurmdbd` + `mariadb` | própria (Slurm) + MariaDB | `control` | Contabilidade (fair-share) e histórico de uso |
| `slurmrestd` | própria (Slurm) | `control` | API REST do Slurm, usada só pela `scripts-api` |
| `munge` | dentro da imagem Slurm | todos | Autentica as mensagens entre os serviços do Slurm |
| `sssd` | própria | todos | Lê usuários e grupos do LDAP do authentik e os expõe aos outros containers |
| `ldap-outpost` | authentik outpost | `control` | Provedor LDAP do authentik, rodando perto da VM |
| `jupyterhub` | própria (JupyterHub + batchspawner + proxy) | `ide` | Abre, encaminha e encerra as sessões de IDE, cada uma como job do Slurm |
| `slurmd` | própria (Slurm + Apptainer) | `compute` | Executa as sessões e os jobs de preparação, aplica cgroups |
| `pkg-proxy` | espelhos: devpi (PyPI), verdaccio (npm), cache nginx (CRAN / Posit) | `egress` | Pacotes de CRAN, Posit Package Manager, PyPI e npm, **só leitura** (seção 7.1) |
| `git-gateway` | própria | `egress` | Git das sessões: só os repositórios vinculados ao projeto, com credencial guardada fora da sessão (seção 7.1) |
| `egress-proxy` | Squid | `egress` | Internet livre para projetos liberados pelo admin, com registro do domínio de cada conexão (decisão 12.24) |
| `edge-tunnel` | `fosrl/pangolin-cli` (Newt) | `edge` | Site do Pangolin **desta VM**: repassa TCP da VPS até o `edge`, e nada mais |

As **imagens das sessões** não são serviços: são imagens OCI publicadas no GHCR (`ide-rstudio`,
`ide-jupyter`, `ide-vscode`), com R, Python, Node, Quarto, Git, compiladores e bibliotecas de
sistema comuns (GDAL, PROJ). O `slurmd` as converte em `.sif` e guarda em cache.

### Por que cada escolha

- **Slurm**, e não Celery, RQ ou Airflow: é o único open source com **reserva de janela nativa**
  (usada para os horários garantidos e para os serviços externos), fair-share, limites por cgroup e
  contabilidade.
- **JupyterHub + batchspawner:** foi feito para "IDE como job da fila". Abre RStudio
  (`jupyter-rsession-proxy`), JupyterLab e VS Code (`code-server`) pelo mesmo caminho, entra pelo
  authentik e expõe uma API que a `scripts-api` usa para abrir, acompanhar e encerrar sessões.
- **Apptainer**, e não Docker, para a sessão: roda **como o usuário, sem root e sem daemon**, com
  `--containall`, a pasta do projeto como home e nenhuma outra pasta do servidor.
- **storage-gateway separado da API:** a API age em nome de qualquer usuário, e isso precisa de uma
  superfície mínima. O gateway lista, recebe em partes, renomeia, move e apaga, sempre com
  `setpriv --reuid=<uid> --regid=<gid> --groups=<gid do projeto>`. Ele **não tem operação de leitura de
  conteúdo**: a interface de Arquivos não consegue devolver uma base, nem se a API errar.
- **Caddy na VM, com o Pangolin só repassando TCP (decisão 12.2):** o TLS termina na VM. A VPS do
  Pangolin, compartilhada e administrada por terceiros, só vê bytes criptografados. O serviço usa
  um **subdomínio e uma porta próprios** (por exemplo, `exec.didilv93.com:8443`), com certificado
  por DNS-01 e um token da Cloudflare restrito à zona `didilv93.com`.

---

## 4. Identidade e permissões

- **Usuário:** conta no authentik, com MFA obrigatório. O provedor LDAP entrega `uidNumber` e
  `gidNumber` estáveis, e o `sssd` faz essa pessoa existir como usuário Linux em todos os
  containers e sessões.
- **Projeto:** **individual ou de equipe** (decisão 12.3). Cada projeto é um grupo do authentik
  `exec-proj-<slug>`, que vira um grupo POSIX dono da pasta (`2770` mais ACL padrão). Um projeto
  individual é um grupo com um membro. Pessoas e grupos são geridos **no authentik**; a plataforma
  não replica essa gestão.
- **Sem dono (decisão 12.14):** todos os membros de um projeto têm o mesmo poder: enviar e
  organizar arquivos, pedir sessões, ajustar a lista de pacotes do projeto, vincular repositórios
  Git e **encerrar o projeto**. Não há papéis no `scripts-db`; ser membro é estar no grupo do authentik. O Linux garante a
  fronteira entre projetos.
- **Admin (decisão 12.18):** é um usuário como os outros, com gerência sobre sessões e projetos,
  **sem acesso ao conteúdo**. Ele:
  - encerra a sessão de qualquer pessoa, muda classes e limites, estende a retenção, encerra
    projetos e cuida das reservas;
  - vê de cada projeto só metadados: nome, membros, espaço usado, último uso, classe e sessões;
  - **não** vê nomes nem conteúdo de arquivos, não abre sessões em projetos de que não é membro e
    não entra nos grupos dos projetos. A API de admin só devolve metadados, e o Linux reforça:
    a conta do admin não tem permissão nas pastas.

  Membros só encerram a própria sessão. Para trabalhar nos próprios dados, o admin usa seus
  próprios projetos, como qualquer usuário.
- **Serviço externo:** provedor OAuth2 no authentik com *client credentials*. Vira uma conta de
  serviço com uid próprio e uma **conta no Slurm** (cotas e reservas).
- **Token do Slurm:** a `scripts-api` gera um JWT do Slurm **para o usuário da requisição**, com
  vida curta. Toda sessão pertence ao usuário certo e entra na fair-share dele.

---

## 5. Fluxos principais

### 5.1 Arquivos (sem fila)

1. O portal lista a pasta do projeto: nome, tamanho, data e quem alterou.
2. Envio em partes, com retomada (protocolo **tus**), pela `scripts-api` até o `storage-gateway`,
   que grava **como o uid do usuário**. No fim, o hash é conferido e registrado (`file.uploaded`).
3. Criar pasta, renomear, mover e apagar, cada um registrado em auditoria.
4. **Não existe** abrir, pré-visualizar nem baixar. Para ver o conteúdo, o usuário abre uma sessão.
5. Enquanto outra pessoa está com uma sessão aberta no projeto (seção 5.6), os demais membros
   continuam podendo **enviar** arquivos, mas renomear, mover e apagar ficam bloqueados para não
   quebrar o que está rodando.

### 5.2 Pedir uma sessão

O usuário escolhe projeto, IDE, núcleos, duração e a lista de pacotes (seção 5.3). A memória
não é escolhida: cada núcleo traz uma fatia fixa, e o portal mostra o total (decisão 12.22). Há dois
modos (decisão 12.10):

**Horário marcado, garantido.**
1. A `scripts-api` calcula os **períodos livres** para aquele tamanho: capacidade da VM menos
   reservas de serviços, sessões já agendadas, a folga mínima para a fila e os períodos em que o
   projeto já está trancado (seção 5.6). O portal só oferece esses períodos.
2. Ao confirmar, a API cria uma **reserva do Slurm** só para aquela pessoa, com os recursos e a
   janela pedidos, e submete a sessão com `--reservation` e `--begin`. A garantia é da reserva: no
   horário, os recursos estão livres.
3. Cancelar devolve a reserva, e o período volta a aparecer como livre.

**Assim que possível.**
1. A sessão entra na fila da classe do projeto.
2. No fim do pedido, o portal mostra o **período previsto** (o `start_time` que o agendador calcula
   mais a duração).
3. A `scripts-api` acompanha a previsão. Se ela **adiantar** (uma sessão cancelada ou encerrada
   antes, por exemplo), o usuário recebe um **e-mail** com o novo período. Atrasos aparecem no
   portal.

Limites por pessoa (CPUs, memória e duração por sessão, sessões ao mesmo tempo, antecedência
máxima de agendamento) são QoS do Slurm, editáveis pelo admin.

### 5.3 Pacotes antes da sessão (decisão 12.9)

1. Cada IDE tem uma **lista padrão de pacotes**, mantida pelo admin. Qualquer membro pode ajustá-la
   para o projeto, e quem pede a sessão pode editá-la no pedido.
2. A lista é **instalada antes de a sessão ser liberada**, num **job de preparação** na partição
   `prep`:
   - sem nenhuma pasta de dados montada, só a biblioteca do projeto
     (`projects/<slug>/.libs/<runtime>/`);
   - rede só para o `pkg-proxy`;
   - com `pak` (R), `uv` (Python) e `npm` (Node).
3. Nas sessões agendadas, a preparação roda **antes do horário** marcado, para não consumir o
   período reservado. Nas sessões "assim que possível", roda logo depois do pedido.
4. Pacotes já instalados no projeto são reaproveitados; só o que falta é instalado.
5. Se algum pacote falhar, a sessão é liberada mesmo assim, com a lista do que falhou e o log da
   preparação, para o usuário resolver dentro do IDE.
6. Dentro da sessão, o usuário pode instalar mais pacotes pelo IDE ou pelo terminal, pelo mesmo
   `pkg-proxy`. Eles ficam na biblioteca do projeto para as próximas sessões.

### 5.4 A sessão

1. Na hora de começar, o batchspawner do JupyterHub submete o job na partição `ide`. O
   `jupyterhub` usa **servidores com nome**, um por projeto.
2. O job abre a pasta gocryptfs do projeto (chave pedida ao OpenBao pela `scripts-api`) e sobe o
   IDE em Apptainer:
   - a pasta do projeto é a home; nenhuma outra pasta do servidor é visível;
   - CPUs e memória presos ao pedido por cgroup;
   - rede só para a camada de saída (seção 7.1).
3. O portal mostra o progresso real ("preparando pacotes", "na fila", "iniciando", "pronta") e
   avisa por e-mail quando a sessão fica pronta.
4. **Persistência:** o encerramento por ociosidade do próprio JupyterHub fica **desligado**. Fechar
   o navegador só desconecta; processos, console, terminais e variáveis continuam vivos até o fim.
5. **Fim:** no `time_limit` do job. Avisos por e-mail e dentro do IDE 30 e 5 minutos antes. Pedir
   mais tempo é aceito na hora se não houver reserva ou agendamento colidindo.
6. Ao terminar, a pasta gocryptfs é fechada, a reserva (se houver) é liberada e a tranca do projeto
   cai.

### 5.5 Inatividade (decisão 12.11)

Uma sessão é **inativa** quando, ao mesmo tempo:
- nenhum navegador está conectado a ela (`last_activity` do JupyterHub), **e**
- o uso de CPU da sessão está perto de zero (amostrado pela `scripts-api` com `sstat`)

por mais de **30 minutos** (configurável pelo admin). Um script rodando com a aba fechada **não** é
inatividade. Aos 20 minutos, o usuário recebe um e-mail e um aviso no IDE; se nada mudar até os 30,
a sessão é encerrada. O período liberado pode adiantar outras sessões, que recebem o aviso da
seção 5.2. Como o limite é curto, a amostragem de CPU roda a cada minuto.

### 5.6 Uma sessão por projeto (decisão 12.12)

Um projeto tem **no máximo uma sessão** pedida, agendada ou aberta por vez, de qualquer membro.
- O `scripts-db` garante isso com uma *exclusion constraint* sobre os intervalos de tempo do
  projeto, então nem pedidos simultâneos escapam.
- Os outros membros veem "em uso por Fulano até 16h" e só podem pedir sessões para depois disso.
- Só o admin encerra a sessão de outra pessoa. Fora isso, a tranca cai quando a dona da sessão
  encerra, o tempo acaba ou a sessão fica inativa (seção 5.5).

### 5.6.1 Limites padrão (proposta, decisão 12.15)

Valores iniciais para a VM de **16 vCPUs e 40 GB** (decisão 12.20), ajustáveis pelo admin. Quando a
VM crescer na fase 8, os limites de CPU, memória e folga são revistos.

| Limite | Valor | Por quê |
|---|---|---|
| Sessão: CPUs | 1 a 8 (padrão 2) | metade da VM no máximo, para uma sessão grande não bloquear todo mundo |
| Sessão: memória | núcleos × fatia: ~2,4 GB por núcleo hoje (1 a 8 núcleos = 2,4 a 19 GB) | decisão 12.22: a reserva segura núcleos, e a memória vem com eles |
| Sessão: duração | 1 a 12 h (padrão 4 h) | um dia de trabalho; mais que isso pede uma nova sessão |
| Mais tempo | +1 h por pedido, até 12 h no total | só se não colidir com reserva ou agendamento |
| Sessões ao mesmo tempo por pessoa | 2 | de projetos diferentes, já que cada projeto tem uma só |
| Horas agendadas por pessoa | 40 h por semana | impede que uma pessoa reserve a semana inteira |
| Antecedência para agendar | de 30 min a 14 dias | 30 min dá tempo à preparação de pacotes |
| Granularidade dos períodos | 30 min | calendário legível |
| Folga sempre livre para "assim que possível" | 2 núcleos (e a memória deles) | quem não agendou sempre tem onde começar |
| Inatividade | 30 min, aviso aos 20 | decisão 12.11 |
| Preparação de pacotes | 2 núcleos (e a memória deles), até 30 min | instalação não precisa de mais; limite evita preparação presa |
| E-mail de previsão adiantada | ganho de 30 min ou mais | evita e-mail por qualquer minuto |
| Disco por projeto | 20 GB (admin aumenta) | bases grandes são exceção conversada |
| Git: tamanho de um envio | 10 MB por push, 2 MB por arquivo | código e notebooks cabem; bases não |
| Git: extensões recusadas | `.csv .tsv .xlsx .xls .parquet .feather .rds .rdata .sav .dta .sqlite .db .zip .gz` | formatos de dados e compactados |
| Saída que gera alerta | 50 MB enviados por sessão por dia, fora o Git | sessão normal só baixa; envio grande é anormal |

### 5.7 Fila e prioridades (decisão 12.7)

Cada trabalho tem uma **classe** (QoS do Slurm):

| Classe | Quem usa | Prioridade | Pode interromper |
|---|---|---|---|
| `alta` | projetos marcados pelo admin, por exemplo numa semana de entrega | maior | `fundo` |
| `normal` | sessões e preparações dos usuários | média | `fundo` |
| `fundo` | lotes de IA (seção 5.9) | menor | ninguém |

Reservas (sessões agendadas e serviços externos) ficam **acima de todas as classes** dentro da
janela reservada.

1. **Ordem da fila.** Sai primeiro a classe maior; dentro da classe, quem usou menos recentemente
   (fair-share) e há mais tempo espera.
2. **Preempção.** Sessões **nunca** são interrompidas. Uma sessão `alta` ou `normal` que não cabe no
   que sobrou interrompe um lote de IA (`PreemptType=preempt/qos`, `PreemptMode=REQUEUE`), que
   salva o progresso, volta para a fila e recomeça pelos itens pendentes. Cada interrupção custa uma
   nova carga do modelo (~3,5 a 6 min).
3. Para a IA não ficar parada para sempre: **envelhecimento** (a prioridade do lote sobe com a
   espera) e **janela garantida** opcional (uma reserva recorrente para a classe `fundo`, por
   exemplo das 2h às 6h).

**Recursos presos e ociosos.** Uma sessão segura CPU e memória mesmo parada, e a IA não usa o que
está alocado. Os controles são os limites por sessão, a inatividade (seção 5.5) e o relatório de uso
real ao fim de cada sessão ("pediu 16 GB, usou 2"). Um limite semanal por pessoa (CPU × horas) fica
disponível como QoS se a ocupação pedir.

### 5.8 Reserva de janela (serviços externos)

1. O serviço pede `POST /reservations` com início, fim e tamanho (por exemplo, 16 CPUs).
2. A `scripts-api` valida cota do cliente, antecedência mínima, duração máxima, conflito com outras
   reservas e **com sessões já agendadas**, e a folga mínima para os usuários.
3. A reserva é criada no Slurm para a conta do cliente; os jobs do cliente usam `--reservation`.
4. O portal mostra as reservas no calendário do admin, e o cálculo de períodos livres (seção 5.2)
   já as desconta.

### 5.9 IA em lotes (decisão 12.1)

O LLM (hoje o `trem-llm`, sempre ligado) passa a ser **um job da fila**, sem experiência de chat:
atende **lotes de operações solicitados por APIs**, como a análise de vagas do linkedinho.

1. Um serviço pede `POST /llm/batches` com os itens e um tempo máximo de IA.
2. A `scripts-api` cria um job na partição **`llm`**, classe `fundo`, que sobe o `llama-server` em
   Apptainer, **sem nenhuma pasta de projeto** e **sem rede de saída**, processa os itens e grava as
   respostas.
3. O serviço acompanha e busca as respostas pela API; nunca fala direto com o modelo.

A VM recebe quase toda a RAM do servidor, e o Slurm decide quando a IA (~80 GB) roda e quando as
sessões rodam. Fora da plataforma, o linkedinho e a trem.API trocam a chamada ao `trem-llm` por
pedidos de lote, e o `trem-llm` é desligado (fase 8).

### 5.10 Sessões de serviço (decisão 12.25)

Um serviço externo cadastrado (seção 4, client credentials) abre uma sessão com **uma imagem
própria** e conversa com ela por HTTP **através da `scripts-api`**. O primeiro uso é a LLM da
trem.API (imagem da trem.ia), em conversa, não em lote; o canal não sabe nada de LLM e serve a
qualquer serviço futuro.

**Contrato da imagem.** Atender HTTP em `$PORT`, no endereço que a plataforma passa, com uma rota de
saúde declarada no cadastro. Nada de Jupyter nem de peça da plataforma dentro dela. A imagem é
publicada pelo CI do repositório dela no `ghcr.io/didiprojects` e entra na VM **pelo digest**, só
convertida para `.sif` como as dos IDEs: nada é construído no servidor.

**Cadastro (admin).** Por cliente, cada serviço tem **opções em ordem de preferência**. Cada opção
é uma imagem (repositório + *digest*), os modelos que ela monta e o **recurso que precisa**: GPUs
e núcleos (a memória vem com os núcleos). Também o tempo máximo, a inatividade e a rota de saúde.
Exemplo: (1) imagem com CUDA e modelo maior, 1 GPU + 4 núcleos; (2) llama.cpp em CPU, 18 núcleos.
Cadastrar uma versão nova de uma opção aposenta a anterior. Pessoas não veem nem abrem sessões de
serviço.

**GPU.** É um recurso do Slurm (GRES `gpu`) que, por enquanto, **só as sessões de serviço** podem
pedir. A sessão de uma pessoa tem o campo, mas a `scripts-api` recusa qualquer GPU e o portal não o
mostra. Enquanto a VM não tem placa (`NODE_GPUS=0`), o nó não oferece nenhuma e as sessões de
serviço vão para a opção de núcleos.

**Fluxo.**

1. O serviço pede `POST /v1/services` com o nome do serviço e o **período** da sessão. A
   `scripts-api` consulta no Slurm as GPUs livres agora (menos as das próprias sessões de serviço
   ainda na fila) e fica com a primeira opção que cabe. Uma GPU ocupada não faz esperar: vale a
   próxima opção. A opção de núcleos sempre serve. A `scripts-api` escolhe uma porta livre da
   faixa de serviços e submete o job na partição `svc`, classe **`normal`**, como a conta de
   serviço do cliente (uid ≥ 10000, sem projeto montado), com os recursos da opção e o período
   como limite de tempo do job. O pedido é "assim que possível": o job espera na fila como a
   sessão de uma pessoa, e num dia cheio os núcleos podem só sobrar horas depois. Enquanto espera,
   a sessão mostra a previsão de início do Slurm. Para a LLM, o pedido inicial é de **1 h**.
2. O job roda a imagem em Apptainer (`--containall`, sem `/srv`, sem rede de saída) com `$PORT`.
3. A `scripts-api` testa a rota de saúde e publica `service.state_changed`
   (`starting` → `running` → `ended`), também em `GET /v1/services/{id}`.
4. O serviço fala com a sessão em `/v1/services/{id}/http/{caminho}`: a `scripts-api` repassa
   método, corpo e resposta com *streaming* (SSE e respostas longas da LLM), **sempre para o nó e a
   porta que ela mesma reservou** para aquele id; nada da requisição escolhe o destino.
5. A sessão **não fica sempre aberta**: termina no fim do período ou antes, se ficar ociosa. Cada
   chamada repassada conta como atividade; sem chamadas pelo tempo de inatividade do cadastro, a
   `scripts-api` encerra o job e libera os núcleos. `DELETE /v1/services/{id}` encerra antes.
6. Esperar a fila, o modelo subir e a sessão acabar é problema de quem consome: a trem.API (e o
   linkedinho, que usa a LLM por ela) trata "na fila", "ainda subindo" e "encerrada", e pede uma
   sessão nova quando precisar. Sem núcleos livres, a análise fica para quando a sessão estiver
   `running`: quem consome espera o tempo que a fila levar, sem desistir no meio.

**Pesos do modelo.** Fora da imagem, em `/srv/exec/models` no disco cifrado da VM, montados **só
leitura** na sessão de serviço e em nenhuma outra. O arquivo entra por operação do admin na VM
(como as demais, sem nada construído no servidor), com o *hash* conferido; o cadastro do cliente
diz quais modelos a imagem pode montar. A sessão continua sem rede de saída, então não baixa pesos
por conta própria.

**Entrada da trem.API, sem a VPS.** A trem.API roda no servidor físico, que alcança a VM pela rede
do libvirt. O `edge` (Caddy) ganha um segundo endereço, publicado **só no IP da VM nessa rede**
(`192.168.122.84`), que atende **apenas** `/v1/services/*` e repassa à `scripts-api`. O resto
(portal, hub, demais rotas da API) só existe pela entrada pública. Mesmo Caddy, mesmos filtros de
log, TLS com certificado por DNS-01 de um nome próprio (resolvido na trem.API por `extra_hosts`,
sem registro público). Quem chega ali: só o servidor físico e os containers dele, todos com o mesmo
IP de origem (`192.168.122.1`); a separação entre a trem e os demais é o token do cliente.

**Isolamento dentro do nó.**

- O firewall das sessões (`session-firewall.nft`) recusa a faixa de portas de serviço para uids de
  pessoas também em `127.0.0.0/8`, como já faz com as portas do Slurm: sem isso, a sessão de uma
  pessoa no mesmo nó falaria com o serviço pelo loopback.
- Uma cadeia de entrada no nó aceita a faixa de serviços só da `scripts-api`.
- Mudança de rede: `tests/e2e/test_egress.py` e um teste novo de serviço (pessoa não alcança a
  porta; `scripts-api` alcança; destino não sai do id).

**Relação com os lotes (5.9).** Continuam para trabalho em fila, sem pressa. A sessão de serviço é
para quem precisa de resposta na hora; o preço é ocupar núcleos enquanto está aberta, contido pelo
período e pela inatividade (o modelo de ~80 GB leva 18 núcleos, decisão 12.22).

---

## 6. Modelo de dados (`scripts-db`)

| Tabela | Conteúdo |
|---|---|
| `projects` | slug, nome, gid, classe, cota de disco, último uso, política de retenção |
| `project_members` | cópia dos membros do grupo do authentik, para consultas e auditoria |
| `project_repos` | repositórios Git vinculados ao projeto, permissão (só ler ou ler e enviar) |
| `package_lists` | lista padrão por IDE (admin) e ajustes por projeto |
| `sessions` | projeto, pessoa, IDE, CPUs, memória, modo (marcado ou quando possível), período previsto ou reservado (`tstzrange`, com *exclusion constraint* por projeto), estado, job e reserva no Slurm, preparação de pacotes, última atividade, uso real |
| `reservations` | serviço externo, início, fim, recursos, reserva no Slurm, estado |
| `clients` | serviços externos: client_id do authentik, conta no Slurm, cotas |
| `llm_batches` | serviço, itens, estado, tempo de IA usado, interrupções |
| `egress_events` | sessão, destino, método, bytes enviados, decisão (liberado ou bloqueado) |
| `audit_events` | quem, o quê, projeto, alvo, IP, quando. **Só inserção**. O alvo de eventos de arquivo é guardado como hash do caminho e tamanho, não como nome, porque nomes de arquivo também podem ser sigilosos |

No disco, e não no banco:

```
/srv/exec/                      (volume LUKS da VM)
├── projects/<slug>/            (gocryptfs, aberto só durante sessões e operações do gateway)
│   ├── ...                     organizado pelo usuário (scripts, bases, resultados)
│   └── .libs/<runtime>/        biblioteca de pacotes do projeto
├── prep-logs/<session-id>.log  log da preparação de pacotes
└── images/                     cache dos .sif
```

---

## 7. Segurança

| Ameaça | Mitigação |
|---|---|
| Um usuário lê dados de outro projeto | Grupo POSIX por projeto; `storage-gateway` agindo como o uid; sessão em Apptainer montando só o próprio projeto; testes automatizados de acesso cruzado (seção 9) |
| A interface de Arquivos devolve uma base | O `storage-gateway` não tem operação de leitura de conteúdo |
| Dados saem pela internet a partir da sessão | Camada de saída controlada (seção 7.1) |
| Dados saem pelo navegador do IDE (download, copiar) | Download de arquivos desligado nos IDEs onde a configuração permitir (a confirmar na fase 2); o que a pessoa vê na tela não tem como ser bloqueado, e é por isso que só membros do projeto abrem sessões |
| Pacote malicioso | A preparação roda sem dados. Na sessão, o pacote só alcança a camada de saída, com os mesmos limites do usuário |
| Disco ou backup vazado | LUKS na VM; gocryptfs por projeto; backups criptografados (restic) com chave fora da VM |
| Terceiro no caminho vê os dados | TLS termina no Caddy dentro da VM; a VPS do Pangolin só repassa TCP (decisão 12.2) |
| Quem administra o Pangolin alcança outros serviços da VM | O `edge-tunnel` fica numa rede Docker isolada em que **só o Caddy existe** |
| A IA (conteúdo não confiável) alcança dados | Job `llm` sem montagem de projetos, com usuário próprio e sem rede de saída |
| Sessão de serviço vira porta para dentro da VM | Só imagens cadastradas por *digest*; job sem projeto e sem saída; a `scripts-api` repassa só para a porta que reservou para o id; pessoas não alcançam a faixa de serviços nem pelo loopback (seção 5.10) |
| Container do servidor físico alcança a entrada local | Ela atende só `/v1/services/*`, com token do cliente; o restante da plataforma não existe nela (seção 5.10) |
| Credencial roubada | MFA obrigatório; tokens curtos; JWT do Slurm por requisição; credenciais do Git fora da sessão |
| Abuso de recursos | QoS e limites por pessoa; cgroups; inatividade; uma sessão por projeto |
| Escalada a partir de container privilegiado | Só `slurmd` e `storage-gateway` são privilegiados, sem portas expostas; a VM isola do resto do servidor |
| Segredo dentro de imagem | Nenhum. Segredos por `.env` ou *Docker secrets* (corrige o `REPO_TOKEN` gravado na imagem da v2) |
| O admin da plataforma lê dados sigilosos | O papel de admin só gerencia: a API de admin devolve metadados, sem nomes nem conteúdo de arquivos; a conta do admin não está nos grupos dos projetos; a auditoria guarda caminhos como hash. Quem tem **root na VM** continua sendo a confiança técnica final: as pastas gocryptfs ficam fechadas fora das sessões, mas durante uma sessão o conteúdo está aberto no servidor. Por isso o root da VM é separado do papel de admin e cada acesso a ele é registrado |
| Ninguém sabe quem fez o quê | `audit_events` + `egress_events` + contabilidade do Slurm + eventos do authentik |

### 7.1 Saída para a internet (decisão 12.13)

As sessões têm internet, porque instalar pacotes e sincronizar com o Git fazem parte do trabalho.
Como a sessão também tem os dados, a saída é tratada como o maior risco da plataforma e passa por
camadas:

1. **Sem rota direta.** A rede das sessões só alcança a camada de saída. Um firewall na VM
   (nftables) bloqueia qualquer outro destino, e não há DNS externo: quem resolve nomes são os
   proxies.
2. **Pacotes, sempre e só leitura (`pkg-proxy`, decisão 12.24).** Espelhos internos de CRAN /
   Posit Package Manager, PyPI e npm, em qualquer sessão: os IDEs já vêm configurados para eles.
   Espelhos por construção não aceitam envio, então publicar um pacote com os dados é impossível,
   sem inspeção TLS e sem CA interna nas imagens.
3. **Git só com os repositórios do projeto (`git-gateway`).** A sessão não fala com o GitHub: o
   remoto aponta para o gateway, que:
   - só encaminha para os repositórios vinculados ao projeto por um membro (`project_repos`);
   - guarda a credencial (GitHub App ou token de deploy) no OpenBao, nunca na sessão;
   - recusa envios acima de um tamanho e arquivos com extensão de base de dados (`.csv`, `.xlsx`,
     `.parquet`, `.rds`, ...), configuráveis pelo admin;
   - registra cada envio: pessoa, repositório, quantidade de commits e de arquivos, e bytes (sem
     nomes de arquivo).
4. **Internet livre (`egress-proxy`, decisão 12.24)**, só em projetos que o admin liberou. Sem
   lista de domínios: a sessão desses projetos sai para qualquer destino, e o proxy registra o
   domínio de cada conexão (sem abrir o HTTPS). Por padrão, projeto sem internet.
5. **Registro e alerta.** Toda conexão de saída vira um `egress_event`. Bytes enviados por sessão
   acima de um limite geram alerta para o admin.

**Risco que sobra:** num projeto com internet liberada, qualquer membro pode enviar dados para fora;
sem internet, um repositório vinculado pode receber dados escondidos em código. A defesa é liberar
internet só onde o admin aceita o risco, o registro de tudo e o alerta de volume. A tela de admin e
a de abrir sessão deixam isso explícito. Enviar arquivos para o projeto (portal ou botão de upload
do IDE) não depende da internet da sessão.

### 7.2 Retenção e criptografia

**Retenção (decisão 12.5):** o projeto é apagado **30 dias** depois do último uso (envio de arquivo
ou sessão). Todos os membros recebem um aviso 7 dias antes. Os backups seguem o mesmo prazo.

**Criptografia por projeto (decisão 12.4):** além do LUKS do disco, cada projeto é uma pasta
**gocryptfs** com chave própria no **OpenBao**. A pasta só fica aberta durante uma sessão ou uma
operação do `storage-gateway`. Apagar a chave torna o projeto ilegível, inclusive nos backups.

---

## 8. Repositórios (decisão 12.6)

A plataforma é dividida em três repositórios dedicados. O repositório **serverScripts** original
fica só com a v2, até a migração (fase 7).

| Repositório | Conteúdo |
|---|---|
| **serverScripts.INFRA** | a **plataforma**: VM, Compose, imagens (Slurm, IDEs, JupyterHub), `storage-gateway`, `git-gateway`, camada de saída, configuração de segurança |
| **serverScripts.API** | a `scripts-api` e o `scripts-worker` (FastAPI + Postgres; mesma imagem, dois processos): projetos, arquivos, sessões, horários, tranca, inatividade, pacotes, prioridades, reservas, lotes de IA, auditoria |
| **serverScripts.FRONT** | o portal, como **micro-frontend** carregado pelo trem.FRONT |

Cada repositório tem a sua proposta detalhada em `docs/` (arquitetura, contrato, dados, telas,
roteiro). Os nomes dos serviços no Compose continuam `scripts-api`, `scripts-worker` e `scripts-db`.

**trem.FRONT vira um shell de micro-frontends.** Ele continua cuidando do login no authentik, do
layout, do tema, do menu e do registro de produtos. O **serverScripts.FRONT** é um *remote* (Module
Federation, com `@module-federation/vite`) que expõe as rotas do produto e recebe do shell a sessão
e o cliente HTTP. O IDE da sessão abre numa aba própria, servida pelo `jupyterhub`, com login pelo
mesmo authentik.

Estrutura do serverScripts.INFRA (detalhada em `docs/ARQUITETURA.md` e `docs/COMPONENTES.md`):

```
serverScripts.INFRA/
├── deploy/
│   ├── compose.yml              perfis: control, compute, ide, egress, edge
│   ├── .env.example
│   └── config/
│       ├── slurm.conf.tmpl      CPUs e memória do nó detectados no boot
│       ├── cgroup.conf
│       ├── slurmdbd.conf.tmpl
│       ├── sssd.conf.tmpl
│       ├── jupyterhub_config.py batchspawner, servidores com nome, sem encerramento por ociosidade
│       ├── squid/               pkg-proxy e egress-proxy (listas, inspeção TLS)
│       ├── nftables.conf        rede das sessões só para a camada de saída
│       └── Caddyfile
├── images/
│   ├── slurm/                   uma imagem para ctld, dbd, restd e slurmd (com Apptainer)
│   ├── ide-rstudio/             R + RStudio Server + Quarto + Git + compiladores
│   ├── ide-jupyter/             JupyterLab + Python + IRkernel + Git + compiladores
│   ├── ide-vscode/              code-server + R + Python + Node + Git + compiladores
│   ├── sssd/
│   └── jupyterhub/
├── services/
│   ├── storage-gateway/         socket unix, sem leitura de conteúdo, com testes
│   └── git-gateway/             proxy Git por projeto, com testes
├── infra/
│   ├── bootstrap.sh             prepara a VM: LUKS, Docker, usuários de serviço
│   └── cloud-init.yaml
└── docs/                      plano (docs/plano/) e documentos da infraestrutura
```

---

## 9. Testes e CI

- **Unitários:** `scripts-api` (pytest, Postgres real), `storage-gateway` e `git-gateway`.
- **Integração em CI:** o GitHub Actions sobe o `deploy/compose.yml` completo, com um LDAP de teste,
  e verifica:
  1. **sessão**: RStudio, JupyterLab e VS Code abrem como job; um script continua rodando depois de
     o navegador desconectar; a sessão termina no tempo pedido;
  2. **acesso cruzado**: o usuário A tenta listar, enviar, renomear e montar o projeto de B pela
     API, pelo gateway e de dentro da sessão. Tudo deve falhar;
  3. **terminal**: de dentro da sessão, `ls /srv`, `ls /home/outro` e afins falham;
  4. **saída**: `curl` para um domínio fora da lista falha; `twine upload` e `npm publish` falham;
     `git push` para um repositório não vinculado e um push com `.csv` falham; um push permitido é
     registrado;
  5. **agendamento**: uma sessão marcada começa no horário mesmo com a fila cheia; dois pedidos
     simultâneos para o mesmo projeto não passam juntos;
  6. **inatividade**: sessão sem navegador e sem CPU é encerrada; com script rodando, não;
  7. **limites**: sessão que passa da memória é contida e avisada.
- **Imagens:** construídas no CI, com tag pelo SHA, publicadas no GHCR e varridas com Trivy.
- **Deploy:** o servidor só puxa as imagens e roda `docker compose up -d`. Nada é construído no
  servidor.

---

## 10. Portabilidade e crescimento

- **Requisitos do host:** um hipervisor (KVM/libvirt ou nuvem) para a VM, ou uma máquina dedicada.
- **Instalar em outro servidor:** criar a VM com `infra/cloud-init.yaml`, rodar
  `infra/bootstrap.sh`, preencher o `.env` e subir os perfis do Compose.
- **Recursos do nó:** o `slurm.conf` é gerado no boot com os CPUs e a memória da VM.
- **Mais de um servidor (futuro):** outra VM sobe só o perfil `compute` e entra no `slurmctld` pela
  mesma chave `munge`, por uma rede privada. Os projetos passam a precisar de armazenamento
  compartilhado (NFS sobre a rede privada, ou CephFS). Com GPU, basta uma partição nova.
- **Kubernetes (futuro):** o Slinky, operador da SchedMD, roda o Slurm em Kubernetes.

---

## 11. Fases

Cada fase termina com uma entrega verificável e um PR por bloco coeso.

| Fase | Entrega | Critério de aceite |
|---|---|---|
| **0. Fundação** | VM "exec" com LUKS e Docker (16 vCPUs, 40 GB, decisão 12.20); provedor LDAP no authentik; token da Cloudflare restrito à zona (DNS-01 do Caddy); subdomínio e porta do Resource TCP no Pangolin | `bootstrap.sh` sobe a VM do zero; um usuário do authentik aparece no `getent passwd` dentro de um container; o Caddy responde pelo Pangolin com certificado válido |
| **1. Cluster em containers** | Slurm completo no compose com `sssd`; classes `alta`/`normal`/`fundo` com preempção; reservas por pessoa | job como usuário do authentik roda; limite de memória aplicado; reserva de uma pessoa garante o horário com a fila cheia; job `normal` interrompe e devolve um `fundo` |
| **2. Sessões** | JupyterHub + batchspawner; imagens `ide-rstudio`, `ide-jupyter`, `ide-vscode`; terminal restrito à pasta; persistência sem a aba; download dos IDEs desligado onde houver opção | abrir cada IDE como job, rodar um script, fechar o navegador, voltar e encontrar o script terminado e o console intacto; terminal não sai da pasta |
| **3. Saída controlada** | firewall da rede das sessões; `pkg-proxy`; `git-gateway`; `egress-proxy`; job de preparação de pacotes | testes de saída da seção 9 verdes; preparação instala a lista padrão antes da sessão abrir |
| **4. serverScripts.API + storage-gateway** | projetos e membros; Arquivos (tus, sem leitura); sessões nos dois modos com períodos livres; e-mail de adiantamento; tranca por projeto; inatividade; gocryptfs + OpenBao; retenção; auditoria | fluxo completo pela API; testes de acesso cruzado, agendamento e inatividade verdes |
| **5. Micro-frontends** | trem.FRONT vira shell; serverScripts.FRONT com Arquivos, Nova sessão, Sessões e as telas de admin | uma pessoa sem conhecimento de servidor envia uma base, pede uma sessão e roda um script sem ajuda |
| **6. Reservas e serviços externos** | client credentials, cotas, `POST /reservations`, calendário | reserva bloqueia os recursos e some dos períodos livres; cota excedida é recusada |
| **7. Operação e migração** | backups restic, monitoramento, revisão de segurança, migração dos usuários atuais | restauração testada; usuários da v2 trabalhando na v3. A v2 só é desligada quando a execução sem sessão existir ou ninguém depender dela |
| **8. IA em lotes** | partição `llm`; `POST /llm/batches`; linkedinho e trem.API migrados; `trem-llm` desligado; VM cresce para ~100 GB. **Obrigatória antes da produção** (decisão 12.20) | uma sessão do linkedinho roda como job da fila e cede a máquina às sessões dos usuários |
| **9. Sessões de serviço** | partição `svc`; cadastro de imagens por cliente; `/v1/services` com repasse HTTP; entrada local no IP do libvirt; firewall da faixa de serviços; trem.API conversando com a LLM da trem.ia (decisão 12.25) | a trem.API abre a sessão pela entrada local, conversa com *streaming* e a sessão fecha por inatividade; uma sessão de pessoa no mesmo nó não alcança o serviço |

As fases 1 a 3 são o maior risco técnico (Slurm e Apptainer em containers, `sssd` compartilhado,
sessões persistentes e inspeção TLS), por isso vêm antes de qualquer tela.

---

## 12. Decisões

1. **Capacidade (2026-11-24):** o LLM entra na fila como partição `llm`, em lotes pedidos por API,
   sem chat (seção 5.9). VM com **~24 threads e ~110 GB**, divididos pela fila
   (tamanho final; começa menor, decisão 12.20).
2. **Acesso (2026-11-24):** pelo Pangolin já existente, com **Resource TCP** num subdomínio e numa
   porta próprios; TLS no Caddy dentro da VM; o túnel da VM só enxerga o Caddy.
3. **Projetos (2026-11-24):** individuais e de equipe, desde o início (seção 4).
4. **Criptografia por projeto (2026-11-24):** gocryptfs + chaves no OpenBao (seção 7.2).
5. **Retenção (2026-11-24):** 30 dias após o último uso, com aviso 7 dias antes (seção 7.2).
6. **Repositórios (2026-11-24):** serverScripts.INFRA, serverScripts.API e serverScripts.FRONT dedicados; o trem.FRONT vira shell de
   micro-frontends (seção 8).
7. **Prioridades (2026-11-24):** classes `alta`/`normal`/`fundo`, preempção só da IA, envelhecimento,
   janela opcional para a IA e tela de administração (seção 5.7).
8. **Experiência (2026-11-24):** duas interfaces, Arquivos (sem fila, sem leitura de conteúdo) e
   Sessões de IDE (na fila, com terminal restrito à pasta e persistentes com a aba fechada). O
   fluxo anterior de execuções por etapas foi abandonado (seção 1).
9. **Pacotes (2026-11-24):** lista padrão por IDE, editável, instalada num job sem dados antes de
   liberar a sessão (seção 5.3).
10. **Agendamento (2026-11-24):** horário marcado é garantido por reserva do Slurm e o portal só
    oferece períodos livres; "assim que possível" informa o período previsto e avisa por e-mail
    quando adiantar (seção 5.2).
11. **Inatividade (2026-11-24):** sessão sem navegador e sem uso de CPU por 30 minutos é
    encerrada, com aviso aos 20 (seção 5.5).
12. **Tranca (2026-11-24):** uma sessão por projeto de cada vez; os demais membros ficam bloqueados
    enquanto ela existir (seção 5.6).
13. **Internet (2026-11-24):** as sessões têm internet, com todas as camadas de controle da seção
    7.1. Refinada pela decisão 12.24.
14. **Sem dono (2026-11-24):** todos os membros de um projeto têm o mesmo poder; só o admin encerra
    sessões de outras pessoas (seção 4).
15. **Limites (2026-11-24):** proposta da seção 5.6.1, a validar no uso.
16. **Encerrar projeto (2026-11-24):** qualquer membro ou o admin. Encerrar apaga os arquivos e
    destrói a chave do projeto no OpenBao, o que torna os backups ilegíveis; não há volta. Com uma
    sessão aberta ou agendada, o projeto só é encerrado depois que ela termina ou é cancelada.
17. **Arquivos durante a sessão de outra pessoa (2026-11-24):** os demais membros continuam
    enviando, mas não renomeiam, movem nem apagam (seção 5.1).
18. **Admin sem acesso ao conteúdo (2026-11-24):** o admin gerencia sessões e projetos por
    metadados, sem ver nomes nem conteúdo de arquivos (seção 4).
19. **Fundação da VM (2026-11-25):** para no máximo 5 projetos e 2 pessoas no primeiro ano:
    - disco de dados de **300 GB** em `qcow2` (cresce conforme o uso) no HDD; o SSD fica com o
      disco de sistema da VM;
    - entrada por **Resource TCP** do Pangolin, com o HTTPS terminado dentro da VM (a VPS não vê o
      tráfego); endereço e porta são configuração (`PUBLIC_HOST`, `PUBLIC_PORT` no `deploy/.env`);
    - disco destravado **manualmente** por SSH (`unlock.sh`) depois de um reboot;
    - *unseal* do OpenBao no mesmo `unlock.sh`, com a chave no disco cifrado.
20. **Tamanho inicial da VM (2026-11-25):** **16 vCPUs e 40 GB**. O servidor divide a memória com o
    `trem-llm` (até 80 GB enquanto analisa), outra VM de 16 GB, o qBittorrent e os containers de
    mídia e do trem: no pico, não sobra mais que isso com garantia. A VM devolve ao servidor a
    memória que libera (*free page reporting*), mas o que ela promete às sessões precisa existir de
    verdade. Durante o desenvolvimento, o linkedinho não analisa enquanto testamos sessões pesadas.
    **Antes da produção**, a fase 8 é adiantada: a IA vira lote preemptível dentro da VM, o
    `trem-llm` é desligado e a VM cresce para ~100 GB.
    **Atualização (2026-12-04):** o `trem-llm` foi desligado no servidor e a VM foi para **24 vCPUs e
    108 GB**; o Slurm anuncia 22 núcleos e 103334 MB (4697 MB por núcleo), e o job do modelo de
    ~80 GB cabe em 18 núcleos. A scripts-api lê esse tamanho do Slurm, sem valor próprio.
21. **Nome dos grupos de projeto (2026-11-25):** `exec-proj-<slug>` no authentik, em vez de
    `exec:proj:<slug>`. O `:` separa os campos do formato de grupo POSIX: com ele, `getent group`
    falha ("Invalid argument") e `chown pessoa:grupo` fica ambíguo. Medido no teste de identidade
    do serverScripts.INFRA.
22. **Memória vem com os núcleos (2026-11-25):** a pessoa escolhe núcleos; cada núcleo traz
    `NODE_MEMORY_MB / NODE_CPUS` de memória (~2,4 GB hoje, ~4 GB quando a VM crescer na fase 8), e
    o portal mostra o total. Motivo: a reserva do Slurm segura núcleos, não memória; medido no
    serverScripts.INFRA (PR 1.6), uma sessão agendada ficou parada no horário porque o job de
    outra pessoa ocupava a memória, e pedir memória na reserva é ignorado (`TRES=cpu=1`). Com a
    memória presa ao núcleo (`DefMemPerCPU`/`MaxMemPerCPU` em todas as partições), quem pede mais
    memória leva mais núcleos, nunca a memória de outra sessão. Vale também para os lotes de IA:
    o Slurm não interrompe um lote para liberar memória a uma sessão reservada que espera (medido
    no PR #14), então um lote com o modelo grande ocupa os núcleos correspondentes. Custo aceito: quem precisa de muita memória e pouca CPU ocupa núcleos ociosos;
    o relatório de uso ao fim da sessão mostra isso. Descartada: a API segurar e liberar sessões
    "assim que possível" conforme a memória das reservas (mais lógica, CPU e memória
    independentes).
23. **Aviso de fim e de inatividade dentro do IDE (2026-11-26):** a fonte é o próprio job no
    Slurm. Como root no nó (a pessoa não fala com o Slurm, roadmap 3.1), `session-notice.sh` lê a
    cada 30 s o fim de cada job
    (o limite de tempo, já com prorrogações) e o aviso de inatividade que a API deixa no
    comentário do job (`exec-idle:<horário do encerramento>`, gravado pela identidade de operador
    via slurmrestd). Ele escreve o aviso pronto em `/run/exec/notice`, montado só para leitura na
    sessão: 30 e 5 minutos antes do fim, e o de inatividade. Cada IDE só mostra o que está lá:
    notificação no JupyterLab (extensão própria), aviso no VS Code (extensão embutida), janela e
    linha no console do RStudio (`Rprofile.site`) e linha em todo terminal. Motivo: o fim real
    está no Slurm, então prorrogar ou encurtar a sessão muda o aviso sem a API precisar alcançar a
    sessão, e a sessão continua sem rota para a API. Limite aceito: no RStudio, um script rodando
    no console adia a janela até ele terminar; o terminal e o e-mail cobrem esse caso. Descartada:
    página ou banner do hub (o IDE ocupa a aba inteira, e o hub não entra nas páginas do IDE).

24. **Internet nas sessões (2026-11-26):** pacotes sempre, em qualquer sessão, pelos espelhos
    internos (CRAN / Posit, PyPI, npm); internet livre é opção **por projeto, liberada pelo
    admin**, e sai pelo `egress-proxy`, que registra o domínio de cada conexão sem abrir o HTTPS.
    Substitui a lista de domínios por projeto da decisão 13 e fecha a questão de inspeção TLS ou
    espelhos: espelhos, sem CA interna nas imagens. Proposta discutida: a pessoa escolher a cada
    sessão se quer internet; descartada porque a sessão tem os dados do projeto montados, e
    qualquer membro abriria um caminho de saída deles, anulando o download desligado, o
    `git-gateway` e o registro de saída. Com os espelhos, "sem internet" continua prático
    (`install.packages`, `pip install`, `npm install` funcionam). Enviar arquivos para o projeto
    não depende da internet da sessão.

25. **Sessões de serviço (2026-12-05):** um serviço cadastrado abre uma sessão com imagem própria
    e fala com ela só através da `scripts-api` (seção 5.10); o canal é genérico, e a LLM da trem.ia
    é o primeiro uso. Revê a decisão 1 ("sem chat") para quem precisa de resposta na hora; os lotes
    continuam. A trem.API, no servidor físico, entra por um endereço do `edge` publicado só no IP
    da VM na rede do libvirt e restrito a `/v1/services/*`, sem passar pela VPS. Descartadas: (a)
    a trem.API falar direto com a sessão pelo proxy do hub, que obrigaria toda imagem de serviço a
    trazer o servidor do Jupyter e espalharia tokens do hub fora da VM; (b) a entrada pública pelo
    Pangolin, que expõe o canal à internet inteira e põe cada resposta da LLM numa ida e volta à
    VPS. Custo aceito: uma segunda entrada na VM, alcançável por qualquer container do servidor
    físico, contida pelo token do cliente e pelas poucas rotas que ela atende.
    **Detalhe (2026-12-05):** classe `normal`, com o período pedido como limite do job (1 h para
    a LLM, "assim que possível"); a sessão não fica sempre aberta e é liberada se ficar ociosa;
    quem consome trata a espera e o fim. Pesos em `/srv/exec/models`, só leitura, fora da imagem.
    Descartada: classe `fundo`, que cederia a máquina às pessoas no meio de uma conversa.
    **Detalhe (2026-12-06):** o serviço tem opções por recurso (GPU e núcleos), e vale a
    primeira com GPU livre na hora; senão, a de núcleos, que espera a fila. GPU é GRES do Slurm,
    por ora só para sessões de serviço. Descartada: esperar a GPU ocupada, que deixaria a
    conversa parada por até uma sessão inteira de outro cliente.

**Em aberto, para as próximas rodadas de detalhe:**

- Lotes de IA e reservas futuras (fase 8): com a memória presa aos núcleos, o lote do modelo grande
  ocupa quase a VM inteira. Verificar se ele começa quando há uma sessão agendada mais adiante e se
  é interrompido no início dela.
