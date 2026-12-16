import Foundation

/// Full console catalogs for the three languages added on 2026-11-27.
///
/// Each catalog is a TSV blob (`key<TAB>text`, one row per key, in the same
/// order as the `I18N` table in `LocalWebConsoleServer.swift`). They live here
/// rather than as extra fields on every `I18N` row so the Traditional Chinese
/// derivation keeps reading exactly `{ zh, en }` rows, and they are injected
/// into the page as side tables (`PTBR`, `KO`, `AR`).
///
/// The parser drops a malformed line instead of guessing;
/// `ConsoleLocalizationTests` pins each catalog's key set to the English base
/// table, so a dropped row fails a test rather than silently painting the
/// English fallback.
enum ConsoleTranslations {
    typealias Row = (key: String, text: String)

    static let portugueseRows = rows(from: portuguese)
    static let koreanRows = rows(from: korean)
    static let arabicRows = rows(from: arabic)

    static func rows(from blob: String) -> [Row] {
        blob.split(separator: "\n", omittingEmptySubsequences: true).compactMap { line in
            guard let tab = line.firstIndex(of: "\t") else { return nil }
            let key = String(line[..<tab])
            let text = String(line[tab...].dropFirst())
            guard !key.isEmpty, !text.isEmpty else { return nil }
            return (key, text)
        }
    }

    /// One JavaScript object literal. Keys and values go through the same
    /// escaper the rest of the console uses, so a quote or U+2028 in a
    /// translation cannot take the inline script down.
    static func javascript(_ rows: [Row]) -> String {
        "{" + rows.map { "\(WEBConsoleHTML.jsLiteral($0.key)):\"\(WEBConsoleHTML.jsLiteral($0.text))\"" }
            .joined(separator: ",") + "}"
    }

    /// Português (Brasil) — translated in full 2026-11-27.
    private static let portuguese = #"""
brandSub	Hub de computação local e execução física · somente loopback
brandClaim	Connect Everything. Conecte tudo e deixe a inteligência colaborar livremente.
brandSlogan	Conecte-se livremente · Comunique-se em privado · Colabore com inteligência
brandPosition	Plataforma de Conexão Inteligente com Privacidade em Primeiro Lugar
brandRole	O nó de computação de borda no dispositivo e de execução de privacidade do POPOPX, a Plataforma de Conexão Inteligente com Privacidade em Primeiro Lugar
brandMission	O POPOPX não se limita a oferecer ferramentas de conexão — ele constrói um ecossistema aberto onde pessoas, IA, agentes, dispositivos e serviços se conectam com segurança e colaboram livremente.
loadingShort	Carregando
connecting	Conectando
live	Conectado
retryState	Reconectando
offline	Desconectado
offlineBanner	O canal ao vivo com o nó caiu. Esta página mostra o último snapshot lido com sucesso.
secAlert	O log de auditoria de segurança está falhando
secAlertHint	as gravações da auditoria de segurança do console falharam — verifique disco e permissões (logs/console-security.jsonl)
retry	Reconectar agora
langGroup	Idioma do console
langFallback	Ainda não há catálogo revisado, então a página permanece em inglês (os resumos e scripts continuam usando o idioma escolhido)
langSaveHint	A página mudou; o nó mantém o próprio idioma até você pressionar Salvar
langSaveFailed	Não foi possível guardar a configuração de idioma; voltando ao idioma que o nó usa
railAria	Etapas de configuração
s1	Hardware e implantação
s2	Emparelhamento do iPhone
s3	Motores e autoridade física
s1Title	Etapa 1 · Varredura de hardware e instalação com um clique
s1Desc	Lê o perfil do Apple Silicon, escolhe a pilha de modelos a partir da memória unificada e instala os motores de IA locais neste Mac.
s2Title	Etapa 2 · Emparelhe o iPhone
s3Title	Etapa 3 · Dez motores e autoridade física
s3Desc	Chaves, compartilhamento de computação ociosa, a sentinela física e a arca cronológica. Toda alteração é gravada explicitamente em config/settings.json.
loading	Aguardando o primeiro snapshot…
loadFailed	Não foi possível ler o estado do nó
reloadRetry	Tentar novamente
noData	Ainda sem dados
chip	Chip
cores	Núcleos de CPU
coresNote	desempenho P · eficiência E
mem	Memória unificada
memNote	Pool compartilhado do Apple Silicon
freeDisk	SSD livre
freeDiskNote	do total
tier	Nível de computação
loadTitle	Carga ao vivo
loadNote	amostrado
memUsed	Memória em uso
pressure	Pressão de memória
processes	Processos
cpu	Carga de CPU
nominal	Normal
warning	Alerta
critical	Crítico
memTitle	Medidor de memória unificada
usedOf	em uso de
toolchainTitle	Sondagens de toolchain
toolchainEmpty	O nó ainda não informou nenhuma sondagem de toolchain.
present	presente
missing	ausente
stepsTitle	Lista de provisionamento
stepsEmpty	Nenhuma implantação executada ainda. Pressione a implantação com um clique para começar.
logTitle	Log de instalação ao vivo
levelFilter	Filtro de nível do log
filterAll	Todos os níveis
filterInfo	info e acima
filterNotice	aviso e acima
filterWarning	alerta e acima
filterError	somente erro
copyLog	Copiar log
clearLog	Limpar
logCleared	Visualização limpa (o log do lado do nó foi mantido)
logLines	linhas de log
logLocked	Rolagem automática pausada
logUnlock	Retomar a rolagem automática
logEmpty	A janela de log está vazia. Ela começa a transmitir assim que uma implantação é executada.
logCopied	Log copiado
deploy	Implantar motores de IA locais com um clique
cancelInstall	Cancelar implantação
idleHint	Sonda brew / ffmpeg / uv / Ollama, baixa os pesos que cabem no nível de memória e prepara o workspace do LTX-2.5.
installing	Implantação em andamento
phaseIdle	Ocioso
phaseDetecting	Detectando
phaseProvisioning	Provisionando
phasePullingLLM	Baixando LLM
phasePreparingWorkspace	Preparando workspace
phaseDownloadingWeights	Baixando pesos
phaseVerifying	Verificando
phaseReady	Motores prontos
phaseFailed	A implantação falhou
phaseCancelled	Cancelado
deployStarted	Implantação solicitada
deployFailed	Não foi possível iniciar a implantação
deployCancel	Cancelamento solicitado
deployCancelFailed	Falha no cancelamento
deployIdle	A implantação não está em execução
bkTitle	Backup e diagnóstico da configuração
bkDesc	Exporte a configuração atual (sem segredos) ou restaure a partir de um arquivo exportado antes.
bkExport	Exportar configuração
bkImport	Restaurar de arquivo
bkExported	Configuração exportada
bkExportFailed	Falha na exportação
bkImported	Configuração restaurada
bkImportRefused	Configuração recusada; nada foi importado
bkImportFailed	Falha na restauração
bkKeptSecrets	Segredos locais preservados
bkWarnings	Avisos de importação
bkTooLarge	O arquivo excede o limite de 8 MiB; nada foi enviado
bkReadFailed	Não foi possível ler o arquivo selecionado
bkGateNote	A importação grava apenas campos permitidos: segredos e tokens de longa duração nunca viajam no arquivo e não podem ser sobrescritos por ele.
bkSnapshotsTitle	Instantâneos locais (livros-razão e configuração)
bkCreate	Criar instantâneo agora
bkSnapRefresh	Atualizar instantâneos
bkVerify	Verificar
bkConfirmVerify	Clique de novo para verificar
bkRestore	Restaurar
bkConfirmRestore	Confirmar restauração (sobrescreve)
bkErase	Excluir
bkConfirmErase	Confirmar exclusão do instantâneo
bkRestart	A restauração passa a valer após reiniciar o nó
bkEmpty	Ainda não há instantâneos
bkSnapshotCreated	Instantâneo criado
bkVerified	Verificação aprovada
bkRestored	Restaurado
bkErased	Instantâneo excluído
bkError	A ação de backup falhou
bkColName	Instantâneo
bkColItems	Itens
bkColBytes	Tamanho
bkColCreated	Criado em
bkColActions	Ações
bkExcludedNote	Os instantâneos excluem as chaves de emparelhamento, a lista de revogação de dispositivos, o token do console, o banco do assistente, os arquivos dos motores e as chaves de malha; uma restauração nunca pode desfazer uma revogação.
chTitle	Privados canais de vídeo descentralizados
chDesc	Transcodificação e segmentação locais, SHA-256 por segmento, manifestos Ed25519 assinados pelo criador e chaves de conteúdo por assinante; os arquivos de vídeo e as chaves ficam neste Mac.
chPrivacyNote	As chaves do canal e de conteúdo ficam apenas no cofre; manifestos, recibos e links são verificados antes de guardados; o nó nunca custodiará fundos.
chRefresh	Atualizar canais
chCreateTitle	Criar um canal
chIdLabel	ID do canal (3–40 minúsculas)
chNameLabel	Nome do canal
chAccessLabel	Acesso padrão
chAccessFree	Aberto
chAccessMembers	Membros
chDescLabel	Descrição
chCreate	Criar canal
chPublishTitle	Publicar a partir da caixa de entrada
chChannelLabel	Canal
chInboxLabel	Nome do arquivo na caixa de entrada
chVideoTitleLabel	Título do vídeo
chPublish	Publicar arquivo
chPublishInbox	Publicar toda a caixa de entrada
chPublishHelp	O arquivo precisa estar na caixa de entrada desse canal; a transcodificação, a segmentação, a cifragem e a assinatura acontecem localmente antes de arquivar.
chSubsTitle	Assinantes
chSubscriberKeyLabel	Chave pública Ed25519 do assinante
chApprove	Aprovar
chRevoke	Revogar
chReceiptTitle	Resgatar um recibo BTCPay v2
chReceiptLabel	Token ou JSON do recibo
chRedeem	Resgatar token
chSatsNote	As linhas de ganhos mantêm sats em 0: o dinheiro liquida diretamente no BTCPay; este nó registra apenas o recibo assinado e o prazo.
chTasksTitle	Tarefas de computação
chTasksHelp	Os participantes enviam o SHA-256 da saída com uma assinatura do trabalhador para /api/channels/proof; emblemas ou dias de recompensa são registrados após a verificação.
chMirrorsTitle	Enxame de espelhos
chMirrorNodeLabel	Nome do espelho
chMirrorKeyLabel	Chave pública Ed25519 do espelho
chTrustMirror	Confiar no espelho
chStatChannels	Canais
chStatVideos	Vídeos
chStatSubscribers	Assinantes
chStatBytes	Tamanho do texto cifrado
chStatOpenTasks	Tarefas abertas
chStatTips	Gorjetas
chUnavailable	O serviço de canais não está montado neste nó
chError	A requisição do canal falhou
chEmpty	Ainda não há canais
chNoVideos	Ainda não há vídeos
chNoSubs	Ainda não há assinantes
chNoEarnings	Ainda não há recibo registrado
chNoTasks	Ainda não há tarefas de computação
chNoMirrors	Ainda não há espelhos confiáveis
chCreated	Canal criado
chLinkMinted	Link de assinatura emitido (válido por 7 dias)
chLinkCopy	Copiar link
chQR	Código QR
chQRFailed	O código QR não está disponível
chPublished	Publicado
chPublishFailed	A publicação falhou
chSubActed	Assinante atualizado
chSubActFailed	A ação do assinante falhou
chRedeemed	Recibo resgatado
chReceiptFailed	O recibo foi recusado
chMemberUntil	Membro até
chKind	Tipo
chEnvelopes	Envelopes de chave
chMirrorTrusted	Espelho confiável
chLinkTitle	Link de assinatura e QR
chPayTitle	Configurações de recebimento
chPayDesc	Três modos de recebimento sem servidor: um endereço direto de autocustódia, uma loja BTCPay pública não custodial com carteira somente leitura e gorjetas por computação; o nó apenas mantém os livros e emite chaves — nunca custodia fundos.
chPayPrivacy	Chaves privadas e frases mnemônicas são recusadas de imediato; a chave de API do BTCPay vai apenas para o Keychain do macOS (o livro guarda um nome de referência) e nunca aparece em disco, logs ou mensagens de erro.
chPayoutKindLabel	Tipo de endereço
chPayoutBitcoin	Endereço Bitcoin
chPayoutLightning	Endereço Lightning
chPayoutLnurl	LNURL (bech32)
chPayoutAddressLabel	Endereço de recebimento
chPayoutSave	Salvar recebimento direto
chPayoutSaved	Recebimento direto assinado em todos os manifestos futuros
chPayoutFailed	O recebimento direto foi recusado
chPayBindTitle	Minha loja BTCPay e carteira somente leitura
chPayBindHelp	Um clique abre uma loja isolada em bpay.popopx.im (deixe o servidor em branco para usá-la); apenas chaves públicas estendidas somente leitura como zpub/xpub passam — xprv/zprv e outras formas privadas são recusados.
chPayWalletLabel	zpub/xpub somente leitura
chPayServerLabel	Servidor (em branco = bpay.popopx.im)
chPayBind	Abrir e vincular
chPayReplace	Trocar carteira
chPayUnbind	Desvincular
chPayPreview	Pré-visualizar 3 endereços
chPaySync	Sincronizar faturas
chPayTest	Fatura de teste
chPayBound	Loja BTCPay isolada vinculada
chPayBoundTag	Vinculada
chPayKeychain	Chave de API no Keychain
chPayMemoryOnly	Somente memória (some com esta execução)
chPayNeverSynced	Nunca sincronizada
chPayNoBinding	Ainda sem vínculo BTCPay
chPayChannelNeeded	Preencha o canal primeiro
chPayWalletNeeded	Preencha o zpub/xpub somente leitura primeiro
chPayFailed	A solicitação ao BTCPay falhou
chPayArmConfirm	Clique de novo para confirmar
chPaySyncing	Sincronizando…
chPaySynced	Faturas sincronizadas
chPayUnlocked	desbloqueados automaticamente
chPayProcessed	Cumprida
chPayTestCreated	Fatura de teste criada
chPayUnbound	Vínculo removido
chPayWalletReplaced	Carteira trocada
chComputeTitle	Gorjetas por computação
chComputeLabel	Interruptor
chComputeOn	Ligado
chComputeOff	Desligado
chComputeSave	Salvar interruptor
chComputeSaved	Gorjetas por computação atualizadas
chComputeHelp	Quando ligado, assinantes trocam trabalho de retransmissão, transcodificação ou legendas por tempo de exibição; os tíquetes só viram selos ou dias de recompensa após verificação popopx.tips.compute.v1.
mtTitle	Métricas de execução (contadores somente leitura)
mtDesc	Contagens cumulativas reais de tarefas, fluxos de trabalho e recibos dos motores, mais uma amostra de aprovações e profundidade de fila a cada 60 segundos; os números ficam neste Mac.
mtRefresh	Atualizar métricas
mtCopy	Copiar relatório
mtReset	Zerar contadores
mtResetArmed	Clique de novo para zerar (não pode ser desfeito)
mtResetDone	Contadores zerados
mtResetNote	Zerar apaga todos os contadores e amostras no disco; não pode ser desfeito.
mtReadOnly	O livro-razão de métricas é somente leitura; o reset será recusado
mtError	A solicitação de métricas falhou
mtSamplesTitle	Amostras (aprovações / fila do agendador)
mtEmptySamples	Ainda sem amostras; o ciclo de fluxos grava uma a cada 60 segundos
mtTaskTotal	Tarefas criadas
mtTaskFailed	Tarefas com falha
mtTaskCancelled	Tarefas canceladas
mtWorkflows	Execuções de fluxo
mtEngines	Invocações de motor
mtApproval	Aguardando aprovação
mtQueue	Fila do agendador
ntTitle	Notificações locais
ntDesc	Eventos do console entram na caixa local por nível e uma notificação do macOS é tentada; os registros guardam apenas categoria, nível e mensagem — nunca o conteúdo do evento. Permissão negada aparece como estado, sem fingir que um banner surgiu.
ntRefresh	Atualizar caixa
ntTest	Enviar notificação de teste
ntTestSent	Notificação de teste registrada
ntClear	Limpar caixa
ntClearArmed	Clique de novo para limpar a caixa
ntCleared	Caixa limpa
ntEnabled	Interruptor geral das notificações locais
ntEnabledSaved	Interruptor de notificações salvo
ntRetention	Dias de retenção (1–30)
ntApply	Aplicar
ntRetentionRange	A retenção deve ficar entre 1 e 30 dias
ntRetentionSaved	Retenção aplicada
ntMuteTitle	Silenciar por categoria (desligado = silenciado)
ntMutedNow	Categoria silenciada
ntUnmutedNow	Categoria reativada
ntRecordsTitle	Caixa de entrada
ntEmpty	A caixa está vazia
ntColTime	Hora
ntColCategory	Categoria
ntColLevel	Nível
ntColMessage	Mensagem
ntColDelivery	Entrega
ntDelivered	Entregue
ntMuted	Silenciada (apenas registrada)
ntPermissionDenied	Permissão negada
ntUnavailable	Não entregue: sem entregador do sistema
ntFailed	Falha na entrega
ntReadOnly	O livro-razão de notificações é somente leitura; as mudanças serão recusadas
ntError	A solicitação de notificação falhou
ntDelivery	Estado da entrega
knTitle	Base de conhecimento
knDesc	Tudo fica neste Mac: nenhum serviço de embeddings, nenhuma chamada de rede, nenhum modelo. A busca é por palavras-chave (CJK em unigramas e bigramas) e cada resultado é marcado como dado não confiável.
knRefresh	Atualizar a base
knCollections	Coleções
knNewCollection	Nova coleção
knCollectionID	ID da coleção (letras minúsculas, números, ponto, hífen, sublinhado)
knCollectionName	Nome da coleção
knCollectionSummary	Resumo da coleção (opcional)
knCreate	Salvar coleção
knImport	Importar
knTargetCollection	Coleção de destino
knDocTitle	Título do documento (opcional; usa o nome do arquivo ou o rótulo de origem)
knDocText	Texto do documento
knImportText	Importar texto
knImportFile	Importar arquivo
knFolderPath	Pasta local (apenas arquivos do primeiro nível; links simbólicos não são seguidos)
knImportFolder	Importar pasta
knDocHint	Tipos de arquivo: txt, md, markdown, json, csv, log, pdf; um arquivo ≤ 8 MiB.
knQuery	Consulta
knSearch	Buscar
knEraseAll	Apagar tudo
knEraseNote	O apagamento é irreversível; excluir uma coleção remove os documentos dela junto.
knDocs	Documentos
knError	A consulta à base de conhecimento falhou
knUnavailable	A base de conhecimento não está disponível
knReadOnly	O registro da base está somente leitura; gravações serão recusadas
knEmptyCollections	Ainda não há coleções
knEmptyDocs	Ainda não há documentos
knEmptyHits	Nenhum resultado
knColHit	Trecho encontrado
knColScore	Pontuação
knColTrust	Confiança
knTrust	Conteúdo não confiável
knColCollection	Coleção
knColDocs	Documentos
knColActions	Ações
knConfirm	Clique de novo para confirmar
knEraseCollection	Excluir coleção
knColDoc	Documento
knColSource	Origem
knColChars	Caracteres
knColChunks	Blocos
knColImported	Importado
knRemove	Excluir
knNeedID	Informe um ID de coleção primeiro
knNeedCollection	Selecione uma coleção primeiro
knNeedText	Informe o texto do documento primeiro
knNeedFolder	Informe o caminho da pasta primeiro
knNeedQuery	Informe uma consulta primeiro
knFileTooLarge	O arquivo excede o limite de 8 MiB; nada foi enviado
knFileRead	Não foi possível ler o arquivo selecionado
knSaved	Coleção salva
knImported	Importação concluída
knUploaded	Arquivo importado
knSearchDone	Busca concluída
knRemoved	Documento excluído
knErased	Apagado
knConfirmEraseAll	Clique de novo para apagar toda a base de conhecimento
installDone	Os motores locais estão prontos
installFailedWhy	A última implantação falhou
planTitle	Escada de admissão de modelos do motor (por tarefa)
planNote	Justificativa do plano
planScopeNote	Esta tabela é a faixa de admissão por tarefa do motor, não o nível de memória da máquina; as três faixas da máquina (≤16 / 17–31 / ≥32 GB) ficam na orientação de primeira execução.
thBand	Faixa de admissão do motor
thLLM	Modelo de linguagem
thVideo	Precisão de vídeo
thResident	Residente
thNote	Política
tierCap	Local em precisão total
tierQuant	Local quantizado
tierLight	Local leve
heavyLocal	Vídeo pesado renderiza localmente
heavyMesh	Vídeo pesado encaminhado para a malha
noPlan	O nó ainda não gerou um plano de modelos.
modelTitle	Gerenciamento de modelos
modelDefault	Padrão · por nível de memória
modelResident	Estimativa residente
modelAdmission	Admissão de memória
modelGguf	GGUF personalizado
modelCopyPull	Copiar comando de download
modelSwapWarn	Este Mac está na linha de swap ou abaixo dela: trabalhos locais pesados são recusados em vez de arriscar um travamento por OOM.
modelSwitched	Modelo local alterado
modelSwitchFailed	Não foi possível alterar o modelo local
modelUnpinned	De volta ao nível do hardware
modelPinnedNote	Fixado — não segue mais o nível de memória
modelUnknown	Este modelo não está no catálogo, então os números de memória continuam sendo a estimativa do próprio nível.
modelCardTitle	Modelo local e modo leve
modelMode	Modo
modelModeLite	Leve · zero modelos
modelModeEnhanced	Com IA · pronto
modelModeNoModel	Com IA · download pendente
modelPullBtn	Baixar agora
modelPulling	Baixando…
modelCancelBtn	Cancelar download
modelLiteOn	Mudar para o modo leve
modelLiteOff	Sair do modo leve
modelProgress	Progresso do download
modelReadyLabel	Modelo local pronto
modelFailed	O download não foi concluído
modelNone	Não há modelo para baixar
modelPullStarted	Download iniciado
modelPullFailed	A solicitação de download falhou
modelBoundary	Os downloads passam apenas pelo Ollama local em 127.0.0.1; nenhum peso entra no instalador nem sai deste Mac.
modelFeatureOff	desligado no modo leve
asMailPreset	Predefinição de provedor de e-mail
asMailPresetNone	Preencher manualmente
asMailPresetHint	Escolher um provedor preenche os hosts e as portas IMAPS/SMTPS; use uma senha específica de app e guarde-a no Keychain ao lado.
asMailPresetApplied	Modelo aplicado
qrTitle	QR de emparelhamento
qrSub	Escaneie no iOS · Descobrir → Emparelhamento com o Mac Node. O túnel criptografado sobe na mesma rede.
qr	Código QR
qrRetry	Recarregar o QR
qrLoading	Gerando o QR…
qrLoadFailed	Não foi possível carregar a imagem do QR
noQR	O nó não consegue gerar a imagem do QR agora; o link criptografado abaixo continua válido e pode ser colado manualmente no iOS.
code	Código de emparelhamento com criptografia ponta a ponta
copyCode	Copiar código
uri	URI de convite /*PPX_SCHEME*/
copyURI	Copiar URI
pairLink	Link de emparelhamento criptografado
copyLink	Copiar link
pairLinkNote	O link é selado com o formato de convite do ecossistema, então não nomeia nenhum nó de sinalização; o QR contém exatamente os mesmos bytes.
pairDiagTitle	Credenciais de emparelhamento brutas (somente neste Mac)
pairDiagNote	O código e a URI de convite abaixo carregam o endereço da fila SMP e servem para diagnóstico; compartilhe o link criptografado acima.
pairDiagEmpty	Ainda sem credencial de emparelhamento; regenere uma oferta e os valores brutos aparecem aqui.
pubkey	Chave pública do nó
expiry	Válido por
expired	Este código de emparelhamento expirou
used	Este código de emparelhamento já foi usado
oneTime	uso único
rotate	Regenerar
rotateFailed	Não foi possível regenerar a oferta de emparelhamento
noPairing	O gateway de sinalização ainda não emitiu uma oferta. Ela aparece quando o daemon estiver ativo.
tunnel	O túnel criptografado com o iPhone está ativo
tunnelSub	A chave deste dispositivo está na lista de permitidos; só ela pode operar os dez motores neste Mac.
devices	Dispositivos emparelhados
devicesEmpty	Nenhum dispositivo concluiu o handshake do QR ainda.
revoke	Revogar
revokeDone	Dispositivo revogado
revokeMissing	Nenhum dispositivo ativo foi revogado; nada mudou
revokeFailed	Falha ao revogar
revokedRow	revogado
deviceModel	Modelo
pairedAt	Emparelhado em
lastSeen	Visto por último
neverSeen	nunca visto
copyPubkey	Copiar chave
generateQR	Gerar / atualizar QR de emparelhamento
copyPairLink	Copiar link de emparelhamento
generateFailed	Não foi possível gerar o QR de emparelhamento
pairHint	Gerar de novo aposenta o código anterior; basta escanear o novo QR em um segundo ou terceiro telefone — os dispositivos já emparelhados não são afetados.
deviceFingerprint	Impressão da chave
statusCol	Estado
devOnline	conectado
devOffline	desconectado
revokeConfirm	Clique novamente para confirmar
bridgeTitle	Ponte de sinalização SMP
daemonStopped	Daemon parado
daemonStarting	Daemon iniciando
daemonRunning	Daemon em execução
daemonDegraded	Daemon degradado
daemonMissing	Binário popopx-chat ausente
accepted	Aceitos
rejected	Rejeitados
delivered	Entregues
outbox	Profundidade da caixa de saída
uptime	Tempo ativo
wsOn	WebSocket ativo
wsOff	WebSocket inativo
daemonPath	Caminho do daemon
bridgeErr	Último erro
daemonInstall	O popopx-chat não está instalado —— baixe da etiqueta de versão fixa v1.2.0, verifique e então execute: curl -fLo popopx-install.sh https://raw.githubusercontent.com/popopx-chat/popopx-chat/v1.2.0/install.sh; echo '5a8d7c4572efed20fc545ea4ce256fd61cd5becee7cb82d0e86be9973d7d07f1  popopx-install.sh' > SHA256SUMS.txt; shasum -a 256 -c SHA256SUMS.txt (se não bater, não execute o script); bash popopx-install.sh v1.2.0. O instalador não usa sudo e coloca o executável em ~/.local/bin/popopx-chat
enginesTitle	Dez motores de negócio
enginesBadge	ativos
enginesLoading	Aguardando os descritores dos motores…
runs	execuções
failures	falhas
artifacts	artefatos
lastRun	última
busyNow	ocupado
idleNow	ocioso
requires	requer
needsModels	requer modelos locais
deterministicFlag	determinístico · sem modelo
ehTitle	Recibos de execução
ehDesc	Cada chamada direta a um motor (console, telefone pareado, agente, agendador) deixa um recibo sem conteúdo, persistido no livro-razão do nó.
ehRefresh	Atualizar recibos
ehEmpty	Ainda não há recibos de execução.
ehUnavailable	O histórico de execução dos motores não está conectado neste nó.
ehError	Falha ao ler os recibos de execução
ehReadOnly	O livro-razão de histórico está somente leitura (esquema mais novo); apenas os recibos em memória são exibidos.
ehTime	Hora
ehEngine	Motor
ehAction	Ação
ehSource	Origem
ehCaller	Chamador
ehResult	Resultado
ehDuration	Duração
ehOk	Sucesso
ehFailed	Falhou
ehSrcConsole	Console local
ehSrcPhone	Telefone pareado
ehSrcAgent	Agente
ehSrcScheduler	Agendador
wfTitle	Fluxos de trabalho
wfDesc	As definições são mantidas por agentes ou pela API; este painel lista definições e execuções recentes. Uma execução manual fica em aguardando identidade até um executor com concessão assumi-la — esta página nunca carrega uma concessão.
wfRefresh	Atualizar fluxos
wfDefsEmpty	Ainda não há definições de fluxo.
wfRunsTitle	Execuções recentes
wfRunsEmpty	Ainda não há execuções.
wfError	Falha ao ler os fluxos de trabalho
wfUnavailable	O motor de fluxos de trabalho não está conectado neste nó.
wfRun	Executar
wfCancel	Cancelar
wfResume	Retomar
wfGoApprove	Ir aprovar
wfApprovalGone	Essa aprovação não está mais pendente
wfFailure	Falha
wfSteps	etapas
wfManual	Sob demanda
wfSchedule	Agenda
wfColWorkflow	Fluxo
wfColTrigger	Gatilho
wfColState	Estado
wfColProgress	Progresso
wfColUpdated	Atualizado
wfStateAwaitingIdentity	Aguardando identidade
wfStateRunning	Em execução
wfStateWaitingApproval	Aguardando aprovação
wfStateInterrupted	Interrompido
wfStateSucceeded	Sucesso
wfStateFailed	Falhou
wfStateCancelled	Cancelado
wfTriggerSchedule	Agendado
wfTriggerMissed	Recuperação
toggleOn	Ativado
toggleOff	Desativado
toggleFailed	Falha na solicitação de alteração
save	Salvar configurações
saving	Salvando…
saved	As configurações coincidem com o nó
dirty	Edições locais não salvas
saveDone	Configurações gravadas
saveFailed	Falha ao salvar
conflict	O nó tem uma revisão mais nova; o formulário foi recarregado a partir dela
revision	revisão
revert	Descartar
reverted	Revertido para o documento do nó
meshTitle	Compartilhamento de computação ociosa
meshOn	compartilhamento ativo
meshOff	compartilhamento desligado
shareEnable	Emprestar ciclos ociosos
maxMem	Memória máxima
maxMemHint	teto seguro nesta máquina
maxJobs	Trabalhos simultâneos
minFree	GB mínimos livres em disco
ownerPresent	Somente enquanto o proprietário estiver presente
windows	Janelas ociosas
windowAdd	Adicionar janela
windowRemove	Remover
windowEmpty	Sem nenhuma janela, o nó nunca aceita trabalho.
from	De
to	Até
weekdayShort	Dias
acceptingNow	Aceitando agora
notAcceptingNow	Não aceita agora
accrued	Pontos acumulados
settled	Trabalhos liquidados
activeJobs	Trabalhos ativos
nextWindow	Próxima janela
meshSandbox	Bytes de sandbox
sentinelTitle	Sentinela do espaço físico
sentinelSub	Bloqueio determinístico: nenhum modelo no circuito, dispara com 🔒 / LOCK_ALL na hora.
sentinelOn	Sentinela armada
sentinelOff	Sentinela desligada
mounts	Volumes para desmontar
mountAdd	Adicionar caminho
mountEmpty	Nenhum caminho de montagem configurado; o bloqueio apenas limpará a área de transferência, bloqueará a tela e chamará o webhook.
mountHint	ex.: /Volumes/ENCRYPTED ou smb://… (desmontado via diskutil no momento do bloqueio)
clipboard	Limpar a área de transferência ao bloquear
lockScreen	Bloquear a tela
sleepDisplays	Suspender os monitores
phrases	Frases de disparo (separadas por vírgula)
hookUrl	URL do Home Assistant / webhook
hookSecret	Segredo de assinatura do webhook
secretShow	Mostrar
secretHide	Ocultar
drill	Executar simulação agora
drillDone	Recibo da simulação retornado
drillFailed	A simulação falhou
drillPending	Simulação em andamento…
drillTitle	Recibos de bloqueio determinístico
receiptEmpty	Nenhum bloqueio registrado ainda. Pressione executar simulação agora para gerar um.
modelFree	sem modelo
modelUsed	modelo envolvido (inesperado)
receiptTrigger	Gatilho
receiptClip	Área de transferência
receiptUnmount	Desmontados
receiptMountFail	Falhas ao desmontar
receiptScreen	Tela
receiptWebhook	Webhook
receiptElapsed	Tempo decorrido
arkTitle	Chrono Ark
arkSub	Bloqueio temporal criptográfico e guarda por batidas perdidas; abre no prazo ou após silêncio.
arkOk	Guardião saudável
arkAlert	Batida atrasada
beat	Intervalo de batida (horas)
missed	Batidas perdidas toleradas
graceDue	Prazo de liberação
lockDur	Bloqueio temporal (segundos)
lockDays	cerca de
daysUnit	dias
unlocks	desbloqueio mais cedo
directory	Diretório do arquivo criptografado
dirHint	Fixo, definido pelo nó em vault/sealed/, que é exatamente onde o chrono_ark grava as cápsulas
dirReveal	Revelar no Finder
dirUnsupported	Uma página não pode listar diretórios locais nem alterar este caminho; “Revelar no Finder” é executado pelo nó nesta máquina.
revealFailed	O nó não conseguiu abrir a pasta do arquivo
archives	Arquivos selados
archivesEmpty	Nada foi selado ainda.
archiveSealedAt	selado em
archiveOpens	abre
archiveRounds	rodadas
archiveFingerprint	impressão digital da chave
archiveOpen	após o bloqueio
archiveSealed	ainda selado
beneficiary	Nome do beneficiário
beneficiaryQueue	Fila de beneficiários
devTitle	Painel do desenvolvedor
devHint	JSON bruto do snapshot e injeção de comandos de rede
devOpen	Expandir
devClose	Recolher
rawFetch	Buscar snapshot bruto
rawCopy	Copiar JSON
rawEmpty	Ainda não buscado.
rawFailed	Falha na busca
rawTruncated	Truncado para exibição
cmdLabel	Injetar um comando ::popopx_sys::NODE_CMD
cmdHint	Formato ::popopx_sys::NODE_CMD::{serviceId}::{action}::{payload}; ele percorre exatamente o mesmo caminho de um comando do iOS.
cmdSend	Executar
cmdClear	Limpar saída
cmdEmpty	Digite um comando primeiro
cmdDone	Comando executado
cmdFailed	Falha no comando
copyDone	Copiado para a área de transferência
copyFailed	Falha ao copiar
loopbackNote	A página e a API vêm somente de 127.0.0.1; nenhum script, fonte ou rastreador externo.
unknown	desconhecido
yes	sim
no	não
never	nunca
secondsUnit	s
ago	atrás
paired	Emparelhado
released	Liberado
now	agora
s4	Pontes de privacidade
s4Title	Pontes de privacidade e confirmação manual
s4Desc	Dados brutos de calendário e de workspace são lidos somente neste Mac; o que aparece aqui é o resumo do próprio nó e as ações que aguardam você.
pvGuarantee	Tudo nesta página vem do snapshot de loopback: títulos de eventos, locais, participantes e corpos de arquivos são descartados antes da codificação, e toda escrita exige uma segunda confirmação aqui ou em um iPhone emparelhado.
pvAccessTitle	Chaves de autorização
pvAuthNote	Uma chave é a própria concessão do nó; o macOS ainda pode negar o acesso ao calendário separadamente, então o estado do sistema aparece abaixo.
pvCalSwitch	Ler horários livres/ocupados do calendário (não o conteúdo dos eventos)
pvReadSwitch	Resumir arquivos dentro dos diretórios autorizados
pvWriteSwitch	Escrever dentro dos diretórios autorizados (cada escrita confirmada)
pvNotifySwitch	Notificar na Central de Notificações quando chegar uma proposta
pvAskAccess	Pedir acesso ao calendário ao macOS
pvAuthAgain	Perguntar ao macOS de novo
pvAuthAsked	Estado de autorização atualizado pelo macOS
pvAuthAskFailed	A solicitação de acesso falhou
pvCheck	Verificar os próximos 7 dias
pvCheckOff	A ponte de calendário está desligada, então nenhuma consulta é enviada
pvCheckFree	Horários livres encontrados
pvCheckNone	Nenhum horário livre nesta janela
pvCheckFailed	Verificação recusada
pvDirsTitle	Diretórios autorizados
pvDirAdd	Adicionar diretório
pvDirRemove	Remover
pvDirHint	Escreva no estilo do usuário, por exemplo ~/Documents/Projects. O nó guarda os três primeiros e só lê dentro deles.
pvDirEmpty	Nenhum diretório ainda; resumos e escritas são ambos recusados.
pvDirMax	Limite de diretórios atingido, remova um primeiro
pvDirOpen	Presente e acessível
pvDirClosed	Ausente ou inacessível
pvDirsKnown	Diretórios que o nó realmente aceita e resolve
pvDirsKnownNote	Esta coluna é a resposta do nó, não as caixas de entrada: ela só coincide depois de salvar, e uma entrada descartada significa que o limite foi ultrapassado.
pvDirNoneSaved	O nó não aceitou nenhum diretório
pvRulesTitle	Regras de horários livres e padrões das propostas
pvWorkStart	Início do expediente
pvWorkEnd	Fim do expediente
pvDuration	Duração padrão (min)
pvBuffer	Margem ao redor (min)
pvLunchStart	Início do almoço
pvLunchEnd	Fim do almoço
pvBlockLunch	Tratar o almoço como ocupado
pvWorkdays	Dias úteis
pvZone	Fuso horário
pvZoneNote	Vazio significa o fuso atual do Mac.
pvCallTemplate	Modelo de link da chamada
pvCallNote	{ref} e {node} são substituídos; vazio significa que as propostas não levam link.
pvPropTitle	Propostas aguardando você
pvBookTitle	Reservas criadas por este nó
pvAuditTitle	Trilha de auditoria local
pvAuditCopy	Copiar trilha
pvNone	Nada aguardando uma decisão
pvNoBookings	Este nó ainda não gravou nenhum evento de calendário
pvNoAudit	Nenhum registro ainda
pvStatPending	Aguardando
pvStatBookings	Reservas
pvStatDirs	Dirs. acessíveis
pvStatDirsNote	acessíveis / limite
pvBadgePending	Aguardando você
pvBadgeQuiet	Nada para você
pvActCreate	criar evento
pvActReschedule	reagendar
pvActCancel	cancelar evento
pvActWrite	gravar arquivo
pvActOrganize	organizar arquivos
pvActInvoke	chamar ferramenta
pvStatePending	aguardando você
pvStateApproved	aprovada
pvStateExecuted	executada
pvStateRejected	rejeitada
pvStateExpired	expirada
pvStateFailed	falha na execução
pvStateCancelled	anulada
pvDomainCal	calendário
pvDomainWs	workspace
pvDomainMCP	MCP
pvDomainHome	casa
pvApprove	Aprovar e executar
pvReject	Rejeitar
pvConfirmAgain	Clique de novo para confirmar
pvCannotApprove	Esta não pode ser executada: a chave ou o diretório de que ela precisa está desligado
pvTtlOver	tempo esgotado
decisionDone	Sua decisão foi aplicada
decisionFailed	Não foi possível aplicar a decisão
s5	Pontes do hub de borda
s5Title	Descoberta local e pontes de protocolo
s5Desc	Somente este Mac e os endereços privados que você listar são sondados. Toda capacidade começa desligada, e uma capacidade ativada ainda passa pela mesma confirmação dupla.
hvGuarantee	Tudo aqui é servido a partir do endereço de loopback: nenhuma saída, nenhuma varredura de portas, nenhum host adivinhado. Um alvo público é recusado antes de existir um socket, e a contagem e o motivo são listados.
hvDiscTitle	Descoberta de capacidades locais
hvDiscIdle	Nada medido ainda
hvScan	Sondar agora
hvScanning	medindo
hvScanFailed	A sondagem falhou
hvBoundary	Loopback mais os alvos de LAN que este proprietário listou
hvKindEngine	motor
hvKindModel	modelo
hvKindWorkspace	workspace
hvKindCalendar	calendário
hvKindLan	LAN
hvKindRefused	recusado
hvStatePresent	presente
hvStateAbsent	ausente
hvStateInstalled	instalado
hvStateAuthorized	autorizado
hvStateDenied	negado pelo macOS
hvStateOff	desligado
hvStateReachable	acessível
hvStateSilent	silencioso
hvStateRefused	recusado
hvStateFull	autorizado
hvStateWrite	somente escrita
hvStateRestricted	restrito
hvStateNotAsked	ainda não solicitado
hvStateNoBridge	não conectado
hvStatCaps	Capacidades
hvStatRefused	Alvos recusados
hvStatRefusedNote	nenhuma conexão tentada
hvStatServers	Servidores MCP
hvStatServersNote	registrados / conectados
hvStatEntities	Entidades visíveis
hvStatEntitiesNote	da lista de permitidos
hvBadgePending	Aguardando você
hvBadgeOn	Pontes ativas
hvBadgeOff	Tudo desligado
hvPropTitle	Ações de ponte aguardando você
hvPropNone	Nenhuma ação de ponte aguarda uma decisão
hvSwitchTitle	Chaves de ponte (todas desligadas por padrão)
hvSwitchNote	Uma chave só passa a valer quando há algo por trás dela: sem servidor MCP registrado, sem endereço do Home Assistant ou do broker e sem servidor CalDAV, o nó a considera desligada.
hvMcpSwitch	Ativar o cliente MCP local (stdio ou HTTP em loopback)
hvHomeSwitch	Ativar Home Assistant e MQTT (somente rede privada)
hvCalDavSwitch	Ativar CalDAV livre/ocupado (somente janelas, nunca o conteúdo dos eventos)
hvAutoScan	Sondar as capacidades locais ao abrir o console
hvReadonly	Casa inteligente somente leitura: espelhar o estado, nunca acionar
hvTelemetry	Aceitar telemetria MQTT (requer filtros de tópico)
hvStatusTitle	Status das pontes
hvStatusIdle	ainda não consultado
hvChecking	consultando
hvRefresh	Consultar de novo
hvGateNote	As três linhas vêm dos mesmos pontos de entrada de ferramentas que um iPhone emparelhado usa: chamadas somente leitura são executadas, qualquer coisa que altere o estado vira proposta e é gravada no log de auditoria local.
hvBridgeMCP	Cliente MCP
hvBridgeHome	Home Assistant · MQTT
hvBridgeCalDav	CalDAV livre/ocupado
hvHaOk	Home Assistant configurado
hvHaAbsent	Home Assistant ausente
hvMqttOk	broker conectado
hvMqttAbsent	broker não conectado
hvRejectedEntries	entradas de registro recusadas
hvHaUrl	URL do Home Assistant
hvHaNote	Somente loopback, 10/8, 172.16/12, 192.168/16 e .local; um endereço público ou domínio externo é recusado antes de existir um socket.
hvHaToken	Token de acesso de longa duração (Keychain)
hvMqttHost	Host MQTT
hvMqttHostPlaceholder	por exemplo 192.168.1.20
hvMqttNote	A mesma fronteira de rede privada; o nó fala MQTT v3.1.1 por conta própria, sem terceiros no meio.
hvMqttPassword	Senha MQTT (Keychain)
hvSecretSave	Guardar no Keychain
hvSecretStored	A credencial está guardada de forma criptografada
hvMqttPort	Porta MQTT
hvSecretFailed	A credencial não foi guardada
hvSecretEmpty	Informe a credencial primeiro
hvServerRequired	Informe o servidor CalDAV primeiro
hvCalDavId	Id do servidor CalDAV
hvCalDavIdNote	Deve corresponder a um servidor já listado no documento de configurações.
hvCalDavPassword	Senha do CalDAV ou token de app
hvCalDavPasswordNote	Apenas referência, de novo: o nó nunca coloca o valor no arquivo de configurações, em uma linha de log ou em qualquer resposta que esta página leia.
hvEntitiesTitle	Lista de entidades permitidas
hvEntityAdd	Adicionar entidade
hvEntityNote	Uma entidade que não está listada aqui não existe para este nó. Fechaduras, alarmes, sirenes, câmeras e aspiradores precisam da segunda confirmação mesmo quando estão listados.
hvEntityEmpty	A lista de permitidos está vazia, então a ponte é considerada desligada
hvEntityLimit	A lista de permitidos atingiu o limite
hvTargetsTitle	Alvos de sondagem na LAN (opcional)
hvTargetAdd	Adicionar alvo
hvTargetNote	Host e porta. Uma tentativa TCP com timeout de 350 ms; um endereço público é recusado e contado em alvos recusados acima.
hvTargetEmpty	Nenhum alvo listado, então somente este Mac é sondado
hvTargetLimit	A lista de sondagem atingiu o limite
upTitle	Atualizações assinadas
upDesc	Um único manifesto HTTPS fixado pelo proprietário é a única busca; uma assinatura inválida ou uma versão que não seja mais nova é ignorada sem exibir cartão.
upCheck	Verificar atualizações
upChecking	verificando
upCheckFailed	A verificação falhou
upFound	Uma nova versão está disponível
upUpToDate	Já está atualizado
upIgnored	ignorado em silêncio
upFailed	A ação de atualização falhou
upDone	concluído
upBadgeReady	Aguardando você
upBadgeOn	Atualizações ativas
upBadgeIncomplete	Incompleto
upBadgeOff	Atualizações desligadas
upCurrent	Versão atual
upKey	Chave do manifesto
upLastCheck	Última verificação
upInstalled	instalado
upPendingTitle	pronto para instalar
upNoPending	Nenhuma versão aguarda uma decisão
upBuild	build
upReleased	lançado
upPackage	pacote
upSummary	O que há de novo
upApprove	Atualizar agora
upSnooze	Lembrar mais tarde
upConfirmAgain	Clique de novo para confirmar
upRefused	recusado
upConfigTitle	Feed de atualizações (configurado pelo proprietário)
upSwitchNote	Você fornece o manifesto e a chave; o nó nunca busca uma chave no host do manifesto e nunca segue um redirecionamento.
upEnabled	Ativar verificações de atualização assinadas
upManifestURL	URL do manifesto
upManifestNote	Deve ser https na porta 443 com exatamente o host que você digitou; todo redirecionamento é recusado.
upPublicKey	Chave pública Ed25519 (base64url)
upKeyNote	Uma chave de 32 bytes; a impressão digital dela aparece nas estatísticas acima e a verificação usa apenas esse valor.
upPackageHosts	Hosts de pacote permitidos (separados por vírgula)
upPackageNote	O host do manifesto é sempre permitido; liste apenas hosts extras que um manifesto assinado possa indicar, como um CDN.
upInterval	Intervalo de verificação (minutos)
upSnoozeHours	Duração da soneca (horas)
upGateNote	A detecção é automática, a instalação não: nada é baixado antes de você pressionar Atualizar agora, e um pacote baixado é conferido quanto ao tamanho em bytes e ao SHA-256 antes de o macOS abri-lo.
dcFeedTitle	Itens mais recentes
dcEmpty	Nenhum item ainda; pressione atualizar
dcRefresh	Atualizar agora
dcRefreshing	atualizando
dcRefreshFailed	A atualização falhou
dcRefreshNote	O cartão carrega um índice legível; o conteúdo assinado é o feed.json, entregue na mesma sessão criptografada e gravado no log de auditoria local.
dcConfigTitle	Configurações do agregador
dcSwitchNote	Desligado por padrão; mesmo ativado, ele é considerado desligado até existir uma pasta, feed ou fonte MCP.
dcEnabled	Ativar o agregador Discover
dcBadgeOn	Agregador ativo
dcBadgeOff	Agregador desligado
dcInterval	Intervalo de atualização (minutos)
dcMaxItems	Máximo de itens por execução
dcFoldersTitle	Pastas locais (somente texto)
dcFolderAdd	Adicionar pasta
dcFolderNote	Somente arquivos de texto simples dentro da sua pasta pessoal são lidos; links simbólicos, arquivos grandes demais e pastas aninhadas profundamente demais são ignorados.
dcFolderEmpty	Nenhuma pasta adicionada
dcFolderLimit	A lista de pastas atingiu o limite
dcFeedsTitle	Feeds RSS / JSON (somente rede privada)
dcFeedAdd	Adicionar feed
dcFeedOn	ativo
dcFeedNote	Um endereço público é recusado pelo EdgeBoundary antes de existir um socket e aparece no status das fontes abaixo.
dcFeedEmpty	Nenhum feed adicionado
dcFeedLimit	A lista de feeds atingiu o limite
dcMcpTitle	Fontes MCP somente leitura
dcMcpAdd	Adicionar fonte MCP
dcMcpNote	Somente ferramentas de leitura; uma ferramenta que altera o estado nunca é executada pelo agregador.
dcMcpEmpty	Nenhuma fonte MCP adicionada
dcMcpLimit	A lista MCP atingiu o limite
dcSourcesTitle	Status das fontes
dcSourcesIdle	ainda não executado
dcSourcesNote	Cada execução é gravada no log de auditoria local; a entrega ainda usa a sessão ponta a ponta vinculada.
dcStatItems	Itens
dcStatSources	Fontes
dcStatLastRun	Última execução
dcStatDelivered	Última entrega
dcKindFolder	pasta
dcKindRSS	RSS / Atom
dcKindJSON	Feed JSON
dcKindMCP	MCP
dcStateOk	ok
dcStateRefused	recusado
geTitle	Mapa de inteligência global (God's Eye View)
geDesc	Um programa de terceiros separado que você instala e executa neste Mac; este nó apenas verifica uma versão fixada, o inicia em 127.0.0.1 e registra a entrada MCP verificada como ferramenta de leitura prioritária.
geStart	Iniciar
geStop	Parar
geHealth	Verificar
geBadgeRunning	Em execução
geBadgeOn	Ligado
geBadgeOff	Desligado
geStatNode	Node.js
geStatInstall	Instalação
geStatPort	Porta de loopback
geStatHealth	Saúde
geRunning	em execução
geStopped	parado
geAbsent	ausente
geUnverified	não verificado
geNoPath	não vinculado
geStatePath	Diretório de instalação
geStateMode	Modo
geStateProcess	Processo local
geStateVerified	Última verificação
geStateError	Último erro
geModeExisting	Vincular uma instalação existente
geModePinned	Clonar uma versão fixada
geMode	Modo de instalação
geModeNote	O modo fixado clona um commit após um clique e exige a chave de download pela rede.
geMcpTitle	Ferramentas MCP
geMcpRegister	Registrar de novo
geMcpSync	Sincronizar ferramentas
geMcpUnregister	Cancelar registro
geMcpRegistered	registrado
geMcpOff	não registrado
geToolsIdle	As ferramentas aparecem aqui depois de iniciar e sincronizar
geToolRead	somente leitura
geToolWrite	escrita · aprovação
geConfigTitle	Programa e porta (configurado pelo proprietário)
geSwitch	Ativar o God's Eye View
geSwitchNote	Desligado por padrão. Salve a chave e os caminhos primeiro, depois pressione Iniciar; este nó nunca o executa na inicialização.
gePath	Diretório de instalação
gePathPlaceholder	~/Tools/gods-eye-view
gePathNote	Um caminho absoluto ou com ~; diretórios de sistema, do Keychain e de dados do nó são recusados.
geVersion	Versão fixada
geVersionNote	O package.json deve informar exatamente esta versão, caso contrário a inicialização é recusada.
gePort	Porta de loopback
gePortNote	Vinculada somente a 127.0.0.1; uma porta ocupada é recusada.
geNodePath	Executável do Node.js
geNodePlaceholder	vazio significa detecção automática
geNodeNote	Requer Node.js 20 ou superior; vazio usa o node do PATH.
gePull	Permitir um clone fixado único
gePullNote	Desligado por padrão; só o clique em Instalar faz a conexão, e o HEAD deve ser igual ao commit 40-hex.
geRepo	Repositório de origem (https)
geRepoNote	Sem credenciais, query ou fragmento.
geRef	Tag ou branch fixada
geRefNote	Usada junto com o commit; uma tag movida não pode mudar o que é executado.
geCommit	Commit fixado (40 hex)
geCommitNote	O HEAD do clone deve ser exatamente igual a ele.
geVerify	Verificar instalação
geInstall	Instalar / verificar
geInstallNote	O modo existente apenas verifica; o modo fixado clona em um diretório de preparação e substitui o destino somente depois de verificar.
geCredTitle	Feeds opcionais (Keychain do macOS)
geCredNote	Os valores vão somente para o Keychain; as configurações guardam referências, que se tornam variáveis de ambiente na inicialização e nunca aparecem na página, na auditoria ou em um snapshot.
geCredStore	Guardar no Keychain
geCredMissing	não guardada
geSourceOn	entregar ao programa local na inicialização
geCredEmpty	A credencial está vazia
geCredStored	Guardada no Keychain
geCredFailed	A credencial não foi guardada
geActionFailed	A ação falhou
geActionDone	Aceito
geSaveFirst	Salve as configurações antes de iniciar
dcStateFailed	falhou
dcStateOff	desligado
dcLabel	rótulo
dcUrl	URL
dcKindField	tipo
dcServer	id do servidor
dcTool	ferramenta
dcArgs	JSON de argumentos
hvRemove	remover
asTitle	Assistente privado
asDesc	Permissões unificadas de conectores e agendas locais. Toda escrita precisa da aprovação do proprietário em um cartão no celular ou neste console, e o executor verifica o recibo assinado.
asBadgeOn	ativo
asBadgeOff	desligado
asBadgePending	pendente
asStatPending	Pendentes
asStatPendingNote	nada é executado antes da aprovação
asStatDrafts	Rascunhos
asStatDraftsNote	o corpo fica neste Mac
asStatConnectors	Conectores ativos
asStatConnectorsNote	somente leitura ou proposta
asStatMail	E-mail
asMailReady	credenciais guardadas
asMailMissing	credenciais ausentes
asSwitchesTitle	Agendas locais
asSwitchNote	Desligado por padrão; salve e depois ative. A escolha sobrevive a uma reinicialização.
asMaster	Chave mestre do assistente
asBriefingSwitch	Resumo privado diário
asPatrolSwitch	Ronda dos dispositivos da casa
asMailSwitch	Triagem de e-mail somente leitura
asBriefPreset	Horário rápido
asBriefHour	Hora do resumo
asBriefHourNote	horário local, 0–23
asBriefMinute	Minuto do resumo
asBriefMinuteNote	0–59
asPatrolInterval	Intervalo da ronda (minutos)
asPatrolIntervalNote	5–1440 minutos
asPatrolOffline	Limite de inatividade (minutos)
asPatrolOfflineNote	uma proposta só é feita após esse tempo
asImapHost	Host IMAP
asImapHostNote	somente TLS implícito, porta 993; sem descoberta
asImapPort	Porta IMAP
asSmtpHost	Host SMTP
asSmtpHostNote	somente TLS implícito, porta 465; sem sondagem
asSmtpPort	Porta SMTP
asPortNote	somente 993 e 465 são utilizáveis
asMailUser	Conta de e-mail
asMailUserNote	usada apenas para entrar, nunca registrada em log
asMailFrom	Endereço remetente
asMailFromNote	o remetente dos rascunhos de resposta
asLookback	Dias de retroatividade
asLookbackNote	1–14 dias
asMaxMessages	Mensagens por execução
asMaxMessagesNote	1–30 mensagens
asBriefingNow	Resumir agora
asPatrolNow	Fazer ronda agora
asMailNow	Triar e-mail agora
asSaveFirst	Salve e ative o assistente primeiro
asRunDone	Concluído
asRunFailed	A execução falhou
asConnectorsTitle	Permissões dos conectores
asConnectorsIdle	Ainda não montado
asConnectorsNote	ler coleta, propor rascunha; uma escrita precisa de um recibo assinado antes.
asPermRead	ler
asPermPropose	propor
asPermWrite	escrever
asPermAdmin	administrar
asKindCalendar	calendário
asKindCalDav	CalDAV
asKindSmartHome	casa inteligente
asKindMcp	MCP
asKindGodsEye	God's Eye View
asKindMail	e-mail
asKindOther	outro
asMailCredsTitle	Credenciais de e-mail (referências do Keychain)
asCredImap	Senha IMAP
asCredSmtp	Senha SMTP
asCredPlaceholder	senha específica de app
asCredStore	Guardar no Keychain
asCredStored	guardada
asCredMissing	ausente
asCredEmpty	Informe a senha
asCredFailed	A credencial não foi guardada
asCredNote	O valor vai somente para o Keychain do macOS; snapshots e o log de auditoria carregam a referência. Salve e ative o assistente primeiro.
asPendingTitle	Aprovações pendentes
asPendingIdle	Nada aguardando
asTtl	restante
asCancelAll	Cancelar todas as pendentes
asPendingNote	Os cartões trazem o alvo e o digest; o recibo é emitido no cartão do celular ou dentro deste nó.
asAuditTitle	Auditoria local (SQLite)
asAuditIdle	Nenhum registro ainda
asDecisionDone	Aplicada
asDecisionFailed	Não aplicada
asRepairsTitle	Dispositivos críticos e ações de reparo
asRepairOn	ativo
asRepairsEmpty	Nenhum dispositivo crítico registrado
asRepairsFull	O limite foi atingido
asRepairAdd	Adicionar regra
asRepairsNote	A ronda é somente leitura; um reparo roda uma vez, só após aprovação.
asInklingTitle	Inkling 2 Mini (local)
asInklingDesc	Inferência multimodal e de JSON estruturado no dispositivo, somente via 127.0.0.1. Os pesos nunca acompanham o instalador, e as imagens ficam neste Mac.
asInklingOff	desligado
asInklingUnknown	não sondado
asInklingReady	pronto
asInklingModelMissing	modelo não baixado
asInklingRuntimeMissing	sem runtime local
asInklingRefused	endpoint recusado
asInklingProbe	Sondar runtimes locais
asInklingEnable	Ativar o Inkling 2 Mini local
asInklingMultimodal	Leitura multimodal de tickets
asInklingJSON	Inferência de JSON estruturado
asInklingOllama	Endpoint do Ollama
asInklingMlx	Endpoint do MLX
asInklingEndpointNote	somente 127.0.0.1, localhost ou [::1]; qualquer outra coisa é recusada sem nenhuma requisição
asInklingModel	Referência do modelo
asInklingModelNote	o nome do modelo dentro do Ollama, ex. inkling-2-mini
asInklingTickets	Caminhos dos tickets (separados por vírgula)
asInklingTicketsNote	até 4, cada um dentro de um diretório de workspace autorizado
asInklingRuntime	runtime
asInklingStats	JSON / mídia / degradado
asInklingLastUsed	último uso
asInklingNever	nunca
asInklingPull	Baixar localmente: 
asInklingNote	O modelo apenas lê e propõe; envio, gravação em calendário ou controle da casa ainda exigem um recibo aprovado por uma pessoa.
opTitle	Operações e memória local
opDesc	Doctor, recordação episódica, memorandos de voz e o watchdog do sistema. Tudo permanece em 127.0.0.1 e nas contas já configuradas; escritas ainda exigem um recibo aprovado por uma pessoa.
opDoctorRun	Executar doctor completo
opDoctorNever	ainda não executado
opDoctorIdle	Use o botão acima; a saída é censurada e nenhum corpo de mensagem é lido.
opDoctorOk	ok
opDoctorWarning	alerta
opDoctorFailed	falhou
opDoctorSkipped	ignorado
opHistoryTitle	Memória episódica local (FTS5 selado)
opHistoryAsk	Pergunte sobre o passado, ex.: qual foi a última conta?
opHistoryRun	Perguntar ao histórico
opHistoryIndex	Indexar workspace
opHistoryNote	Títulos, corpos e fontes são selados com AES-GCM; o índice de texto completo só vê resumos HMAC dos tokens. Zero bytes saem deste Mac.
opHistoryEmpty	Nenhum registro indexado ainda; indexe um workspace ou gere um resumo primeiro.
opHistoryNoAnswer	Nada relevante foi encontrado
opQueryEmpty	Digite uma pergunta
opIndexDone	Indexação concluída
opVoiceTitle	Memorandos de voz (no dispositivo)
opVoiceIdle	Nenhum memorando de voz ainda. O áudio do celular se torna aprovações pendentes primeiro.
opVoiceNote	Fala no dispositivo da Apple ou whisper.cpp em 127.0.0.1; a transcrição fica em memória até que uma aprovação a grave.
opWatchTitle	Watchdog do sistema e abertura ao iniciar a sessão
opWatchInstall	Abrir ao iniciar a sessão
opWatchUninstall	Remover a abertura ao iniciar a sessão
opWatchCheck	Verificar agora
opWatchRefresh	Atualizar status
opWatchIdle	Nenhuma verificação registrada ainda
opWatchNote	O LaunchAgent usa argv fixos de loopback; saídas inesperadas reiniciam com backoff exponencial, e os alertas são deduplicados por 30 minutos e enviados ao celular.
opWatchInstalled	instalado
opWatchAbsent	não instalado
rtTitle	Runtime de execução unificado
rtDesc	Toda execução de motor vinda do telefone, deste console, dos agentes e do PAP converge aqui; dispositivos verificados, decisões de confiança zero, aprovações e estado de cancelamento aparecem exatamente como o runtime os reporta.
rtRefresh	Atualizar o estado do runtime
rtStatActive	Tarefas ativas
rtStatActiveNote	ainda não terminais
rtStatRunning	Em execução
rtStatRunningNote	vagas de motor em uso
rtStatApproval	Aguardando aprovação
rtStatApprovalNote	cartões de aprovação no telefone
rtStatDenied	Recusas de confiança zero
rtStatDeniedNote	recusas do ponto de decisão
rtStatSessions	Sessões verificadas
rtStatSessionsNote	sessões de dispositivos verificados
rtStatAudit	Eventos de auditoria
rtStatAuditNote	eventos de segurança estruturados
rtTasksTitle	Tarefas ativas
rtTasksEmpty	Nenhuma tarefa ativa agora
rtRecentTitle	Terminais recentes
rtRecentEmpty	Nenhuma tarefa terminal ainda
rtNote	O runtime não coleta amostras de CPU e memória por tarefa, então nenhum número de uso aparece aqui; as aprovações acontecem no telefone e o resultado do cancelamento mostra a fase que o runtime realmente retornou.
rtStateHelp	Status em uma linha: na fila / em execução significa que a tarefa avança neste Mac; aguardando aprovação significa que ela está pausada no seu telefone até você confirmar.
rtPhaseHelp	Cancelamento em uma linha: após tocar em Cancelar, a linha passa por solicitado → parando → terminado; se avisar que a inferência subjacente pode continuar rodando, o modelo em processo não pode ser interrompido à força e a fase do runtime é a verdade.
rtApprovalHelp	Contagem de aprovações em uma linha: é o número de tarefas esperando sua confirmação no telefone agora; elas não seguem sozinhas sem confirmação ou recusa.
rtCancel	Cancelar
rtUnavailable	Não foi possível ler o estado do runtime
rtBadgeOff	não montado
rtBadgeIdle	ocioso
rtBadgeBusy	em execução
rtMayKeepRunning	a inferência subjacente pode continuar rodando
rtStateCreated	criada
rtStateQueued	na fila
rtStateAwaitingIdentity	aguardando identidade
rtStateAwaitingAuthorization	aguardando autorização
rtStateAwaitingApproval	aguardando aprovação
rtStateReady	pronta
rtStateRunning	em execução
rtStateCompleted	concluída
rtStateFailed	falhou
rtStateCancelling	cancelando
rtStateCancelled	cancelada
rtStateExpired	expirada
rtOriginPhone	comando do telefone
rtOriginConsole	console local
rtOriginSolo	plano solo
rtOriginPap	tarefa PAP
rtOriginAgent	pipeline de agentes
rtPhaseRequested	cancelamento solicitado
rtPhaseStopping	execução parando
rtPhaseTerminated	execução terminada
rtPhaseFailed	falha no cancelamento
cmpTitle	Executor de computação · espaços isolados
cmpDesc	Um espaço de trabalho isolado por tarefa: o token de capacidade é a única chave e o espaço é destruído com a tarefa; sem shell nem Process, e as leituras nunca saem do espaço.
cmpLangNote	Este cartão cobre seis catálogos (en, zh, zh-Hant derivado do zh, pt-BR, ko, ar); os outros 15 idiomas recorrem ao inglês.
cmpBadgeOn	ativado
cmpBadgeOff	desativado
cmpStatActive	Espaços ativos
cmpStatActiveNote	em execução
cmpStatQueued	Na fila
cmpStatQueuedNote	aguardando uma vaga
cmpStatWorkers	Executores
cmpStatWorkersNote	prontos
cmpStatZero	Retenção zero
cmpStatZeroNote	sobrescrito ao terminar
cmpProbe	Verificar executor
cmpRefresh	Atualizar estado
cmpPurge	Limpar resíduos
cmpProbeNote	A autoverificação faz um ciclo real de criar, resumir e apagar e assina o recibo com a chave do cofre.
cmpPolicyTitle	Política de execução
cmpPolicyNote	Desativado por padrão; a política é gravada em config/settings.json na hora. Os limites seguem o perfil: 2 ou 4 simultâneos, 512 MiB ou 2 GiB por espaço, 15 ou 60 minutos.
cmpSwitch	Ativar o executor de computação
cmpProfile	Perfil de recursos
cmpProfilePersonal	Nó pessoal
cmpProfileDedicated	Trabalhador dedicado
cmpRetention	Retenção padrão
cmpRetainZero	Retenção zero (sobrescrever)
cmpRetainSession	Apagar ao terminar
cmpRetainRetained	Manter o resultado
cmpWorkersTitle	Estado dos executores
cmpWorkersNote	O modelo local usa Ollama em 127.0.0.1; a automação aceita apenas ferramentas MCP somente leitura, e ferramentas de escrita são recusadas sem proposta.
cmpWorkerFile	Tarefa de arquivo
cmpWorkerModel	Modelo local
cmpWorkerAutomation	Automação (MCP somente leitura)
cmpStateReady	pronto
cmpStateOff	desligado
cmpStateLightweight	modo leve
cmpStateUnavailable	indisponível
cmpJobsTitle	Tarefas e tokens
cmpJobsIdle	Nenhuma tarefa registrada ainda
cmpJobsNote	Só o resumo do token é guardado; expiração ou revogação o encerram, e conclusão, falha ou cancelamento revogam o acesso na hora.
cmpStatusQueued	na fila
cmpStatusRunning	em execução
cmpStatusCompleted	concluída
cmpStatusFailed	falhou
cmpStatusCancelled	cancelada
cmpJobTerminate	Encerrar e apagar
cmpJobToken	token restante
cmpJobFiles	arquivos
cmpErasureTitle	Recibos de apagamento
cmpErasureNote	Cada recibo cobre o resumo do manifesto e é assinado com HMAC-SHA256; os últimos 64 ficam em ledger/compute.json.
cmpErasureIdle	Nenhum recibo ainda
cmpErasureRemoved	apagado
cmpErasureKept	mantido
cmpProbeOk	autoverificação aprovada
cmpProbeFailed	autoverificação falhou
cmpProbeNever	sem autoverificação ainda
cmpFailed	a ação de computação falhou
cmpTerminated	encerrado e limpo
cmpPolicySaved	política salva
alTitle	Gestão de licenças de agente · emissão e revogação
alDesc	Emite licenças de curta duração e escopo de motor para Agent Hosts externos como OpenClaw e Linger; o nó guarda apenas um resumo SHA-256 e mostra o token em texto claro uma única vez, na emissão.
alBadgeOn	emitidas
alBadgeOff	desativado
alStatActive	Licenças ativas
alStatActiveNote	válidas e não revogadas
alStatTotal	Total geral
alStatTotalNote	inclui registros mortos
alStatRevoked	Revogadas
alStatRevokedNote	invalidam na hora
alIssueTitle	Emitir uma licença
alLabelField	Rótulo
alTTLField	Validade
alTTL1h	1 hora
alTTL24h	24 horas
alEnginesField	Motores permitidos (allowed_engines)
alIssue	Emitir licença
alRevokeAll	Revogar todas
alIssueNote	As licenças só são emitidas neste console local ou por um comando aprovado do telefone; licenças vencidas, revogadas ou fora de escopo no endpoint de motores são recusadas com 403.
alTokenTitle	Token de uso único (mostrado uma única vez)
alTokenOnce	Copie agora; o servidor guarda apenas um resumo e este token nunca mais pode ser exibido.
alListTitle	Licenças existentes
alListNote	A revogação vale na hora: o registro morre na memória e em ledger/agent-leases.json, e a próxima chamada é recusada.
alEmpty	Ainda não há licenças
alStateActive	ativa
alStateExpired	vencida
alStateRevoked	revogada
alRevoke	Revogar
alExpiresIn	expira em
alUsed	usado
alLabelRequired	dê um rótulo à licença
alEngineRequired	escolha ao menos um motor permitido
alFailed	a ação de licença falhou
wsTitle	Área de trabalho do agente · registro, concessões, aprovações e tarefas
wsDesc	Um único lugar do registro e das concessões até a execução e os recibos: cada ação passa pelo pipeline e pelos registros reais, e a página nunca guarda um recibo nem um token.
wsRefresh	Atualizar a área de trabalho
wsIdentityNote	Identidade de execução: as execuções de modelo usam o agente, a impressão digital do dispositivo e o token de licença acima; o token é mostrado só uma vez, na emissão.
wsExecAgentField	Agente de execução
wsFingerprintField	Impressão digital do dispositivo
wsLeaseTokenField	Token de licença
wsAgentTitle	Registro e ciclo de vida
wsAgentIdField	ID do agente
wsAgentNameField	Nome de exibição
wsRegister	Registrar agente
wsRegisterNote	O registro é apenas um lançamento no livro: a executabilidade vem de uma concessão, e o pipeline continua verificando cada porta.
wsAgentsTitle	Agentes
wsAgentsEmpty	Nenhum agente registrado ainda
wsApprovalsTitle	Caixa de aprovações
wsApprovalsEmpty	Nada aguardando uma decisão
wsApprovalsNote	Aprovar registra apenas um recibo do lado do servidor; o solicitante precisa reenviar o mesmo requestId para o pipeline resgatá-lo e continuar.
wsGrantIssueTitle	Emitir uma concessão de capacidade
wsGrantAgentField	Agente de destino
wsGrantFingerprintField	Impressão digital vinculada do dispositivo
wsGrantLeaseField	ID da licença vinculada
wsGrantRunsField	Execuções por hora
wsEnginesField	Motores permitidos
wsToolsField	Ferramentas permitidas (a partir dos modelos disponíveis)
wsGrantIssue	Emitir concessão
wsGrantNote	Ferramentas de risco forçam uma aprovação do proprietário; a versão da concessão avança a cada emissão ou revogação, então recibos antigos morrem na hora.
wsGrantsTitle	Concessões
wsGrantsEmpty	Nenhuma concessão emitida ainda
wsGrantsNote	A revogação é imediata: a próxima avaliação de capacidade recusa.
wsTasksTitle	Central de tarefas
wsTasksEmpty	Nenhum registro de tarefa ainda
wsTasksNote	Uma projeção somente de leitura; tarefas não terminais deixadas por um processo anterior são sinalizadas para uma decisão explícita do operador.
wsTemplatesTitle	Modelos de tarefa
wsTemplatesEmpty	Nenhum modelo disponível
wsTemplatesNote	Um modelo só preenche um formulário; a execução ainda passa por licença, capacidade, aprovação e recibo.
wsLoaded	área de trabalho atualizada
wsFailed	a ação da área de trabalho falhou
wsBadgePending	aguardando
wsBadgeReady	área de trabalho pronta
wsStatAgents	Agentes
wsStatAgentsNote	registros do livro de registro
wsStatGrants	Concessões vivas
wsStatGrantsNote	concessões não revogadas
wsStatPending	Aguardando
wsStatPendingNote	esperando o proprietário
wsStatTasks	Tarefas abertas
wsStatTasksNote	inclui sinalizações de atenção necessária
wsStatusActive	ativa
wsStatusSuspended	suspensa
wsStatusRevoked	revogada
wsSuspend	Suspender
wsActivate	Reativar
wsRevoke	Revogar
wsGrantsCount	concessões
wsRegisterRequired	o id e o nome do agente são obrigatórios
wsGrantIdentityRequired	o agente, a impressão digital e o id da licença são obrigatórios
wsGrantScopeRequired	escolha ao menos um motor ou ferramenta
wsRun	Executar
wsArgRequired	este argumento é obrigatório
wsExecIdentityRequired	preencha primeiro o agente de execução e a impressão digital
wsNoLeaseToken	emita uma licença e cole o token dela na identidade de execução primeiro
wsApprovalNeeded	na fila para aprovação do proprietário
wsExecDone	execução concluída
wsDeduplicated	reprodução idempotente: recibo original devolvido, nada reexecutou
wsStateQueued	na fila
wsStateWaiting	aguardando aprovação
wsStateRunning	em execução
wsStateSucceeded	concluída
wsStateFailed	falhou
wsStateCancelled	cancelada
wsStateTimedOut	expirou
wsNeedsAttention	precisa de atenção
wsRiskSensitive	de risco
wsRiskReadOnly	somente leitura
wsApprove	Aprovar
wsTaskLink	Tarefa vinculada
wsDeny	Recusar
wsExpiresTag	expira
hbTitle	Verificação de hardware e benchmark no dispositivo
hbDesc	Um clique sonda o Ollama em 127.0.0.1:11434 e o modelo local configurado, e registra o chip real, a memória unificada e a latência medida em um relatório marcado measured_on_device.
hbSelfcheck	Autoverificação do modelo
hbBenchmark	Executar benchmark
hbBadgeRunning	executando
hbBadgeMeasured	medido
hbBadgeIdle	não verificado
hbBadgeOff	desligado
hbStatReachable	Alcançável
hbStatReachableNote	sonda somente loopback
hbStatModel	Modelo
hbStatModelNote	instalado significa pronto
hbStatLatency	Melhor latência
hbStatLatencyNote	ms medidos
hbStatMemory	Memória residente
hbStatMemoryNote	informada pelo daemon
hbReachable	alcançável
hbUnreachable	inacessível
hbInstalled	instalado
hbMissing	não instalado
hbNoTokens	sem contagem de tokens
hbNoReport	Ainda sem relatório; rode a autoverificação primeiro
hbGeneratedAt	gerado
hbRunningBench	benchmark em execução; pode levar um minuto
hbRunningCheck	verificando o modelo local
hbMarkdownTitle	Relatório em Markdown
hbExportNote	O relatório traz measured_on_device: true; o nível estimado fica separado e nunca se mistura com as colunas medidas.
hbFailed	a verificação ou o benchmark falhou
dlTitle	Apagamento de dados públicos (extensão Delistd opcional)
dlDesc	Verifique corretores de dados públicos e envie pedidos de remoção GDPR/CCPA pela ferramenta delistd de código aberto MIT que você instala neste Mac; o Mac Node não guarda seu nome nem seu telefone, e cada envio externo exige aprovação no telefone.
dlBadgeOn	ativado
dlBadgeOff	desativado
dlBadgeMissing	não instalado
dlStatInstalled	Instalado localmente
dlStatInstalledNote	apenas caminhos absolutos fixos
dlStatPending	Envios pendentes
dlStatPendingNote	uma aprovação no telefone por envio
dlStatApproval	Aprovação
dlStatApprovalNote	sempre travada
dlStatAuto	Envio automático em lote
dlStatAutoNote	não existe
dlPolicyTitle	Política do conector
dlSwitch	Ativar o conector Delistd
dlSwitchNote	Desativado por padrão; só quando o delistd está instalado neste Mac e você o ativa é gravado um registro MCP. Nenhum daemon é iniciado.
dlApprovalLocked	Envios externos sempre exigem aprovação no telefone (não pode ser desligada)
dlPathLabel	Caminho do binário (opcional)
dlPathNote	deixe vazio para sondar go/bin, .local/bin e caminhos do Homebrew
dlDetect	Detectar novamente
dlToolsTitle	Níveis de ferramentas
dlTierRead	leitura
dlTierWrite	envio externo
dlTierNote	scan_brokers e check_removal_status rodam como leitura; send_gdpr_ccpa_request e submit_optout_form sempre viram aprovações pendentes, e ferramentas desconhecidas são recusadas como escrita.
dlSaved	salvo
dlFailed	a ação do Delistd falhou
dlNotInstalled	delistd não encontrado; instale primeiro
dlLangNote	Este cartão cobre seis catálogos (en, zh, zh-Hant derivado de zh, pt-BR, ko, ar); os outros 15 idiomas usam o inglês.
cvTitle	Visão e segurança privadas (extensão opcional Frigate / cctvQL)
cvDesc	Conecta a saúde e o texto de eventos das câmeras autorizadas por meio do serviço cctvQL de código aberto MIT que você mesmo instala; imagens, clipes e movimentos de PTZ exigem uma aprovação no telefone por vez, a biometria fica permanentemente desativada na v1 e o vídeo bruto nunca sai da rede local.
cvBadgeOn	ligado
cvBadgeOff	desligado
cvBadgeMissing	cctvQL não encontrado
cvStatCameras	Câmeras autorizadas
cvStatCamerasNote	nomes na lista de permissões
cvStatPending	Ações pendentes
cvStatPendingNote	uma aprovação no telefone por vez
cvStatApproval	Aprovação
cvStatApprovalNote	sempre travada como ativa
cvStatBio	Biometria
cvStatBioNote	permanentemente desativada na v1
cvPolicyTitle	Política do conector
cvSwitch	Ativar o conector Frigate / cctvQL
cvSwitchNote	Desligado por padrão; a sondagem é apenas um stat, nunca um processo nem uma chamada de rede; ativar grava exatamente um registro MCP.
cvApprovalLocked	capturas, clipes e PTZ sempre exigem aprovação no telefone (travado como ativo)
cvEndpointLabel	Ponto de extremidade MCP em loopback
cvEndpointNote	somente o loopback 127.0.0.1 é aceito; deixe vazio para usar o binário stdio local
cvFrigateLabel	Endereço Frigate na LAN
cvFrigateNote	somente faixas privadas (por exemplo 192.168.x.x); este nó nunca disca para ele, apenas o repassa ao cctvql.
cvCamerasLabel	Lista de câmeras autorizadas
cvCamerasNote	um nome por linha (letras, dígitos, ponto, sublinhado, hífen), no máximo 32; vazio recusa toda chamada por câmera.
cvPtzLabel	Permitir controle PTZ (allow_ptz)
cvPtzNote	desligado por padrão; point_camera ainda exige uma aprovação por vez.
cvDetect	Detectar novamente
cvSave	Salvar política
cvRevokeAll	Revogar todas as câmeras
cvToolsTitle	Níveis das ferramentas
cvTierRead	leitura
cvTierAsk	aprovação
cvTierNote	as cinco ferramentas de leitura rodam dentro da lista de câmeras e são embrulhadas pelo ToolOutputSanitizer; latest_snapshot, read_clip e point_camera sempre viram aprovações pendentes; ferramentas não declaradas são recusadas como escrita.
cvSaved	salvo
cvFailed	a ação do conector de visão falhou
cvNotReady	cctvQL não encontrado; instale-o seguindo as instruções primeiro
cvRevoked	autorizações de câmera removidas e seus cartões pendentes anulados
cvLangNote	Este cartão cobre seis catálogos (en, zh, zh-Hant derivado de zh, pt-BR, ko, ar); os outros 15 idiomas usam o inglês.
imTitle	Pontes oficiais de IM externo (Telegram / WhatsApp / WeCom)
imDesc	Conecte a Telegram Bot API, a WhatsApp Cloud API e o WeCom pelos endpoints oficiais. As três ficam desligadas por padrão; o texto recebido é limpo e marcado como não confiável antes de chegar ao seu telefone, e cada envio espera um cartão de aprovação.
imBadgeOn	ligado
imBadgeOff	desligado
imStatPlatforms	Plataformas ligadas
imStatPlatformsNote	de três
imStatPending	Envios pendentes
imStatPendingNote	uma aprovação no telefone por envio
imStatApproval	Aprovação
imStatApprovalNote	sempre bloqueada
imPolicyTitle	Política da ponte
imSecretLabel	Credencial oficial
imSecretPlaceholder	cole o token ou segredo aqui
imSaveCredential	Guardar no Keychain
imAccountLabel	ID da conta
imAccountNote	o phone-number id do WhatsApp ou o CorpID do WeCom; o Telegram não precisa
imAgentLabel	ID do agente (WeCom)
imAgentNote	apenas dígitos
imConversationLabel	Conversa padrão
imConversationNote	opcional; o cartão de envio sempre mostra a conversa real
imSaveFields	Guardar campos
imEnable	Ligar
imDisable	Desligar
imTest	Testar ligação
imRefresh	Atualizar
imSwitchNote	Desligado por padrão: sem polling, sem análise de webhook e sem saída até uma plataforma ser ligada. Ligar adiciona o domínio oficial dessa plataforma à lista de rede; cada envio continua sendo um cartão de aprovação única.
imApprovalLocked	Cada envio precisa de uma aprovação única no telefone (bloqueado)
imSaved	salvo
imFailed	a ação da ponte de IM falhou
imLangNote	Este cartão cobre seis catálogos (en, zh, zh-Hant derivado de zh, pt-BR, ko, ar); os outros 15 idiomas usam o inglês.
gvTitle	Dispositivos e capacidades · política de recursos
gvDesc	Cinco pontes registram-se em um único diretório de capacidades; câmera, microfone, localização e escritas da casa exigem aprovação a cada uso por padrão, e as listas de arquivos, comandos e rede permanecem independentes.
gvDevicesTitle	Dispositivos registrados
gvPendingTitle	Aprovações pendentes
gvPolicyTitle	Listas de permissão de recursos
gvFileTitle	Escopo de arquivos (um caminho absoluto por linha)
gvCommandTitle	Prefixos de comando (um por linha)
gvNetworkTitle	Domínios de rede (um por linha, curingas permitidos)
gvSave	Salvar listas
gvApprove	Aprovar
gvReject	Rejeitar
gvRevoke	Revogar
gvNoDevices	Nenhuma ponte registrada ainda
gvNoPending	Nenhuma aprovação aguardando
gvAllow	Permitir
gvAsk	Perguntar sempre
gvDeny	Proibir
gvSensitive	sensível
gvSummaryNote	O quadro de resumo de capacidades contém apenas identificadores e política — sem rótulos, nomes de host ou caminhos de arquivo.
gvRowsHint	um por linha
gvRegistryNote	As mudanças entram em vigor imediatamente; revogar cancela todos os cartões pendentes dessa capacidade.
gvPolicyNote	Composição de shell, escalonamento de privilégios e exclusão de diretórios do sistema são recusados de imediato, sem cartão de aprovação.
gvSaved	salvo
gvFailed	a ação falhou
suTitle	Atualização automática assinada
suDesc	O appcast e o pacote são verificados pelo Sparkle com a chave Ed25519 embutida no bundle, e as atualizações vêm apenas de uma origem https; o que aparece abaixo é o estado real do nó.
suCheck	Verificar atualizações
suForce	Forçar instalação
suPolicyManual	Manual (padrão)
suPolicySecurity	Apenas correções de segurança
suPolicyAuto	Totalmente automático
suPolicyNote	As três políticas ficam em settings.json; em qualquer uma delas, falha de assinatura recusa a instalação e tarefas não drenadas adiam a reinicialização.
suAuditIdle	Ainda não há eventos de auditoria de atualização
suBoundary	Fronteira honesta: este cartão prova que a estrutura está conectada e que os testes de assinatura passam; uma versão online real, assinada e notarizada, ainda não foi verificada.
suUnavailable	indisponível
suRefused	recusado
suBadgeOn	montado
suBadgeOff	não configurado
suVersion	Versão
suBuild	compilação
suPolicy	Política
suTasks	Tarefas ativas
suRunning	em execução
suAwaiting	aguardando aprovação
suLastCheck	Última verificação
suDeferred	instalação adiada até a fila esvaziar
suIdle	nenhuma instalação adiada
suPending	Versão pendente
suFeed	Origem
suChecking	Verificando…
suCheckStarted	Uma verificação de atualização foi iniciada
suCheckFailed	a verificação de atualização falhou
suPolicySaved	Política de atualização guardada
suPolicyFailed	falha ao guardar a política de atualização
suForceArmed	Instalação forçada registrada; reinicialização liberada
suForceFailed	a instalação forçada falhou
obTitle	Estado pronto para uso
obDesc	Nenhum comando de terminal na primeira inicialização: a identidade do nó, a porta vinculada e as capacidades prontas estão abaixo. Pacotes de modelo opcionais só são baixados após a sua confirmação.
obReady	Capacidades prontas (sem download)
obOptional	Pacotes de modelo opcionais
obPairing	QR de pareamento deste Mac
obRegenerate	Atualizar
obBoundary	O console escuta apenas 127.0.0.1; ações de alto risco ainda exigem a confirmação do proprietário (Sentinel fail-closed).
obBadgeReady	pronto
obBadgeIncomplete	integração inicial incompleta
obUnavailable	indisponível
obNoteDone	Integração inicial concluída
obNoteSkipped	Integração inicial ignorada; reabra pela barra de menus
obNotePending	A integração inicial ainda não foi concluída; continue na barra de menus ou na janela nativa
obIdentitySource	Origem da identidade
obIdentityKeychain	Keychain do macOS
obIdentityFile	Arquivo local (Keychain indisponível)
obPort	Porta do console
obLocalOnly	Modo privado local
obChip	Processador
obMemory	Memória
obDisk	Disco livre
obTier	Nível recomendado
obNoQR	O QR ainda não está pronto
chChannelNeeded	Preencha o canal primeiro
chIngestTitle	Importação de vídeo externo
chIngestHelp	Suporta .mp4/.mov/.m4v/.mkv/.webm/.avi: contêineres padrão com H.264/HEVC + AAC fazem remux sem perda em segundos; outros codecs passam por transcode de hardware VideoToolbox, codificação móvel ideal e assinatura Ed25519.
chIngestPick	Escolher arquivo de vídeo
chIngestDrop	Ou solte um vídeo aqui (escolher ou arrastar e soltar)
chIngestCoverLabel	Segundo do quadro de capa (vazio = automático)
chIngestUnsupported	Somente arquivos de vídeo mp4, mov, m4v, mkv, webm e avi são suportados
chIngestUploading	Enviando
chIngestUploaded	Importado e publicado
chIngestFailed	Falha na importação do vídeo externo
chWatchTitle	Pasta monitorada de vídeos (cópia zero)
chWatchHelp	Informe o caminho de uma pasta local para conceder um bookmark com escopo de segurança; novos vídeos são identificados no local, assinados com Ed25519 e adicionados ao canal sem cópia para o disco do sistema. Varredura a cada 15 segundos.
chWatchPathLabel	Caminho da pasta monitorada
chWatchSet	Vincular pasta monitorada
chWatchScan	Varrer agora
chWatchClear	Desvincular pasta monitorada
chWatchLinked	Pasta monitorada vinculada
chWatchScanned	Pasta monitorada varrida
chWatchCleared	Pasta monitorada desvinculada
chWatchNeedPath	Informe primeiro o caminho absoluto de uma pasta local
chWatchBadge	Monitorada
chDirectTitle	Conexão direta P2P e mascaramento por relay
chDirectHelp	Relay primeiro por padrão: a assistência entre redes encaminha cifras apenas pelo relay criptografado POPOPX e nunca expõe IPs públicos reais a DHT pública ou nós não autenticados; o Cabin em LAN no mesmo Wi-Fi funciona por proximidade. Espelhos diretos públicos só são aceitos após ativar Permitir aceleração direta pública.
chDirectLabel	Permitir aceleração direta pública
chDirectOn	Ligado
chDirectOff	Desligado
chDirectSave	Salvar interruptor de conexão direta
chDirectSaved	Política de conexão direta atualizada
chDirectStateDefault	Relay primeiro (IPs públicos mascarados)
chDirectStateOn	Aceleração direta pública permitida
tipTitle	Recebimentos de gorjetas
tipDesc	Quando ativado, os visitantes podem enviar gorjetas diretamente para você; os valores vão automaticamente para a carteira de recebimento que você configurar, sem ajustes extras.
tipPrivacyNote	Os registros e ajustes de recebimento ficam guardados em local seguro neste Mac; a tela não mostra seu endereço completo da carteira nem detalhes privados.
tipStep1Title	Passo 1 · Ativar recebimentos
tipStep1Help	Clique no botão abaixo e o sistema prepara automaticamente um ambiente de pagamento seguro, sem configuração manual.
tipQuickStart	Ativar recebimentos de gorjetas
tipStagePreparing	Preparando um ambiente de pagamento seguro…
tipStageActivating	Ativando seu canal de pagamento…
tipStageReady	Tudo pronto
tipStageFailed	Não foi possível ativar. Tente novamente
tipAdminPromptTitle	Só falta sua confirmação
tipAdminPrompt	Digite a senha de login do seu Mac na janela do sistema para autorizar o ambiente de pagamento seguro
tipAdminWaiting	O sistema continua automaticamente, sem mais nada para fazer.
tipReadyTitle	Recebimentos ativos
tipReadyHelp	Seu ambiente de pagamento está pronto. Agora configure sua carteira de recebimento para começar a receber.
tipStep2Title	Passo 2 · Configurar minha carteira de recebimento
tipStep2Help	Marque as moedas que deseja receber, preencha o endereço da sua carteira e toque em salvar.
tipStep2Locked	Conclua o passo 1 para ativar os recebimentos primeiro.
tipStep2Available	Depois de configurar sua carteira, as gorjetas vão para ela automaticamente.
tipCoinsLabel	Moedas aceitas
tipAddrPlaceholder	Digite o endereço da sua carteira de recebimento
tipAutoCollectNote	A transferência automática para sua própria carteira já vem ativada; os valores recebidos vão para ela automaticamente.
tipSaveAndStart	Salvar e começar a receber
tipDefaultLimitNote	Estes são os valores padrão de transferência automática; normalmente não é preciso alterar.
tipAdvanced	Configurações avançadas
tipLimitLabel	Valor da transferência automática
tipLimitPlaceholder	Valor da transferência automática
tipAdvancedService	Controles do serviço de pagamento
tipPause	Pausar recebimentos
tipResume	Retomar recebimentos
tipRestart	Reiniciar recebimentos
tipSelfCheck	Verificar status do recebimento
tipRefresh	Atualizar
tipDashboardTitle	Meu painel de recebimentos
tipStatStatus	Status do recebimento
tipStatPaid	Pagamentos concluídos
tipStatVolume	Total recebido
tipStatPendingNote	Aguardando / parcial
tipStatDeliveredNote	Comprovantes enviados
tipRunning	Recebendo
tipStopped	Pausado
tipUninitialized	Não ativado
tipUnavailableShort	Indisponível
tipUnavailable	Os recebimentos de gorjetas ainda não estão prontos. Tente novamente em instantes.
tipConfigured	Configurado
tipNotConfigured	Falta configurar
tipRecentTitle	Recebimentos recentes
tipCollect	Sacar agora para minha carteira
tipPoll	Sincronizar últimos recebimentos
tipColTime	Hora
tipColCoin	Moeda
tipColAmount	Valor
tipColStatus	Status do recebimento
tipColDelivery	Status do comprovante
tipRecentEmpty	Ainda não há recebimentos.
tipOrderUnpaid	Aguardando pagamento
tipOrderPartial	Recebido em parte
tipOrderPaid	Recebido
tipOrderExpired	Expirado
tipDeliveryNone	Não necessário
tipDeliveryPending	Preparando envio
tipDeliveryDelivered	Enviado
tipDeliveryFailed	Não enviado
tipCollectRowOk	Saque solicitado
tipCollectRowFailed	Saque indisponível
tipCollectDone	Solicitação de saque enviada
tipCollectPartial	Alguns saques não puderam ser concluídos. Tente novamente em instantes.
tipPollDone	Últimos recebimentos sincronizados
tipCheckDone	Status do recebimento verificado
tipSaveStartDone	Salvo. Você já pode receber
tipCoinsRequired	Escolha pelo menos uma moeda.
tipAddressRequired	Digite o endereço da carteira de recebimento.
tipWalletInvalid	Esse endereço de carteira não é válido. Confira e tente novamente.
tipLimitInvalid	Esse valor de transferência automática não é válido. Confira e tente novamente.
tipError	Algo não deu certo
tipErrorNetwork	A rede está se recuperando e o sistema vai tentar de novo automaticamente
tipErrorInput	Confira os dados preenchidos e tente novamente
tipErrorUnexpected	Não foi possível concluir agora. Tente novamente em instantes.
tipSetupFailed	O ambiente de pagamento seguro ainda não está pronto. Tente novamente em instantes.
tipLifecycleDone	Status do recebimento atualizado
tipReadinessReady	Canal de pagamento pronto
tipReadinessSyncing	Conectando o canal de pagamento
tipReadinessOffline	Canal de pagamento indisponível
tipChecksEmpty	Ainda não há moedas de recebimento para verificar.
tipCheckedAt	Última verificação
"""#

    /// 한국어 — translated in full 2026-11-27.
    private static let korean = #"""
brandSub	로컬 연산 및 물리 실행 허브 · 루프백 전용
brandClaim	Connect Everything. 모든 것을 연결해 지능이 자유롭게 협업하게 합니다.
brandSlogan	자유롭게 연결 · 비공개로 소통 · 지능적으로 협업
brandPosition	프라이버시 우선 지능형 연결 플랫폼
brandRole	프라이버시 우선 지능형 연결 플랫폼 POPOPX의 온디바이스 엣지 연산 및 프라이버시 실행 노드
brandMission	POPOPX는 단순히 연결 도구를 제공하지 않습니다 — 사람, AI, 에이전트, 기기, 서비스가 안전하게 연결되고 자유롭게 협업하는 개방형 생태계를 만듭니다.
loadingShort	불러오는 중
connecting	연결 중
live	연결됨
retryState	다시 연결 중
offline	오프라인
offlineBanner	노드와의 실시간 채널이 끊어졌습니다. 이 페이지는 마지막으로 성공적으로 읽은 스냅샷을 표시합니다.
secAlert	보안 감사 로그 쓰기 실패
secAlertHint	콘솔 보안 감사 기록에 실패했습니다 — 디스크와 권한을 확인하세요 (logs/console-security.jsonl)
retry	지금 다시 연결
langGroup	콘솔 언어
langFallback	아직 교정된 카탈로그가 없어 페이지가 영어로 유지됩니다 (브리핑과 스크립트는 선택한 언어를 계속 사용합니다)
langSaveHint	페이지는 전환되었습니다. 저장을 누르기 전까지 노드는 자체 언어 설정을 유지합니다
langSaveFailed	언어 설정을 저장하지 못했습니다. 노드가 사용하는 언어로 되돌아갑니다
railAria	설정 단계
s1	하드웨어 및 배포
s2	iPhone 페어링
s3	엔진 및 물리 권한
s1Title	1단계 · 하드웨어 스캔 및 원클릭 설치
s1Desc	Apple Silicon 프로파일을 읽고, 통합 메모리에 맞춰 모델 스택을 고르고, 이 Mac에 로컬 AI 엔진을 설치합니다.
s2Title	2단계 · iPhone 페어링
s3Title	3단계 · 열 개의 엔진과 물리 권한
s3Desc	스위치, 유휴 컴퓨트 공유, 물리 센티널, Chrono Ark. 모든 변경은 config/settings.json에 명시적으로 기록됩니다.
loading	첫 스냅샷을 기다리는 중…
loadFailed	노드 상태를 읽지 못했습니다
reloadRetry	다시 시도
noData	아직 데이터 없음
chip	칩
cores	CPU 코어
coresNote	성능 P · 효율 E
mem	통합 메모리
memNote	공유 Apple Silicon 풀
freeDisk	여유 SSD
freeDiskNote	전체 용량 대비
tier	컴퓨트 등급
loadTitle	실시간 부하
loadNote	샘플링 기준
memUsed	사용 중인 메모리
pressure	메모리 압력
processes	프로세스
cpu	CPU 부하
nominal	정상
warning	경고
critical	위험
memTitle	통합 메모리 게이지
usedOf	사용 / 총
toolchainTitle	툴체인 프로브
toolchainEmpty	노드가 아직 툴체인 프로브를 보고하지 않았습니다.
present	있음
missing	없음
stepsTitle	프로비저닝 체크리스트
stepsEmpty	아직 배포를 실행하지 않았습니다. 원클릭 배포를 눌러 시작하십시오.
logTitle	실시간 설치 로그
levelFilter	로그 레벨 필터
filterAll	모든 레벨
filterInfo	info 이상
filterNotice	notice 이상
filterWarning	warning 이상
filterError	error만
copyLog	로그 복사
clearLog	지우기
logCleared	화면을 지웠습니다 (노드 측 로그는 유지됨)
logLines	로그 줄
logLocked	자동 스크롤 일시 정지
logUnlock	자동 스크롤 재개
logEmpty	로그 창이 비어 있습니다. 배포가 실행되면 바로 스트리밍이 시작됩니다.
logCopied	로그를 복사했습니다
deploy	로컬 AI 엔진 원클릭 배포
cancelInstall	배포 취소
idleHint	brew / ffmpeg / uv / Ollama를 프로브하고, 메모리 등급에 맞는 가중치를 가져오며 LTX-2.5 워크스페이스를 준비합니다.
installing	배포 실행 중
phaseIdle	대기
phaseDetecting	감지 중
phaseProvisioning	프로비저닝 중
phasePullingLLM	LLM 가져오는 중
phasePreparingWorkspace	워크스페이스 준비 중
phaseDownloadingWeights	가중치 다운로드 중
phaseVerifying	검증 중
phaseReady	엔진 준비 완료
phaseFailed	배포 실패
phaseCancelled	취소됨
deployStarted	배포를 요청했습니다
deployFailed	배포를 시작하지 못했습니다
deployCancel	취소를 요청했습니다
deployCancelFailed	취소하지 못했습니다
deployIdle	배포가 실행 중이 아닙니다
bkTitle	구성 백업 및 진단
bkDesc	현재 구성을 내보내거나(비밀 없음) 이전에 내보낸 파일에서 복원합니다.
bkExport	구성 내보내기
bkImport	파일에서 복원
bkExported	구성을 내보냈습니다
bkExportFailed	내보내기 실패
bkImported	구성을 복원했습니다
bkImportRefused	구성이 거부되어 가져오지 않았습니다
bkImportFailed	복원 실패
bkKeptSecrets	로컬 비밀 유지됨
bkWarnings	가져오기 경고
bkTooLarge	파일이 8 MiB 한도를 초과해 업로드하지 않았습니다
bkReadFailed	선택한 파일을 읽을 수 없습니다
bkGateNote	가져오기는 허용된 필드만 기록합니다: 비밀과 장기 토큰은 파일에 포함되지 않으며 파일로 덮어쓸 수 없습니다.
bkSnapshotsTitle	로컬 스냅샷(원장 및 설정)
bkCreate	지금 스냅샷 만들기
bkSnapRefresh	스냅샷 새로 고치기
bkVerify	검증
bkConfirmVerify	다시 클릭하여 검증
bkRestore	복원
bkConfirmRestore	복원 확인(덮어씀)
bkErase	삭제
bkConfirmErase	스냅샷 삭제 확인
bkRestart	복원은 노드를 다시 시작한 뒤 적용됩니다
bkEmpty	아직 스냅샷이 없습니다
bkSnapshotCreated	스냅샷이 생성되었습니다
bkVerified	검증 통과
bkRestored	복원되었습니다
bkErased	스냅샷이 삭제되었습니다
bkError	백업 작업이 실패했습니다
bkColName	스냅샷
bkColItems	항목
bkColBytes	크기
bkColCreated	생성 시각
bkColActions	작업
bkExcludedNote	스냅샷에는 페어링 키, 장치 철회 목록, 콘솔 토큰, 어시스턴트 데이터베이스, 엔진 파일, 메시 키가 포함되지 않습니다. 복원으로 장치 철회를 되돌릴 수는 없습니다.
chTitle	분산형 프라이빗 비디오 채널
chDesc	로컬 트랜스코딩과 분할, 구간별 SHA-256, 창작자가 서명한 Ed25519 매니페스트, 구독자별 콘텐츠 키를 사용하며 비디오 파일과 키는 이 Mac에만 머뭅니다.
chPrivacyNote	채널 키와 콘텐츠 키는 금고에만 보관됩니다. 매니페스트, 영수증, 링크는 검증 후에만 저장되며 노드는 자금을 보관하지 않습니다.
chRefresh	채널 새로고침
chCreateTitle	채널 만들기
chIdLabel	채널 ID(소문자 3–40자)
chNameLabel	채널 이름
chAccessLabel	기본 액세스
chAccessFree	공개
chAccessMembers	멤버
chDescLabel	소개
chCreate	채널 생성
chPublishTitle	받은 편지함에서 게시
chChannelLabel	채널
chInboxLabel	받은 편지함 파일 이름
chVideoTitleLabel	비디오 제목
chPublish	파일 게시
chPublishInbox	받은 편지함 전체 게시
chPublishHelp	파일은 해당 채널의 받은 편지함에 있어야 하며 트랜스코딩, 분할, 암호화, 서명이 모두 로컬에서 끝난 뒤에 보관됩니다.
chSubsTitle	구독자
chSubscriberKeyLabel	구독자 Ed25519 공개 키
chApprove	승인
chRevoke	철회
chReceiptTitle	BTCPay v2 영수증 사용
chReceiptLabel	영수증 토큰 또는 JSON
chRedeem	토큰 사용
chSatsNote	수익 행의 sats는 항상 0입니다. 결제는 BTCPay에서 직접 정산되며 이 노드는 서명된 영수증과 기간만 기록합니다.
chTasksTitle	컴퓨트 작업
chTasksHelp	참여자는 작업자 서명과 함께 출력 SHA-256을 /api/channels/proof로 제출하며 배지나 보상 일수는 검증 후 기록됩니다.
chMirrorsTitle	미러 스웜
chMirrorNodeLabel	미러 이름
chMirrorKeyLabel	미러 Ed25519 공개 키
chTrustMirror	미러 신뢰
chStatChannels	채널
chStatVideos	비디오
chStatSubscribers	구독자
chStatBytes	암호문 크기
chStatOpenTasks	열린 작업
chStatTips	팁
chUnavailable	이 노드에 채널 서비스가 구성되지 않았습니다
chError	채널 요청 실패
chEmpty	아직 채널이 없습니다
chNoVideos	아직 비디오가 없습니다
chNoSubs	아직 구독자가 없습니다
chNoEarnings	아직 영수증 기록이 없습니다
chNoTasks	아직 컴퓨트 작업이 없습니다
chNoMirrors	아직 신뢰하는 미러가 없습니다
chCreated	채널 생성됨
chLinkMinted	구독 링크 발급됨(7일 유효)
chLinkCopy	링크 복사
chQR	QR 코드
chQRFailed	QR 코드를 사용할 수 없습니다
chPublished	게시됨
chPublishFailed	게시 실패
chSubActed	구독자 상태 갱신됨
chSubActFailed	구독자 작업 실패
chRedeemed	영수증 사용됨
chReceiptFailed	영수증이 거부되었습니다
chMemberUntil	멤버 만료
chKind	유형
chEnvelopes	키 봉투
chMirrorTrusted	미러 신뢰됨
chLinkTitle	구독 링크와 QR
chPayTitle	수익 설정
chPayDesc	세 가지 서버 없는 수익 모드: 자기 보관 직결 주소, 읽기 전용 지갑을 쓰는 공용 비수탁 BTCPay 스토어, 컴퓨트 팁. 노드는 장부와 키 발급만 하며 자금은 절대 보관하지 않습니다.
chPayPrivacy	개인 키와 니모닉은 즉시 거부됩니다. BTCPay API 키는 macOS Keychain에만 저장되고(장부에는 참조 이름만 기록) 디스크, 로그, 오류 메시지에 절대 나타나지 않습니다.
chPayoutKindLabel	주소 종류
chPayoutBitcoin	Bitcoin 주소
chPayoutLightning	Lightning 주소
chPayoutLnurl	LNURL 주소
chPayoutAddressLabel	수익 주소
chPayoutSave	직결 수익 저장
chPayoutSaved	직결 수익이 향후 모든 매니페스트에 서명되었습니다
chPayoutFailed	직결 수익이 거부되었습니다
chPayBindTitle	내 BTCPay 스토어와 읽기 전용 지갑
chPayBindHelp	한 번의 클릭으로 bpay.popopx.im에 격리된 스토어를 엽니다(서버를 비우면 이 주소 사용). zpub/xpub 같은 읽기 전용 확장 공개 키만 통과하며 xprv/zprv 등 개인 키 형태는 거부됩니다.
chPayWalletLabel	읽기 전용 zpub/xpub
chPayServerLabel	서버 (비우면 bpay.popopx.im)
chPayBind	열고 연결
chPayReplace	지갑 교체
chPayUnbind	연결 해제
chPayPreview	주소 3개 미리보기
chPaySync	인보이스 동기화
chPayTest	테스트 인보이스
chPayBound	격리된 BTCPay 스토어가 연결되었습니다
chPayBoundTag	연결됨
chPayKeychain	API 키는 Keychain에 있음
chPayMemoryOnly	메모리 전용(이번 실행과 함께 사라짐)
chPayNeverSynced	동기화 안 됨
chPayNoBinding	아직 BTCPay 연결이 없습니다
chPayChannelNeeded	먼저 채널을 입력하세요
chPayWalletNeeded	먼저 읽기 전용 zpub/xpub를 입력하세요
chPayFailed	BTCPay 요청이 실패했습니다
chPayArmConfirm	한 번 더 클릭하여 확인
chPaySyncing	동기화 중…
chPaySynced	인보이스 동기화됨
chPayUnlocked	자동 잠금 해제
chPayProcessed	이행됨
chPayTestCreated	테스트 인보이스가 생성되었습니다
chPayUnbound	연결이 해제되었습니다
chPayWalletReplaced	지갑이 교체되었습니다
chComputeTitle	컴퓨트 팁
chComputeLabel	스위치
chComputeOn	켜짐
chComputeOff	꺼짐
chComputeSave	스위치 저장
chComputeSaved	컴퓨트 팁이 업데이트되었습니다
chComputeHelp	켜면 구독자가 중계, 트랜스코드, 자막 작업으로 시청 시간을 받을 수 있습니다. 작업 티켓은 popopx.tips.compute.v1 검증 후에만 배지나 보상 일수로 기록됩니다.
mtTitle	실행 지표(읽기 전용 카운터)
mtDesc	작업, 워크플로, 엔진 영수증의 실제 누적 카운터와 60초마다 기록되는 승인 및 스케줄러 대기열 샘플입니다. 숫자는 이 Mac에만 남습니다.
mtRefresh	지표 새로 고치기
mtCopy	보고서 복사
mtReset	카운터 초기화
mtResetArmed	다시 클릭하여 0으로 초기화(되돌릴 수 없음)
mtResetDone	카운터를 초기화했습니다
mtResetNote	초기화하면 디스크의 모든 카운터와 샘플이 0이 됩니다. 되돌릴 수 없습니다.
mtReadOnly	지표 원장이 읽기 전용이라 초기화가 거부됩니다
mtError	지표 요청이 실패했습니다
mtSamplesTitle	샘플(승인 / 스케줄러 대기열)
mtEmptySamples	아직 샘플이 없습니다. 워크플로 주기가 60초마다 하나를 기록합니다
mtTaskTotal	생성된 작업
mtTaskFailed	실패한 작업
mtTaskCancelled	취소된 작업
mtWorkflows	워크플로 실행
mtEngines	엔진 호출
mtApproval	승인 대기
mtQueue	스케줄러 대기열
ntTitle	로컬 알림
ntDesc	콘솔 이벤트가 수준에 따라 로컬 받은 편지함에 들어가고 macOS 알림 하나를 시도합니다. 기록에는 범주, 수준, 메시지만 담기며 이벤트 페이로드는 절대 담기지 않습니다. 권한이 거부되면 배너가 표시된 척하지 않고 상태로 보여 줍니다.
ntRefresh	받은 편지함 새로 고치기
ntTest	테스트 알림 보내기
ntTestSent	테스트 알림이 기록되었습니다
ntClear	받은 편지함 비우기
ntClearArmed	다시 클릭하여 받은 편지함 비우기
ntCleared	받은 편지함을 비웠습니다
ntEnabled	로컬 알림 마스터 스위치
ntEnabledSaved	알림 스위치가 저장되었습니다
ntRetention	보존 일수(1–30)
ntApply	적용
ntRetentionRange	보존 기간은 1–30일 사이여야 합니다
ntRetentionSaved	보존 기간이 적용되었습니다
ntMuteTitle	범주별 음소거(스위치 끔 = 음소거)
ntMutedNow	해당 범주를 음소거했습니다
ntUnmutedNow	해당 범주를 복원했습니다
ntRecordsTitle	받은 편지함
ntEmpty	받은 편지함이 비어 있습니다
ntColTime	시간
ntColCategory	범주
ntColLevel	수준
ntColMessage	메시지
ntColDelivery	전달
ntDelivered	전달됨
ntMuted	음소거됨(기록만)
ntPermissionDenied	권한 거부됨
ntUnavailable	전달 안 됨: 시스템 전달자 없음
ntFailed	전달 실패
ntReadOnly	알림 원장이 읽기 전용이라 변경이 거부됩니다
ntError	알림 요청이 실패했습니다
ntDelivery	전달 상태
knTitle	지식 베이스
knDesc	모든 내용은 이 Mac에만 저장됩니다: 임베딩 서비스, 네트워크 호출, 모델이 없습니다. 검색은 키워드 방식(중국어는 단일 글자와 두 글자로 분할)이며 모든 결과는 신뢰할 수 없는 데이터로 표시됩니다.
knRefresh	지식 베이스 새로고침
knCollections	컬렉션
knNewCollection	새 컬렉션
knCollectionID	컬렉션 ID (소문자, 숫자, 점, 하이픈, 밑줄)
knCollectionName	컬렉션 이름
knCollectionSummary	컬렉션 설명 (선택)
knCreate	컬렉션 저장
knImport	가져오기
knTargetCollection	대상 컬렉션
knDocTitle	문서 제목 (선택; 파일 이름이나 출처 라벨을 기본값으로 사용)
knDocText	문서 텍스트
knImportText	텍스트 가져오기
knImportFile	파일 가져오기
knFolderPath	로컬 폴더 (첫 계층 파일만; 심볼릭 링크는 따라가지 않음)
knImportFolder	폴더 가져오기
knDocHint	파일 형식: txt, md, markdown, json, csv, log, pdf; 파일 하나 ≤ 8 MiB.
knQuery	검색어
knSearch	검색
knEraseAll	지식 베이스 비우기
knEraseNote	삭제는 되돌릴 수 없으며, 컬렉션을 삭제하면 그 문서들도 함께 제거됩니다.
knDocs	문서
knError	지식 베이스 요청 실패
knUnavailable	지식 베이스를 사용할 수 없습니다
knReadOnly	지식 원장이 읽기 전용이라 쓰기가 거부됩니다
knEmptyCollections	아직 컬렉션이 없습니다
knEmptyDocs	아직 문서가 없습니다
knEmptyHits	일치하는 항목 없음
knColHit	일치 구간
knColScore	점수
knColTrust	신뢰
knTrust	신뢰할 수 없는 내용
knColCollection	컬렉션
knColDocs	문서 수
knColActions	작업
knConfirm	한 번 더 클릭해 확인
knEraseCollection	컬렉션 삭제
knColDoc	문서
knColSource	출처
knColChars	문자 수
knColChunks	블록 수
knColImported	가져온 시각
knRemove	삭제
knNeedID	먼저 컬렉션 ID를 입력하세요
knNeedCollection	먼저 컬렉션을 선택하세요
knNeedText	먼저 문서 텍스트를 입력하세요
knNeedFolder	먼저 폴더 경로를 입력하세요
knNeedQuery	먼저 검색어를 입력하세요
knFileTooLarge	파일이 8 MiB 한도를 초과해 업로드하지 않았습니다
knFileRead	선택한 파일을 읽을 수 없습니다
knSaved	컬렉션 저장됨
knImported	가져오기 완료
knUploaded	파일 가져옴
knSearchDone	검색 완료
knRemoved	문서 삭제됨
knErased	삭제됨
knConfirmEraseAll	한 번 더 클릭하면 지식 베이스 전체가 지워집니다
installDone	로컬 엔진이 준비되었습니다
installFailedWhy	마지막 배포 실패
planTitle	엔진 모델 승인 단계(작업별)
planNote	계획 근거
planScopeNote	이 표는 엔진의 작업별 승인 대역이며 기기의 메모리 등급이 아닙니다. 기기의 세 구간(≤16 / 17–31 / ≥32 GB)은 첫 실행 안내에 있습니다.
thBand	엔진 승인 대역
thLLM	언어 모델
thVideo	영상 정밀도
thResident	상주
thNote	정책
tierCap	풀 정밀도 로컬
tierQuant	양자화 로컬
tierLight	경량 로컬
heavyLocal	무거운 영상은 로컬에서 렌더링
heavyMesh	무거운 영상은 메시로 라우팅
noPlan	노드가 아직 모델 계획을 생성하지 않았습니다.
modelTitle	모델 관리
modelDefault	기본 · 메모리 등급 기준
modelResident	예상 상주량
modelAdmission	메모리 허용
modelGguf	사용자 지정 GGUF
modelCopyPull	가져오기 명령 복사
modelSwapWarn	이 Mac은 스왑 한계선에 있거나 그 이하입니다. OOM 멈춤 위험을 감수하는 대신 무거운 로컬 작업을 거부합니다.
modelSwitched	로컬 모델을 전환했습니다
modelSwitchFailed	로컬 모델을 전환하지 못했습니다
modelUnpinned	하드웨어 등급으로 복귀
modelPinnedNote	고정됨 — 더 이상 메모리 등급을 따르지 않습니다
modelUnknown	이 모델은 카탈로그에 없으므로 메모리 수치는 여전히 등급 자체의 추정치입니다.
modelCardTitle	로컬 모델 및 경량 모드
modelMode	모드
modelModeLite	경량 · 모델 없음
modelModeEnhanced	AI 강화 · 준비됨
modelModeNoModel	AI 강화 · 가져오기 대기
modelPullBtn	지금 가져오기
modelPulling	가져오는 중…
modelCancelBtn	가져오기 취소
modelLiteOn	경량 모드로 전환
modelLiteOff	경량 모드 해제
modelProgress	가져오기 진행률
modelReadyLabel	로컬 모델 준비됨
modelFailed	가져오기가 끝나지 않았습니다
modelNone	가져올 모델이 없습니다
modelPullStarted	가져오기를 시작했습니다
modelPullFailed	가져오기 요청이 실패했습니다
modelBoundary	가져오기는 127.0.0.1의 로컬 Ollama를 통해서만 이루어집니다. 어떤 가중치도 설치 프로그램에 들어가거나 이 Mac을 떠나지 않습니다.
modelFeatureOff	경량 모드에서는 꺼짐
asMailPreset	메일 제공자 프리셋
asMailPresetNone	직접 입력
asMailPresetHint	제공자를 고르면 IMAPS/SMTPS 호스트와 포트가 채워집니다. 앱 전용 비밀번호를 사용하고 오른쪽 Keychain에 저장하십시오.
asMailPresetApplied	템플릿을 적용했습니다
qrTitle	페어링 QR
qrSub	iOS에서 스캔하십시오 · Discover → Mac Node 페어링. 암호화 터널은 같은 네트워크에서 열립니다.
qr	QR 코드
qrRetry	QR 다시 불러오기
qrLoading	QR을 렌더링하는 중…
qrLoadFailed	QR 이미지를 불러오지 못했습니다
noQR	노드가 지금은 QR 이미지를 렌더링할 수 없습니다. 아래의 암호화 링크는 여전히 유효하며 iOS에서 직접 붙여넣을 수 있습니다.
code	종단간 암호화 페어링 코드
copyCode	코드 복사
uri	/*PPX_SCHEME*/ 초대 URI
copyURI	URI 복사
pairLink	암호화 페어링 링크
copyLink	링크 복사
pairLinkNote	링크는 생태계 초대 형식으로 봉인되어 있어 시그널링 노드를 지칭하지 않습니다. QR에도 완전히 동일한 바이트가 담겨 있습니다.
pairDiagTitle	원시 페어링 자격 증명 (이 Mac 전용)
pairDiagNote	아래 코드와 초대 URI에는 SMP 큐 주소가 포함되어 있으며 문제 해결용입니다. 공유는 위의 암호화 링크로 하십시오.
pairDiagEmpty	아직 페어링 자격 증명이 없습니다. 오퍼를 재생성하면 원시 값이 여기에 나타납니다.
pubkey	노드 공개 키
expiry	유효 기간
expired	이 페어링 코드는 만료되었습니다
used	이 페어링 코드는 이미 사용되었습니다
oneTime	1회용
rotate	재생성
rotateFailed	페어링 오퍼를 재생성하지 못했습니다
noPairing	시그널링 게이트웨이가 아직 오퍼를 발급하지 않았습니다. 데몬이 올라오면 나타납니다.
tunnel	iPhone과의 암호화 터널이 연결되었습니다
tunnelSub	이 기기 키만 허용 목록에 있으며, 이 키만이 이 Mac의 열 개 엔진을 구동할 수 있습니다.
devices	페어링된 기기
devicesEmpty	아직 QR 핸드셰이크를 완료한 기기가 없습니다.
revoke	해지
revokeDone	기기를 해지했습니다
revokeMissing	해지할 활성 기기가 없어 변경 없음
revokeFailed	해지에 실패했습니다
revokedRow	해지됨
deviceModel	모델
pairedAt	페어링 시각
lastSeen	마지막 확인
neverSeen	확인된 적 없음
copyPubkey	키 복사
generateQR	페어링 QR 생성 / 새로 고침
copyPairLink	페어링 링크 복사
generateFailed	페어링 QR을 생성하지 못했습니다
pairHint	다시 생성하면 이전 코드는 폐기됩니다. 새 QR을 두 번째, 세 번째 휴대폰으로 스캔하면 되며 이미 페어링된 기기는 영향을 받지 않습니다.
deviceFingerprint	키 지문
statusCol	상태
devOnline	온라인
devOffline	오프라인
revokeConfirm	다시 클릭하여 확인
bridgeTitle	SMP 시그널링 브리지
daemonStopped	데몬 중지됨
daemonStarting	데몬 시작 중
daemonRunning	데몬 실행 중
daemonDegraded	데몬 성능 저하
daemonMissing	popopx-chat 바이너리 없음
accepted	수락됨
rejected	거부됨
delivered	전달됨
outbox	발신함 적체
uptime	가동 시간
wsOn	WebSocket 연결됨
wsOff	WebSocket 끊김
daemonPath	데몬 경로
bridgeErr	마지막 오류
daemonInstall	popopx-chat이 설치되어 있지 않습니다 —— 고정 릴리스 태그 v1.2.0에서 내려받아 검증한 뒤 실행하십시오: curl -fLo popopx-install.sh https://raw.githubusercontent.com/popopx-chat/popopx-chat/v1.2.0/install.sh; echo '5a8d7c4572efed20fc545ea4ce256fd61cd5becee7cb82d0e86be9973d7d07f1  popopx-install.sh' > SHA256SUMS.txt; shasum -a 256 -c SHA256SUMS.txt (값이 다르면 스크립트를 실행하지 마십시오); bash popopx-install.sh v1.2.0. 설치 스크립트는 sudo를 쓰지 않으며 실행 파일은 ~/.local/bin/popopx-chat에 설치됩니다
enginesTitle	열 개의 비즈니스 엔진
enginesBadge	사용 중
enginesLoading	엔진 설명자를 기다리는 중…
runs	실행
failures	실패
artifacts	산출물
lastRun	마지막
busyNow	작업 중
idleNow	유휴
requires	필요
needsModels	로컬 모델 필요
deterministicFlag	결정적 · 모델 없음
ehTitle	실행 영수증
ehDesc	직접 엔진 호출(콘솔, 페어링된 휴대폰, 에이전트, 스케줄러)은 내용 없는 영수증을 하나씩 남기며 노드 원장에 영구 저장됩니다.
ehRefresh	영수증 새로고침
ehEmpty	아직 실행 영수증이 없습니다.
ehUnavailable	이 노드에는 엔진 실행 기록이 연결되어 있지 않습니다.
ehError	실행 영수증을 읽지 못했습니다
ehReadOnly	기록 원장이 읽기 전용(더 새로운 스키마)이라 메모리에 있는 영수증만 표시됩니다.
ehTime	시간
ehEngine	엔진
ehAction	동작
ehSource	출처
ehCaller	호출자
ehResult	결과
ehDuration	소요 시간
ehOk	성공
ehFailed	실패
ehSrcConsole	콘솔
ehSrcPhone	페어링된 휴대폰
ehSrcAgent	에이전트
ehSrcScheduler	스케줄러
wfTitle	워크플로
wfDesc	정의는 에이전트나 API가 관리합니다. 이 패널은 정의와 최근 실행을 보여줍니다. 수동 실행은 임대를 가진 실행자가 인계할 때까지 실행 ID 대기 상태로 멈추며, 이 페이지는 임대를 전달하지 않습니다.
wfRefresh	워크플로 새로고침
wfDefsEmpty	아직 워크플로 정의가 없습니다.
wfRunsTitle	최근 실행
wfRunsEmpty	아직 실행 기록이 없습니다.
wfError	워크플로를 읽지 못했습니다
wfUnavailable	이 노드에는 워크플로 엔진이 연결되어 있지 않습니다.
wfRun	실행
wfCancel	취소
wfResume	재개
wfGoApprove	승인하러 가기
wfApprovalGone	해당 승인은 더 이상 대기 중이 아닙니다
wfFailure	실패 원인
wfSteps	단계
wfManual	수동
wfSchedule	일정
wfColWorkflow	워크플로
wfColTrigger	트리거
wfColState	상태
wfColProgress	진행
wfColUpdated	업데이트
wfStateAwaitingIdentity	실행 ID 대기
wfStateRunning	실행 중
wfStateWaitingApproval	승인 대기
wfStateInterrupted	중단됨
wfStateSucceeded	성공
wfStateFailed	실패
wfStateCancelled	취소됨
wfTriggerSchedule	예약
wfTriggerMissed	지연 보충
toggleOn	켜짐
toggleOff	꺼짐
toggleFailed	스위치 요청이 실패했습니다
save	설정 저장
saving	저장 중…
saved	설정이 노드와 일치합니다
dirty	로컬 편집 내용이 저장되지 않았습니다
saveDone	설정을 기록했습니다
saveFailed	저장 실패
conflict	노드에 더 새로운 리비전이 있어 양식을 그 리비전으로 다시 불러왔습니다
revision	리비전
revert	버리기
reverted	노드 문서로 되돌렸습니다
meshTitle	유휴 컴퓨트 공유
meshOn	공유 켜짐
meshOff	공유 꺼짐
shareEnable	유휴 사이클 제공
maxMem	최대 메모리
maxMemHint	이 기기의 안전 상한
maxJobs	동시 작업 수
minFree	최소 여유 디스크 GB
ownerPresent	소유자가 있을 때만
windows	유휴 시간대
windowAdd	시간대 추가
windowRemove	제거
windowEmpty	시간대가 없으면 노드는 작업을 전혀 받지 않습니다.
from	시작
to	종료
weekdayShort	요일
acceptingNow	지금 수락 중
notAcceptingNow	지금 수락하지 않음
accrued	적립 포인트
settled	정산된 작업
activeJobs	활성 작업
nextWindow	다음 시간대
meshSandbox	샌드박스 바이트
sentinelTitle	물리 공간 센티널
sentinelSub	결정적 잠금: 루프에 모델이 없으며 🔒 / LOCK_ALL에서 즉시 작동합니다.
sentinelOn	센티널 무장됨
sentinelOff	센티널 꺼짐
mounts	마운트 해제할 볼륨
mountAdd	경로 추가
mountEmpty	구성된 마운트 경로가 없습니다. 잠금은 클립보드 지우기, 화면 잠금, 웹훅 호출만 수행합니다.
mountHint	예: /Volumes/ENCRYPTED 또는 smb://… (잠금 시 diskutil로 마운트 해제)
clipboard	잠금 시 클립보드 지우기
lockScreen	화면 잠금
sleepDisplays	디스플레이 잠자기
phrases	트리거 문구 (쉼표로 구분)
hookUrl	Home Assistant / 웹훅 URL
hookSecret	웹훅 서명 비밀
secretShow	표시
secretHide	숨기기
drill	지금 드릴 실행
drillDone	드릴 영수증이 반환되었습니다
drillFailed	드릴 실패
drillPending	드릴 실행 중…
drillTitle	결정적 잠금 영수증
receiptEmpty	아직 잠금 기록이 없습니다. 지금 드릴 실행을 눌러 하나를 생성하십시오.
modelFree	제로 모델
modelUsed	모델 개입 (예상 밖)
receiptTrigger	트리거
receiptClip	클립보드
receiptUnmount	마운트 해제됨
receiptMountFail	마운트 실패
receiptScreen	화면
receiptWebhook	웹훅
receiptElapsed	소요 시간
arkTitle	Chrono Ark
arkSub	암호학적 타임록과 놓친 박동 보호. 예정된 시간이나 침묵 후에 열립니다.
arkOk	보호자 정상
arkAlert	하트비트 지연
beat	하트비트 간격 (시간)
missed	허용 누락 박동
graceDue	공개 기한
lockDur	타임록 (초)
lockDays	약
daysUnit	일
unlocks	최초 해제 시각
directory	암호화 아카이브 디렉터리
dirHint	노드가 vault/sealed/로 고정하며, chrono_ark가 캡슐을 쓰는 곳도 바로 여기입니다
dirReveal	Finder에서 보기
dirUnsupported	페이지는 로컬 디렉터리를 나열하거나 이 경로를 변경할 수 없습니다. “Finder에서 보기”는 노드가 이 기기에서 실행합니다.
revealFailed	노드가 아카이브 폴더를 열지 못했습니다
archives	봉인된 아카이브
archivesEmpty	아직 봉인된 것이 없습니다.
archiveSealedAt	봉인
archiveOpens	열림
archiveRounds	라운드
archiveFingerprint	키 지문
archiveOpen	잠금 경과
archiveSealed	아직 봉인 상태
beneficiary	수혜자 이름
beneficiaryQueue	수혜자 대기열
devTitle	개발자 서랍
devHint	원시 스냅샷 JSON 및 와이어 명령 주입
devOpen	펼치기
devClose	접기
rawFetch	원시 스냅샷 가져오기
rawCopy	JSON 복사
rawEmpty	아직 가져오지 않았습니다.
rawFailed	가져오기 실패
rawTruncated	표시용으로 잘림
cmdLabel	::popopx_sys::NODE_CMD 명령 주입
cmdHint	형식: ::popopx_sys::NODE_CMD::{serviceId}::{action}::{payload}. iOS 명령이 지나는 것과 동일한 경로를 사용합니다.
cmdSend	실행
cmdClear	출력 지우기
cmdEmpty	먼저 명령을 입력하십시오
cmdDone	명령을 실행했습니다
cmdFailed	명령 실패
copyDone	클립보드에 복사했습니다
copyFailed	복사 실패
loopbackNote	페이지와 API는 127.0.0.1에서만 제공됩니다. 외부 스크립트, 글꼴, 추적기는 없습니다.
unknown	알 수 없음
yes	예
no	아니요
never	없음
secondsUnit	초
ago	전
paired	페어링됨
released	해제됨
now	지금
s4	프라이버시 브리지
s4Title	프라이버시 브리지 및 수동 확인
s4Desc	원시 캘린더 및 워크스페이스 데이터는 이 Mac에서만 읽힙니다. 여기에 나열되는 것은 노드 자체의 다이제스트와 사용자를 기다리는 작업입니다.
pvGuarantee	이 페이지의 모든 내용은 루프백 스냅샷에서 나옵니다. 일정 제목, 장소, 참석자, 파일 본문은 인코딩 전에 폐기되며, 모든 쓰기는 여기 또는 페어링된 휴대폰에서 두 번째 확인을 거칩니다.
pvAccessTitle	권한 스위치
pvAuthNote	스위치는 노드 자체의 승인입니다. macOS가 캘린더 접근을 별도로 거부할 수 있으므로 시스템 상태를 아래에 표시합니다.
pvCalSwitch	캘린더 여유/바쁨 슬롯 읽기 (일정 내용 아님)
pvReadSwitch	승인된 디렉터리 안의 파일 요약
pvWriteSwitch	승인된 디렉터리 안에 쓰기 (매번 확인)
pvNotifySwitch	제안이 도착하면 알림 센터에서 알림
pvAskAccess	macOS에 캘린더 접근 요청
pvAuthAgain	macOS에 다시 요청
pvAuthAsked	macOS에서 권한 상태를 갱신했습니다
pvAuthAskFailed	접근 요청이 실패했습니다
pvCheck	향후 7일 자체 점검
pvCheckOff	캘린더 브리지가 꺼져 있어 쿼리를 보내지 않습니다
pvCheckFree	여유 슬롯을 찾았습니다
pvCheckNone	이 구간 안에 여유 슬롯이 없습니다
pvCheckFailed	자체 점검이 거부되었습니다
pvDirsTitle	승인된 디렉터리
pvDirAdd	디렉터리 추가
pvDirRemove	제거
pvDirHint	사용자 경로 형식으로 입력하십시오. 예: ~/Documents/Projects. 노드는 처음 세 개만 유지하며 그 안에서만 읽습니다.
pvDirEmpty	아직 디렉터리가 없습니다. 요약과 쓰기가 모두 거부됩니다.
pvDirMax	디렉터리 상한에 도달했습니다. 먼저 하나를 제거하십시오
pvDirOpen	존재하고 접근 가능
pvDirClosed	없거나 접근 불가
pvDirsKnown	노드가 실제로 수락하고 해석하는 디렉터리
pvDirsKnownNote	이 열은 입력 상자가 아니라 노드의 응답입니다. 저장 후에만 일치하며, 항목이 빠졌다면 상한을 넘은 것입니다.
pvDirNoneSaved	노드가 수락한 디렉터리가 없습니다
pvRulesTitle	여유 슬롯 규칙 및 제안 기본값
pvWorkStart	업무 시작
pvWorkEnd	업무 종료
pvDuration	기본 길이 (분)
pvBuffer	앞뒤 여유 (분)
pvLunchStart	점심 시작
pvLunchEnd	점심 종료
pvBlockLunch	점심을 바쁨으로 처리
pvWorkdays	근무일
pvZone	시간대
pvZoneNote	비워 두면 Mac의 현재 시간대를 사용합니다.
pvCallTemplate	통화 링크 템플릿
pvCallNote	{ref}와 {node}가 치환됩니다. 비워 두면 제안에 링크가 포함되지 않습니다.
pvPropTitle	사용자를 기다리는 제안
pvBookTitle	이 노드가 생성한 예약
pvAuditTitle	로컬 감사 기록
pvAuditCopy	기록 복사
pvNone	결정을 기다리는 항목 없음
pvNoBookings	이 노드는 아직 캘린더 일정을 쓰지 않았습니다
pvNoAudit	아직 항목 없음
pvStatPending	대기 중
pvStatBookings	예약
pvStatDirs	접근 가능 디렉터리
pvStatDirsNote	접근 가능 / 상한
pvBadgePending	확인 대기
pvBadgeQuiet	확인할 항목 없음
pvActCreate	일정 생성
pvActReschedule	일정 변경
pvActCancel	일정 취소
pvActWrite	파일 쓰기
pvActOrganize	파일 정리
pvActInvoke	도구 호출
pvStatePending	확인 대기
pvStateApproved	승인됨
pvStateExecuted	실행됨
pvStateRejected	거부됨
pvStateExpired	만료됨
pvStateFailed	실행 실패
pvStateCancelled	무효화됨
pvDomainCal	캘린더
pvDomainWs	워크스페이스
pvDomainMCP	MCP
pvDomainHome	홈
pvApprove	승인 후 실행
pvReject	거부
pvConfirmAgain	한 번 더 클릭하여 확인
pvCannotApprove	실행할 수 없습니다: 필요한 스위치나 디렉터리가 꺼져 있습니다
pvTtlOver	시간 초과
decisionDone	결정이 적용되었습니다
decisionFailed	결정을 적용하지 못했습니다
s5	엣지 허브 브리지
s5Title	로컬 검색 및 프로토콜 브리지
s5Desc	이 Mac과 사용자가 나열한 사설 주소만 프로브합니다. 모든 기능은 꺼진 상태로 시작하며, 켜져 있어도 동일한 2차 확인 게이트를 거칩니다.
hvGuarantee	여기의 모든 것은 루프백 주소에서 제공됩니다: 외부 송신도, 포트 스윕도, 호스트 추측도 없습니다. 공개 대상은 소켓이 생기기 전에 거부되며, 개수와 사유가 나열됩니다.
hvDiscTitle	로컬 기능 검색
hvDiscIdle	아직 측정된 항목 없음
hvScan	지금 프로브
hvScanning	측정 중
hvScanFailed	프로브가 실패했습니다
hvBoundary	루프백 + 소유자가 나열한 LAN 대상
hvKindEngine	엔진
hvKindModel	모델
hvKindWorkspace	워크스페이스
hvKindCalendar	캘린더
hvKindLan	LAN
hvKindRefused	거부됨
hvStatePresent	있음
hvStateAbsent	없음
hvStateInstalled	설치됨
hvStateAuthorized	승인됨
hvStateDenied	macOS에서 거부
hvStateOff	꺼짐
hvStateReachable	접근 가능
hvStateSilent	무응답
hvStateRefused	거부됨
hvStateFull	권한 있음
hvStateWrite	쓰기 전용
hvStateRestricted	제한됨
hvStateNotAsked	아직 요청 안 함
hvStateNoBridge	연결 안 됨
hvStatCaps	기능
hvStatRefused	거부된 대상
hvStatRefusedNote	연결 시도 없음
hvStatServers	MCP 서버
hvStatServersNote	등록됨 / 연결됨
hvStatEntities	표시되는 엔터티
hvStatEntitiesNote	허용 목록 기준
hvBadgePending	확인 대기
hvBadgeOn	브리지 켜짐
hvBadgeOff	모두 꺼짐
hvPropTitle	사용자를 기다리는 브리지 작업
hvPropNone	결정을 기다리는 브리지 작업이 없습니다
hvSwitchTitle	브리지 스위치 (기본값 모두 꺼짐)
hvSwitchNote	스위치는 뒤에 받쳐 주는 것이 있어야 효력이 있습니다. 등록된 MCP 서버, Home Assistant 또는 브로커 주소, CalDAV 서버가 없으면 노드는 꺼진 것으로 간주합니다.
hvMcpSwitch	로컬 MCP 클라이언트 사용 (stdio 또는 루프백 HTTP)
hvHomeSwitch	Home Assistant 및 MQTT 사용 (사설 네트워크 전용)
hvCalDavSwitch	CalDAV 여유/바쁨 사용 (시간대만, 일정 내용은 절대 아님)
hvAutoScan	콘솔을 열면 로컬 기능 프로브
hvReadonly	스마트 홈 읽기 전용: 상태만 미러링하고 절대 작동하지 않음
hvTelemetry	MQTT 텔레메트리 수락 (토픽 필터 필요)
hvStatusTitle	브리지 상태
hvStatusIdle	아직 요청 안 함
hvChecking	요청 중
hvRefresh	다시 요청
hvGateNote	세 줄 모두 페어링된 휴대폰이 쓰는 것과 동일한 도구 진입점에서 나옵니다. 읽기 전용 호출은 실행되고, 상태를 바꾸는 것은 제안이 되어 로컬 감사 로그에 기록됩니다.
hvBridgeMCP	MCP 클라이언트
hvBridgeHome	Home Assistant · MQTT
hvBridgeCalDav	CalDAV 여유/바쁨
hvHaOk	Home Assistant 구성됨
hvHaAbsent	Home Assistant 없음
hvMqttOk	브로커 연결됨
hvMqttAbsent	브로커 연결 안 됨
hvRejectedEntries	거부된 레지스트리 항목
hvHaUrl	Home Assistant URL
hvHaNote	루프백, 10/8, 172.16/12, 192.168/16, .local만 허용됩니다. 공개 주소나 외부 도메인은 소켓이 생기기 전에 거부됩니다.
hvHaToken	장기 액세스 토큰 (Keychain)
hvMqttHost	MQTT 호스트
hvMqttHostPlaceholder	예: 192.168.1.20
hvMqttNote	동일한 사설 네트워크 경계입니다. 노드가 MQTT v3.1.1을 직접 사용하며 중간에 제3자가 없습니다.
hvMqttPassword	MQTT 비밀번호 (Keychain)
hvSecretSave	Keychain에 저장
hvSecretStored	자격 증명이 암호화되어 저장되었습니다
hvMqttPort	MQTT 포트
hvSecretFailed	자격 증명이 저장되지 않았습니다
hvSecretEmpty	먼저 자격 증명을 입력하십시오
hvServerRequired	먼저 CalDAV 서버를 지정하십시오
hvCalDavId	CalDAV 서버 ID
hvCalDavIdNote	설정 문서에 이미 나열된 서버와 일치해야 합니다.
hvCalDavPassword	CalDAV 비밀번호 또는 앱 토큰
hvCalDavPasswordNote	다시 말하지만 참조만 저장합니다. 노드는 이 값을 설정 파일, 로그 줄, 또는 이 페이지가 읽는 어떤 응답에도 넣지 않습니다.
hvEntitiesTitle	엔터티 허용 목록
hvEntityAdd	엔터티 추가
hvEntityNote	여기에 나열되지 않은 엔터티는 이 노드에 존재하지 않습니다. 잠금, 경보, 사이렌, 카메라, 로봇청소기는 나열되어 있어도 2차 확인이 필요합니다.
hvEntityEmpty	허용 목록이 비어 있어 브리지가 꺼진 것으로 표시됩니다
hvEntityLimit	허용 목록이 상한에 도달했습니다
hvTargetsTitle	LAN 프로브 대상 (선택 사항)
hvTargetAdd	대상 추가
hvTargetNote	호스트와 포트. 350 ms 타임아웃의 TCP 시도 1회이며, 공개 주소는 거부되어 위의 거부된 대상에 집계됩니다.
hvTargetEmpty	나열된 대상이 없어 이 Mac만 프로브합니다
hvTargetLimit	프로브 목록이 상한에 도달했습니다
upTitle	서명된 업데이트
upDesc	소유자가 고정한 HTTPS 매니페스트 하나만 가져옵니다. 서명이 잘못되었거나 더 새롭지 않은 버전은 카드 없이 무시됩니다.
upCheck	업데이트 확인
upChecking	확인 중
upCheckFailed	확인에 실패했습니다
upFound	새 버전을 사용할 수 있습니다
upUpToDate	이미 최신입니다
upIgnored	조용히 무시됨
upFailed	업데이트 작업이 실패했습니다
upDone	완료
upBadgeReady	확인 대기
upBadgeOn	업데이트 켜짐
upBadgeIncomplete	불완전
upBadgeOff	업데이트 꺼짐
upCurrent	현재 버전
upKey	매니페스트 키
upLastCheck	마지막 확인
upInstalled	설치됨
upPendingTitle	설치 준비 완료
upNoPending	결정을 기다리는 릴리스가 없습니다
upBuild	빌드
upReleased	출시
upPackage	패키지
upSummary	새로운 점
upApprove	지금 업데이트
upSnooze	나중에 알림
upConfirmAgain	한 번 더 클릭하여 확인
upRefused	거부됨
upConfigTitle	업데이트 피드 (소유자 구성)
upSwitchNote	매니페스트와 키를 모두 직접 제공합니다. 노드는 매니페스트 호스트에서 키를 가져오지 않으며 리디렉션도 따르지 않습니다.
upEnabled	서명된 업데이트 확인 사용
upManifestURL	매니페스트 URL
upManifestNote	입력한 호스트와 정확히 일치하는 443 포트의 https여야 하며, 모든 리디렉션은 거부됩니다.
upPublicKey	Ed25519 공개 키 (base64url)
upKeyNote	32바이트 키입니다. 지문이 위 통계에 표시되며 검증에는 이 값만 사용됩니다.
upPackageHosts	허용 패키지 호스트 (쉼표로 구분)
upPackageNote	매니페스트 호스트는 항상 허용됩니다. 서명된 매니페스트가 가리킬 수 있는 추가 호스트만 나열하십시오 (예: CDN).
upInterval	확인 간격 (분)
upSnoozeHours	미루기 기간 (시간)
upGateNote	감지는 자동이지만 설치는 아닙니다. 지금 업데이트를 누르기 전에는 아무것도 내려받지 않으며, 내려받은 패키지는 macOS가 열기 전에 바이트 크기와 SHA-256을 검사합니다.
dcFeedTitle	최신 항목
dcEmpty	아직 항목이 없습니다. 새로고침을 누르십시오
dcRefresh	지금 새로고침
dcRefreshing	새로고침 중
dcRefreshFailed	새로고침에 실패했습니다
dcRefreshNote	카드에는 읽을 수 있는 인덱스가 담기고, 서명된 페이로드는 feed.json으로 동일한 암호화 세션에서 전달되어 로컬 감사 로그에 기록됩니다.
dcConfigTitle	애그리게이터 설정
dcSwitchNote	기본값은 꺼짐입니다. 켜져 있어도 폴더, 피드, MCP 소스가 없으면 꺼진 것으로 표시됩니다.
dcEnabled	Discover 애그리게이터 사용
dcBadgeOn	애그리게이터 켜짐
dcBadgeOff	애그리게이터 꺼짐
dcInterval	새로고침 간격 (분)
dcMaxItems	실행당 최대 항목 수
dcFoldersTitle	로컬 폴더 (텍스트 전용)
dcFolderAdd	폴더 추가
dcFolderNote	홈 폴더 아래의 일반 텍스트 파일만 읽습니다. 심볼릭 링크, 너무 큰 파일, 너무 깊이 중첩된 폴더는 건너뜁니다.
dcFolderEmpty	추가된 폴더 없음
dcFolderLimit	폴더 목록이 상한에 도달했습니다
dcFeedsTitle	RSS / JSON 피드 (사설 네트워크 전용)
dcFeedAdd	피드 추가
dcFeedOn	켜짐
dcFeedNote	공개 주소는 소켓이 생기기 전에 EdgeBoundary에서 거부되며 아래 소스 상태에 표시됩니다.
dcFeedEmpty	추가된 피드 없음
dcFeedLimit	피드 목록이 상한에 도달했습니다
dcMcpTitle	읽기 전용 MCP 소스
dcMcpAdd	MCP 소스 추가
dcMcpNote	읽기 전용 도구만 사용합니다. 상태를 바꾸는 도구는 애그리게이터가 절대 실행하지 않습니다.
dcMcpEmpty	추가된 MCP 소스 없음
dcMcpLimit	MCP 목록이 상한에 도달했습니다
dcSourcesTitle	소스 상태
dcSourcesIdle	아직 실행 안 함
dcSourcesNote	모든 실행은 로컬 감사 로그에 기록되며, 전달은 여전히 바인딩된 종단간 세션을 사용합니다.
dcStatItems	항목
dcStatSources	소스
dcStatLastRun	마지막 실행
dcStatDelivered	마지막 전달
dcKindFolder	폴더
dcKindRSS	RSS / Atom
dcKindJSON	JSON 피드
dcKindMCP	MCP
dcStateOk	정상
dcStateRefused	거부됨
geTitle	글로벌 인텔리전스 맵 (God's Eye View)
geDesc	사용자가 이 Mac에 직접 설치하고 실행하는 별도의 타사 프로그램입니다. 이 노드는 고정된 버전을 검증하고, 127.0.0.1에서 실행하고, 검증된 MCP 항목을 읽기 우선 도구로 등록할 뿐입니다.
geStart	시작
geStop	중지
geHealth	확인
geBadgeRunning	실행 중
geBadgeOn	켜짐
geBadgeOff	꺼짐
geStatNode	Node.js
geStatInstall	설치
geStatPort	루프백 포트
geStatHealth	상태
geRunning	실행 중
geStopped	중지됨
geAbsent	없음
geUnverified	미검증
geNoPath	바인딩 없음
geStatePath	설치 디렉터리
geStateMode	모드
geStateProcess	로컬 프로세스
geStateVerified	마지막 검증
geStateError	마지막 오류
geModeExisting	기존 설치에 바인딩
geModePinned	고정 버전 클론
geMode	설치 모드
geModeNote	고정 모드는 클릭 한 번으로 커밋 하나를 클론하며 네트워크 가져오기 스위치가 필요합니다.
geMcpTitle	MCP 도구
geMcpRegister	다시 등록
geMcpSync	도구 동기화
geMcpUnregister	등록 해제
geMcpRegistered	등록됨
geMcpOff	등록되지 않음
geToolsIdle	시작과 동기화 후에 도구가 여기에 표시됩니다
geToolRead	읽기 전용
geToolWrite	쓰기 · 승인 필요
geConfigTitle	프로그램 및 포트 (소유자 구성)
geSwitch	God's Eye View 사용
geSwitchNote	기본값은 꺼짐입니다. 먼저 스위치와 경로를 저장한 뒤 시작을 누르십시오. 이 노드는 부팅 시 절대 실행하지 않습니다.
gePath	설치 디렉터리
gePathPlaceholder	~/Tools/gods-eye-view
gePathNote	절대 경로 또는 ~ 경로입니다. 시스템, Keychain, 노드 데이터 디렉터리는 거부됩니다.
geVersion	고정 버전
geVersionNote	package.json이 정확히 이 버전을 보고하지 않으면 시작이 거부됩니다.
gePort	루프백 포트
gePortNote	127.0.0.1에만 바인딩되며, 사용 중인 포트는 거부됩니다.
geNodePath	Node.js 실행 파일
geNodePlaceholder	비워 두면 자동 감지
geNodeNote	Node.js 20 이상이 필요하며, 비워 두면 PATH의 node를 사용합니다.
gePull	1회 한정 고정 클론 허용
gePullNote	기본값은 꺼짐입니다. 설치를 클릭할 때만 외부로 연결하며, HEAD는 40-hex 커밋과 같아야 합니다.
geRepo	소스 저장소 (https)
geRepoNote	자격 증명, 쿼리, 프래그먼트 없음.
geRef	고정 태그 또는 브랜치
geRefNote	커밋과 함께 사용합니다. 태그가 이동해도 실행되는 내용은 바뀌지 않습니다.
geCommit	고정 커밋 (40 hex)
geCommitNote	클론의 HEAD가 정확히 일치해야 합니다.
geVerify	설치 검증
geInstall	설치 / 검증
geInstallNote	기존 모드는 검증만 합니다. 고정 모드는 스테이징 디렉터리로 클론하고 검증을 통과한 뒤에만 대상을 교체합니다.
geCredTitle	선택적 피드 (macOS Keychain)
geCredNote	값은 Keychain에만 저장됩니다. 설정에는 참조가 남고, 이는 실행 시 환경 변수가 되며 페이지, 감사, 스냅샷에는 절대 나타나지 않습니다.
geCredStore	Keychain에 저장
geCredMissing	저장 안 됨
geSourceOn	실행 시 로컬 프로그램에 전달
geCredEmpty	자격 증명이 비어 있습니다
geCredStored	Keychain에 저장됨
geCredFailed	자격 증명이 저장되지 않았습니다
geActionFailed	작업이 실패했습니다
geActionDone	수락됨
geSaveFirst	시작 전에 설정을 저장하십시오
dcStateFailed	실패
dcStateOff	꺼짐
dcLabel	레이블
dcUrl	URL
dcKindField	종류
dcServer	서버 ID
dcTool	도구
dcArgs	인수 JSON
hvRemove	제거
asTitle	프라이빗 어시스턴트
asDesc	통합 커넥터 권한과 로컬 스케줄. 모든 쓰기는 휴대폰 카드나 이 콘솔에서 소유자의 승인이 필요하며, 실행기가 서명된 영수증을 검증합니다.
asBadgeOn	켜짐
asBadgeOff	꺼짐
asBadgePending	대기
asStatPending	대기 중
asStatPendingNote	승인 전에는 아무것도 실행되지 않습니다
asStatDrafts	초안
asStatDraftsNote	본문은 이 Mac에 남습니다
asStatConnectors	커넥터 켜짐
asStatConnectorsNote	읽기 또는 제안만
asStatMail	메일
asMailReady	자격 증명 저장됨
asMailMissing	자격 증명 없음
asSwitchesTitle	로컬 스케줄
asSwitchNote	기본값은 꺼짐입니다. 저장한 뒤 활성화하십시오. 선택은 재시작 후에도 유지됩니다.
asMaster	어시스턴트 마스터 스위치
asBriefingSwitch	일일 프라이빗 브리핑
asPatrolSwitch	홈 기기 순찰
asMailSwitch	읽기 전용 메일 분류
asBriefPreset	빠른 시각
asBriefHour	브리핑 시
asBriefHourNote	로컬 시간, 0–23
asBriefMinute	브리핑 분
asBriefMinuteNote	0–59
asPatrolInterval	순찰 간격 (분)
asPatrolIntervalNote	5–1440분
asPatrolOffline	오프라인 임계값 (분)
asPatrolOfflineNote	이 시간이 지난 뒤에만 제안이 만들어집니다
asImapHost	IMAP 호스트
asImapHostNote	암시적 TLS 전용, 포트 993, 검색 없음
asImapPort	IMAP 포트
asSmtpHost	SMTP 호스트
asSmtpHostNote	암시적 TLS 전용, 포트 465, 프로빙 없음
asSmtpPort	SMTP 포트
asPortNote	993과 465만 사용할 수 있습니다
asMailUser	메일 계정
asMailUserNote	로그인에만 사용되며 기록되지 않습니다
asMailFrom	보낸 사람 주소
asMailFromNote	답장 초안의 보낸 사람
asLookback	조회 기간 (일)
asLookbackNote	1–14일
asMaxMessages	실행당 메시지 수
asMaxMessagesNote	1–30개 메시지
asBriefingNow	지금 브리핑
asPatrolNow	지금 순찰
asMailNow	지금 메일 분류
asSaveFirst	먼저 어시스턴트를 저장하고 활성화하십시오
asRunDone	완료
asRunFailed	실행이 실패했습니다
asConnectorsTitle	커넥터 권한
asConnectorsIdle	아직 조립되지 않음
asConnectorsNote	읽기는 수집하고, 제안은 초안을 만듭니다. 쓰기는 먼저 서명된 영수증이 필요합니다.
asPermRead	읽기
asPermPropose	제안
asPermWrite	쓰기
asPermAdmin	관리
asKindCalendar	캘린더
asKindCalDav	CalDAV
asKindSmartHome	스마트 홈
asKindMcp	MCP
asKindGodsEye	God's Eye View
asKindMail	메일
asKindOther	기타
asMailCredsTitle	메일 자격 증명 (Keychain 참조)
asCredImap	IMAP 비밀번호
asCredSmtp	SMTP 비밀번호
asCredPlaceholder	앱 전용 비밀번호
asCredStore	Keychain에 저장
asCredStored	저장됨
asCredMissing	없음
asCredEmpty	비밀번호를 입력하십시오
asCredFailed	자격 증명이 저장되지 않았습니다
asCredNote	값은 macOS Keychain에만 저장되며, 스냅샷과 감사 로그에는 참조가 남습니다. 먼저 어시스턴트를 저장하고 활성화하십시오.
asPendingTitle	대기 중인 승인
asPendingIdle	대기 중인 항목 없음
asTtl	남음
asCancelAll	대기 중인 항목 모두 취소
asPendingNote	카드에는 대상과 다이제스트가 담기며, 영수증은 휴대폰 카드나 이 노드 내부에서 발급됩니다.
asAuditTitle	로컬 감사 (SQLite)
asAuditIdle	아직 항목 없음
asDecisionDone	적용됨
asDecisionFailed	적용되지 않음
asRepairsTitle	중요 기기 및 복구 작업
asRepairOn	켜짐
asRepairsEmpty	등록된 중요 기기 없음
asRepairsFull	한도에 도달했습니다
asRepairAdd	규칙 추가
asRepairsNote	순찰은 읽기 전용입니다. 복구는 승인 후 한 번만 실행됩니다.
asInklingTitle	Inkling 2 Mini (로컬)
asInklingDesc	127.0.0.1에서만 이루어지는 온디바이스 멀티모달 및 구조화 JSON 추론. 가중치는 설치 프로그램에 포함되지 않으며 이미지는 이 Mac에 남습니다.
asInklingOff	꺼짐
asInklingUnknown	프로브 안 됨
asInklingReady	준비됨
asInklingModelMissing	모델을 가져오지 않음
asInklingRuntimeMissing	로컬 런타임 없음
asInklingRefused	엔드포인트 거부됨
asInklingProbe	로컬 런타임 프로브
asInklingEnable	로컬 Inkling 2 Mini 사용
asInklingMultimodal	멀티모달 티켓 읽기
asInklingJSON	구조화 JSON 추론
asInklingOllama	Ollama 엔드포인트
asInklingMlx	MLX 엔드포인트
asInklingEndpointNote	127.0.0.1, localhost, [::1]만 허용되며 그 외에는 요청 한 건도 보내지 않고 거부합니다
asInklingModel	모델 참조
asInklingModelNote	Ollama 내부의 모델 이름, 예: inkling-2-mini
asInklingTickets	티켓 경로 (쉼표로 구분)
asInklingTicketsNote	최대 4개, 각각 승인된 워크스페이스 디렉터리 안에 있어야 합니다
asInklingRuntime	런타임
asInklingStats	JSON / 미디어 / 성능 저하
asInklingLastUsed	마지막 사용
asInklingNever	없음
asInklingPull	로컬로 가져오기: 
asInklingNote	모델은 읽기와 제안만 합니다. 발송, 캘린더 쓰기, 홈 제어에는 여전히 사람이 승인한 영수증이 필요합니다.
opTitle	운영 및 로컬 메모리
opDesc	닥터, 에피소딕 회상, 음성 메모, 시스템 워치독. 모든 것은 127.0.0.1과 이미 구성된 계정에 머물며, 쓰기에는 여전히 사람이 승인한 영수증이 필요합니다.
opDoctorRun	전체 스택 닥터 실행
opDoctorNever	아직 실행 안 함
opDoctorIdle	위 버튼을 사용하십시오. 출력은 마스킹되며 메시지 본문은 읽지 않습니다.
opDoctorOk	정상
opDoctorWarning	경고
opDoctorFailed	실패
opDoctorSkipped	건너뜀
opHistoryTitle	로컬 에피소딕 메모리 (봉인된 FTS5)
opHistoryAsk	과거에 대해 물어보십시오. 예: 마지막 청구서는 무엇이었나요?
opHistoryRun	기록에 질문
opHistoryIndex	워크스페이스 인덱싱
opHistoryNote	제목, 본문, 출처는 AES-GCM으로 봉인되며, 전문 인덱스는 HMAC 토큰 다이제스트만 봅니다. 어떤 바이트도 이 Mac을 떠나지 않습니다.
opHistoryEmpty	아직 인덱싱된 항목이 없습니다. 워크스페이스를 인덱싱하거나 먼저 브리핑을 실행하십시오.
opHistoryNoAnswer	관련 내용을 찾지 못했습니다
opQueryEmpty	질문을 입력하십시오
opIndexDone	인덱싱 완료
opVoiceTitle	음성 메모 (온디바이스)
opVoiceIdle	아직 음성 메모가 없습니다. 휴대폰의 오디오는 먼저 대기 중인 승인이 됩니다.
opVoiceNote	Apple 온디바이스 음성 인식 또는 127.0.0.1 whisper.cpp를 사용합니다. 승인이 기록하기 전까지 전사 내용은 메모리에만 남습니다.
opWatchTitle	시스템 워치독 및 로그인 시 실행
opWatchInstall	로그인 시 실행
opWatchUninstall	로그인 시 실행 제거
opWatchCheck	지금 확인
opWatchRefresh	상태 새로고침
opWatchIdle	아직 기록된 점검 없음
opWatchNote	LaunchAgent는 고정된 루프백 argv를 사용합니다. 예기치 않은 종료는 지수 백오프로 재시작하며, 알림은 30분간 중복 제거되어 휴대폰으로 전송됩니다.
opWatchInstalled	설치됨
opWatchAbsent	설치 안 됨
rtTitle	통합 실행 런타임
rtDesc	휴대폰, 이 콘솔, 에이전트, PAP에서 들어온 모든 엔진 실행이 이곳에 모입니다. 검증된 기기, 제로 트러스트 결정, 승인과 취소 상태를 런타임이 실제로 보고한 그대로 보여 줍니다.
rtRefresh	런타임 상태 새로 고침
rtStatActive	활성 작업
rtStatActiveNote	아직 종료되지 않음
rtStatRunning	실행 중
rtStatRunningNote	사용 중인 엔진 슬롯
rtStatApproval	승인 대기
rtStatApprovalNote	휴대폰에서 기다리는 승인 카드
rtStatDenied	제로 트러스트 거부
rtStatDeniedNote	결정 지점의 거부 횟수
rtStatSessions	검증된 세션
rtStatSessionsNote	검증된 기기 세션
rtStatAudit	감사 이벤트
rtStatAuditNote	구조화된 보안 이벤트 수
rtTasksTitle	활성 작업
rtTasksEmpty	지금 활성 작업이 없습니다
rtRecentTitle	최근 종료
rtRecentEmpty	아직 종료된 작업이 없습니다
rtNote	런타임은 작업별 CPU와 메모리를 샘플링하지 않으므로 여기에 사용량 숫자가 표시되지 않습니다. 승인은 휴대폰에서 이루어지고, 취소 결과는 런타임이 실제로 반환한 단계를 보여 줍니다.
rtStateHelp	상태 한 줄 설명: 대기열 / 실행 중은 이 Mac에서 작업이 진행 중임을 뜻하고, 승인 대기는 확인할 때까지 휴대폰에서 멈춰 있음을 뜻합니다.
rtPhaseHelp	취소 한 줄 설명: 취소를 누르면 요청됨 → 중지 중 → 종료됨 순서로 표시되며, 기반 추론이 계속 실행 중일 수 있다는 경고가 나오면 프로세스 내 모델을 강제로 중단할 수 없으므로 런타임 단계가 사실입니다.
rtApprovalHelp	승인 대기 수 한 줄 설명: 지금 휴대폰에서 확인을 기다리는 작업 수이며, 확인하거나 거부하기 전에는 스스로 진행되지 않습니다.
rtCancel	취소
rtUnavailable	런타임 상태를 읽지 못했습니다
rtBadgeOff	미탑재
rtBadgeIdle	유휴
rtBadgeBusy	실행 중
rtMayKeepRunning	기반 추론이 계속 실행 중일 수 있습니다
rtStateCreated	생성됨
rtStateQueued	대기열
rtStateAwaitingIdentity	신원 확인 대기
rtStateAwaitingAuthorization	권한 부여 대기
rtStateAwaitingApproval	승인 대기
rtStateReady	준비됨
rtStateRunning	실행 중
rtStateCompleted	완료됨
rtStateFailed	실패
rtStateCancelling	취소 중
rtStateCancelled	취소됨
rtStateExpired	만료됨
rtOriginPhone	휴대폰 명령
rtOriginConsole	로컬 콘솔
rtOriginSolo	솔로 계획
rtOriginPap	PAP 작업
rtOriginAgent	에이전트 파이프라인
rtPhaseRequested	취소 요청됨
rtPhaseStopping	실행 중지 중
rtPhaseTerminated	실행 종료됨
rtPhaseFailed	취소 실패
cmpTitle	컴퓨트 실행기 · 격리 작업 공간
cmpDesc	작업마다 격리된 작업 공간 하나: 능력 토큰이 유일한 열쇠이며 작업과 함께 공간이 소각됩니다. shell과 Process는 없고 읽기는 작업 공간을 벗어나지 않습니다.
cmpLangNote	이 카드는 여섯 개 카탈로그(en, zh, zh에서 파생된 zh-Hant, pt-BR, ko, ar)를 제공하며 나머지 15개 언어는 영어로 대체됩니다.
cmpBadgeOn	켜짐
cmpBadgeOff	꺼짐
cmpStatActive	활성 작업 공간
cmpStatActiveNote	실행 중
cmpStatQueued	대기열
cmpStatQueuedNote	슬롯 대기 중
cmpStatWorkers	작업자
cmpStatWorkersNote	준비됨
cmpStatZero	제로 보존
cmpStatZeroNote	종료 시 덮어쓰기
cmpProbe	실행기 검증
cmpRefresh	상태 새로고침
cmpPurge	잔여물 정리
cmpProbeNote	자체 점검은 실제 생성, 요약, 삭제 왕복을 수행하고 보관 키로 영수증에 서명합니다.
cmpPolicyTitle	실행 정책
cmpPolicyNote	기본은 꺼짐이며 정책은 즉시 config/settings.json에 기록됩니다. 상한은 등급을 따릅니다: 동시 2 또는 4, 작업 공간당 512 MiB 또는 2 GiB, 실행 15 또는 60분.
cmpSwitch	컴퓨트 실행기 켜기
cmpProfile	자원 등급
cmpProfilePersonal	개인 노드
cmpProfileDedicated	전용 작업자
cmpRetention	기본 보존 모드
cmpRetainZero	제로 보존 (덮어쓰기)
cmpRetainSession	종료 시 삭제
cmpRetainRetained	결과 보존
cmpWorkersTitle	작업자 상태
cmpWorkersNote	로컬 모델은 127.0.0.1 Ollama를 사용하고 자동화는 MCP 읽기 전용 도구만 허용하며 쓰기 도구는 제안 없이 거부됩니다.
cmpWorkerFile	파일 작업
cmpWorkerModel	로컬 모델
cmpWorkerAutomation	자동화 (MCP 읽기 전용)
cmpStateReady	준비됨
cmpStateOff	꺼짐
cmpStateLightweight	경량 모드
cmpStateUnavailable	사용 불가
cmpJobsTitle	작업과 토큰
cmpJobsIdle	아직 기록된 작업이 없습니다
cmpJobsNote	토큰은 요약만 저장되며 만료나 철회로 즉시 무효가 되고 완료, 실패, 취소 모두 접근을 즉시 회수합니다.
cmpStatusQueued	대기 중
cmpStatusRunning	실행 중
cmpStatusCompleted	완료
cmpStatusFailed	실패
cmpStatusCancelled	취소됨
cmpJobTerminate	종료 및 삭제
cmpJobToken	남은 토큰
cmpJobFiles	파일
cmpErasureTitle	삭제 영수증
cmpErasureNote	각 영수증은 매니페스트 요약을 담고 HMAC-SHA256으로 서명되며 최근 64개가 ledger/compute.json에 보관됩니다.
cmpErasureIdle	아직 영수증이 없습니다
cmpErasureRemoved	삭제됨
cmpErasureKept	보존됨
cmpProbeOk	자체 점검 통과
cmpProbeFailed	자체 점검 실패
cmpProbeNever	자체 점검 전
cmpFailed	컴퓨트 작업 실패
cmpTerminated	종료 및 정리됨
cmpPolicySaved	정책 저장됨
alTitle	에이전트 리스 관리 · 발급 및 폐기
alDesc	OpenClaw, Linger 같은 외부 Agent Host 에 짧은 수명과 엔진 범위를 가진 리스를 발급합니다. 노드는 SHA-256 요약만 저장하고 평문 토큰은 발급 시 한 번만 보여 줍니다.
alBadgeOn	발급됨
alBadgeOff	꺼짐
alStatActive	유효 리스
alStatActiveNote	만료·폐기 아님
alStatTotal	전체
alStatTotalNote	죽은 기록 포함
alStatRevoked	폐기됨
alStatRevokedNote	즉시 무효
alIssueTitle	새 리스 발급
alLabelField	용도 라벨
alTTLField	유효 기간
alTTL1h	1시간
alTTL24h	24시간
alEnginesField	허용 엔진(allowed_engines)
alIssue	리스 발급
alRevokeAll	전체 폐기
alIssueNote	리스는 이 로컬 콘솔이나 승인된 휴대폰 명령에서만 발급됩니다. 엔진 엔드포인트에서 만료·폐기·범위 밖 리스는 403 으로 거부됩니다.
alTokenTitle	일회용 토큰(한 번만 표시)
alTokenOnce	지금 복사하세요. 서버에는 요약만 남으며 이 토큰은 다시 볼 수 없습니다.
alListTitle	기존 리스
alListNote	폐기는 즉시 적용됩니다. 메모리와 ledger/agent-leases.json 에서 기록이 사라지고 다음 호출부터 거부됩니다.
alEmpty	아직 리스가 없습니다
alStateActive	유효
alStateExpired	만료됨
alStateRevoked	폐기됨
alRevoke	폐기
alExpiresIn	남은 시간
alUsed	사용
alLabelRequired	리스에 라벨을 붙여 주세요
alEngineRequired	허용 엔진을 하나 이상 선택하세요
alFailed	리스 작업이 실패했습니다
wsTitle	에이전트 워크스페이스 · 등록, 권한 부여, 승인 및 작업
wsDesc	등록과 권한 부여에서 실행과 영수증까지 한곳에서: 모든 동작은 실제 파이프라인과 원장을 거치며, 페이지는 영수증이나 토큰을 저장하지 않습니다.
wsRefresh	워크스페이스 새로 고침
wsIdentityNote	실행 신원: 템플릿 실행은 위의 에이전트, 기기 지문, 리스 토큰을 사용합니다. 토큰은 발급 시 한 번만 표시됩니다.
wsExecAgentField	실행 에이전트
wsFingerprintField	기기 지문
wsLeaseTokenField	리스 토큰
wsAgentTitle	등록과 수명 주기
wsAgentIdField	에이전트 ID
wsAgentNameField	표시 이름
wsRegister	에이전트 등록
wsRegisterNote	등록은 원장 기록일 뿐입니다. 실행 가능성은 권한 부여에서 오며, 파이프라인은 여전히 모든 관문을 확인합니다.
wsAgentsTitle	에이전트
wsAgentsEmpty	아직 등록된 에이전트가 없습니다
wsApprovalsTitle	승인 수신함
wsApprovalsEmpty	결정을 기다리는 항목이 없습니다
wsApprovalsNote	승인은 서버 측 영수증만 등록합니다. 요청자는 동일한 requestId를 다시 제출해야 파이프라인이 영수증을 상환하고 계속합니다.
wsGrantIssueTitle	기능 권한 부여 발급
wsGrantAgentField	대상 에이전트
wsGrantFingerprintField	바인딩된 기기 지문
wsGrantLeaseField	바인딩된 리스 ID
wsGrantRunsField	시간당 실행 수
wsEnginesField	허용된 엔진
wsToolsField	허용된 도구 (사용 가능한 템플릿 기준)
wsGrantIssue	권한 부여 발급
wsGrantNote	위험한 도구는 소유자 승인을 강제합니다. 권한 버전은 발급 또는 취소 때마다 올라가므로 오래된 영수증은 즉시 무효가 됩니다.
wsGrantsTitle	권한 부여
wsGrantsEmpty	아직 발급된 권한이 없습니다
wsGrantsNote	취소는 즉시 적용됩니다. 다음 기능 평가가 거부합니다.
wsTasksTitle	작업 센터
wsTasksEmpty	아직 작업 기록이 없습니다
wsTasksNote	읽기 전용 투영입니다. 이전 프로세스가 남긴 비종료 작업은 운영자의 명시적 결정이 필요하다고 표시됩니다.
wsTemplatesTitle	작업 템플릿
wsTemplatesEmpty	사용 가능한 템플릿이 없습니다
wsTemplatesNote	템플릿은 양식만 채웁니다. 실행은 여전히 리스, 기능, 승인, 영수증을 거칩니다.
wsLoaded	워크스페이스가 새로 고쳐졌습니다
wsFailed	워크스페이스 동작이 실패했습니다
wsBadgePending	대기 중
wsBadgeReady	워크스페이스 준비됨
wsStatAgents	에이전트
wsStatAgentsNote	원장에 등록된 기록
wsStatGrants	유효한 권한
wsStatGrantsNote	취소되지 않은 권한
wsStatPending	대기
wsStatPendingNote	소유자의 결정을 기다림
wsStatTasks	열린 작업
wsStatTasksNote	주의 필요 표시 포함
wsStatusActive	활성
wsStatusSuspended	일시 중지됨
wsStatusRevoked	취소됨
wsSuspend	일시 중지
wsActivate	다시 활성화
wsRevoke	취소
wsGrantsCount	권한
wsRegisterRequired	에이전트 ID와 이름이 필요합니다
wsGrantIdentityRequired	에이전트, 지문, 리스 ID가 필요합니다
wsGrantScopeRequired	엔진이나 도구를 하나 이상 선택하세요
wsRun	실행
wsArgRequired	이 인수는 필수입니다
wsExecIdentityRequired	먼저 실행 에이전트와 지문을 입력하세요
wsNoLeaseToken	먼저 리스를 발급하고 토큰을 실행 신원에 붙여 넣으세요
wsApprovalNeeded	소유자 승인 대기열에 들어갔습니다
wsExecDone	실행이 완료되었습니다
wsDeduplicated	멱등 재생: 원래 영수증이 반환되었고 다시 실행되지 않았습니다
wsStateQueued	대기열에 있음
wsStateWaiting	승인 대기 중
wsStateRunning	실행 중
wsStateSucceeded	성공
wsStateFailed	실패
wsStateCancelled	취소됨
wsStateTimedOut	시간 초과
wsNeedsAttention	주의 필요
wsRiskSensitive	위험
wsRiskReadOnly	읽기 전용
wsApprove	승인
wsTaskLink	연결된 작업
wsDeny	거부
wsExpiresTag	만료
hbTitle	기기 하드웨어 자가 점검과 실측 벤치마크
hbDesc	한 번의 클릭으로 127.0.0.1:11434 의 Ollama 와 설정된 로컬 모델을 확인하고, 실제 칩과 통합 메모리, 측정된 지연을 measured_on_device 로 표시된 보고서에 기록합니다.
hbSelfcheck	모델 자가 점검
hbBenchmark	벤치마크 실행
hbBadgeRunning	실행 중
hbBadgeMeasured	측정됨
hbBadgeIdle	미점검
hbBadgeOff	꺼짐
hbStatReachable	연결 가능
hbStatReachableNote	루프백만 확인
hbStatModel	모델
hbStatModelNote	설치되면 준비 완료
hbStatLatency	최단 지연
hbStatLatencyNote	측정된 밀리초
hbStatMemory	상주 메모리
hbStatMemoryNote	데몬 보고 값
hbReachable	연결됨
hbUnreachable	연결 안 됨
hbInstalled	설치됨
hbMissing	미설치
hbNoTokens	토큰 수 없음
hbNoReport	아직 보고서가 없습니다. 먼저 자가 점검을 실행하세요
hbGeneratedAt	생성 시각
hbRunningBench	벤치마크 실행 중입니다. 1분 정도 걸릴 수 있습니다
hbRunningCheck	로컬 모델을 점검하는 중
hbMarkdownTitle	Markdown 보고서
hbExportNote	보고서에는 measured_on_device: true 가 붙습니다. 추정 등급은 따로 표기되며 실측 열과 섞이지 않습니다.
hbFailed	점검 또는 벤치마크가 실패했습니다
dlTitle	공개 데이터 삭제(선택형 Delistd 확장)
dlDesc	직접 설치한 MIT 오픈소스 도구 delistd로 공개 데이터 브로커를 스캔하고 GDPR/CCPA 삭제 요청을 제출합니다. Mac Node는 이름과 전화번호를 저장하지 않으며, 모든 외부 전송은 휴대폰 승인이 필요합니다.
dlBadgeOn	켜짐
dlBadgeOff	꺼짐
dlBadgeMissing	설치 안 됨
dlStatInstalled	로컬 설치
dlStatInstalledNote	고정 절대 경로만 확인
dlStatPending	대기 중인 전송
dlStatPendingNote	건당 휴대폰 승인
dlStatApproval	승인
dlStatApprovalNote	항상 잠김
dlStatAuto	자동 일괄 전송
dlStatAutoNote	존재하지 않음
dlPolicyTitle	커넥터 정책
dlSwitch	Delistd 커넥터 사용
dlSwitchNote	기본값은 꺼짐이며, 이 Mac에 delistd가 설치되어 있고 직접 켤 때만 MCP 등록 한 건이 기록됩니다. 상주 프로세스는 시작되지 않습니다.
dlApprovalLocked	외부 전송은 항상 휴대폰 승인이 필요합니다(끌 수 없음)
dlPathLabel	바이너리 경로(선택)
dlPathNote	비워 두면 go/bin, .local/bin 및 Homebrew 경로를 확인합니다
dlDetect	다시 감지
dlToolsTitle	도구 등급
dlTierRead	읽기
dlTierWrite	외부 전송
dlTierNote	scan_brokers와 check_removal_status는 읽기로 실행되고, send_gdpr_ccpa_request와 submit_optout_form은 항상 승인 대기 제안이 되며, 알 수 없는 도구는 쓰기로 거부됩니다.
dlSaved	저장됨
dlFailed	Delistd 작업 실패
dlNotInstalled	delistd를 찾지 못했습니다. 먼저 설치하세요
dlLangNote	이 카드는 여섯 개 카탈로그(en, zh, zh-Hant는 zh에서 파생, pt-BR, ko, ar)를 다루며 나머지 15개 언어는 영어로 대체됩니다.
cvTitle	프라이빗 비전 및 보안 (Frigate / cctvQL 선택 확장)
cvDesc	직접 설치한 MIT 오픈 소스 cctvQL 서비스를 통해 승인된 카메라의 상태와 이벤트 텍스트를 연결합니다. 화면, 클립, PTZ 조작은 매번 휴대폰 승인이 필요하고, 생체 인식은 v1에서 영구 비활성화되며, 원본 영상은 근거리 네트워크를 떠나지 않습니다.
cvBadgeOn	켜짐
cvBadgeOff	꺼짐
cvBadgeMissing	cctvQL을 찾지 못함
cvStatCameras	승인된 카메라
cvStatCamerasNote	허용 목록의 이름
cvStatPending	대기 중 작업
cvStatPendingNote	매번 휴대폰 승인
cvStatApproval	승인
cvStatApprovalNote	항상 잠금
cvStatBio	생체 인식
cvStatBioNote	v1에서 영구 비활성화
cvPolicyTitle	커넥터 정책
cvSwitch	Frigate / cctvQL 커넥터 켜기
cvSwitchNote	기본은 꺼짐입니다. 탐지는 stat만 사용하며 프로세스나 네트워크 호출이 없고, 켜면 MCP 등록이 정확히 하나 기록됩니다.
cvApprovalLocked	화면, 클립, PTZ는 항상 휴대폰 승인이 필요합니다 (잠금)
cvEndpointLabel	루프백 MCP 엔드포인트
cvEndpointNote	127.0.0.1 루프백만 허용됩니다. 비워 두면 로컬 stdio 바이너리를 사용합니다.
cvFrigateLabel	Frigate LAN 주소
cvFrigateNote	사설 대역만 허용됩니다 (예: 192.168.x.x). 이 노드는 직접 연결하지 않고 cctvql에 인수로만 전달합니다.
cvCamerasLabel	승인된 카메라 허용 목록
cvCamerasNote	한 줄에 이름 하나(영문, 숫자, 점, 밑줄, 하이픈), 최대 32개; 비우면 카메라 단위 호출이 모두 거부됩니다.
cvPtzLabel	PTZ 제어 허용 (allow_ptz)
cvPtzNote	기본은 꺼짐이며 point_camera는 여전히 매번 승인됩니다.
cvDetect	다시 감지
cvSave	정책 저장
cvRevokeAll	모든 카메라 권한 취소
cvToolsTitle	도구 등급
cvTierRead	읽기
cvTierAsk	승인
cvTierNote	다섯 개의 읽기 도구는 카메라 허용 목록 안에서 실행되고 ToolOutputSanitizer로 감싸집니다. latest_snapshot, read_clip, point_camera는 항상 대기 승인이 되며, 선언되지 않은 도구는 쓰기로 거부됩니다.
cvSaved	저장됨
cvFailed	비전 커넥터 작업이 실패했습니다
cvNotReady	cctvQL을 찾지 못했습니다. 먼저 설치 안내를 따라 설치하세요.
cvRevoked	카메라 권한이 제거되고 대기 중 카드가 무효화되었습니다
cvLangNote	이 카드는 여섯 개 카탈로그(en, zh, zh-Hant는 zh에서 파생, pt-BR, ko, ar)를 다루며 나머지 15개 언어는 영어로 대체됩니다.
imTitle	외부 IM 공식 브리지 (Telegram / WhatsApp / WeCom)
imDesc	Telegram Bot API, WhatsApp Cloud API, WeCom을 공식 엔드포인트로 연결합니다. 셋 모두 기본적으로 꺼져 있으며, 수신 본문은 제어 문자를 제거하고 신뢰할 수 없음으로 표시한 뒤 휴대폰으로 전달되고, 모든 발신은 승인 카드를 기다립니다.
imBadgeOn	켜짐
imBadgeOff	꺼짐
imStatPlatforms	켜진 플랫폼
imStatPlatformsNote	3개 중
imStatPending	대기 중인 발신
imStatPendingNote	발신마다 휴대폰 승인 한 번
imStatApproval	승인
imStatApprovalNote	항상 잠김
imPolicyTitle	브리지 정책
imSecretLabel	공식 자격 증명
imSecretPlaceholder	토큰이나 비밀을 여기에 붙여넣으세요
imSaveCredential	Keychain에 저장
imAccountLabel	계정 ID
imAccountNote	WhatsApp의 phone-number id 또는 WeCom의 CorpID이며 Telegram에는 필요 없습니다
imAgentLabel	에이전트 ID (WeCom)
imAgentNote	숫자만
imConversationLabel	기본 대화
imConversationNote	선택 사항이며 발송 카드는 항상 실제 대화를 표시합니다
imSaveFields	필드 저장
imEnable	켜기
imDisable	끄기
imTest	연결 테스트
imRefresh	새로 고침
imSwitchNote	기본적으로 꺼짐: 플랫폼을 켜기 전에는 폴링도, 웹훅 분석도, 외부 전송도 없습니다. 켜면 해당 플랫폼의 공식 도메인이 네트워크 허용 목록에 추가되며, 모든 발신은 여전히 일회성 승인 카드입니다.
imApprovalLocked	모든 발신에는 휴대폰의 일회성 승인이 필요합니다 (잠김)
imSaved	저장됨
imFailed	IM 브리지 작업이 실패했습니다
imLangNote	이 카드는 여섯 개 카탈로그(en, zh, zh-Hant는 zh에서 파생, pt-BR, ko, ar)를 다루며 나머지 15개 언어는 영어로 대체됩니다.
gvTitle	기기 및 기능 · 리소스 정책
gvDesc	다섯 가지 브리지가 하나의 기능 디렉터리로 등록됩니다. 카메라, 마이크, 위치 및 홈 쓰기는 기본적으로 매번 승인을 요구하며, 파일·명령·네트워크 허용 목록은 서로 독립적으로 유지됩니다.
gvDevicesTitle	등록된 기기
gvPendingTitle	대기 중인 승인
gvPolicyTitle	리소스 허용 목록
gvFileTitle	파일 범위(줄마다 절대 경로 하나)
gvCommandTitle	명령 접두사(줄마다 하나)
gvNetworkTitle	네트워크 도메인(줄마다 하나, 와일드카드 허용)
gvSave	허용 목록 저장
gvApprove	승인
gvReject	거부
gvRevoke	철회
gvNoDevices	아직 등록된 브리지가 없습니다
gvNoPending	대기 중인 승인이 없습니다
gvAllow	허용
gvAsk	매번 묻기
gvDeny	금지
gvSensitive	민감
gvSummaryNote	기능 요약 프레임은 식별자와 정책만 담으며 라벨, 호스트 이름 또는 파일 경로는 포함하지 않습니다.
gvRowsHint	줄마다 하나
gvRegistryNote	변경은 즉시 적용되며, 철회하면 해당 기능의 대기 중인 카드가 모두 취소됩니다.
gvPolicyNote	셸 조합, 권한 상승 및 시스템 디렉터리 삭제는 승인 카드 없이 즉시 거부됩니다.
gvSaved	저장됨
gvFailed	작업 실패
suTitle	서명된 자동 업데이트
suDesc	appcast와 업데이트 패키지는 모두 번들에 내장된 Ed25519 공개 키로 Sparkle이 검증하며, 업데이트는 https 배포 원본에서만 가져옵니다. 아래는 노드의 실제 상태입니다.
suCheck	업데이트 확인
suForce	강제 설치
suPolicyManual	수동 (기본)
suPolicySecurity	보안 패치만
suPolicyAuto	완전 자동
suPolicyNote	세 가지 정책은 settings.json에 저장됩니다. 어느 정책이든 서명 검증 실패 시 설치가 거부되고, 작업이 정리되지 않으면 재시작이 연기됩니다.
suAuditIdle	아직 업데이트 감사 이벤트가 없습니다
suBoundary	정직한 경계: 이 카드는 프레임워크 연결과 서명 단위 테스트 통과를 증명합니다. 실제 서명·공증된 온라인 릴리스는 아직 검증되지 않았습니다.
suUnavailable	사용 불가
suRefused	거부됨
suBadgeOn	장착됨
suBadgeOff	미구성
suVersion	현재 버전
suBuild	빌드
suPolicy	정책
suTasks	활성 작업
suRunning	실행 중
suAwaiting	승인 대기
suLastCheck	마지막 확인
suDeferred	작업이 비워질 때까지 설치가 연기됨
suIdle	연기된 설치 없음
suPending	대기 버전
suFeed	피드
suChecking	확인 중…
suCheckStarted	업데이트 확인을 시작했습니다
suCheckFailed	업데이트 확인 실패
suPolicySaved	업데이트 정책이 저장됨
suPolicyFailed	업데이트 정책 저장 실패
suForceArmed	강제 설치가 기록되었고 재시작이 허용됨
suForceFailed	강제 설치 실패
obTitle	개봉 즉시 사용 상태
obDesc	첫 실행에는 터미널 명령이 필요하지 않습니다. 노드 신원, 바인딩된 포트, 준비된 기능은 아래와 같습니다. 선택 모델 팩은 사용자가 확인한 뒤에만 다운로드됩니다.
obReady	준비된 기능 (다운로드 불필요)
obOptional	선택 모델 팩
obPairing	이 Mac의 페어링 QR
obRegenerate	새로 고침
obBoundary	콘솔은 127.0.0.1에만 바인딩되며, 고위험 작업은 여전히 소유자의 확인이 필요합니다 (Sentinel fail-closed).
obBadgeReady	준비됨
obBadgeIncomplete	초기 안내 미완료
obUnavailable	사용할 수 없음
obNoteDone	첫 실행 안내가 완료되었습니다
obNoteSkipped	첫 실행 안내를 건너뛰었습니다. 메뉴 막대에서 다시 열 수 있습니다
obNotePending	첫 실행 안내가 아직 완료되지 않았습니다. 메뉴 막대나 기본 창에서 계속하세요
obIdentitySource	신원 출처
obIdentityKeychain	macOS 키체인(Keychain)
obIdentityFile	로컬 파일 (Keychain 사용 불가)
obPort	콘솔 포트
obLocalOnly	로컬 전용 모드
obChip	칩
obMemory	메모리
obDisk	여유 디스크
obTier	권장 등급
obNoQR	QR 코드가 아직 준비되지 않았습니다
chChannelNeeded	먼저 채널을 입력하세요
chIngestTitle	외부 동영상 가져오기
chIngestHelp	지원 형식 .mp4/.mov/.m4v/.mkv/.webm/.avi: 표준 컨테이너에 H.264/HEVC + AAC이면 무손실 고속 리먹싱; 그 외 코덱은 VideoToolbox 하드웨어 트랜스코드, 모바일 골든 인코딩과 Ed25519 서명을 거칩니다.
chIngestPick	동영상 파일 선택
chIngestDrop	또는 여기로 동영상을 끌어다 놓으세요 (파일 선택 또는 끌어다 놓기)
chIngestCoverLabel	커버 프레임 초 (비움 = 자동)
chIngestUnsupported	mp4, mov, m4v, mkv, webm, avi 동영상 파일만 지원합니다
chIngestUploading	업로드 중
chIngestUploaded	가져오기 및 게시 완료
chIngestFailed	외부 동영상 가져오기 실패
chWatchTitle	외부 동영상 감시 폴더 (제로 카피)
chWatchHelp	로컬 디렉터리 경로를 입력해 보안 범위 북마크를 부여하세요. 새 동영상은 제자리에서 식별되고 Ed25519로 서명되어 시스템 디스크 복사 없이 채널에 추가됩니다. 15초마다 자동 스캔합니다.
chWatchPathLabel	감시 폴더 경로
chWatchSet	감시 폴더 연결
chWatchScan	지금 스캔
chWatchClear	감시 폴더 연결 해제
chWatchLinked	감시 폴더 연결됨
chWatchScanned	감시 폴더 스캔 완료
chWatchCleared	감시 폴더 연결 해제됨
chWatchNeedPath	먼저 로컬 폴더의 절대 경로를 입력하세요
chWatchBadge	감시 중
chDirectTitle	P2P 직접 연결 및 릴레이 마스킹
chDirectHelp	기본값은 릴레이 우선입니다. 네트워크 간 지원은 POPOPX 암호화 릴레이를 통해서만 암호문을 전달하며 공용 DHT나 미인증 노드에 실제 공용 IP를 노출하지 않습니다. 같은 Wi-Fi LAN의 Cabin은 근거리 직접 연결을 사용합니다. 공용 직접 미러는 공용 직접 가속 허용을 켠 뒤에만 수락됩니다.
chDirectLabel	공용 직접 가속 허용
chDirectOn	켜짐
chDirectOff	꺼짐
chDirectSave	직접 연결 스위치 저장
chDirectSaved	직접 연결 정책이 업데이트되었습니다
chDirectStateDefault	릴레이 우선 (공용 IP 마스킹됨)
chDirectStateOn	공용 직접 가속 허용됨
tipTitle	팁 결제
tipDesc	켜면 방문자가 바로 팁을 보낼 수 있으며, 받은 금액은 설정한 수취 지갑으로 추가 설정 없이 자동으로 들어옵니다.
tipPrivacyNote	결제 기록과 설정은 이 Mac의 안전한 위치에만 보관되며, 화면에는 지갑 주소 전체나 개인 정보가 표시되지 않습니다.
tipStep1Title	1단계 · 결제 켜기
tipStep1Help	아래 버튼을 누르면 안전한 결제 환경이 자동으로 준비되며 수동 설정은 필요 없습니다.
tipQuickStart	팁 결제 켜기
tipStagePreparing	안전한 결제 환경을 준비하는 중…
tipStageActivating	결제 채널을 활성화하는 중…
tipStageReady	준비 완료
tipStageFailed	켜지 못했습니다. 다시 시도해 주세요
tipAdminPromptTitle	확인이 한 번 필요합니다
tipAdminPrompt	안전한 결제 환경을 승인하려면 시스템 창에서 Mac 로그인 암호를 입력하세요
tipAdminWaiting	시스템이 자동으로 이어서 진행하므로 다른 작업은 필요 없습니다.
tipReadyTitle	결제가 켜졌습니다
tipReadyHelp	결제 환경이 준비되었습니다. 이제 수취 지갑을 설정하면 팁을 받기 시작합니다.
tipStep2Title	2단계 · 내 수취 지갑 설정
tipStep2Help	받을 코인을 선택하고 지갑 주소를 입력한 뒤 저장을 누르세요.
tipStep2Locked	먼저 1단계에서 결제를 켜 주세요.
tipStep2Available	지갑을 설정하면 팁이 지갑으로 자동으로 들어옵니다.
tipCoinsLabel	받을 코인
tipAddrPlaceholder	수취 지갑 주소를 입력하세요
tipAutoCollectNote	내 지갑으로 자동 이체가 기본으로 켜져 있어 받은 팁이 지갑으로 자동 이동합니다.
tipSaveAndStart	저장하고 결제 시작
tipDefaultLimitNote	아래는 자동 이체 기본 금액이며 보통 변경할 필요가 없습니다.
tipAdvanced	고급 설정
tipLimitLabel	자동 이체 금액
tipLimitPlaceholder	자동 이체 금액
tipAdvancedService	결제 서비스 관리
tipPause	결제 일시 중지
tipResume	결제 다시 시작
tipRestart	결제 다시 켜기
tipSelfCheck	결제 상태 확인
tipRefresh	새로고침
tipDashboardTitle	내 결제 현황판
tipStatStatus	결제 상태
tipStatPaid	완료된 결제 수
tipStatVolume	누적 수령 금액
tipStatPendingNote	대기 / 부분 입금
tipStatDeliveredNote	영수증 발송됨
tipRunning	결제 중
tipStopped	일시 중지됨
tipUninitialized	꺼짐
tipUnavailableShort	사용할 수 없음
tipUnavailable	팁 결제가 아직 준비되지 않았습니다. 잠시 후 다시 시도해 주세요.
tipConfigured	설정됨
tipNotConfigured	설정 필요
tipRecentTitle	최근 결제 기록
tipCollect	지금 내 지갑으로 출금
tipPoll	최신 입금 확인
tipColTime	시간
tipColCoin	코인
tipColAmount	금액
tipColStatus	결제 상태
tipColDelivery	영수증 상태
tipRecentEmpty	아직 결제 기록이 없습니다.
tipOrderUnpaid	결제 대기
tipOrderPartial	부분 입금
tipOrderPaid	입금 완료
tipOrderExpired	만료됨
tipDeliveryNone	발송 불필요
tipDeliveryPending	발송 준비 중
tipDeliveryDelivered	발송됨
tipDeliveryFailed	발송 안 됨
tipCollectRowOk	출금 접수됨
tipCollectRowFailed	출금할 수 없음
tipCollectDone	출금 신청이 접수되었습니다
tipCollectPartial	일부 코인의 출금을 완료하지 못했습니다. 잠시 후 다시 시도해 주세요.
tipPollDone	최신 입금을 확인했습니다
tipCheckDone	결제 상태를 확인했습니다
tipSaveStartDone	저장되었으며 결제를 시작할 수 있습니다
tipCoinsRequired	코인을 하나 이상 선택하세요.
tipAddressRequired	수취 지갑 주소를 입력하세요.
tipWalletInvalid	지갑 주소 형식이 올바르지 않습니다. 확인 후 다시 시도해 주세요.
tipLimitInvalid	자동 이체 금액이 올바르지 않습니다. 확인 후 다시 시도해 주세요.
tipError	작업을 완료하지 못했습니다
tipErrorNetwork	네트워크가 복구 중이며 시스템이 자동으로 다시 시도합니다
tipErrorInput	입력한 내용을 확인한 뒤 다시 시도해 주세요
tipErrorUnexpected	지금은 완료하지 못했습니다. 잠시 후 다시 시도해 주세요.
tipSetupFailed	안전한 결제 환경이 아직 준비되지 않았습니다. 잠시 후 다시 시도해 주세요.
tipLifecycleDone	결제 상태가 업데이트되었습니다
tipReadinessReady	결제 채널 준비 완료
tipReadinessSyncing	결제 채널에 연결하는 중
tipReadinessOffline	결제 채널을 사용할 수 없음
tipChecksEmpty	확인할 결제 코인이 아직 없습니다.
tipCheckedAt	최근 확인
"""#

    /// العربية — translated in full 2026-11-27; the page flips to `dir="rtl"` for this catalog.
    private static let arabic = #"""
brandSub	مركز الحوسبة المحلية والتنفيذ الفيزيائي · على loopback فقط
brandClaim	Connect Everything. نصل كل شيء، ليتعاون الذكاء بحرية.
brandSlogan	اتصال حر · تواصل خاص · تعاون ذكي
brandPosition	منصة الاتصال الذكية التي تضع الخصوصية أولا
brandRole	عقدة الحوسبة الطرفية والتنفيذ الخصوصي على الجهاز في POPOPX، منصة الاتصال الذكية التي تضع الخصوصية أولا
brandMission	لا تكتفي POPOPX بأدوات اتصال، بل تبني منظومة مفتوحة يتصل فيها الناس والذكاء الاصطناعي والوكلاء والأجهزة والخدمات بأمان ويتعاونون بحرية.
loadingShort	يتم التحميل
connecting	يتم الاتصال
live	متصل
retryState	إعادة الاتصال
offline	غير متصل
offlineBanner	انقطع الاتصال الحي بالعقدة. تعرض هذه الصفحة آخر لقطة قرئت بنجاح.
secAlert	فشل كتابة سجل التدقيق الأمني
secAlertHint	فشلت كتابة تدقيق أمان الطرفية — تحقق من القرص والأذونات (logs/console-security.jsonl)
retry	إعادة الاتصال الآن
langGroup	لغة لوحة التحكم
langFallback	لا توجد بعد قائمة لغوية مدققة، لذا تبقى الصفحة بالإنجليزية (تظل الموجزات والنصوص البرمجية باللغة المختارة)
langSaveHint	تبدلت الصفحة؛ وتحتفظ العقدة بلغتها إلى أن تضغط حفظ
langSaveFailed	تعذر تخزين إعداد اللغة؛ العودة إلى اللغة التي تستخدمها العقدة
railAria	خطوات الإعداد
s1	العتاد والنشر
s2	اقتران iPhone
s3	المحركات والسلطة الفيزيائية
s1Title	الخطوة 1 · مسح العتاد والتثبيت بنقرة واحدة
s1Desc	يقرأ ملف Apple Silicon ويختار حزمة النماذج وفق الذاكرة الموحدة، ويثبت محركات الذكاء الاصطناعي المحلية على هذا Mac.
s2Title	الخطوة 2 · اقتران iPhone
s3Title	الخطوة 3 · عشرة محركات والسلطة الفيزيائية
s3Desc	المفاتيح، ومشاركة الحوسبة الخاملة، والحارس الفيزيائي، وChrono Ark. تكتب العقدة كل تغيير في config/settings.json بشكل صريح.
loading	بانتظار أول لقطة…
loadFailed	تعذر قراءة حالة العقدة
reloadRetry	إعادة المحاولة
noData	لا بيانات بعد
chip	الشريحة
cores	أنوية المعالج
coresNote	أداء P · كفاءة E
mem	الذاكرة الموحدة
memNote	مجمع Apple Silicon المشترك
freeDisk	مساحة SSD الحرة
freeDiskNote	من الإجمالي
tier	فئة الحوسبة
loadTitle	الحمل الحي
loadNote	عينة لحظية
memUsed	الذاكرة المستخدمة
pressure	ضغط الذاكرة
processes	العمليات
cpu	حمل المعالج
nominal	طبيعي
warning	تحذير
critical	حرج
memTitle	مقياس الذاكرة الموحدة
usedOf	مستخدم من
toolchainTitle	فحوص سلسلة الأدوات
toolchainEmpty	لم تبلغ العقدة عن أي فحص لسلسلة الأدوات بعد.
present	موجود
missing	مفقود
stepsTitle	قائمة التجهيز
stepsEmpty	لا توجد عملية نشر بعد. اضغط النشر بنقرة واحدة للبدء.
logTitle	سجل التثبيت الحي
levelFilter	مرشح مستوى السجل
filterAll	كل المستويات
filterInfo	info وما فوق
filterNotice	notice وما فوق
filterWarning	warning وما فوق
filterError	error فقط
copyLog	نسخ السجل
clearLog	مسح
logCleared	تم مسح العرض (سجل العقدة محفوظ)
logLines	أسطر السجل
logLocked	التمرير التلقائي متوقف
logUnlock	استئناف التمرير التلقائي
logEmpty	نافذة السجل فارغة. يبدأ البث فور تشغيل عملية نشر.
logCopied	تم نسخ السجل
deploy	نشر محركات الذكاء الاصطناعي المحلية بنقرة واحدة
cancelInstall	إلغاء النشر
idleHint	يفحص brew / ffmpeg / uv / Ollama، وينزل الأوزان التي تناسب فئة الذاكرة، ويهيئ مساحة عمل LTX-2.5.
installing	النشر قيد التنفيذ
phaseIdle	خامل
phaseDetecting	قيد الكشف
phaseProvisioning	قيد التجهيز
phasePullingLLM	قيد تنزيل النموذج اللغوي
phasePreparingWorkspace	قيد تهيئة مساحة العمل
phaseDownloadingWeights	قيد تنزيل الأوزان
phaseVerifying	قيد التحقق
phaseReady	المحركات جاهزة
phaseFailed	فشل النشر
phaseCancelled	ملغى
deployStarted	تم طلب النشر
deployFailed	تعذر بدء النشر
deployCancel	تم طلب الإلغاء
deployCancelFailed	فشل الإلغاء
deployIdle	النشر غير قيد التشغيل
bkTitle	نسخ الإعدادات الاحتياطي والتشخيص
bkDesc	صدّر الإعدادات الحالية (بلا أسرار) أو استعد من ملف صدّرته سابقًا.
bkExport	تصدير الإعدادات
bkImport	استعادة من ملف
bkExported	تم تصدير الإعدادات
bkExportFailed	فشل التصدير
bkImported	تمت استعادة الإعدادات
bkImportRefused	رُفضت الإعدادات؛ لم يُستورد شيء
bkImportFailed	فشلت الاستعادة
bkKeptSecrets	أُبقيت الأسرار المحلية
bkWarnings	تحذيرات الاستيراد
bkTooLarge	يتجاوز الملف حد 8 MiB؛ لم يُرفع شيء
bkReadFailed	تعذر قراءة الملف المحدد
bkGateNote	الاستيراد يكتب الحقول المسموح بها فقط: الأسرار والرموز طويلة الأمد لا ترد في الملف ولا يمكن للملف تجاوزها.
bkSnapshotsTitle	لقطات محلية (السجلات والإعدادات)
bkCreate	إنشاء لقطة الآن
bkSnapRefresh	تحديث اللقطات
bkVerify	تحقق
bkConfirmVerify	انقر مجددًا للتحقق
bkRestore	استعادة
bkConfirmRestore	تأكيد الاستعادة (تستبدل الحالي)
bkErase	حذف
bkConfirmErase	تأكيد حذف اللقطة
bkRestart	تسري الاستعادة بعد إعادة تشغيل العقدة
bkEmpty	لا توجد لقطات بعد
bkSnapshotCreated	أُنشئت اللقطة
bkVerified	نجح التحقق
bkRestored	تمت الاستعادة
bkErased	حُذفت اللقطة
bkError	فشلت عملية النسخ الاحتياطي
bkColName	اللقطة
bkColItems	العناصر
bkColBytes	الحجم
bkColCreated	أُنشئت في
bkColActions	الإجراءات
bkExcludedNote	لا تتضمن اللقطات مفاتيح الاقتران وقائمة إلغاء الأجهزة ورمز وحدة التحكم وقاعدة بيانات المساعد وملفات المحركات ومفاتيح الشبكة؛ ولا يمكن للاستعادة أن تلغي إلغاء جهاز أبدًا.
chTitle	قنوات فيديو خاصة لامركزية
chDesc	ترميز وتقطيع محليان، وSHA-256 لكل مقطع، وبيانات وصفية Ed25519 موقعة من المنشئ، ومفاتيح محتوى لكل مشترك؛ تبقى ملفات الفيديو والمفاتيح على هذا الجهاز.
chPrivacyNote	مفاتيح القناة والمحتوى في الخزنة فقط؛ ولا تُخزَّن البيانات الوصفية والإيصالات والروابط إلا بعد التحقق؛ ولا تحتفظ العقدة بأي أموال أبدًا.
chRefresh	تحديث القنوات
chCreateTitle	إنشاء قناة
chIdLabel	معرّف القناة (3–40 حرفًا صغيرًا)
chNameLabel	اسم القناة
chAccessLabel	الوصول الافتراضي
chAccessFree	مفتوح
chAccessMembers	أعضاء
chDescLabel	الوصف
chCreate	إنشاء القناة
chPublishTitle	النشر من صندوق الوارد
chChannelLabel	القناة
chInboxLabel	اسم ملف صندوق الوارد
chVideoTitleLabel	عنوان الفيديو
chPublish	نشر الملف
chPublishInbox	نشر صندوق الوارد كله
chPublishHelp	يجب أن يكون الملف في صندوق وارد هذه القناة؛ ويكتمل الترميز والتقطيع والتشفير والتوقيع محليًا قبل الأرشفة.
chSubsTitle	المشتركون
chSubscriberKeyLabel	مفتاح Ed25519 العام للمشترك
chApprove	موافقة
chRevoke	إلغاء
chReceiptTitle	استبدال إيصال BTCPay v2
chReceiptLabel	رمز الإيصال أو JSON
chRedeem	استبدال الرمز
chSatsNote	تبقى قيم sats في صفوف الأرباح صفرًا: تُسوَّى المدفوعات مباشرة في BTCPay، ولا تسجل هذه العقدة سوى الإيصال الموقّع ومدة العضوية.
chTasksTitle	مهام الحوسبة
chTasksHelp	يرسل المشاركون SHA-256 للمخرجات مع توقيع العامل إلى /api/channels/proof، وتُسجَّل الشارات أو أيام المكافأة بعد التحقق.
chMirrorsTitle	سرب المرايا
chMirrorNodeLabel	اسم المرآة
chMirrorKeyLabel	مفتاح Ed25519 العام للمرآة
chTrustMirror	الوثوق بالمرآة
chStatChannels	القنوات
chStatVideos	الفيديوهات
chStatSubscribers	المشتركون
chStatBytes	حجم النص المشفّر
chStatOpenTasks	المهام المفتوحة
chStatTips	الإكراميات
chUnavailable	خدمة القنوات غير مجمّعة على هذه العقدة
chError	فشل طلب القناة
chEmpty	لا توجد قنوات بعد
chNoVideos	لا توجد فيديوهات بعد
chNoSubs	لا يوجد مشتركون بعد
chNoEarnings	لا توجد إيصالات مسجلة بعد
chNoTasks	لا توجد مهام حوسبة بعد
chNoMirrors	لا توجد مرايا موثوقة بعد
chCreated	تم إنشاء القناة
chLinkMinted	أُصدر رابط الاشتراك (صالح 7 أيام)
chLinkCopy	نسخ الرابط
chQR	رمز QR
chQRFailed	رمز QR غير متاح
chPublished	تم النشر
chPublishFailed	فشل النشر
chSubActed	تم تحديث المشترك
chSubActFailed	فشل إجراء المشترك
chRedeemed	تم استبدال الإيصال
chReceiptFailed	رُفض الإيصال
chMemberUntil	عضو حتى
chKind	النوع
chEnvelopes	مغلفات المفاتيح
chMirrorTrusted	تم الوثوق بالمرآة
chLinkTitle	رابط الاشتراك ورمز QR
chPayTitle	إعدادات التحصيل
chPayDesc	ثلاثة أنماط تحصيل بلا خادم: عنوان مباشر بالحفظ الذاتي، ومتجر BTCPay عام غير حافظ بمحفظة للقراءة فقط، وبقشيش الحوسبة؛ العقدة تحتفظ بالدفاتر وتصدر المفاتيح فقط ولا تحتفظ بالأموال أبدًا.
chPayPrivacy	تُرفض المفاتيح الخاصة والعبارات الاستذكارية فورًا؛ مفتاح BTCPay API يُحفظ في Keychain في macOS فقط (يحتفظ الدفتر باسم مرجعي) ولا يظهر أبدًا على القرص أو في السجلات أو رسائل الخطأ.
chPayoutKindLabel	نوع العنوان
chPayoutBitcoin	عنوان Bitcoin
chPayoutLightning	عنوان Lightning
chPayoutLnurl	عنوان LNURL
chPayoutAddressLabel	عنوان التحصيل
chPayoutSave	حفظ التحصيل المباشر
chPayoutSaved	وُقّع التحصيل المباشر في كل البيانات الوصفية المستقبلية
chPayoutFailed	رُفض التحصيل المباشر
chPayBindTitle	متجر BTCPay ومحفظة القراءة فقط
chPayBindHelp	نقرة واحدة تفتح متجرًا معزولًا على bpay.popopx.im (اترك الخادم فارغًا لاستخدامه)؛ لا تمر إلا المفاتيح العامة الممتدة للقراءة فقط مثل zpub/xpub وتُرفض الأشكال الخاصة مثل xprv/zprv.
chPayWalletLabel	zpub/xpub للقراءة فقط
chPayServerLabel	الخادم (فارغ = bpay.popopx.im)
chPayBind	فتح وربط
chPayReplace	تبديل المحفظة
chPayUnbind	فك الربط
chPayPreview	معاينة 3 عناوين
chPaySync	مزامنة الفواتير
chPayTest	فاتورة تجريبية
chPayBound	تم ربط متجر BTCPay معزول
chPayBoundTag	مرتبط
chPayKeychain	مفتاح API في Keychain
chPayMemoryOnly	في الذاكرة فقط (يختفي مع هذا التشغيل)
chPayNeverSynced	لم تتم المزامنة قط
chPayNoBinding	لا يوجد ربط BTCPay بعد
chPayChannelNeeded	أدخل القناة أولًا
chPayWalletNeeded	أدخل zpub/xpub للقراءة فقط أولًا
chPayFailed	فشل طلب BTCPay
chPayArmConfirm	انقر مرة أخرى للتأكيد
chPaySyncing	جارٍ المزامنة…
chPaySynced	تمت مزامنة الفواتير
chPayUnlocked	فُتح تلقائيًا
chPayProcessed	نُفّذ
chPayTestCreated	أُنشئت فاتورة تجريبية
chPayUnbound	أُزيل الربط
chPayWalletReplaced	تم تبديل المحفظة
chComputeTitle	بقشيش الحوسبة
chComputeLabel	المفتاح
chComputeOn	مفعّل
chComputeOff	معطّل
chComputeSave	حفظ المفتاح
chComputeSaved	تم تحديث بقشيش الحوسبة
chComputeHelp	عند التفعيل يمكن للمشتركين مبادلة عمل النقل وإعادة الترميز والترجمة بوقت مشاهدة؛ لا تُسجل التذاكر كشارات أو أيام مكافأة إلا بعد التحقق من popopx.tips.compute.v1.
mtTitle	مقاييس التشغيل (عدادات للقراءة فقط)
mtDesc	عدادات تراكمية حقيقية للمهام وسير العمل وإيصالات المحركات، مع عينة واحدة كل 60 ثانية لطلبات الموافقة وعمق قائمة الجدولة؛ تبقى الأرقام على هذا الجهاز.
mtRefresh	تحديث المقاييس
mtCopy	نسخ التقرير
mtReset	تصفير العدادات
mtResetArmed	انقر مجددًا للتصفير (لا يمكن التراجع)
mtResetDone	صُفّرت العدادات
mtResetNote	التصفير يمحو كل العدادات والعينات على القرص ولا يمكن التراجع عنه.
mtReadOnly	سجل المقاييس للقراءة فقط؛ سيُرفض التصفير
mtError	فشل طلب المقاييس
mtSamplesTitle	العينات (الموافقات / قائمة الجدولة)
mtEmptySamples	لا عينات بعد؛ يكتب دَور سير العمل واحدة كل 60 ثانية
mtTaskTotal	المهام المنشأة
mtTaskFailed	المهام الفاشلة
mtTaskCancelled	المهام الملغاة
mtWorkflows	تنفيذات سير العمل
mtEngines	استدعاءات المحركات
mtApproval	بانتظار الموافقة
mtQueue	قائمة الجدولة
ntTitle	الإشعارات المحلية
ntDesc	تدخل أحداث وحدة التحكم صندوق الوارد المحلي حسب المستوى وتُحاول إشعار macOS واحد؛ لا تحمل السجلات سوى الفئة والمستوى والرسالة، ولا تحمل محتوى الحدث أبدًا. رفض الإذن يظهر كحالة بدل الادعاء بأن لافتة ظهرت.
ntRefresh	تحديث صندوق الوارد
ntTest	إرسال إشعار تجريبي
ntTestSent	سُجّل الإشعار التجريبي
ntClear	تفريغ صندوق الوارد
ntClearArmed	انقر مجددًا لتفريغ صندوق الوارد
ntCleared	فُرّغ صندوق الوارد
ntEnabled	المفتاح الرئيسي للإشعارات المحلية
ntEnabledSaved	حُفظ مفتاح الإشعارات
ntRetention	أيام الاحتفاظ (1–30)
ntApply	تطبيق
ntRetentionRange	يجب أن يكون الاحتفاظ بين 1 و30 يومًا
ntRetentionSaved	طُبّق الاحتفاظ
ntMuteTitle	كتم حسب الفئة (إيقاف المفتاح = كتم)
ntMutedNow	كُتمت هذه الفئة
ntUnmutedNow	أُعيدت هذه الفئة
ntRecordsTitle	صندوق الوارد
ntEmpty	صندوق الوارد فارغ
ntColTime	الوقت
ntColCategory	الفئة
ntColLevel	المستوى
ntColMessage	الرسالة
ntColDelivery	التسليم
ntDelivered	سُلّم
ntMuted	مكتوم (مسجّل فقط)
ntPermissionDenied	الإذن مرفوض
ntUnavailable	لم يُسلَّم: لا يوجد مُسلِّم للنظام
ntFailed	فشل التسليم
ntReadOnly	سجل الإشعارات للقراءة فقط؛ ستُرفض التغييرات
ntError	فشل طلب الإشعارات
ntDelivery	حالة التسليم
knTitle	قاعدة المعرفة
knDesc	يبقى كل شيء على هذا الـ Mac: لا خدمة تضمين، ولا اتصال شبكة، ولا نموذج. البحث بالكلمات المفتاحية (الصينية تُقسَّم إلى أحرف مفردة وثنائيات) وكل نتيجة تُوسم بأنها بيانات غير موثوقة.
knRefresh	تحديث قاعدة المعرفة
knCollections	المجموعات
knNewCollection	مجموعة جديدة
knCollectionID	معرّف المجموعة (حروف لاتينية صغيرة وأرقام ونقطة وشرطة وشرطة سفلية)
knCollectionName	اسم المجموعة
knCollectionSummary	وصف المجموعة (اختياري)
knCreate	حفظ المجموعة
knImport	استيراد
knTargetCollection	المجموعة الهدف
knDocTitle	عنوان المستند (اختياري؛ يُستخدم اسم الملف أو وسم المصدر افتراضيًا)
knDocText	نص المستند
knImportText	استيراد نص
knImportFile	استيراد ملف
knFolderPath	مجلد محلي (ملفات المستوى الأول فقط؛ لا تُتبَّع الروابط الرمزية)
knImportFolder	استيراد مجلد
knDocHint	أنواع الملفات: txt وmd وmarkdown وjson وcsv وlog وpdf؛ حجم الملف الواحد ≤ 8 MiB.
knQuery	عبارة البحث
knSearch	بحث
knEraseAll	محو قاعدة المعرفة
knEraseNote	المحو لا رجعة فيه؛ وحذف مجموعة يزيل مستنداتها معها.
knDocs	المستندات
knError	فشل طلب قاعدة المعرفة
knUnavailable	قاعدة المعرفة غير متاحة
knReadOnly	سجل قاعدة المعرفة للقراءة فقط؛ ستُرفض الكتابة
knEmptyCollections	لا توجد مجموعات بعد
knEmptyDocs	لا توجد مستندات بعد
knEmptyHits	لا نتائج
knColHit	المقتطف المطابق
knColScore	الدرجة
knColTrust	الثقة
knTrust	محتوى غير موثوق
knColCollection	المجموعة
knColDocs	عدد المستندات
knColActions	إجراءات
knConfirm	انقر مرة أخرى للتأكيد
knEraseCollection	حذف المجموعة
knColDoc	المستند
knColSource	المصدر
knColChars	الأحرف
knColChunks	الكتل
knColImported	وقت الاستيراد
knRemove	حذف
knNeedID	أدخل معرّف المجموعة أولًا
knNeedCollection	اختر مجموعة أولًا
knNeedText	أدخل نص المستند أولًا
knNeedFolder	أدخل مسار المجلد أولًا
knNeedQuery	أدخل عبارة البحث أولًا
knFileTooLarge	يتجاوز الملف حد 8 MiB؛ لم يُرفع شيء
knFileRead	تعذّرت قراءة الملف المحدد
knSaved	حُفظت المجموعة
knImported	اكتمل الاستيراد
knUploaded	استُورد الملف
knSearchDone	اكتمل البحث
knRemoved	حُذف المستند
knErased	تم المحو
knConfirmEraseAll	انقر مرة أخرى لمحو قاعدة المعرفة بالكامل
installDone	المحركات المحلية جاهزة
installFailedWhy	فشل آخر نشر
planTitle	سلّم قبول نماذج المحرك (لكل مهمة)
planNote	مبرر الخطة
planScopeNote	هذا الجدول نطاق قبول المحرك لكل مهمة وليس فئة ذاكرة الجهاز؛ الفئات الثلاث للجهاز (≤16 / 17–31 / ≥32 GB) موجودة في إرشادات التشغيل الأول.
thBand	نطاق قبول المحرك
thLLM	النموذج اللغوي
thVideo	دقة الفيديو
thResident	المقيم في الذاكرة
thNote	السياسة
tierCap	محلي بدقة كاملة
tierQuant	محلي مكمم
tierLight	محلي خفيف
heavyLocal	الفيديو الثقيل يعالج محليا
heavyMesh	الفيديو الثقيل يوجه إلى شبكة mesh
noPlan	لم تنتج العقدة خطة نماذج بعد.
modelTitle	إدارة النماذج
modelDefault	افتراضي · حسب فئة الذاكرة
modelResident	الإقامة المقدرة
modelAdmission	قبول الذاكرة
modelGguf	GGUF مخصص
modelCopyPull	نسخ أمر التنزيل
modelSwapWarn	هذا Mac عند حد المبادلة أو دونه: ترفض العقدة المهام المحلية الثقيلة بدل المخاطرة بتعليق النظام بسبب نفاد الذاكرة.
modelSwitched	تم تبديل النموذج المحلي
modelSwitchFailed	تعذر تبديل النموذج المحلي
modelUnpinned	العودة إلى فئة العتاد
modelPinnedNote	مثبت — لم يعد يتبع فئة الذاكرة
modelUnknown	هذا النموذج ليس في الكتالوج، لذا لا تزال أرقام الذاكرة تقديرا خاصا بالفئة.
modelCardTitle	النموذج المحلي والوضع الخفيف
modelMode	الوضع
modelModeLite	خفيف · بلا نماذج
modelModeEnhanced	معزز بالذكاء الاصطناعي · جاهز
modelModeNoModel	معزز بالذكاء الاصطناعي · بانتظار التنزيل
modelPullBtn	تنزيل الآن
modelPulling	قيد التنزيل…
modelCancelBtn	إلغاء التنزيل
modelLiteOn	التبديل إلى الوضع الخفيف
modelLiteOff	الخروج من الوضع الخفيف
modelProgress	تقدم التنزيل
modelReadyLabel	النموذج المحلي جاهز
modelFailed	لم يكتمل التنزيل
modelNone	لا يوجد نموذج لتنزيله
modelPullStarted	بدأ التنزيل
modelPullFailed	فشل طلب التنزيل
modelBoundary	لا يجري التنزيل إلا عبر Ollama المحلي على 127.0.0.1؛ ولا يدخل أي وزن إلى برنامج التثبيت ولا يغادر هذا Mac.
modelFeatureOff	متوقف في الوضع الخفيف
asMailPreset	إعداد مسبق لمزود البريد
asMailPresetNone	إدخال يدوي
asMailPresetHint	اختيار مزود يملأ مضيفي IMAPS/SMTPS ومنافذهما؛ استخدم كلمة مرور خاصة بالتطبيق واحفظها في Keychain على اليمين.
asMailPresetApplied	تم تطبيق القالب
qrTitle	رمز QR للاقتران
qrSub	امسحه من iOS · اكتشف ← اقتران Mac Node. ينهض النفق المشفر على الشبكة نفسها.
qr	رمز QR
qrRetry	إعادة تحميل رمز QR
qrLoading	يتم إنشاء رمز QR…
qrLoadFailed	تعذر تحميل صورة QR
noQR	لا تستطيع العقدة إنشاء صورة QR الآن؛ والارتباط المشفر أدناه صالح ويمكن لصقه يدويا في iOS.
code	رمز اقتران مشفر من طرف إلى طرف
copyCode	نسخ الرمز
uri	معرف URI للدعوة /*PPX_SCHEME*/
copyURI	نسخ URI
pairLink	رابط الاقتران المشفر
copyLink	نسخ الرابط
pairLinkNote	الرابط مختوم بصيغة دعوة المنظومة، لذا لا يسمي أي عقدة إشارة؛ ويحمل رمز QR البايتات نفسها تماما.
pairDiagTitle	بيانات الاقتران الخام (هذا Mac فقط)
pairDiagNote	يحمل الرمز ورابط الدعوة أدناه عنوان طابور SMP، وهما لاستكشاف الأخطاء؛ شارك الرابط المشفر أعلاه.
pairDiagEmpty	لا توجد بيانات اقتران بعد؛ أعد تدوير العرض فتظهر القيم الخام هنا.
pubkey	المفتاح العام للعقدة
expiry	صالح لمدة
expired	انتهت صلاحية رمز الاقتران هذا
used	تم استخدام رمز الاقتران هذا
oneTime	استخدام واحد
rotate	إعادة الإنشاء
rotateFailed	تعذر تدوير عرض الاقتران
noPairing	لم تصدر بوابة الإشارة عرضا بعد. يظهر بمجرد تشغيل الخادم.
tunnel	النفق المشفر مع iPhone قائم
tunnelSub	مفتاح هذا الجهاز مدرج في القائمة البيضاء؛ وهو وحده ما يمكنه تشغيل المحركات العشرة على هذا Mac.
devices	الأجهزة المقترنة
devicesEmpty	لم يكمل أي جهاز مصافحة QR بعد.
revoke	إبطال
revokeDone	أبطل الجهاز
revokeMissing	لا يوجد جهاز نشط لإبطاله؛ لم يتغير شيء
revokeFailed	فشل الإبطال
revokedRow	مبطل
deviceModel	الطراز
pairedAt	وقت الاقتران
lastSeen	آخر ظهور
neverSeen	لم يظهر قط
copyPubkey	نسخ المفتاح
generateQR	إنشاء / تحديث رمز QR للاقتران
copyPairLink	نسخ رابط الاقتران
generateFailed	تعذر إنشاء رمز QR للاقتران
pairHint	إعادة الإنشاء تُبطل الرمز السابق؛ امسح رمز QR الجديد بهاتف ثانٍ أو ثالث — الأجهزة المقترنة سابقا لا تتأثر.
deviceFingerprint	بصمة المفتاح
statusCol	الحالة
devOnline	متصل
devOffline	غير متصل
revokeConfirm	انقر مرة أخرى للتأكيد
bridgeTitle	جسر إشارة SMP
daemonStopped	الخادم متوقف
daemonStarting	الخادم يبدأ
daemonRunning	الخادم يعمل
daemonDegraded	الخادم متدهور
daemonMissing	ملف popopx-chat التنفيذي مفقود
accepted	مقبول
rejected	مرفوض
delivered	تم التسليم
outbox	عمق صندوق الصادر
uptime	مدة التشغيل
wsOn	WebSocket متصل
wsOff	WebSocket منقطع
daemonPath	مسار الخادم
bridgeErr	آخر خطأ
daemonInstall	popopx-chat غير مثبت —— نزّله من وسم الإصدار الثابت v1.2.0، وتحقق منه ثم شغّله: curl -fLo popopx-install.sh https://raw.githubusercontent.com/popopx-chat/popopx-chat/v1.2.0/install.sh; echo '5a8d7c4572efed20fc545ea4ce256fd61cd5becee7cb82d0e86be9973d7d07f1  popopx-install.sh' > SHA256SUMS.txt; shasum -a 256 -c SHA256SUMS.txt (إن لم تطابق، فلا تشغّل السكربت); bash popopx-install.sh v1.2.0. لا يستخدم المثبّت sudo ويضع الملف التنفيذي في ~/.local/bin/popopx-chat
enginesTitle	عشرة محركات أعمال
enginesBadge	نشط
enginesLoading	بانتظار أوصاف المحركات…
runs	تشغيلات
failures	إخفاقات
artifacts	مخرجات
lastRun	آخر
busyNow	مشغول
idleNow	خامل
requires	يحتاج
needsModels	يحتاج نماذج محلية
deterministicFlag	حتمي · بلا نموذج
ehTitle	إيصالات التنفيذ
ehDesc	كل استدعاء مباشر لمحرك (من وحدة التحكم أو الهاتف المقترن أو الوكيل أو المجدول) يترك إيصالاً بلا محتوى يُحفظ في سجل العقدة.
ehRefresh	تحديث الإيصالات
ehEmpty	لا توجد إيصالات تنفيذ بعد.
ehUnavailable	سجل تنفيذ المحركات غير موصول على هذه العقدة.
ehError	تعذّرت قراءة إيصالات التنفيذ
ehReadOnly	سجل التنفيذ للقراءة فقط (مخطط أحدث)؛ تُعرض الإيصالات الموجودة في الذاكرة فقط.
ehTime	الوقت
ehEngine	المحرك
ehAction	الإجراء
ehSource	المصدر
ehCaller	المستدعي
ehResult	النتيجة
ehDuration	المدة
ehOk	نجح
ehFailed	فشل
ehSrcConsole	وحدة التحكم
ehSrcPhone	هاتف مقترن
ehSrcAgent	الوكيل
ehSrcScheduler	المجدول
wfTitle	سير العمل
wfDesc	تُدار التعريفات بواسطة الوكلاء أو واجهة البرمجة؛ تعرض هذه اللوحة التعريفات وأحدث التشغيلات. التشغيل اليدوي يبقى بانتظار هوية التنفيذ حتى يتولاه منفّذ يحمل تصريحاً — وهذه الصفحة لا تحمل أي تصريح.
wfRefresh	تحديث سير العمل
wfDefsEmpty	لا توجد تعريفات سير عمل بعد.
wfRunsTitle	أحدث التشغيلات
wfRunsEmpty	لا توجد تشغيلات بعد.
wfError	تعذّرت قراءة سير العمل
wfUnavailable	محرك سير العمل غير موصول على هذه العقدة.
wfRun	تشغيل
wfCancel	إلغاء
wfResume	استئناف
wfGoApprove	الانتقال إلى الموافقة
wfApprovalGone	لم يعد طلب الموافقة هذا بانتظار القرار
wfFailure	سبب الفشل
wfSteps	خطوات
wfManual	يدوي
wfSchedule	الجدولة
wfColWorkflow	سير العمل
wfColTrigger	المحفّز
wfColState	الحالة
wfColProgress	التقدم
wfColUpdated	آخر تحديث
wfStateAwaitingIdentity	بانتظار هوية التنفيذ
wfStateRunning	قيد التشغيل
wfStateWaitingApproval	بانتظار الموافقة
wfStateInterrupted	متوقف مؤقتاً
wfStateSucceeded	نجح
wfStateFailed	فشل
wfStateCancelled	أُلغي
wfTriggerSchedule	مجدول
wfTriggerMissed	تعويض فائت
toggleOn	تم التشغيل
toggleOff	تم الإيقاف
toggleFailed	فشل طلب التبديل
save	حفظ الإعدادات
saving	قيد الحفظ…
saved	الإعدادات مطابقة للعقدة
dirty	تعديلات محلية غير محفوظة
saveDone	تمت كتابة الإعدادات
saveFailed	فشل الحفظ
conflict	تحتفظ العقدة بمراجعة أحدث؛ وقد أعيد تحميل النموذج منها
revision	المراجعة
revert	تجاهل
reverted	أعيد إلى مستند العقدة
meshTitle	مشاركة الحوسبة الخاملة
meshOn	المشاركة نشطة
meshOff	المشاركة متوقفة
shareEnable	إعارة الدورات الخاملة
maxMem	أقصى ذاكرة
maxMemHint	سقف آمن على هذا الجهاز
maxJobs	المهام المتزامنة
minFree	أدنى مساحة قرص حرة (GB)
ownerPresent	فقط أثناء وجود المالك
windows	نوافذ الخمول
windowAdd	إضافة نافذة
windowRemove	إزالة
windowEmpty	بلا نافذة لا تقبل العقدة أي عمل أبدا.
from	من
to	إلى
weekdayShort	الأيام
acceptingNow	تقبل الآن
notAcceptingNow	لا تقبل الآن
accrued	النقاط المتراكمة
settled	المهام المحسومة
activeJobs	المهام النشطة
nextWindow	النافذة التالية
meshSandbox	بايتات صندوق العزل
sentinelTitle	حارس الفضاء الفيزيائي
sentinelSub	إغلاق حتمي: لا نموذج في الحلقة، ويطلق فورا عند 🔒 / LOCK_ALL.
sentinelOn	الحارس مسلح
sentinelOff	الحارس متوقف
mounts	الأحجام المراد فصلها
mountAdd	إضافة مسار
mountEmpty	لا مسارات تحميل مهيأة؛ سيقتصر الإغلاق على مسح الحافظة وقفل الشاشة واستدعاء webhook.
mountHint	مثال: /Volumes/ENCRYPTED أو smb://… (يفصل عبر diskutil وقت القفل)
clipboard	مسح الحافظة عند القفل
lockScreen	قفل الشاشة
sleepDisplays	إسبات الشاشات
phrases	عبارات التشغيل (مفصولة بفواصل)
hookUrl	رابط Home Assistant / webhook
hookSecret	سر توقيع webhook
secretShow	إظهار
secretHide	إخفاء
drill	تشغيل التدريب الآن
drillDone	عاد إيصال التدريب
drillFailed	فشل التدريب
drillPending	التدريب قيد التنفيذ…
drillTitle	إيصالات الإغلاق الحتمي
receiptEmpty	لا إغلاق مسجل بعد. اضغط تشغيل التدريب الآن لإنتاج واحد.
modelFree	بلا نموذج
modelUsed	نموذج مشارك (غير متوقع)
receiptTrigger	سبب التشغيل
receiptClip	الحافظة
receiptUnmount	تم الفصل
receiptMountFail	إخفاقات الفصل
receiptScreen	الشاشة
receiptWebhook	Webhook
receiptElapsed	المدة المستغرقة
arkTitle	Chrono Ark
arkSub	قفل زمني تشفيري مع رعاية النبضات الفائتة؛ يفتح في موعده أو بعد الصمت.
arkOk	الوصي سليم
arkAlert	تأخر النبض
beat	فترة النبض (ساعات)
missed	النبضات الفائتة المسموح بها
graceDue	موعد الإفراج
lockDur	القفل الزمني (بالثواني)
lockDays	نحو
daysUnit	يوما
unlocks	أقرب فتح
directory	مجلد الأرشيف المشفر
dirHint	تحدده العقدة عند vault/sealed/، وهو بالضبط حيث يكتب chrono_ark كبسولاته
dirReveal	إظهار في Finder
dirUnsupported	لا يمكن لصفحة سرد المجلدات المحلية أو تغيير هذا المسار؛ وتنفذ العقدة «إظهار في Finder» على هذا الجهاز.
revealFailed	تعذر على العقدة فتح مجلد الأرشيف
archives	الأرشيفات المختومة
archivesEmpty	لم يختم شيء بعد.
archiveSealedAt	ختم
archiveOpens	يفتح
archiveRounds	جولات
archiveFingerprint	بصمة المفتاح
archiveOpen	تجاوز القفل
archiveSealed	لا يزال مختوما
beneficiary	اسم المستفيد
beneficiaryQueue	طابور المستفيدين
devTitle	درج المطور
devHint	لقطة JSON خام وحقن أوامر الشبكة
devOpen	توسيع
devClose	طي
rawFetch	جلب اللقطة الخام
rawCopy	نسخ JSON
rawEmpty	لم تجلب بعد.
rawFailed	فشل الجلب
rawTruncated	مقتطعة للعرض
cmdLabel	حقن أمر ::popopx_sys::NODE_CMD
cmdHint	الصيغة ::popopx_sys::NODE_CMD::{serviceId}::{action}::{payload}؛ ويسلك المسار نفسه الذي يسلكه أمر iOS بالضبط.
cmdSend	تنفيذ
cmdClear	مسح الناتج
cmdEmpty	اكتب أمرا أولا
cmdDone	تم تنفيذ الأمر
cmdFailed	فشل الأمر
copyDone	تم النسخ إلى الحافظة
copyFailed	فشل النسخ
loopbackNote	الصفحة وAPI تأتيان من 127.0.0.1 فقط؛ لا سكربتات خارجية ولا خطوط ولا متتبعات.
unknown	غير معروف
yes	نعم
no	لا
never	أبدا
secondsUnit	ث
ago	مضت
paired	مقترن
released	أفرج عنه
now	الآن
s4	جسور الخصوصية
s4Title	جسور الخصوصية والتأكيد اليدوي
s4Desc	تقرأ بيانات التقويم ومساحة العمل الخام على هذا Mac فقط؛ وما يعرض هنا هو خلاصة العقدة نفسها والإجراءات التي تنتظرك.
pvGuarantee	كل ما في هذه الصفحة يأتي من لقطة loopback: تهمل عناوين الأحداث ومواقعها وحاضروها ونصوص الملفات قبل ترميزها، وكل كتابة تحتاج تأكيدا ثانيا هنا أو على هاتف مقترن.
pvAccessTitle	مفاتيح التفويض
pvAuthNote	المفتاح هو منح العقدة نفسها؛ وقد يرفض macOS الوصول إلى التقويم بشكل منفصل، لذا تظهر حالة النظام أدناه.
pvCalSwitch	قراءة فترات انشغال التقويم (لا محتوى الأحداث)
pvReadSwitch	تلخيص الملفات داخل المجلدات المصرح بها
pvWriteSwitch	الكتابة داخل المجلدات المصرح بها (بتأكيد لكل عملية)
pvNotifySwitch	إشباري في مركز الإشعارات عند وصول اقتراح
pvAskAccess	طلب وصول التقويم من macOS
pvAuthAgain	اسأل macOS مجددا
pvAuthAsked	تم تحديث حالة التفويض من macOS
pvAuthAskFailed	فشل طلب الوصول
pvCheck	فحص ذاتي للأيام السبعة القادمة
pvCheckOff	جسر التقويم متوقف، لذا لا يرسل أي استعلام
pvCheckFree	تم العثور على فترات حرة
pvCheckNone	لا فترة حرة داخل هذه النافذة
pvCheckFailed	تم رفض الفحص الذاتي
pvDirsTitle	المجلدات المصرح بها
pvDirAdd	إضافة مجلد
pvDirRemove	إزالة
pvDirHint	اكتبها على نمط المستخدم، مثل ~/Documents/Projects. وتحتفظ العقدة بالأولى ثلاثا وتقرأ داخلها فقط.
pvDirEmpty	لا مجلد بعد؛ التلخيص والكتابة مرفوضان كلاهما.
pvDirMax	بلغ عدد المجلدات سقفه، أزل واحدا أولا
pvDirOpen	موجود ويمكن الوصول إليه
pvDirClosed	مفقود أو يتعذر الوصول إليه
pvDirsKnown	المجلدات التي تقبلها العقدة فعلا وتحلها
pvDirsKnownNote	هذا العمود جواب العقدة لا حقول الإدخال: لا يتطابق إلا بعد الحفظ، وسقوط مدخل منه يعني تجاوز السقف.
pvDirNoneSaved	لم تقبل العقدة أي مجلد
pvRulesTitle	قواعد الفترات الحرة وافتراضات الاقتراح
pvWorkStart	بداية العمل
pvWorkEnd	نهاية العمل
pvDuration	المدة الافتراضية (دقيقة)
pvBuffer	هامش حولها (دقيقة)
pvLunchStart	بداية الغداء
pvLunchEnd	نهاية الغداء
pvBlockLunch	عد الغداء مشغولا
pvWorkdays	أيام العمل
pvZone	المنطقة الزمنية
pvZoneNote	الحقل الفارغ يعني المنطقة الزمنية الحالية لهذا Mac.
pvCallTemplate	قالب رابط المكالمة
pvCallNote	يستبدل {ref} و{node} بالقيم الفعلية؛ والفراغ يعني أن الاقتراحات لا تحمل رابطا.
pvPropTitle	اقتراحات تنتظرك
pvBookTitle	حجوزات أنشأتها هذه العقدة
pvAuditTitle	سجل التدقيق المحلي
pvAuditCopy	نسخ السجل
pvNone	لا شيء ينتظر قرارا
pvNoBookings	لم تكتب هذه العقدة حدث تقويم بعد
pvNoAudit	لا مدخلات بعد
pvStatPending	بالانتظار
pvStatBookings	الحجوزات
pvStatDirs	مجلدات متاحة
pvStatDirsNote	متاح / السقف
pvBadgePending	بانتظارك
pvBadgeQuiet	لا شيء لك
pvActCreate	إنشاء حدث
pvActReschedule	إعادة جدولة
pvActCancel	إلغاء حدث
pvActWrite	كتابة ملف
pvActOrganize	تنظيم ملفات
pvActInvoke	استدعاء أداة
pvStatePending	بانتظارك
pvStateApproved	معتمد
pvStateExecuted	تم التنفيذ
pvStateRejected	مرفوض
pvStateExpired	منتهي الصلاحية
pvStateFailed	فشل التنفيذ
pvStateCancelled	ملغى
pvDomainCal	التقويم
pvDomainWs	مساحة العمل
pvDomainMCP	MCP
pvDomainHome	المنزل
pvApprove	موافقة وتنفيذ
pvReject	رفض
pvConfirmAgain	انقر مرة أخرى للتأكيد
pvCannotApprove	لا يمكن تنفيذ هذا الإجراء: المفتاح أو المجلد الذي يحتاجه غير نشط
pvTtlOver	انتهت المهلة
decisionDone	تم تطبيق قرارك
decisionFailed	تعذر تطبيق القرار
s5	جسور المركز الطرفي
s5Title	الاكتشاف المحلي وجسور البروتوكولات
s5Desc	لا تفحص العقدة إلا هذا Mac والعناوين الخاصة التي تسردها. تبدأ كل قدرة متوقفة، وحتى النشطة منها تمر بالبوابة نفسها للتأكيد الثاني.
hvGuarantee	كل شيء هنا يقدم من عنوان loopback: لا خروج للشبكة، ولا مسح منافذ، ولا مضيف تخميني. وترفض العقدة أي هدف عام قبل إنشاء أي مقبس، وتدرج العدد والسبب.
hvDiscTitle	اكتشاف القدرات المحلية
hvDiscIdle	لم يجر أي قياس بعد
hvScan	فحص الآن
hvScanning	قيد القياس
hvScanFailed	فشل الفحص
hvBoundary	العنوان المحلي (loopback) إضافة إلى أهداف الشبكة المحلية التي سردها المالك
hvKindEngine	محرك
hvKindModel	نموذج
hvKindWorkspace	مساحة عمل
hvKindCalendar	تقويم
hvKindLan	شبكة محلية
hvKindRefused	مرفوض
hvStatePresent	موجود
hvStateAbsent	غائب
hvStateInstalled	مثبت
hvStateAuthorized	مصرح به
hvStateDenied	مرفوض من macOS
hvStateOff	متوقف
hvStateReachable	متاح
hvStateSilent	صامت
hvStateRefused	مرفوض
hvStateFull	مصرح به
hvStateWrite	كتابة فقط
hvStateRestricted	مقيد
hvStateNotAsked	لم يطلب بعد
hvStateNoBridge	غير مرتبط
hvStatCaps	القدرات
hvStatRefused	الأهداف المرفوضة
hvStatRefusedNote	لم تحاول العقدة أي اتصال
hvStatServers	خوادم MCP
hvStatServersNote	مسجل / متصل
hvStatEntities	الكيانات المرئية
hvStatEntitiesNote	من قائمة السماح
hvBadgePending	بانتظارك
hvBadgeOn	الجسور نشطة
hvBadgeOff	الكل متوقف
hvPropTitle	إجراءات الجسور التي تنتظرك
hvPropNone	لا إجراء جسر ينتظر قرارا
hvSwitchTitle	مفاتيح الجسور (كلها متوقفة افتراضيا)
hvSwitchNote	لا يسري المفتاح إلا إذا كان خلفه شيء: بلا خادم MCP مسجل، ولا عنوان Home Assistant أو وسيط، ولا خادم CalDAV، تقرأه العقدة متوقفا.
hvMcpSwitch	تمكين عميل MCP المحلي (stdio أو HTTP عبر loopback)
hvHomeSwitch	تمكين Home Assistant وMQTT (الشبكة الخاصة فقط)
hvCalDavSwitch	تمكين CalDAV للفترات الحرة/المشغولة (نوافذ فقط، لا محتوى الأحداث أبدا)
hvAutoScan	فحص القدرات المحلية عند فتح لوحة التحكم
hvReadonly	المنزل الذكي للقراءة فقط: انعكاس الحالة، دون تشغيل فعلي
hvTelemetry	قبول قياسات MQTT (يتطلب عوامل تصفية للموضوعات)
hvStatusTitle	حالة الجسور
hvStatusIdle	لم يستعلم بعد
hvChecking	قيد السؤال
hvRefresh	اسأل مجددا
hvGateNote	الأسطر الثلاثة كلها تأتي من نقاط إدخال الأدوات نفسها التي يستخدمها هاتف مقترن: تنفذ العقدة نداءات القراءة فقط، وكل ما يغير الحالة يصبح اقتراحا وتكتبه العقدة في سجل التدقيق المحلي.
hvBridgeMCP	عميل MCP
hvBridgeHome	Home Assistant · MQTT
hvBridgeCalDav	CalDAV للفترات الحرة/المشغولة
hvHaOk	Home Assistant مهيأ
hvHaAbsent	Home Assistant غير موجود
hvMqttOk	الوسيط متصل
hvMqttAbsent	الوسيط غير متصل
hvRejectedEntries	مدخلات السجل المرفوضة
hvHaUrl	رابط Home Assistant
hvHaNote	loopback و10/8 و172.16/12 و192.168/16 و.local فقط؛ وترفض العقدة أي عنوان عام أو نطاق خارجي قبل إنشاء أي مقبس.
hvHaToken	رمز وصول طويل الأمد (Keychain)
hvMqttHost	مضيف MQTT
hvMqttHostPlaceholder	مثال: 192.168.1.20
hvMqttNote	الحدود نفسها للشبكة الخاصة؛ وتتحدث العقدة MQTT v3.1.1 بنفسها، دون طرف ثالث في الوسط.
hvMqttPassword	كلمة مرور MQTT (Keychain)
hvSecretSave	حفظ في Keychain
hvSecretStored	بيانات الاعتماد مخزنة مشفرة
hvMqttPort	منفذ MQTT
hvSecretFailed	لم تخزن بيانات الاعتماد
hvSecretEmpty	اكتب بيانات الاعتماد أولا
hvServerRequired	حدد خادم CalDAV أولا
hvCalDavId	معرف خادم CalDAV
hvCalDavIdNote	يجب أن يطابق خادما مدرجا بالفعل في مستند الإعدادات.
hvCalDavPassword	كلمة مرور CalDAV أو رمز التطبيق
hvCalDavPasswordNote	مرجع فقط مرة أخرى: لا تضع العقدة القيمة في ملف الإعدادات ولا في سطر سجل ولا في أي رد تقرأه هذه الصفحة.
hvEntitiesTitle	قائمة الكيانات المسموح بها
hvEntityAdd	إضافة كيان
hvEntityNote	الكيان غير المدرج هنا لا وجود له عند هذه العقدة. والأقفال وأجهزة الإنذار والصفارات والكاميرات والمكنسات تحتاج التأكيد الثاني حتى لو كانت مدرجة.
hvEntityEmpty	قائمة السماح فارغة، لذا يظهر الجسر متوقفا
hvEntityLimit	بلغت قائمة السماح سقفها
hvTargetsTitle	أهداف فحص الشبكة المحلية (اختياري)
hvTargetAdd	إضافة هدف
hvTargetNote	المضيف والمنفذ. محاولة TCP واحدة بمهلة 350 ms؛ وترفض العقدة أي عنوان عام وتحسبه ضمن الأهداف المرفوضة أعلاه.
hvTargetEmpty	لا هدف مدرج، لذا تفحص العقدة هذا Mac فقط
hvTargetLimit	بلغت قائمة الفحص سقفها
upTitle	التحديثات ذات التوقيع
upDesc	بيان HTTPS واحد يثبته المالك هو المصدر الوحيد للجلب؛ وتتجاهل العقدة أي توقيع سيئ أو إصدار غير أحدث دون بطاقة.
upCheck	التحقق من التحديثات
upChecking	قيد التحقق
upCheckFailed	فشل التحقق
upFound	يتوفر إصدار جديد
upUpToDate	لديك أحدث إصدار
upIgnored	تم التجاهل بهدوء
upFailed	فشل إجراء التحديث
upDone	تم
upBadgeReady	بانتظارك
upBadgeOn	التحديثات نشطة
upBadgeIncomplete	غير مكتمل
upBadgeOff	التحديثات متوقفة
upCurrent	الإصدار الحالي
upKey	مفتاح البيان
upLastCheck	آخر تحقق
upInstalled	مثبت
upPendingTitle	جاهز للتثبيت
upNoPending	لا إصدار ينتظر قرارا
upBuild	البناء
upReleased	صدر
upPackage	الحزمة
upSummary	ما الجديد
upApprove	تحديث الآن
upSnooze	ذكرني لاحقا
upConfirmAgain	انقر مرة أخرى للتأكيد
upRefused	مرفوض
upConfigTitle	مصدر التحديث (يهيئه المالك)
upSwitchNote	أنت توفر البيان والمفتاح معا؛ ولا تجلب العقدة مفتاحا من مضيف البيان ولا تتبع أي إعادة توجيه.
upEnabled	تمكين فحوص التحديث ذات التوقيع
upManifestURL	رابط البيان
upManifestNote	يجب أن يكون https على المنفذ 443 وبالمضيف الذي كتبته بالضبط؛ وترفض العقدة كل إعادة توجيه.
upPublicKey	المفتاح العام Ed25519 (base64url)
upKeyNote	مفتاح من 32 بايتا؛ وتظهر بصمته في الإحصاءات أعلاه ولا يستخدم التحقق سوى هذه القيمة.
upPackageHosts	مضيفات الحزم المسموح بها (مفصولة بفواصل)
upPackageNote	مضيف البيان مسموح دائما؛ أدرج فقط المضيفات الإضافية التي قد يشير إليها بيان ذو توقيع، مثل CDN.
upInterval	فترة الفحص (دقائق)
upSnoozeHours	مدة التأجيل (ساعات)
upGateNote	الكشف تلقائي، أما التثبيت فليس كذلك: لا ينزل شيء قبل أن تضغط تحديث الآن، وتفحص العقدة الحزمة المنزلة من حيث الحجم وSHA-256 قبل أن يفتحها macOS.
dcFeedTitle	أحدث العناصر
dcEmpty	لا عناصر بعد؛ اضغط تحديث
dcRefresh	تحديث الآن
dcRefreshing	قيد التحديث
dcRefreshFailed	فشل التحديث
dcRefreshNote	تحمل البطاقة فهرسا قابلا للقراءة؛ والحمولة المذيلة بالتوقيع هي feed.json، وتسلمها العقدة في الجلسة المشفرة نفسها وتكتبها في سجل التدقيق المحلي.
dcConfigTitle	إعدادات مجمع المحتوى
dcSwitchNote	متوقف افتراضيا؛ وحتى بعد تشغيله يظهر متوقفا إلى أن يوجد مجلد أو تغذية أو مصدر MCP.
dcEnabled	تمكين مجمع Discover
dcBadgeOn	مجمع المحتوى نشط
dcBadgeOff	مجمع المحتوى متوقف
dcInterval	فترة التحديث (دقائق)
dcMaxItems	أقصى عدد عناصر في الدورة
dcFoldersTitle	المجلدات المحلية (نص فقط)
dcFolderAdd	إضافة مجلد
dcFolderNote	تقرأ العقدة ملفات النص العادي فقط داخل مجلد المستخدم الرئيسي؛ وتتجاوز الروابط الرمزية والملفات المفرطة الحجم والمجلدات المتداخلة بعمق زائد.
dcFolderEmpty	لم يضف مجلد
dcFolderLimit	بلغت قائمة المجلدات سقفها
dcFeedsTitle	تغذيات RSS / JSON (الشبكة الخاصة فقط)
dcFeedAdd	إضافة تغذية
dcFeedOn	نشط
dcFeedNote	ترفض العقدة العنوان العام بواسطة EdgeBoundary قبل إنشاء أي مقبس، ويظهر ذلك في حالة المصدر أدناه.
dcFeedEmpty	لم تضف تغذية
dcFeedLimit	بلغت قائمة التغذيات سقفها
dcMcpTitle	مصادر MCP للقراءة فقط
dcMcpAdd	إضافة مصدر MCP
dcMcpNote	أدوات القراءة فقط؛ ولا يشغل مجمع المحتوى أداة تغير الحالة أبدا.
dcMcpEmpty	لم يضف مصدر MCP
dcMcpLimit	بلغت قائمة MCP سقفها
dcSourcesTitle	حالة المصادر
dcSourcesIdle	لم يجر تشغيل بعد
dcSourcesNote	تكتب العقدة كل دورة في سجل التدقيق المحلي؛ ولا يزال التسليم يستخدم الجلسة المقترنة من طرف إلى طرف.
dcStatItems	العناصر
dcStatSources	المصادر
dcStatLastRun	آخر تشغيل
dcStatDelivered	آخر تسليم
dcKindFolder	مجلد
dcKindRSS	RSS / Atom
dcKindJSON	تغذية JSON
dcKindMCP	MCP
dcStateOk	سليم
dcStateRefused	مرفوض
geTitle	خريطة الذكاء العالمية (God's Eye View)
geDesc	برنامج طرف ثالث منفصل تثبته وتشغله على هذا Mac؛ ولا تتحقق هذه العقدة إلا من إصدار مثبت، وتطلقه على 127.0.0.1، وتسجل مدخل MCP المتحقق منه كأداة تبدأ بالقراءة.
geStart	تشغيل
geStop	إيقاف
geHealth	فحص
geBadgeRunning	يعمل
geBadgeOn	نشط
geBadgeOff	متوقف
geStatNode	Node.js
geStatInstall	التثبيت
geStatPort	منفذ loopback
geStatHealth	السلامة
geRunning	يعمل
geStopped	متوقف
geAbsent	غائب
geUnverified	غير متحقق منه
geNoPath	غير مرتبط
geStatePath	مجلد التثبيت
geStateMode	الوضع
geStateProcess	العملية المحلية
geStateVerified	آخر تحقق
geStateError	آخر خطأ
geModeExisting	ربط تثبيت قائم
geModePinned	استنساخ إصدار مثبت
geMode	وضع التثبيت
geModeNote	يستنسخ الوضع المثبت التزاما واحدا بعد نقرة ويتطلب مفتاح التنزيل من الشبكة.
geMcpTitle	أدوات MCP
geMcpRegister	إعادة التسجيل
geMcpSync	مزامنة الأدوات
geMcpUnregister	إلغاء التسجيل
geMcpRegistered	مسجل
geMcpOff	غير مسجل
geToolsIdle	تظهر الأدوات هنا بعد التشغيل والمزامنة
geToolRead	قراءة فقط
geToolWrite	كتابة · موافقة
geConfigTitle	البرنامج والمنفذ (يهيئهما المالك)
geSwitch	تمكين God's Eye View
geSwitchNote	متوقف افتراضيا. احفظ المفتاح والمسارات أولا، ثم اضغط تشغيل؛ ولا تشغله هذه العقدة عند الإقلاع.
gePath	مجلد التثبيت
gePathPlaceholder	~/Tools/gods-eye-view
gePathNote	مسار مطلق أو يبدأ بـ ~؛ وترفض العقدة مجلدات النظام وKeychain وبيانات العقدة.
geVersion	الإصدار المثبت
geVersionNote	يجب أن يعلن package.json هذا الإصدار بالضبط وإلا رفضت العقدة التشغيل.
gePort	منفذ loopback
gePortNote	مرتبط بـ 127.0.0.1 فقط؛ وترفض العقدة أي منفذ مشغول.
geNodePath	ملف Node.js التنفيذي
geNodePlaceholder	الفراغ يعني الكشف التلقائي
geNodeNote	يتطلب Node.js 20 أو أحدث؛ والفراغ يستخدم node من PATH.
gePull	السماح باستنساخ مثبت لمرة واحدة
gePullNote	متوقف افتراضيا؛ والنقرة على تثبيت وحدها هي التي تطلب، ويجب أن يساوي HEAD التزام 40-hex.
geRepo	مستودع المصدر (https)
geRepoNote	بلا بيانات اعتماد ولا استعلام ولا جزء.
geRef	الوسم أو الفرع المثبت
geRefNote	يستخدم مع الالتزام؛ والوسم المتحرك لا يغير ما يعمل.
geCommit	الالتزام المثبت (40 hex)
geCommitNote	يجب أن يساويه HEAD للنسخة المستنسخة بالضبط.
geVerify	التحقق من التثبيت
geInstall	تثبيت / تحقق
geInstallNote	وضع التثبيت القائم يتحقق فقط؛ والوضع المثبت يستنسخ إلى مجلد مؤقت ولا يستبدل الهدف إلا بعد نجاح التحقق.
geCredTitle	تغذيات اختيارية (macOS Keychain)
geCredNote	تذهب القيم إلى Keychain فقط؛ وتحتفظ الإعدادات بمراجع تصبح متغيرات بيئة عند الإطلاق ولا تظهر أبدا في الصفحة أو سجل التدقيق أو أي لقطة.
geCredStore	حفظ في Keychain
geCredMissing	غير مخزنة
geSourceOn	تمرر إلى البرنامج المحلي عند الإطلاق
geCredEmpty	بيانات الاعتماد فارغة
geCredStored	خزنت في Keychain
geCredFailed	لم تخزن بيانات الاعتماد
geActionFailed	فشل الإجراء
geActionDone	مقبول
geSaveFirst	احفظ الإعدادات قبل التشغيل
dcStateFailed	فشل
dcStateOff	متوقف
dcLabel	التسمية
dcUrl	URL
dcKindField	النوع
dcServer	معرف الخادم
dcTool	الأداة
dcArgs	وسائط JSON
hvRemove	إزالة
asTitle	المساعد الخاص
asDesc	أذونات موحدة للموصلات وجداول زمنية محلية. كل كتابة تحتاج موافقة المالك على بطاقة في الهاتف أو في لوحة التحكم هذه، وتتحقق طبقة التنفيذ من الإيصال المذيل بالتوقيع.
asBadgeOn	نشط
asBadgeOff	متوقف
asBadgePending	قيد الانتظار
asStatPending	قيد الانتظار
asStatPendingNote	لا شيء ينفذ قبل الموافقة
asStatDrafts	المسودات
asStatDraftsNote	يبقى النص على هذا Mac
asStatConnectors	الموصلات النشطة
asStatConnectorsNote	قراءة أو اقتراح فقط
asStatMail	البريد
asMailReady	بيانات الاعتماد مخزنة
asMailMissing	بيانات الاعتماد مفقودة
asSwitchesTitle	الجداول المحلية
asSwitchNote	متوقف افتراضيا؛ احفظ ثم مكن. ويبقى الاختيار بعد إعادة التشغيل.
asMaster	المفتاح الرئيسي للمساعد
asBriefingSwitch	موجز خاص يومي
asPatrolSwitch	دورية أجهزة المنزل
asMailSwitch	فرز بريد للقراءة فقط
asBriefPreset	وقت سريع
asBriefHour	ساعة الموجز
asBriefHourNote	التوقيت المحلي، 0–23
asBriefMinute	دقيقة الموجز
asBriefMinuteNote	0–59
asPatrolInterval	فترة الدورية (دقائق)
asPatrolIntervalNote	5–1440 دقيقة
asPatrolOffline	حد انقطاع الاتصال (دقائق)
asPatrolOfflineNote	لا تقدم العقدة اقتراحا إلا بعد هذه المدة
asImapHost	مضيف IMAP
asImapHostNote	TLS ضمني فقط، المنفذ 993؛ بلا اكتشاف
asImapPort	منفذ IMAP
asSmtpHost	مضيف SMTP
asSmtpHostNote	TLS ضمني فقط، المنفذ 465؛ بلا فحص
asSmtpPort	منفذ SMTP
asPortNote	لا يستخدم سوى 993 و465
asMailUser	حساب البريد
asMailUserNote	للتسجيل فقط، ولا تسجله العقدة أبدا
asMailFrom	عنوان المرسل
asMailFromNote	حقل المرسل في مسودات الرد
asLookback	أيام الرجوع
asLookbackNote	1–14 يوما
asMaxMessages	الرسائل في الدورة
asMaxMessagesNote	1–30 رسالة
asBriefingNow	موجز الآن
asPatrolNow	دورية الآن
asMailNow	فرز البريد الآن
asSaveFirst	احفظ المساعد ومكنه أولا
asRunDone	تم
asRunFailed	فشل التشغيل
asConnectorsTitle	أذونات الموصلات
asConnectorsIdle	لم تجمع بعد
asConnectorsNote	القراءة تجمع، والاقتراح يصوغ مسودات؛ والكتابة تحتاج إيصالا ذا توقيع أولا.
asPermRead	قراءة
asPermPropose	اقتراح
asPermWrite	كتابة
asPermAdmin	إدارة
asKindCalendar	تقويم
asKindCalDav	CalDAV
asKindSmartHome	منزل ذكي
asKindMcp	MCP
asKindGodsEye	God's Eye View
asKindMail	بريد
asKindOther	أخرى
asMailCredsTitle	بيانات اعتماد البريد (مراجع Keychain)
asCredImap	كلمة مرور IMAP
asCredSmtp	كلمة مرور SMTP
asCredPlaceholder	كلمة مرور خاصة بالتطبيق
asCredStore	حفظ في Keychain
asCredStored	مخزنة
asCredMissing	مفقودة
asCredEmpty	أدخل كلمة المرور
asCredFailed	لم تخزن بيانات الاعتماد
asCredNote	تذهب القيمة إلى Keychain في macOS فقط؛ وتتضمن اللقطات وسجل التدقيق المرجع. احفظ المساعد ومكنه أولا.
asPendingTitle	الموافقات المعلقة
asPendingIdle	لا شيء بالانتظار
asTtl	المتبقي
asCancelAll	إلغاء كل المعلق
asPendingNote	تحمل البطاقات الهدف والخلاصة؛ ويصدر الإيصال على بطاقة الهاتف أو داخل هذه العقدة.
asAuditTitle	التدقيق المحلي (SQLite)
asAuditIdle	لا مدخلات بعد
asDecisionDone	تم التطبيق
asDecisionFailed	لم يطبق
asRepairsTitle	الأجهزة الحرجة وإجراءات الإصلاح
asRepairOn	نشط
asRepairsEmpty	لا جهاز حرج مسجل
asRepairsFull	بلغ الحد
asRepairAdd	إضافة قاعدة
asRepairsNote	الدورية للقراءة فقط؛ وتنفذ العقدة الإصلاح مرة واحدة، وبعد الموافقة فقط.
asInklingTitle	Inkling 2 Mini (محلي)
asInklingDesc	استدلال متعدد الوسائط ومنظم بصيغة JSON على الجهاز عبر 127.0.0.1 فقط. لا ترفق الأوزان ببرنامج التثبيت أبدا، وتبقى الصور على هذا Mac.
asInklingOff	متوقف
asInklingUnknown	لم يفحص
asInklingReady	جاهز
asInklingModelMissing	النموذج لم ينزل
asInklingRuntimeMissing	لا بيئة تشغيل محلية
asInklingRefused	نقطة النهاية مرفوضة
asInklingProbe	فحص بيئات التشغيل المحلية
asInklingEnable	تمكين Inkling 2 Mini المحلي
asInklingMultimodal	قراءة التذاكر متعددة الوسائط
asInklingJSON	استدلال JSON منظم
asInklingOllama	نقطة نهاية Ollama
asInklingMlx	نقطة نهاية MLX
asInklingEndpointNote	127.0.0.1 أو localhost أو [::1] فقط؛ وأي شيء آخر ترفضه العقدة دون أي طلب
asInklingModel	مرجع النموذج
asInklingModelNote	اسم النموذج داخل Ollama، مثل inkling-2-mini
asInklingTickets	مسارات التذاكر (مفصولة بفواصل)
asInklingTicketsNote	حتى 4، وكل مسار داخل مجلد مصرح به في مساحة العمل
asInklingRuntime	بيئة التشغيل
asInklingStats	JSON / وسائط / متدهور
asInklingLastUsed	آخر استخدام
asInklingNever	أبدا
asInklingPull	تنزيل محلي: 
asInklingNote	لا يقرأ النموذج ويقترح إلا؛ أما الإرسال أو كتابة التقويم أو التحكم بالمنزل فما زالت تحتاج إيصالا معتمدا من إنسان.
opTitle	العمليات والذاكرة المحلية
opDesc	الطبيب والاسترجاع العرضي ومذكرات الصوت ومراقب النظام. يبقى كل شيء على 127.0.0.1 وعلى الحسابات المهيأة بالفعل؛ ولا تزال الكتابات تحتاج إيصالا معتمدا من إنسان.
opDoctorRun	تشغيل فحص الحزمة الكامل
opDoctorNever	لم يجر تشغيل بعد
opDoctorIdle	استخدم الزر أعلاه؛ الناتج منقح ولا تقرأ العقدة أي نص رسالة.
opDoctorOk	سليم
opDoctorWarning	تحذير
opDoctorFailed	فشل
opDoctorSkipped	متجاوز
opHistoryTitle	الذاكرة العرضية المحلية (FTS5 مختومة)
opHistoryAsk	اسأل عن الماضي، مثلا: ما آخر فاتورة؟
opHistoryRun	اسأل السجل
opHistoryIndex	فهرسة مساحة العمل
opHistoryNote	العناوين والنصوص والمصادر مختومة بـ AES-GCM؛ ولا يرى فهرس النص الكامل إلا بصمات رموز HMAC. ولا تغادر أي بايتات هذا Mac.
opHistoryEmpty	لا مدخلات مفهرسة بعد؛ افهرس مساحة عمل أو شغل موجزا أولا.
opHistoryNoAnswer	لم يعثر على شيء ذي صلة
opQueryEmpty	أدخل سؤالا
opIndexDone	اكتملت الفهرسة
opVoiceTitle	مذكرات صوتية (على الجهاز)
opVoiceIdle	لا مذكرات صوتية بعد. ويصبح الصوت الوارد من الهاتف موافقات معلقة أولا.
opVoiceNote	التعرف على الكلام على الجهاز من Apple أو whisper.cpp على 127.0.0.1؛ ويبقى النص في الذاكرة حتى تكتبه موافقة.
opWatchTitle	مراقب النظام والتشغيل عند تسجيل الدخول
opWatchInstall	التشغيل عند تسجيل الدخول
opWatchUninstall	إزالة التشغيل عند تسجيل الدخول
opWatchCheck	فحص الآن
opWatchRefresh	تحديث الحالة
opWatchIdle	لا فحوص مسجلة بعد
opWatchNote	يستخدم LaunchAgent وسائط argv ثابتة عبر loopback؛ وتعاد التشغيلات غير المتوقعة بتباعد أسي متزايد، وتزال التكرارات في التنبيهات خلال 30 دقيقة وترسل إلى الهاتف.
opWatchInstalled	مثبت
opWatchAbsent	غير مثبت
rtTitle	وقت التشغيل الموحّد للتنفيذ
rtDesc	كل تنفيذ محرك قادم من الهاتف أو هذه الطرفية أو الوكلاء أو PAP يمر من هنا؛ الأجهزة الموثّقة وقرارات الثقة الصفرية وحالات الموافقة والإلغاء تُعرض تمامًا كما يبلّغ عنها وقت التشغيل.
rtRefresh	تحديث حالة التشغيل
rtStatActive	المهام النشطة
rtStatActiveNote	لم تنتهِ بعد
rtStatRunning	قيد التنفيذ
rtStatRunningNote	خانات المحرك المستخدمة
rtStatApproval	بانتظار الموافقة
rtStatApprovalNote	بطاقات الموافقة تنتظر على الهاتف
rtStatDenied	رفض الثقة الصفرية
rtStatDeniedNote	مرات رفض نقطة القرار
rtStatSessions	الجلسات الموثّقة
rtStatSessionsNote	جلسات أجهزة موثّقة
rtStatAudit	أحداث التدقيق
rtStatAuditNote	عدد الأحداث الأمنية المُهيكلة
rtTasksTitle	المهام النشطة
rtTasksEmpty	لا توجد مهمة نشطة الآن
rtRecentTitle	أحدث المنتهية
rtRecentEmpty	لا توجد مهمة منتهية بعد
rtNote	لا يأخذ وقت التشغيل عيّنات من CPU والذاكرة لكل مهمة، لذا لا تظهر أرقام استخدام هنا؛ الموافقات تتم على الهاتف، ونتيجة الإلغاء تعرض المرحلة التي أعادها وقت التشغيل فعليًا.
rtStateHelp	الحالة في سطر واحد: «في الانتظار / قيد التشغيل» يعني أن المهمة تتقدم على هذا الجهاز، و«بانتظار الموافقة» يعني أنها متوقفة على هاتفك حتى تؤكد.
rtPhaseHelp	الإلغاء في سطر واحد: بعد الضغط على إلغاء تنتقل المهمة عبر «طُلب الإلغاء ← جارٍ الإيقاف ← انتهى»، وإذا ظهر تحذير بأن الاستدلال الأساسي قد يبقى يعمل فهذا يعني أن النموذج داخل العملية لا يمكن إيقافه قسراً وأن مرحلة وقت التشغيل هي الحقيقة.
rtApprovalHelp	عدد الموافقات في سطر واحد: هو عدد المهام التي تنتظر تأكيدك على الهاتف الآن، ولا تتقدم من تلقاء نفسها دون تأكيد أو رفض.
rtCancel	إلغاء
rtUnavailable	تعذّرت قراءة حالة التشغيل
rtBadgeOff	غير مركّب
rtBadgeIdle	خامل
rtBadgeBusy	قيد التنفيذ
rtMayKeepRunning	قد يستمر الاستدلال الأساسي في العمل
rtStateCreated	أُنشئت
rtStateQueued	في الانتظار
rtStateAwaitingIdentity	بانتظار الهوية
rtStateAwaitingAuthorization	بانتظار التخويل
rtStateAwaitingApproval	بانتظار الموافقة
rtStateReady	جاهزة
rtStateRunning	قيد التنفيذ
rtStateCompleted	اكتملت
rtStateFailed	فشلت
rtStateCancelling	قيد الإلغاء
rtStateCancelled	أُلغيت
rtStateExpired	منتهية الصلاحية
rtOriginPhone	أمر الهاتف
rtOriginConsole	الطرفية المحلية
rtOriginSolo	خطة فردية
rtOriginPap	مهمة PAP
rtOriginAgent	مسار الوكلاء
rtPhaseRequested	طُلب الإلغاء
rtPhaseStopping	التنفيذ يتوقف
rtPhaseTerminated	انتهى التنفيذ
rtPhaseFailed	فشل الإلغاء
cmpTitle	منفّذ الحوسبة · مساحات معزولة
cmpDesc	مساحة عمل معزولة لكل مهمة: رمز القدرة هو المفتاح الوحيد وتُحرق المساحة مع المهمة؛ لا shell ولا Process، والقراءة لا تتجاوز المساحة.
cmpLangNote	تغطي هذه البطاقة ست لغات (en, zh, وzh-Hant المشتقة من zh، وpt-BR، وko، وar) وتعتمد اللغات الخمس عشرة الأخرى على الإنجليزية.
cmpBadgeOn	مفعّل
cmpBadgeOff	متوقف
cmpStatActive	مساحات نشطة
cmpStatActiveNote	قيد التنفيذ
cmpStatQueued	في الانتظار
cmpStatQueuedNote	بانتظار مقعد
cmpStatWorkers	المنفّذات
cmpStatWorkersNote	جاهزة
cmpStatZero	احتفاظ صفري
cmpStatZeroNote	يُطمس عند الانتهاء
cmpProbe	تحقق من المنفّذ
cmpRefresh	تحديث الحالة
cmpPurge	إزالة المخلفات
cmpProbeNote	يفحص التشخيص دورة حقيقية إنشاء ثم بصمة ثم محو ويوقّع الإيصال بمفتاح الخزنة.
cmpPolicyTitle	سياسة التنفيذ
cmpPolicyNote	متوقف افتراضيًا وتُكتب السياسة فورًا في config/settings.json. تتبع الحدود الفئة: 2 أو 4 متزامنة، و512 MiB أو 2 GiB لكل مساحة، و15 أو 60 دقيقة.
cmpSwitch	تفعيل منفّذ الحوسبة
cmpProfile	فئة الموارد
cmpProfilePersonal	عقدة شخصية
cmpProfileDedicated	عامل مخصص
cmpRetention	وضع الاحتفاظ الافتراضي
cmpRetainZero	احتفاظ صفري (طمس)
cmpRetainSession	حذف عند الانتهاء
cmpRetainRetained	الإبقاء على النتيجة
cmpWorkersTitle	حالة المنفّذات
cmpWorkersNote	يستخدم النموذج المحلي Ollama على 127.0.0.1 وتقبل الأتمتة أدوات MCP للقراءة فقط، وترفض أدوات الكتابة دون اقتراح.
cmpWorkerFile	مهمة ملفات
cmpWorkerModel	نموذج محلي
cmpWorkerAutomation	أتمتة (MCP للقراءة فقط)
cmpStateReady	جاهز
cmpStateOff	متوقف
cmpStateLightweight	وضع خفيف
cmpStateUnavailable	غير متاح
cmpJobsTitle	المهام والرموز
cmpJobsIdle	لا مهام مسجلة بعد
cmpJobsNote	يُخزَّن ملخص الرمز فقط، والانتهاء أو الإلغاء يبطله، والإكمال أو الفشل أو الإلغاء يسحب الوصول فورًا.
cmpStatusQueued	في الانتظار
cmpStatusRunning	قيد التنفيذ
cmpStatusCompleted	مكتملة
cmpStatusFailed	فشلت
cmpStatusCancelled	ملغاة
cmpJobTerminate	إنهاء ومحو
cmpJobToken	الرمز المتبقي
cmpJobFiles	ملفات
cmpErasureTitle	إيصالات المحو
cmpErasureNote	يغطي كل إيصال بصمة القائمة ويُوقَّع بـ HMAC-SHA256، ويُحفظ آخر 64 في ledger/compute.json.
cmpErasureIdle	لا إيصالات بعد
cmpErasureRemoved	محي
cmpErasureKept	محتفظ به
cmpProbeOk	نجح التشخيص
cmpProbeFailed	فشل التشخيص
cmpProbeNever	لا تشخيص بعد
cmpFailed	فشلت عملية الحوسبة
cmpTerminated	أُنهي ونُظف
cmpPolicySaved	حُفظت السياسة
alTitle	إدارة تصاريح الوكيل · الإصدار والإبطال
alDesc	أصدر تصاريح قصيرة الأجل محدودة المحركات لمضيفي وكلاء خارجيين مثل OpenClaw وLinger؛ لا يحتفظ العقد إلا ببصمة SHA-256، ويُعرض الرمز الصريح مرة واحدة عند الإصدار.
alBadgeOn	صادرة
alBadgeOff	متوقف
alStatActive	تصاريح سارية
alStatActiveNote	غير منتهية وغير مبطلة
alStatTotal	الإجمالي
alStatTotalNote	يشمل السجلات المنتهية
alStatRevoked	مبطلة
alStatRevokedNote	تسقط فورًا
alIssueTitle	إصدار تصريح جديد
alLabelField	التسمية
alTTLField	مدة الصلاحية
alTTL1h	ساعة واحدة
alTTL24h	24 ساعة
alEnginesField	المحركات المسموحة (allowed_engines)
alIssue	إصدار التصريح
alRevokeAll	إبطال الكل
alIssueNote	تُصدر التصاريح من هذه اللوحة المحلية فقط أو من أمر هاتفي معتمد؛ وتُرفض التصاريح المنتهية أو المبذلة أو الخارجة عن النطاق على نقطة المحركات بالرمز 403.
alTokenTitle	رمز لمرة واحدة (يُعرض مرة واحدة)
alTokenOnce	انسخه الآن؛ لا يحتفظ الخادم إلا ببصمة، ولن يظهر هذا الرمز مرة أخرى.
alListTitle	التصاريح الحالية
alListNote	الإبطال يسري فورًا: يزول السجل من الذاكرة ومن ledger/agent-leases.json، ويُرفض النداء التالي.
alEmpty	لا توجد تصاريح بعد
alStateActive	ساري
alStateExpired	منتهٍ
alStateRevoked	مبطل
alRevoke	إبطال
alExpiresIn	ينتهي بعد
alUsed	استُخدم
alLabelRequired	أعطِ التصريح تسمية
alEngineRequired	اختر محركًا مسموحًا واحدًا على الأقل
alFailed	فشلت عملية التصريح
wsTitle	مساحة عمل الوكيل · التسجيل والتصاريح والموافقات والمهام
wsDesc	مكان واحد من التسجيل والتصاريح حتى التنفيذ والإيصالات: كل إجراء يمر عبر المسار والسجلات الحقيقية، ولا تحفظ الصفحة أي إيصال أو رمز.
wsRefresh	تحديث مساحة العمل
wsIdentityNote	هوية التنفيذ: تستخدم عمليات القالب الوكيل وبصمة الجهاز ورمز الإيجار أعلاه؛ ويُعرض الرمز مرة واحدة فقط عند الإصدار.
wsExecAgentField	الوكيل المنفذ
wsFingerprintField	بصمة الجهاز
wsLeaseTokenField	رمز الإيجار
wsAgentTitle	التسجيل ودورة الحياة
wsAgentIdField	معرّف الوكيل
wsAgentNameField	اسم العرض
wsRegister	تسجيل الوكيل
wsRegisterNote	التسجيل مجرد قيد في السجل: القدرة على التنفيذ تأتي من التصريح، ولا يزال المسار يفحص كل بوابة.
wsAgentsTitle	الوكلاء
wsAgentsEmpty	لا يوجد وكلاء مسجلون بعد
wsApprovalsTitle	صندوق الموافقات
wsApprovalsEmpty	لا شيء ينتظر قرارًا
wsApprovalsNote	الموافقة تسجل إيصالًا على الخادم فقط؛ وعلى الطالب إعادة إرسال نفس requestId كي يسترد المسار الإيصال ويواصل.
wsGrantIssueTitle	إصدار تصريح قدرة
wsGrantAgentField	الوكيل المستهدف
wsGrantFingerprintField	بصمة الجهاز المرتبطة
wsGrantLeaseField	معرّف الإيجار المرتبط
wsGrantRunsField	عمليات التشغيل في الساعة
wsEnginesField	المحركات المسموح بها
wsToolsField	الأدوات المسموح بها (من القوالب المتاحة)
wsGrantIssue	إصدار التصريح
wsGrantNote	الأدوات الخطرة تفرض موافقة المالك؛ وترتفع نسخة التصريح عند كل إصدار أو إلغاء، فتموت الإيصالات القديمة فورًا.
wsGrantsTitle	التصاريح
wsGrantsEmpty	لم يصدر أي تصريح بعد
wsGrantsNote	الإلغاء فوري: يرفض تقييم القدرة التالي.
wsTasksTitle	مركز المهام
wsTasksEmpty	لا توجد سجلات مهام بعد
wsTasksNote	عرض للقراءة فقط؛ المهام غير المنتهية التي تركها تشغيل سابق تُعلَّم لقرار صريح من المشغّل.
wsTemplatesTitle	قوالب المهام
wsTemplatesEmpty	لا قوالب متاحة
wsTemplatesNote	القالب يملأ نموذجًا فقط؛ ولا يزال التنفيذ يمر عبر الإيجار والقدرة والموافقة والإيصال.
wsLoaded	تم تحديث مساحة العمل
wsFailed	فشل إجراء مساحة العمل
wsBadgePending	قيد الانتظار
wsBadgeReady	مساحة العمل جاهزة
wsStatAgents	الوكلاء
wsStatAgentsNote	سجلات مسجلة في السجل
wsStatGrants	تصاريح سارية
wsStatGrantsNote	تصاريح غير ملغاة
wsStatPending	قيد الانتظار
wsStatPendingNote	بانتظار المالك
wsStatTasks	مهام مفتوحة
wsStatTasksNote	تتضمن علامات الحاجة إلى انتباه
wsStatusActive	نشط
wsStatusSuspended	معلّق
wsStatusRevoked	ملغى
wsSuspend	تعليق
wsActivate	إعادة تنشيط
wsRevoke	إلغاء
wsGrantsCount	تصاريح
wsRegisterRequired	معرّف الوكيل والاسم مطلوبان
wsGrantIdentityRequired	الوكيل والبصمة ومعرّف الإيجار مطلوبة
wsGrantScopeRequired	اختر محركًا أو أداة واحدة على الأقل
wsRun	تشغيل
wsArgRequired	هذه الوسيطة مطلوبة
wsExecIdentityRequired	املأ الوكيل المنفذ والبصمة أولًا
wsNoLeaseToken	أصدر إيجارًا والصق رمزه في هوية التنفيذ أولًا
wsApprovalNeeded	في قائمة انتظار موافقة المالك
wsExecDone	اكتمل التشغيل
wsDeduplicated	إعادة تشغيل لا متكررة: أُعيد الإيصال الأصلي ولم يُعد التنفيذ
wsStateQueued	في قائمة الانتظار
wsStateWaiting	بانتظار الموافقة
wsStateRunning	قيد التشغيل
wsStateSucceeded	نجح
wsStateFailed	فشل
wsStateCancelled	أُلغي
wsStateTimedOut	انتهت المهلة
wsNeedsAttention	يحتاج إلى انتباه
wsRiskSensitive	محفوف بالمخاطر
wsRiskReadOnly	للقراءة فقط
wsApprove	موافقة
wsTaskLink	المهمة المرتبطة
wsDeny	رفض
wsExpiresTag	ينتهي
hbTitle	فحص عتاد الجهاز والقياس الفعلي للأداء
hbDesc	نقرة واحدة تفحص Ollama على 127.0.0.1:11434 والنموذج المحلي المضبوط، وتسجل الشريحة الحقيقية والذاكرة الموحدة والكمون المقاس في تقرير يحمل measured_on_device.
hbSelfcheck	فحص النموذج الذاتي
hbBenchmark	تشغيل القياس
hbBadgeRunning	قيد التشغيل
hbBadgeMeasured	مقيس
hbBadgeIdle	لم يُفحص
hbBadgeOff	متوقف
hbStatReachable	متاح
hbStatReachableNote	فحص الالتفاف المحلي فقط
hbStatModel	النموذج
hbStatModelNote	مثبت يعني جاهز
hbStatLatency	أفضل كمون
hbStatLatencyNote	مللي ثانية مقاسة
hbStatMemory	الذاكرة المقيمة
hbStatMemoryNote	بحسب الخادم الخفي
hbReachable	متاح
hbUnreachable	غير متاح
hbInstalled	مثبت
hbMissing	غير مثبت
hbNoTokens	لا يحصي الرموز
hbNoReport	لا يوجد تقرير بعد؛ شغّل الفحص الذاتي أولًا
hbGeneratedAt	أُنشئ في
hbRunningBench	القياس قيد التنفيذ؛ قد يستغرق دقيقة
hbRunningCheck	جارٍ فحص النموذج المحلي
hbMarkdownTitle	تقرير Markdown
hbExportNote	يحمل التقرير measured_on_device: true؛ ويُدرج التقدير منفصلًا ولا يختلط بالأعمدة المقاسة.
hbFailed	فشل الفحص أو القياس
dlTitle	محو البيانات العامة (امتداد ⁨Delistd⁩ الاختياري)
dlDesc	افحص وسطاء البيانات العامة وقدّم طلبات حذف ⁨GDPR/CCPA⁩ عبر أداة ⁨delistd⁩ مفتوحة المصدر برخصة ⁨MIT⁩ التي تنصّبها بنفسك على هذا الـ⁨Mac⁩؛ لا يخزّن ⁨Mac Node⁩ اسمك أو رقم هاتفك، وكل إرسال خارجي يتطلب موافقة الهاتف.
dlBadgeOn	مفعّل
dlBadgeOff	متوقف
dlBadgeMissing	غير مثبّت
dlStatInstalled	مثبّت محليًا
dlStatInstalledNote	مسارات مطلقة ثابتة فقط
dlStatPending	إرسالات معلّقة
dlStatPendingNote	موافقة هاتف لكل إرسال
dlStatApproval	الموافقة
dlStatApprovalNote	مقفلة دائمًا
dlStatAuto	إرسال جماعي تلقائي
dlStatAutoNote	غير موجود
dlPolicyTitle	سياسة الموصل
dlSwitch	تفعيل موصل ⁨Delistd⁩
dlSwitchNote	متوقف افتراضيًا؛ لا يُكتب سجل ⁨MCP⁩ إلا عند تثبيت ⁨delistd⁩ على هذا الـ⁨Mac⁩ وتفعيله يدويًا، ولا تبدأ أي عملية دائمة.
dlApprovalLocked	الإرسال الخارجي يتطلب دائمًا موافقة الهاتف (لا يمكن إيقافها)
dlPathLabel	مسار الملف التنفيذي (اختياري)
dlPathNote	اتركه فارغًا لفحص مسارات ⁨go/bin⁩ و⁨.local/bin⁩ و⁨Homebrew⁩
dlDetect	إعادة الكشف
dlToolsTitle	تصنيف الأدوات
dlTierRead	قراءة
dlTierWrite	إرسال خارجي
dlTierNote	تُنفَّذ ⁨scan_brokers⁩ و⁨check_removal_status⁩ كقراءة؛ و⁨send_gdpr_ccpa_request⁩ و⁨submit_optout_form⁩ تصبح دائمًا عروضًا معلّقة، والأدوات غير المعروفة تُرفض كتابةً.
dlSaved	تم الحفظ
dlFailed	فشل إجراء ⁨Delistd⁩
dlNotInstalled	لم يتم العثور على ⁨delistd⁩؛ ثبّته أولًا
dlLangNote	تغطي هذه البطاقة ستة كتالوجات (⁨en⁩، ⁨zh⁩، ⁨zh-Hant⁩ مشتق من ⁨zh⁩، ⁨pt-BR⁩، ⁨ko⁩، ⁨ar⁩) وتعود اللغات الخمس عشرة الأخرى إلى الإنجليزية.
cvTitle	الرؤية والأمن الخاصان (امتداد Frigate / cctvQL الاختياري)
cvDesc	اربط صحة الكاميرات المصرح بها ونص أحداثها عبر خدمة cctvQL مفتوحة المصدر التي تثبتها بنفسك؛ الصور والمقاطع وحركات PTZ تحتاج موافقة هاتف واحدة لكل مرة، والتعرف الحيوي معطل نهائيا في الإصدار الأول، والفيديو الخام لا يغادر الشبكة المحلية.
cvBadgeOn	مفعّل
cvBadgeOff	متوقف
cvBadgeMissing	cctvQL غير موجود
cvStatCameras	الكاميرات المصرح بها
cvStatCamerasNote	الأسماء في قائمة السماح
cvStatPending	إجراءات معلّقة
cvStatPendingNote	موافقة هاتف واحدة لكل مرة
cvStatApproval	الموافقة
cvStatApprovalNote	مقفلة دائما على التشغيل
cvStatBio	التعرف الحيوي
cvStatBioNote	معطل نهائيا في الإصدار الأول
cvPolicyTitle	سياسة الموصل
cvSwitch	تفعيل موصل Frigate / cctvQL
cvSwitchNote	متوقف افتراضيا؛ الفحص مجرد stat ولا يشغّل عملية ولا يتصل بالشبكة؛ التفعيل يكتب تسجيل MCP واحدا فقط.
cvApprovalLocked	الصور والمقاطع وPTZ تتطلب دائما موافقة الهاتف (مقفلة على التشغيل)
cvEndpointLabel	نقطة نهاية MCP عبر الاسترجاع المحلي
cvEndpointNote	يُقبل فقط عنوان الاسترجاع 127.0.0.1؛ اتركه فارغا لاستخدام ملف stdio المحلي
cvFrigateLabel	عنوان Frigate في الشبكة المحلية
cvFrigateNote	النطاقات الخاصة فقط مثل 192.168.x.x؛ لا يتصل بها هذا العقد أبدا، بل يمررها إلى cctvql فقط.
cvCamerasLabel	قائمة الكاميرات المصرح بها
cvCamerasNote	اسم واحد في كل سطر (حروف وأرقام ونقطة وشرطة سفلية وشرطة)، بحد أقصى 32؛ الفراغ يرفض كل استدعاء مرتبط بكاميرا.
cvPtzLabel	السماح بالتحكم PTZ (allow_ptz)
cvPtzNote	متوقف افتراضيا؛ ويظل point_camera بحاجة إلى موافقة لكل مرة.
cvDetect	إعادة الكشف
cvSave	حفظ السياسة
cvRevokeAll	سحب إذن كل الكاميرات
cvToolsTitle	مستويات الأدوات
cvTierRead	قراءة
cvTierAsk	موافقة
cvTierNote	أدوات القراءة الخمس تعمل ضمن قائمة الكاميرات وتُغلّف عبر ToolOutputSanitizer؛ أما latest_snapshot وread_clip وpoint_camera فتصبح دائما موافقات معلّقة؛ والأدوات غير المعلنة تُرفض ككتابة.
cvSaved	تم الحفظ
cvFailed	فشل إجراء موصل الرؤية
cvNotReady	cctvQL غير موجود؛ ثبّته وفق الإرشادات أولا
cvRevoked	أزيلت أذونات الكاميرا وأُبطلت بطاقاتها المعلّقة
cvLangNote	تغطي هذه البطاقة ستة كتالوجات (⁨en⁩، ⁨zh⁩، ⁨zh-Hant⁩ مشتق من ⁨zh⁩، ⁨pt-BR⁩، ⁨ko⁩، ⁨ar⁩) وتعود اللغات الخمس عشرة الأخرى إلى الإنجليزية.
imTitle	جسور IM الخارجية الرسمية (Telegram / WhatsApp / WeCom)
imDesc	اربط Telegram Bot API و WhatsApp Cloud API و WeCom عبر نقاط النهاية الرسمية. الثلاثة متوقفة افتراضيًا؛ يُنقّى نص الوارد ويُعلَّم غير موثوق قبل وصوله إلى هاتفك، وكل إرسال ينتظر بطاقة موافقة.
imBadgeOn	مفعّل
imBadgeOff	متوقف
imStatPlatforms	المنصات المفعّلة
imStatPlatformsNote	من أصل ثلاث
imStatPending	رسائل بانتظار الموافقة
imStatPendingNote	موافقة واحدة على الهاتف لكل إرسال
imStatApproval	الموافقة
imStatApprovalNote	مقفلة دائمًا
imPolicyTitle	سياسة الجسر
imSecretLabel	بيانات الاعتماد الرسمية
imSecretPlaceholder	ألصق الرمز أو السر هنا
imSaveCredential	حفظ في Keychain
imAccountLabel	معرّف الحساب
imAccountNote	معرّف رقم الهاتف في WhatsApp أو CorpID في WeCom؛ وTelegram لا يحتاج إليه
imAgentLabel	معرّف الوكيل في WeCom
imAgentNote	أرقام فقط
imConversationLabel	المحادثة الافتراضية
imConversationNote	اختياري؛ بطاقة الإرسال تعرض دائمًا المحادثة الفعلية
imSaveFields	حفظ الحقول
imEnable	تفعيل
imDisable	إيقاف
imTest	اختبار الاتصال
imRefresh	تحديث
imSwitchNote	متوقف افتراضيًا: لا استطلاع ولا تحليل Webhook ولا إرسال حتى يتم تفعيل منصة. التفعيل يضيف نطاقها الرسمي إلى قائمة الشبكة، وكل إرسال يبقى بطاقة موافقة لمرة واحدة.
imApprovalLocked	كل إرسال يحتاج موافقة واحدة من الهاتف (مقفل)
imSaved	تم الحفظ
imFailed	فشل إجراء جسر IM
imLangNote	تغطي هذه البطاقة ستة كتالوجات (⁨en⁩، ⁨zh⁩، ⁨zh-Hant⁩ مشتق من ⁨zh⁩، ⁨pt-BR⁩، ⁨ko⁩، ⁨ar⁩) وتعود اللغات الخمس عشرة الأخرى إلى الإنجليزية.
gvTitle	الأجهزة والقدرات · سياسة الموارد
gvDesc	تُسجَّل الجسور الخمسة في دليل قدرات واحد؛ وتتطلب الكاميرا والميكروفون والموقع وعمليات كتابة المنزل موافقة لكل استخدام افتراضيًا، وتبقى قوائم الملفات والأوامر والشبكة مستقلة.
gvDevicesTitle	الأجهزة المسجَّلة
gvPendingTitle	الموافقات المعلّقة
gvPolicyTitle	قوائم السماح للموارد
gvFileTitle	نطاق الملفات (مسار مطلق واحد في كل سطر)
gvCommandTitle	بادئات الأوامر (واحد في كل سطر)
gvNetworkTitle	نطاقات الشبكة (نطاق واحد في كل سطر، مع دعم أحرف البدل)
gvSave	حفظ القوائم
gvApprove	موافقة
gvReject	رفض
gvRevoke	إلغاء
gvNoDevices	لا يوجد جسر مسجَّل بعد
gvNoPending	لا توجد موافقة معلّقة
gvAllow	سماح
gvAsk	اسأل في كل مرة
gvDeny	منع
gvSensitive	حساس
gvSummaryNote	يحمل إطار ملخص القدرات المعرّفات والسياسة فقط، دون تسميات أو أسماء مضيفين أو مسارات ملفات.
gvRowsHint	واحد في كل سطر
gvRegistryNote	تسري التغييرات فورًا؛ وإلغاء القدرة يلغي كل البطاقات المعلّقة الخاصة بها.
gvPolicyNote	يُرفض تركيب الصدفة ورفع الصلاحيات وحذف أدلة النظام فورًا دون بطاقة موافقة.
gvSaved	تم الحفظ
gvFailed	فشل الإجراء
suTitle	تحديث تلقائي موقَّع
suDesc	يتم التحقق من appcast وحزمة التحديث بواسطة Sparkle مقابل مفتاح Ed25519 المضمَّن في الحزمة، ولا يُجلب التحديث إلا من مصدر https؛ ما يظهر أدناه هو حالة العقدة الفعلية.
suCheck	التحقق من التحديثات
suForce	فرض التثبيت
suPolicyManual	يدوي (افتراضي)
suPolicySecurity	تصحيحات الأمان فقط
suPolicyAuto	تلقائي بالكامل
suPolicyNote	تُحفظ السياسات الثلاث في settings.json؛ وفي كل سياسة يُرفض التثبيت عند فشل التحقق من التوقيع، وتُؤجَّل إعادة التشغيل ما دامت المهام لم تنتهِ.
suAuditIdle	لا توجد أحداث تدقيق تحديث بعد
suBoundary	الحد الصادق: تُثبت هذه البطاقة أن الإطار موصول وأن اختبارات التوقيع تنجح؛ أما التحديث الموقَّع والموثَّق عبر الإنترنت فلم يُتحقق منه بعد.
suUnavailable	غير متاح
suRefused	مرفوض
suBadgeOn	مُركَّب
suBadgeOff	غير مهيأ
suVersion	الإصدار
suBuild	بناء
suPolicy	السياسة
suTasks	المهام النشطة
suRunning	قيد التشغيل
suAwaiting	بانتظار الموافقة
suLastCheck	آخر تحقق
suDeferred	تأجَّل التثبيت حتى ينتهي الطابور
suIdle	لا تثبيت مؤجَّل
suPending	الإصدار المعلَّق
suFeed	المصدر
suChecking	جارٍ التحقق…
suCheckStarted	بدأ تحقق واحد من التحديث
suCheckFailed	فشل التحقق من التحديث
suPolicySaved	حُفظت سياسة التحديث
suPolicyFailed	فشل حفظ سياسة التحديث
suForceArmed	سُجِّل التثبيت القسري وسُمح بإعادة التشغيل
suForceFailed	فشل التثبيت القسري
obTitle	حالة جاهزية الاستخدام الفوري
obDesc	لا حاجة لأي أوامر طرفية عند التشغيل الأول: هوية العقدة والمنفذ المرتبط والقدرات الجاهزة أدناه. لا تُنزَّل حزم النماذج الاختيارية إلا بعد موافقتك.
obReady	قدرات جاهزة (بدون تنزيل)
obOptional	حزم نماذج اختيارية
obPairing	رمز QR للاقتران لهذا الـ Mac
obRegenerate	تحديث
obBoundary	وحدة التحكم تستمع إلى 127.0.0.1 فقط؛ العمليات عالية الخطورة تتطلب تأكيد المالك (Sentinel fail-closed).
obBadgeReady	جاهز
obBadgeIncomplete	الإعداد الأولي غير مكتمل
obUnavailable	غير متاح
obNoteDone	اكتمل الإعداد الأولي
obNoteSkipped	تم تخطي الإعداد الأولي؛ أعد فتحه من شريط القوائم
obNotePending	الإعداد الأولي غير مكتمل بعد؛ تابع من شريط القوائم أو النافذة الأصلية
obIdentitySource	مصدر الهوية
obIdentityKeychain	سلسلة مفاتيح macOS (Keychain)
obIdentityFile	ملف محلي (Keychain غير متاح)
obPort	منفذ وحدة التحكم
obLocalOnly	الوضع الخاص المحلي
obChip	الشريحة
obMemory	الذاكرة
obDisk	القرص المتاح
obTier	الفئة الموصى بها
obNoQR	رمز QR ليس جاهزًا بعد
chChannelNeeded	املأ القناة أولاً
chIngestTitle	استيراد فيديو خارجي
chIngestHelp	يدعم .mp4/.mov/.m4v/.mkv/.webm/.avi: الحاويات القياسية بترميز H.264/HEVC + AAC تُعيد التغليف دون خسارة خلال ثوانٍ؛ أما الترميزات الأخرى فتمر عبر ترميز عتاد VideoToolbox والترميز المحمول المثالي وتوقيع Ed25519.
chIngestPick	اختر ملف فيديو
chIngestDrop	أو أسقط مقطع فيديو هنا (اختيار أو سحب وإفلات)
chIngestCoverLabel	ثانية إطار الغلاف (فارغ = تلقائي)
chIngestUnsupported	ملفات الفيديو المدعومة فقط هي mp4 و mov و m4v و mkv و webm و avi
chIngestUploading	جارٍ الرفع
chIngestUploaded	تم الاستيراد والنشر
chIngestFailed	فشل استيراد الفيديو الخارجي
chWatchTitle	مجلد مراقبة الفيديو (بدون نسخ)
chWatchHelp	أدخل مسار مجلد محلي لمنح إشارة مرجعية محمية النطاق؛ تُكتشف الفيديوهات الجديدة في مكانها وتُوقَّع بـ Ed25519 وتُضاف إلى القناة دون نسخ إلى قرص النظام. يُمسح كل 15 ثانية.
chWatchPathLabel	مسار مجلد المراقبة
chWatchSet	ربط مجلد المراقبة
chWatchScan	امسح الآن
chWatchClear	إلغاء ربط مجلد المراقبة
chWatchLinked	تم ربط مجلد المراقبة
chWatchScanned	تم مسح مجلد المراقبة
chWatchCleared	تم إلغاء ربط مجلد المراقبة
chWatchNeedPath	أدخل أولاً مسارًا مطلقًا لمجلد محلي
chWatchBadge	مراقب
chDirectTitle	الاتصال المباشر P2P وإخفاء المرحّل
chDirectHelp	المرحّل أولاً افتراضيًا: تمر المساعدة بين الشبكات بالشيفرة عبر مرحّل POPOPX المشفر فقط ولا تكشف عناوين IP العامة الحقيقية لأي DHT عامة أو عقد غير موثقة؛ ويعمل Cabin على شبكة Wi-Fi المحلية نفسها اتصالاً قريبًا. لا تُقبل المرايا العامة المباشرة إلا بعد تفعيل السماح بتسريع الاتصال المباشر العام.
chDirectLabel	السماح بتسريع الاتصال المباشر العام
chDirectOn	مفعّل
chDirectOff	معطّل
chDirectSave	حفظ مفتاح الاتصال المباشر
chDirectSaved	تم تحديث سياسة الاتصال المباشر
chDirectStateDefault	المرحّل أولاً (عناوين IP العامة مخفية)
chDirectStateOn	تسريع الاتصال المباشر العام مسموح
tipTitle	استلام الإكراميات
tipDesc	عند التفعيل، يمكن للزوار إرسال الإكراميات إليك مباشرة، وتصل الأموال تلقائيًا إلى محفظة الاستلام التي تحددها دون أي إعداد إضافي.
tipPrivacyNote	تُحفظ سجلات الدفع وإعداداته في مكان آمن على هذا الـ Mac فقط، ولا تعرض الشاشة عنوان محفظتك كاملًا أو تفاصيلك الخاصة.
tipStep1Title	الخطوة 1 · تفعيل استلام المدفوعات
tipStep1Help	اضغط على الزر أدناه وسيهيئ النظام بيئة دفع آمنة تلقائيًا دون أي إعداد يدوي.
tipQuickStart	تفعيل استلام الإكراميات
tipStagePreparing	جارٍ تجهيز بيئة دفع آمنة…
tipStageActivating	جارٍ تفعيل قناة الدفع…
tipStageReady	جاهز
tipStageFailed	تعذر التفعيل. يرجى المحاولة مرة أخرى
tipAdminPromptTitle	تأكيد سريع واحد
tipAdminPrompt	أدخل كلمة سر الدخول إلى الـ Mac في نافذة النظام لتفويض بيئة الدفع الآمنة
tipAdminWaiting	سيكمل النظام تلقائيًا، ولا يلزم أي إجراء آخر.
tipReadyTitle	استلام المدفوعات مفعّل
tipReadyHelp	بيئة الدفع جاهزة. الآن أعد محفظة الاستلام لتبدأ في استقبال الإكراميات.
tipStep2Title	الخطوة 2 · إعداد محفظة الاستلام
tipStep2Help	اختر العملات التي تريد استلامها، وأدخل عنوان محفظتك، ثم اضغط حفظ.
tipStep2Locked	أكمل الخطوة 1 أولًا لتفعيل استلام المدفوعات.
tipStep2Available	بعد إعداد محفظتك، تذهب الإكراميات إليها تلقائيًا.
tipCoinsLabel	العملات المقبولة
tipAddrPlaceholder	أدخل عنوان محفظة الاستلام
tipAutoCollectNote	التحويل التلقائي إلى محفظتك مفعّل افتراضيًا، لذا تنتقل الإكراميات المستلمة إلى محفظتك تلقائيًا.
tipSaveAndStart	حفظ وبدء الاستلام
tipDefaultLimitNote	هذه هي المبالغ الافتراضية للتحويل التلقائي، ولا يلزم تغييرها عادة.
tipAdvanced	الإعدادات المتقدمة
tipLimitLabel	مبلغ التحويل التلقائي
tipLimitPlaceholder	مبلغ التحويل التلقائي
tipAdvancedService	إدارة خدمة الدفع
tipPause	إيقاف استلام المدفوعات مؤقتًا
tipResume	استئناف استلام المدفوعات
tipRestart	إعادة تشغيل استلام المدفوعات
tipSelfCheck	التحقق من حالة الدفع
tipRefresh	تحديث
tipDashboardTitle	لوحة استلام مدفوعاتي
tipStatStatus	حالة الدفع
tipStatPaid	عدد المدفوعات المكتملة
tipStatVolume	إجمالي المبالغ المستلمة
tipStatPendingNote	بانتظار / جزئي
tipStatDeliveredNote	الإيصالات المرسلة
tipRunning	يستقبل المدفوعات
tipStopped	متوقف مؤقتًا
tipUninitialized	غير مفعّل
tipUnavailableShort	غير متاح حاليًا
tipUnavailable	استلام الإكراميات غير جاهز بعد. يرجى المحاولة مرة أخرى بعد قليل.
tipConfigured	تم الإعداد
tipNotConfigured	بانتظار الإعداد
tipRecentTitle	مدفوعات الإكراميات الأخيرة
tipCollect	السحب الآن إلى محفظتي
tipPoll	مزامنة أحدث المبالغ المستلمة
tipColTime	الوقت
tipColCoin	العملة
tipColAmount	المبلغ
tipColStatus	حالة الدفع
tipColDelivery	حالة الإيصال
tipRecentEmpty	لا توجد مدفوعات إكراميات بعد.
tipOrderUnpaid	بانتظار الدفع
tipOrderPartial	مستلم جزئيًا
tipOrderPaid	تم الاستلام
tipOrderExpired	منتهي الصلاحية
tipDeliveryNone	لا يلزم الإرسال
tipDeliveryPending	جارٍ التحضير للإرسال
tipDeliveryDelivered	تم الإرسال
tipDeliveryFailed	لم يُرسل
tipCollectRowOk	تم قبول السحب
tipCollectRowFailed	السحب غير متاح حاليًا
tipCollectDone	تم إرسال طلب السحب
tipCollectPartial	تعذر إكمال بعض عمليات السحب. يرجى المحاولة مرة أخرى بعد قليل.
tipPollDone	تمت مزامنة أحدث المبالغ المستلمة
tipCheckDone	تم التحقق من حالة الدفع
tipSaveStartDone	تم الحفظ ويمكنك الآن استلام المدفوعات
tipCoinsRequired	اختر عملة واحدة على الأقل.
tipAddressRequired	أدخل عنوان محفظة الاستلام.
tipWalletInvalid	عنوان المحفظة غير صحيح. يرجى التحقق والمحاولة مرة أخرى.
tipLimitInvalid	مبلغ التحويل التلقائي غير صحيح. يرجى التحقق والمحاولة مرة أخرى.
tipError	لم تكتمل العملية
tipErrorNetwork	الشبكة تعود تدريجيًا وسيعيد النظام المحاولة تلقائيًا
tipErrorInput	يرجى التحقق مما أدخلته والمحاولة مرة أخرى
tipErrorUnexpected	تعذر الإكمال الآن. يرجى المحاولة مرة أخرى بعد قليل.
tipSetupFailed	بيئة الدفع الآمنة غير جاهزة بعد. يرجى المحاولة مرة أخرى بعد قليل.
tipLifecycleDone	تم تحديث حالة الدفع
tipReadinessReady	قناة الدفع جاهزة
tipReadinessSyncing	جارٍ ربط قناة الدفع
tipReadinessOffline	قناة الدفع غير متاحة حاليًا
tipChecksEmpty	لا توجد عملات دفع للتحقق منها بعد.
tipCheckedAt	آخر تحقق
"""#
}
