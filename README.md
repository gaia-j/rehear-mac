<p align="center">
  <img src="docs/brand/rehear-app-icon-256.png" width="128" height="128" alt="Ícone do rehear.">
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/brand/rehear-logo-horizontal-off-white.svg">
    <img src="docs/brand/rehear-logo-horizontal-preto.svg" width="280" alt="rehear.">
  </picture>
</p>

<p align="center"><strong>Hear what just happened.</strong></p>

<p align="center">
  Português · <a href="README.en.md">English</a>
</p>

---

O som passa e não volta: uma frase importante numa chamada, uma ideia dita em voz alta,
um trecho de música numa live, um ruído que só aparece de vez em quando. Quando você
percebe que queria ter gravado, já passou.

O **rehear.** dá ao seu Mac uma memória curta para o som. Ele fica quieto na barra de
menus, guardando os últimos minutos do áudio do sistema e do microfone. Quando algo
merece ficar, um clique ou um atalho salva o que acabou de acontecer: os últimos 30
segundos, 1 minuto, 5 minutos ou tudo o que está no buffer. O que não for salvo
simplesmente expira.

- **Retroativo:** você decide o que guardar depois de ouvir, sem precisar apertar "gravar" antes.
- **Duas fontes, em sincronia:** áudio do sistema e microfone ficam em faixas separadas, alinhadas pelo mesmo relógio. Você exporta mixado ou separado, em M4A ou WAV.
- **Discreto:** só na barra de menus, sem ícone no Dock e com baixo consumo de CPU, memória e energia para ficar aberto o dia inteiro.
- **Privado:** tudo fica no seu Mac. Sem rede, sem conta e sem telemetria.
- **Nativo:** Swift 6, SwiftUI e frameworks da Apple:
  - **Core Audio Process Taps** para o sistema, sem driver virtual;
  - **AVAudioEngine** para o microfone.

  Sem dependências externas. Não captura vídeo nem imagens da tela.

## Sumário

- [Requisitos](#requisitos)
- [Compilar](#compilar)
- [Instalar](#instalar)
- [Assinatura e permissões estáveis](#assinatura-e-permissões-estáveis)
- [Permissões](#permissões)
- [Uso](#uso)
- [Arquitetura](#arquitetura)
- [Testes](#testes)
- [Estrutura do projeto](#estrutura-do-projeto)
- [Limitações conhecidas](#limitações-conhecidas)

## Requisitos

| | |
|---|---|
| Hardware | Mac com Apple Silicon (o projeto compila só para `arm64`) |
| Sistema | macOS 14.2 ou superior (primeira versão com a API de Process Taps) |
| Ferramentas | Xcode 16 ou superior (validado com Xcode 27.2 / Swift 6.4, SDK macOS 27.2) |

## Compilar

### Pelo Xcode

1. Abra `AudioReplay.xcodeproj`.
2. Em *Signing & Capabilities*, escolha o seu **Team** (veja [Assinatura](#assinatura-e-permissões-estáveis)).
3. Selecione o esquema **AudioReplay** e use ⌘R para rodar ou ⌘U para os testes.

### Pela linha de comando

Se `xcode-select` aponta para as Command Line Tools, use `DEVELOPER_DIR` ou rode
`sudo xcode-select -s /Applications/Xcode.app` uma vez.

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
```

```bash
xcodebuild -project AudioReplay.xcodeproj -scheme AudioReplay -configuration Release -derivedDataPath build/DerivedData build
```

```bash
xcodebuild -project AudioReplay.xcodeproj -scheme AudioReplay -derivedDataPath build/DerivedData test
```

O app fica em `build/DerivedData/Build/Products/Release/Rehear.app`.

## Instalar

1. Compile em **Release** (comando acima).
2. Copie o app para `/Applications`:

   ```bash
   cp -R build/DerivedData/Build/Products/Release/Rehear.app /Applications/
   ```

3. Abra o app em `/Applications`. O símbolo do rehear. (uma onda dentro de uma seta de retorno) aparece na barra de menus.
4. Para iniciar junto com o macOS, ative **Ajustes › Geral › Abrir ao iniciar sessão**. Isso usa `SMAppService.mainApp`. Se o macOS pedir aprovação, use o botão "Aprovar em Itens de Início…".

O registro de login aponta para o app no local em que ele está. Instale-o em
`/Applications` antes de ativar a opção.

## Assinatura e permissões estáveis

O projeto vem com assinatura *ad hoc* (`CODE_SIGN_IDENTITY = "-"`), para compilar em
qualquer máquina sem conta de desenvolvedor. O app já roda assim, com Hardened Runtime e
o entitlement `com.apple.security.device.audio-input`.

O TCC (o sistema de privacidade do macOS) associa permissões à assinatura. Com assinatura
ad hoc, **cada novo build pode pedir as permissões de novo**. Para uso diário:

- escolha seu *Team* (uma Apple ID gratuita serve) em *Signing & Capabilities*, ou
- passe `DEVELOPMENT_TEAM=SEU_TEAM_ID CODE_SIGN_IDENTITY="Apple Development"` ao `xcodebuild`.

Se as permissões ficarem num estado estranho durante o desenvolvimento, este comando zera
todas as permissões **deste app** (só do bundle id indicado):

```bash
tccutil reset All com.audioreplay.AudioReplay
```

Para distribuir para outras pessoas, use um certificado *Developer ID* e notarize o app.
O bundle id padrão é `com.audioreplay.AudioReplay` e pode ser alterado no projeto.

## Permissões

| Permissão | Quando é pedida | Onde mudar depois |
|---|---|---|
| **Gravação de áudio do sistema** (`NSAudioCaptureUsageDescription`) | Na primeira vez que a captura do tap começa | Ajustes do Sistema › Privacidade e Segurança › Gravação de Tela e Áudio do Sistema › *Apenas Áudio do Sistema* |
| **Microfone** (`NSMicrophoneUsageDescription`) | Na primeira captura do microfone (`AVCaptureDevice.requestAccess`) | Ajustes do Sistema › Privacidade e Segurança › Microfone |
| **Itens de início** | Ao ativar "Abrir ao iniciar sessão" | Ajustes do Sistema › Geral › Itens de Início |

Observações:

- Não existe API pública para *consultar* a permissão de áudio do sistema. Quando ela é negada, o tap continua funcionando, mas entrega silêncio. O rehear. mede o nível do sinal: depois de 2 minutos de silêncio total com a captura ativa, o menu mostra um aviso com atalho para os Ajustes.
- O estado da permissão do microfone é conferido de novo quando o menu ou os Ajustes abrem e quando o Mac acorda. Se ela for revogada, a captura do microfone para e o menu mostra "Sem permissão".
- Os atalhos globais usam `RegisterEventHotKey` (Carbon) e **não** precisam da permissão de Acessibilidade nem de Monitoramento de Entrada.
- Com o microfone em captura contínua, o macOS mostra o indicador laranja de microfone em uso o tempo todo. Isso é esperado. Desative o microfone em Ajustes › Áudio se quiser só o áudio do sistema.

## Uso

Clique no ícone da barra de menus para ver:

- se a captura está ligada e quanto áudio já está disponível no buffer (também aparece ao lado do ícone, como `4:32`);
- o estado e o nível de cada fonte (Sistema e Microfone);
- os botões **30 s · 1 min · 5 min · Tudo**, que salvam o trecho correspondente;
- o formato (M4A ou WAV) e o conteúdo da exportação: mixado, fontes separadas ou ambos.

Atalhos globais padrão (configuráveis em **Ajustes › Atalhos**):

| Ação | Atalho |
|---|---|
| Salvar últimos 30 s | ⌃⌥⌘1 |
| Salvar último 1 min | ⌃⌥⌘2 |
| Salvar últimos 5 min | ⌃⌥⌘3 |
| Salvar todo o buffer | ⌃⌥⌘0 |
| Pausar / retomar | (sem atalho) |

**Ao salvar, o áudio salvo sai do buffer.** Só ficam os últimos 3 segundos do trecho
salvo. Assim, o próximo salvamento não repete o que já foi guardado, mas também não começa
num corte seco: ele emenda com 3 s de sobreposição.

As gravações vão para `~/Music/rehear` (configurável), com nomes como
`rehear 2026-12-04 11-23-45 - Mix.m4a`, `... - Sistema.m4a` e `... - Microfone.m4a`.

### Ajustes

- **Duração do buffer**: de 30 s a 60 min.
- **Armazenamento**:
  - *Automático* (padrão): RAM para buffers de até 10 min, disco acima disso.
  - *RAM*.
  - *Disco*: arquivos temporários em `~/Library/Caches/com.audioreplay.AudioReplay/Sessions/`.
  - Consumo aproximado: cerca de 2,1 MB por minuto (192 + 96 kbps).
- **Microfone**: qual dispositivo usar ("Padrão do sistema" acompanha o padrão do macOS).
- **Volume** de cada fonte (0–200%), aplicado na exportação. Dá para ajustar depois de gravar.
- **Exportação**:
  - M4A: AAC 48 kHz, 192 kbps estéreo para Mix/Sistema e 96 kbps mono para o Microfone.
  - WAV: PCM 24 bits, 48 kHz.

## Arquitetura

```
 HAL IO thread (tempo real)           AVAudioEngine tap thread
 Process Tap → agregado privado        inputNode.installTap
          │ só memcpy                          │ só memcpy
          ▼                                    ▼
   ARRing (C, SPSC lock-free)          ARRing (C, SPSC lock-free)
          │  timestamps mach host              │  timestamps mach host
          ▼  (fila "pipeline.system")          ▼  (fila "pipeline.mic")
   ┌───────────────────────────────────────────────────────────┐
   │ timer de 1 s (com leeway) → drena o ring                  │
   │ → resample para 48 kHz (AVAudioConverter)                 │
   │ → correção de drift (duplica/descarta 1 amostra, preenche │
   │   lacunas com silêncio, reinicia o run em saltos grandes) │
   │ → AAC contínuo (192k estéreo / 96k mono)                  │
   │ → segmentos de 469 pacotes ≈ 10 s → expiração             │
   └───────────────────────────────────────────────────────────┘
          │ segmentos imutáveis (RAM ou arquivo na fila "writer")
          ▼
   Exportação (fila "export") — lê snapshots e nunca para a captura
   TimelineReader (decodifica sob demanda, com pré-roll) → mix + limitador
   → AVAudioFile (M4A/WAV)
```

- **Nada bloqueia as threads de áudio.** Os callbacks só copiam amostras para um ring buffer lock-free em C (`ARRingBuffer.c`, atômicos C11). Não alocam memória, não usam locks, não acessam disco e não codificam. Se o ring encher, o registro é descartado e contado.
- **Fontes independentes e sincronizadas.** Cada fonte tem seu próprio pipeline, codificador e segmentos. Dentro de um *run* (captura contínua), a amostra `k` corresponde ao instante `âncora + k/48000` no relógio monotônico `mach_absolute_time`, o mesmo usado por `AudioTimeStamp.mHostTime` e `AVAudioTime.hostTime`. Na exportação, cada fonte é posicionada pela sua âncora.
- **Correção de drift.** O erro "posição esperada pelo timestamp − amostras produzidas" é suavizado e corrigido com 1 amostra por bloco quando passa de 0,5 ms. Saltos acima de 50 ms viram silêncio (ou descarte de sobreposição). Saltos acima de 5 s abrem um novo run.
- **AAC sem emendas.** O codificador é contínuo durante todo o run, então os limites de segmento não geram silêncio de *priming*. A latência do codec é medida uma vez, com um impulso, e compensada. A decodificação no meio do buffer usa 3 pacotes de pré-roll.
- **Exportação não interrompe a captura.** Os segmentos são imutáveis. A exportação usa um snapshot, que inclui o segmento parcial, e roda na sua própria fila. Um segmento que expira durante a exportação só tem o arquivo apagado quando a última referência some.
- **Sem clipping.** Depois do ganho e da mixagem passa um limitador de pico (ataque instantâneo, release de 150 ms, teto de −1 dBFS), seguido de um *clamp*.
- **Eventos do sistema:**
  - Mudança do dispositivo de saída padrão ou do formato do tap: o tap e o agregado são recriados.
  - Mudança de configuração do `AVAudioEngine`, microfone desconectado ou reconectado, ou padrão de entrada alterado: o microfone é reiniciado.
  - Suspensão do Mac: a captura para antes de dormir e volta 1,5 s depois de acordar. O buffer é mantido.
- **Limpeza.** Cada execução usa uma pasta `Sessions/<uuid>` nova. Pastas de sessões anteriores (crash, *force quit*) são apagadas ao iniciar, e a pasta atual é apagada ao sair.

### Consumo de CPU, RAM e energia

O app foi pensado para ficar aberto o dia todo:

- **Poucos wake-ups**:
  - Os pipelines processam em lote uma vez por segundo, com timer de *leeway* de 300 ms.
  - O IOProc do agregado pede buffers de cerca de 2048 quadros. É uma configuração por cliente, então não afeta outros apps.
  - O tap do microfone usa blocos de ~100 ms.
- **Codificação em lote**: um único `AVAudioConverter` AAC por fonte, alimentado com blocos de até 2 s.
- **RAM previsível**:
  - O buffer guarda AAC, não PCM: ~21 MB para 10 min.
  - Acima de 10 min, o modo automático usa disco.
  - A exportação decodifica em streaming, em blocos de 64 k quadros.
- **UI econômica**:
  - O texto da barra de menus atualiza a cada 1 s só enquanto o buffer enche ou o menu está aberto. Depois, a cada 5 s, com tolerância.
  - Os medidores de nível só são publicados com a UI visível.
- **Resample só quando preciso**: se o dispositivo já está em 48 kHz, não há conversão.

## Testes

`AudioReplayTests` compila o núcleo (`AudioReplayCore/`) direto no bundle de testes. Não
precisa do app hospedeiro, então não aparece nenhum pedido de permissão. São 36 testes:

- **RingBufferTests**:
  - ida e volta estéreo, mono e intercalado;
  - downmix;
  - overflow com descarte contado;
  - integridade na volta do buffer (*wrap-around*);
  - produtor e consumidor concorrentes.
- **RollingBufferTests**:
  - segmentos de 10 s contíguos;
  - expiração;
  - redução do buffer;
  - modo disco (arquivos criados e apagados);
  - segmento expirado continua vivo enquanto é referenciado;
  - limpeza de sessões antigas;
  - medição da latência do codec.
- **SyncTests**:
  - fontes de 44,1 kHz e 48 kHz com inícios diferentes alinhadas em ±1 ms;
  - drift de +400 ppm e −250 ppm corrigido em 90 s;
  - lacuna de 700 ms preenchida mantendo o sincronismo;
  - decisões do corretor.
- **ExportTests**:
  - duração e formato M4A/WAV;
  - número de canais;
  - mix + separadas;
  - ausência de clipping com ganho de 2× em sinais de nível máximo;
  - ganhos aplicados;
  - continuidade entre segmentos;
  - exportação concorrente com a captura;
  - nomes únicos sem sobras temporárias.
- **DiscardAfterSaveTests**:
  - depois de salvar, só os últimos 3 s ficam no buffer;
  - o salvamento seguinte começa 3 s antes do fim do anterior;
  - o áudio da sobreposição fica alinhado no novo arquivo;
  - salvar duas vezes seguidas só traz a sobreposição;
  - exportar antes do limite de descarte falha.

## Estrutura do projeto

```
AudioReplay.xcodeproj        projeto (pastas sincronizadas do Xcode 16+) + esquema compartilhado
AudioReplay/App/             app: MenuBarExtra, Ajustes, captura (tap/agregado, AVAudioEngine),
                             controlador, atalhos globais, login automático, marca
AudioReplay/Assets.xcassets  ícone do app, ícones da barra de menus e logo
AudioReplayCore/             núcleo testável: ring buffer em C, pipeline, codec AAC, segmentos,
                             correção de drift, leitor de linha do tempo, limitador, exportador
AudioReplayTests/            testes unitários (XCTest)
Config/                      Info.plist, entitlements, bridging header
docs/brand/                  ícone e logo usados nos READMEs
```

## Limitações conhecidas

- O tap global captura a mixagem de todos os processos. O próprio rehear. é excluído.
- A latência de entrada do microfone é compensada com `presentationLatency`. A latência de saída do alto-falante não é somada ao áudio do sistema. Na prática a diferença costuma ficar em poucos milissegundos.
- A exportação M4A recodifica o áudio (AAC → PCM → AAC) para aplicar ganho, mixagem e limitador. Para máxima fidelidade, exporte em WAV.
