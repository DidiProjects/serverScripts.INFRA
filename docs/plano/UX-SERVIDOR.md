# Servidor: nova experiência (arquitetura)

Proposta de 2026-12-02, do dono do produto, com protótipo navegável em
https://claude.ai/artifact/TrFz3u9H6xpPKMvvcFZ7CT (5 telas). Este documento diz o que muda em cada
repositório para chegar lá, em que ordem, e o que precisa ser provado antes.

---

## 1. O que muda para a pessoa

| Hoje | Proposta |
|---|---|
| Produto "Scripts" no menu do trem, com "Arquivos" e "Sessões de IDE" | Um item **Servidor**, com **Arquivos** e **Sessões** |
| Arquivos: tabela própria, uma ação por vez | Gerenciador **SVAR File Manager**: árvore, seleção múltipla (Ctrl/Shift/Ctrl+A), ações em lote, menu de contexto, modos Cartões/Tabela/Painéis, painel de detalhes, **barra de uso do disco do projeto** |
| Sessões: lista de cartões + formulário genérico | Aba **Iniciar**: sessões abertas e um cartão por IDE (JupyterLab, RStudio, VS Code e **Terminal**, este a implementar); aba **Histórico** |
| Formulário: núcleos num campo numérico, horas em número, horário marcado por lista de janelas | Núcleos com **autocomplete** (a memória vem junto e aparece em cada opção); **duração hh:mm** com mínimo e máximo; horário marcado com **calendário (MUI X DatePicker)** e **hora digitada hh:mm** |
| Tela "IA em lotes" no admin | **IA sai da experiência**: lotes e reservas pedidos por serviços (linkedinho e outros) aparecem só no **histórico do admin**, filtrável por Pessoas / Serviços externos |

Nada muda no que protege os dados: sem baixar, sem visualizar conteúdo, sem copiar arquivo por
fora de uma sessão; os IDEs guardam os próprios arquivos em `.ide` (INFRA #54), que o portal não
mostra.

---

## 2. serverScripts.FRONT

### 2.1 Navegação

- `src/remote/manifest.ts`: `label: 'Servidor'`; `menu`: **Arquivos** (`arquivos`) e **Sessões**
  (`sessoes`, com o selo de sessões abertas). O contrato do shell (`contract: 1`) não muda: o trem
  continua montando um produto com menu.
- `adminMenu`: sai **IA em lotes** (`AiPage` é removida); entra **Histórico** (2.5). O ajuste da
  janela da IA (`llm.window` em Prioridades e limites) é configuração do admin, não experiência da
  pessoa, e fica.
- Ctrl K: "Nova sessão de JupyterLab / RStudio / VS Code" por IDE, levando ao formulário já com o
  IDE escolhido.

### 2.2 Arquivos com SVAR File Manager

- Dependência: `@svar-ui/react-filemanager` **2.6.0** (MIT, sem edição paga; `react >= 18`), com o
  tema **Material** do próprio pacote e as cores do tema do trem por variáveis CSS. Entra como
  dependência do remote, não compartilhada com o shell.
- **Dicionário pt-BR próprio** (a biblioteca só traz inglês e chinês), passado pelo `Locale` de
  `@svar-ui/react-core`: "Meus arquivos", "Adicionar", "Nova pasta", "Enviar arquivos", "Apagar",
  "Recortar", "Colar", "de … usados", "Parece que não há nada aqui" etc.
- **Adaptador** (`src/services/fileManagerAdapter.ts`) entre as ações da biblioteca e a API, por
  `api.intercept` / `api.on`:

  | Ação da SVAR | O que faz aqui |
  |---|---|
  | `request-data` (pasta aberta) | `GET /v1/projects/{slug}/files?path=` → itens `{id: "/<caminho>", type: "folder"\|"file", size, date}`; `.ide` filtrada na raiz |
  | `create-file` com `file.file` (envio, por botão ou arrastar) | **interceptada**: entrega o `File` ao envio tus que já existe (`useUploads`), que retoma se a conexão cair; a lista atualiza quando o envio termina. Verificado no código da 2.6.0: `Layout.handleUpload` transforma cada arquivo escolhido ou arrastado nessa ação |
  | `create-file` de pasta | `POST …/files/folders` |
  | `rename-file` | `POST …/files/rename` |
  | `move-files` (recortar/colar, arrastar entre painéis, "Mover para…") | `POST …/files/move` com vários caminhos de uma vez |
  | `delete-files` | `POST …/files/delete` com vários caminhos, depois de uma confirmação que lista os itens |
  | `copy-files`, `download-file`, `open-file` de arquivo | **bloqueadas** (`return false`): o produto não copia nem entrega conteúdo |
  | "Novo arquivo" (vazio) | fora do menu `add` (`menuOptions`) |

- `drive = { used, total }` vem do detalhe do projeto (`disk.used`, `disk.quota`), já existente.
- **Tranca** (sessão de outra pessoa no projeto): `readonly` na biblioteca, mais a faixa que já
  existe; envios continuam liberados, como hoje.
- Fora do componente, no topo da página: o seletor de projeto, o aviso de retenção e o botão
  **"<IDE> aberto · voltar"** quando há sessão pronta nesse projeto (o `open_url` da lista,
  API #58).
- O painel de envios (progresso por arquivo) continua sendo do portal, no canto da tela.

### 2.3 Sessões, aba Iniciar

- Rotas: `sessoes` (Iniciar) e `sessoes/historico`.
- Topo: as sessões abertas, na fila ou marcadas, com Abrir / +1 h / Encerrar (as ações de hoje).
- Catálogo: um cartão por IDE, vindo da API (3.3), para que o **Terminal** apareça sozinho quando
  existir; enquanto `available: false`, o cartão mostra "Em breve".
- "Iniciar" leva a `sessoes/nova?ide=<id>`.

### 2.4 Nova sessão

- **Núcleos**: `Autocomplete` do MUI com as opções de `min` a `max` dos limites, cada uma com a
  memória (`núcleos × memória por núcleo`); aceita digitar.
- **Duração**: campo com máscara `hh:mm`, `min`/`max` dos limites (por exemplo 00:30 a 12:00);
  enviado à API como duração ISO 8601 (`PT3H30M`).
- **Quando**: "Assim que possível" (mostra a previsão) ou "Horário marcado":
  `DatePicker` do `@mui/x-date-pickers` (MIT; locale ptBR; adaptador dayjs) com os dias sem
  horário livre desabilitados, e a **hora digitada** `hh:mm`; abaixo, as janelas livres do dia.
  Enviado como data-hora RFC 3339 com fuso (`2026-12-04T09:00:00-03:00`).
- Pacotes: recolhido por padrão ("Pacotes instalados antes de abrir · R (12)").
- Resumo fixo ao lado com o botão "Pedir sessão" / "Marcar sessão".

### 2.5 Histórico

- Pessoa (`sessoes/historico`): sessões encerradas com filtros de projeto e período, uso real em
  barras (memória de pico e núcleos médios, API #60) e o aviso "Pediu mais que o necessário".
- Admin (`admin/historico`): o mesmo, de todos, mais o que **serviços externos** pediram (lotes de
  IA e reservas), com filtro Todos / Pessoas / Serviços externos.

---

## 3. serverScripts.API

### 3.1 Datas e durações no formato da API

- `SessionRequest`: `duration` em **ISO 8601** (`PT30M` … `PT12H`) no lugar de `hours: float`;
  `start` em **RFC 3339 com fuso obrigatório** (sem fuso → 422). A API guarda em UTC e responde
  em UTC; o portal mostra no fuso do navegador.
- `ExtendRequest`: `duration` igual.
- `Session` (resposta): `duration` (ISO 8601) ao lado de `hours`, que fica uma versão por
  compatibilidade (regra do OPERACAO: migrações compatíveis com a versão anterior) e depois sai.
- Validação: múltiplos de 5 minutos, dentro de `session.hours` dos limites (que passa a ser
  `session.duration` em minutos, com migração dos valores atuais).
- `GET /v1/sessions/availability`: `duration` no lugar de `hours`.

### 3.2 Opções do formulário

- `GET /v1/session-options` (ou dentro de `/v1/me`): `cpus {min, max, default}`,
  `duration {min, max, default}`, `memory_per_cpu_mb` (do nó de sessões no Slurm, `NODE_MEMORY_MB / NODE_CPUS`), por pessoa
  quando houver limites por classe.

### 3.3 Catálogo de IDEs

- `GET /v1/ides`: `[{id, name, available}]`, de `IDE_IMAGES` mais o que o hub aceita. `Ide`
  ganha `terminal` quando o INFRA tiver a imagem (4.1).

### 3.4 Histórico

- `GET /v1/sessions?state=past` ganha filtros `project`, `from`, `to` e paginação por cursor (já
  tem `next_cursor`).
- `GET /v1/admin/history?kind=all|person|service&from&to&cursor`: união de sessões, lotes de IA
  (`llm_batches`) e reservas de serviços externos, com o mesmo formato de linha (quando, quem, o
  quê, classe, pedido, duração, fim). As tabelas já existem; é uma consulta nova.

### 3.5 Arquivos

- Nada novo: listar, criar pasta, renomear, mover e apagar **em lote** já existem e já recebem
  vários caminhos. Cópia continua fora (o `storage-gateway` não tem a operação, e uma cópia pelo
  portal seria um caminho de leitura de conteúdo).

---

## 4. serverScripts.INFRA

### 4.1 Sessão de Terminal (feito)

Uma sessão só com a linha de comando, para rodar scripts longos sem abrir um IDE.

- **Imagem** `images/ide-terminal`: a mesma base de ferramentas dos outros IDEs (R, Python e a
  biblioteca do projeto em `.ide/.libs`), mais o `ttyd` servido pelo `jupyter-server-proxy` num
  **socket Unix** (como RStudio e VS Code: nenhuma porta TCP na rede do nó), em
  `<servidor>/terminal/`. Sem login próprio: o hub autentica.
- Igual aos outros IDEs: home `.ide`, abre na raiz do projeto, aviso de fim no prompt
  (`notice.bashrc`), confinamento e firewall da sessão, `git` pelo `git-gateway`, pacotes pelos
  espelhos.
- Hub: `_IDES["terminal"] = "/terminal/"`; `ide-images.sh` passa a converter `terminal`;
  CI de imagens e teste de fila ganham o IDE (abre, responde pelo proxy, confinamento).
- Feito com `ttyd` 1.7.7 dentro de `tmux` (fechar a aba não para o script; abrir de novo volta à
  mesma tela). O `ttyd` só aceita socket Unix terminado em `.sock`: a imagem passa o próprio
  caminho, num diretório 0700.
- Alternativa descartada: o terminal do JupyterLab com a interface escondida. Funciona, mas leva
  o JupyterLab inteiro para uma sessão que quer ser leve e deixa o resto da interface a um clique.

### 4.2 Resto

- Nada para Arquivos nem para o formulário.

---

## 5. Ordem

1. **Prova de conceito da SVAR** no FRONT (antes de qualquer tela): o adaptador com a API real
   de teste, o envio interceptado indo pelo tus (inclusive arrastando vários arquivos), o
   bloqueio de copiar/baixar, o tema e o dicionário pt-BR. Se a interceptação do envio não
   segurar, a alternativa é esconder o envio da biblioteca e manter a área de envio do portal.
2. API 3.1 + 3.2 (contrato de datas e opções), compatível com o portal atual.
3. FRONT 2.1 + 2.4 + 2.3 (menu, formulário, aba Iniciar) sobre o contrato novo.
4. FRONT 2.2 (Arquivos com SVAR).
5. API 3.4 + FRONT 2.5 (históricos); sai a tela de IA.
6. INFRA 4.1 + API 3.3 (Terminal): feito.

## 6. Em aberto

- **Tema**: o Material da SVAR com as cores do trem por variáveis CSS deve bastar; se destoar do
  MUI, o caminho é sobrescrever as classes `wx-*` no remote.
- **Acessibilidade da SVAR**: navegação por teclado existe (atalhos documentados); leitores de
  tela não são documentados. Testar na prova de conceito.
- **Pastas inteiras por arrastar**: a biblioteca não envia pastas; fica como hoje (só arquivos).
