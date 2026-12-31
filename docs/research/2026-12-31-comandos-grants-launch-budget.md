# Ultra Deep Research: Cómo Publicar ComandOS para Grants Líquidos en Crypto y Presupuesto Real (iOS, Windows Nativo y Mantenimiento 12 Meses)

- **Date:** 2026-12-31
- **Decision unlocked:** (1) Qué arquitectura de publicación y qué programas de grants **líquidos en crypto** (USDC/XLM/ETH/BTC sin vesting bloqueado) atacar en Q1 2027; (2) qué falta realmente en el código de **ComandOS** para iOS, Windows nativo y lanzamiento público OSS; (3) **cuánto pedir** (desglose auditable por hitos, costos duros y mantenimiento a 12 meses).
- **Level:** Deep / Architectural Decision (auditoría directa del codebase + fuentes primarias fechadas a dic 2026 + refutación adversarial)
- **Continues from:** [2026-12-30-crowdfunding-crypto-grants-path.md](./2026-12-30-crowdfunding-crypto-grants-path.md)
- **Constraints:**
  - Repo: `github.com/0xjesus/comandos` (MIT, 21 crates Rust + `xtask`, 3,175 Rust tests, app Flutter `v2.4.66+12129`, 74 Flutter test files, cero telemetría).
  - Builder en México (sin entidad US requerida; pagos en crypto líquido preferidos; cero tokens especulativos/memecoins que dañen credibilidad devtool).
- **Expiry / Revisit trigger:** Revisar **2027-03-31**, o antes cuando abran **Stellar SCF #47**, **Celo Prezenti Season 4**, **Octant Epoch 14** o **Base Builder Grants Round 3**.

---

## Verdict & Confidence

- **Recommendation:**
  1. **NO pidas un solo grant monolítico de $100K+ ni prometas "Windows 100% nativo en 1 mes".** El código tiene **`0` bloques `cfg(windows)`** y **`1,273` referencias a `tmux`**; cualquier revisor técnico que inspeccione el repo rechazará una estimación ingenua.
  2. **Publica primero un "Pre-Grant Release Pack" (2–3 semanas)** que elimine las 4 objeciones fatales de todo comité: (a) UI bilingüe EN/ES (hoy es 100% español), (b) GitHub Actions CI verde + binarios firmados, (c) parches críticos de `SECURITY.md:54-71`, y (d) video demo 90s + screenshots + perfil onchain en **Karma GAP**.
  3. **Usa una estrategia de "Stack de Grants Líquidos" (misma base MIT, hitos separados y no duplicados)** combinando:
     - **Crowdfunding líquido permissionless (día 1):** **Juicebox v5 en Base** (USDC/ETH con NFTs de supporter, 2.5% al retirar) + **Giveth** (0% fee, habilita GIVbacks + Octant) + **Drips `FUNDING.json`** (5 min, habilita Drips Wave USDC) + **Polar.sh / GitHub Sponsors** en paralelo para el 80% de devs fiat.
     - **Grants líquidos de ecosistema (Q1 2027) usando el puente natural de ComandOS — `AskCard` Agent Wallet / `x402` Spending Guard:**
       - **Circle Developer Grants (ABIERTO HOY, rolling, USDC líquido):** pedir **$18,000–$20,000 USDC** (su banda de aprobación más rápida: $10K–$20K) para `AskCard` + Circle Agent Wallet/Nanopayments Guard + **App iOS v1**.
       - **Avalanche Team1 Builder Grants:** pedir **$10,000 Mini Grant** para **Cliente Windows Nativo (Flutter UI + WSL2)** + guardrails MCP.
       - **Stellar Community Fund (SCF #47 en Q1 2027)** y/o **Celo Prezenti Season 4 Frontier Pool ($15K+ USDm líquido):** pedir **$45,000–$60,000** (SCF en XLM líquido) para el **Port Rust 100% Nativo Windows ConPTY (sin WSL2)** + integración Soroban/Stellar USDC + **12 meses de mantenimiento LTS**.
  4. **Presupuesto real total (2 niveles claros):**
     - **Paquete Core (Lanzamiento OSS + iOS v1 + Windows UI Nativo/WSL2 + 6m mantenimiento):** **$48,000 USD** (~3 meses build + 6 meses soporte).
     - **Paquete Full (+ Daemon Windows 100% Nativo ConPTY sin WSL2 + iOS Push/v2 + 12m LTS + auditoría):** **$110,000 USD** (+$62,000 adicionales; rango $95K–$125K).
- **Confidence:** **High** en auditoría de código, costos duros y estado de grants (verificado el 31-dic-2026 contra páginas primarias); **Medium** en fechas exactas de reapertura de rondas Q1 2027 (SCF #47, Prezenti S4, Octant E14, Base R3).
- **Reversal condition:** Si Circle o SCF aprueban una sola ronda >$75K que cubra Core + ConPTY Windows de una vez, consolidar en un solo grant maestro y dejar Juicebox/Giveth solo para comunidad y mantenimiento perpetuo.

---

## 1. Auditoría Real del Código: Qué Ya Existe vs. Qué Falta

Auditoría directa sobre el repositorio `0xjesus/comandos` (`v2.4.66+12129`, MIT):

### A. Bloqueadores de Publicación OSS / Pre-Grant (que HOY causarían rechazo)
1. **Idioma único (solo español):** No existe configuración `l10n`/`intl` en `mobile/`. Para evaluadores globales (Circle, Solana, Stellar, Octant, HN) la UI en inglés es requisito de entrada.
2. **Cero CI/CD público:** Tienes **3,175 tests en Rust** (500 archivos) y **74 archivos de test en Flutter**, pero **0 archivos en `.github/workflows/`**. `install.sh` no está probado en máquina limpia (`README.md:130`), Android firma release con clave `debug` (`mobile/android/app/build.gradle*:48`), Linux no tiene `.deb`/AppImage y macOS no está notarizado (`app-sandbox = false`).
3. **Deuda de seguridad documentada en `SECURITY.md:54-71`:**
   - Rutas GET sin autenticación en tailnet (`/fs/find`, `/project-icons`).
   - Lectura/apertura sin restricción en `/chat/media` y `/chat/open-file`.
   - Token único no expirante en QR (sin revocación por dispositivo ni rate-limit), sin headers CSP/`X-Frame-Options`, `/remote-on` omite chequeo de Funnel.
   - `comandos-notifyd` anclado a `gtk3-rs 0.18` archivado (advisories `RUSTSEC-2024-0411..0420/0429` en `crates/comandos-notifyd/Cargo.toml:19-25`).
4. **Falta paquete de prueba visual y gobernanza OSS:** `README.md:13` declara *"There is no screenshot of the current interface yet"*. Faltan video demo 60–90s, screenshots, `CONTRIBUTING.md`, `CODE_OF_CONDUCT.md`, `CHANGELOG.md` y plantillas de issues/PRs.

### B. App iOS (`mobile/ios/`) — Más avanzada de lo que dice el README, con 4 bloqueadores quirúrgicos
- **Ya existe:** `mobile/ios/`, `Podfile` (`iOS 14.0`), `Info.plist` con permisos de cámara/micrófono/voz/red local, y un puente Swift de 380 líneas (`mobile/ios/Runner/AppDelegate.swift:26-380`) con escáner QR `AVFoundation` y notificaciones locales `UNUserNotificationCenter`.
- **4 bloqueadores reales para publicar en TestFlight / App Store:**
  1. **`flutter_pty: ^0.4.2` (`mobile/pubspec.yaml:43`) compila `fork()` y `execvp()` en iOS** (`forkpty.c:54`, `flutter_pty_unix.c:183`) → fallo de SDK o rechazo automático de App Store. Hay que desacoplarlo/excluirlo en compilación iOS.
  2. **Métodos faltantes en `AppDelegate.swift:44-118`:** faltan `pickFile` (adjuntos en chat), `prepareMediaPlayback` y `watchRunning`.
  3. **Cumplimiento App Store obligatorio:** sin `DEVELOPMENT_TEAM`, sin `Runner.entitlements`, sin `PrivacyInfo.xcprivacy` (obligatorio por Apple), discrepancia de bundle ID (`app.comandos.mobile` vs Android `app.comandos.comandos_mobile`), y **Apple Guideline 4.2.7 (Remote Desktop Clients)** — debe posicionarse como cliente companion/SSH para equipos propiedad del usuario en LAN/Tailscale (como Termius, Blink Shell y Happy Coder), nunca como thin-client cloud.
  4. **Paridad de background/push:** Android usa 12 archivos Kotlin con Foreground Services (`WatchService`, `VoiceCallService`, Android Auto). Sin backend hospedado, iOS suspende el polling en segundo plano. **Alcance honesto:** *iOS v1* = Foreground + audio/notificaciones locales + TestFlight/App Store; *iOS v2* (Fase 2) = relay APNs opt-in/self-hostable (o UnifiedPush/ntfy) + CallKit.

### C. Windows Nativo — El hallazgo más crítico (2 rutas con 4x de diferencia)
- **Estado actual medido en el código:**
  - `mobile/windows/` **no existe**. Plugins sin soporte Windows: `just_audio`, `webview_flutter`; `desktop_audio.dart:11-235` usa solo comandos Linux/macOS (`pw-play`/`afplay`/`wl-paste`/`osascript`); `native_terminal_pane.dart:116-164` invoca `tmux attach-session` directo.
  - **En Rust (`crates/`):** **`cfg(windows)` = `0`** en los 21 crates; **`nix`** es dependencia incondicional en **9 crates**; `pty-process = "=0.5.3"` es Unix-only; **434** llamadas Unix/`nix`/UDS/`/proc`; **172** referencias a `/proc/`/`SIGTERM`/`systemctl`/`xdg-open`; y **`1,273` referencias a `tmux`** (sesiones persistentes, splits, captura de panes y handoff de 7 fases dependen de `tmux`, que no existe nativo en Windows).
- **Comparativa de las 2 rutas Windows:**

| Dimensión | Ruta A: Windows Native UI + Daemon WSL2 (v1) | Ruta B: 100% Nativo Windows sin WSL2 (ConPTY Daemon) |
|---|---|---|
| **Qué corre nativo en Windows** | App Flutter Windows (`mobile/windows/`), instalador MSIX/Inno firmado, MS Store, audio/clipboard Win32, terminal vía WebSocket/`wsl.exe` | Todo: App Flutter + `comandos-server` + `comandos-cli` + multiplexor persistente **ConPTY** (`portable-pty`) + Named Pipes + WinRT Toasts |
| **Compatibilidad con Claude Code / Codex CLI** | Excelente (ambos soportan WSL2 como primera clase con sandboxing OS-level) | Excelente para devs .NET/PowerShell sin WSL2 (ambos ya tienen binarios nativos Windows en 2026) |
| **Esfuerzo real** | **4–5 semanas** (~160 h) | **12–16 semanas** (~520 h) — reescritura arquitectónica (`SessionBackend` trait + ConPTY multiplexer + 434 ports Win32) |
| **Riesgo técnico** | Bajo (reusa los 3,175 tests Linux intactos) | Alto (detach/reattach ConPTY, scrollback, permisos, señales, mantenimiento continuo de 2 backends) |
| **Costo estimado (@ $90–$95/h)** | **~$14,400 USD** | **~$49,400 USD** |

---

## 2. Panorama de Grants Líquidos en Crypto (Verificado al 31-dic-2026)

### Regla de oro para que te aprueben grants crypto
Un evaluador de fundación (Circle, Stellar, Celo, Solana, Avalanche) **no financia una herramienta genérica de Claude/Codex sin valor verificable para su red**. La forma limpia, técnica y sin humo de desbloquear grants líquidos es construir un **módulo opcional MIT dentro de ComandOS**:

> **Agent Wallet & `x402` Spending Guard en `AskCard`:** cuando un agente (Claude Code, Codex, AGY, OpenCode) intenta ejecutar un pago autónomo (`x402` / Circle Agent Wallet / Stellar USDC / Celo USDm), ComandOS intercepta la solicitud, valida políticas locales (límite diario, allowlist de dominios/contratos) y presenta una **`AskCard` de aprobación 1-tap** en escritorio o iOS/Android con recibo local auditable.

### Mapa de Canales Líquidos (Zero Vesting / Zero Memecoin)

| Programa / Plataforma | Activo Líquido | Estado al 31-dic-2026 | Rango Típico Aprobado | Fit con ComandOS | Acción Recomendada |
|---|---|---|---|---|---|
| **Circle Developer Grants** (`circle.com/grant`) | **USDC líquido** (por hitos) | **ABIERTO (rolling)** | **$10K–$20K** típicos ($25K+ con tracción; max $100K) | **MUY ALTO** — prioridad explícita #1: *"Agentic economic activity"* (Agent Wallets, Nanopayments, Arc) | **POSTULAR EN ENE 2027** ($18K–$20K USDC: Guard `AskCard` + iOS v1) |
| **Juicebox v5 en Base** (`juicebox.money`) | **USDC / ETH líquido** | **ABIERTO HOY** (permissionless) | $10K–$35K+ (depende de lanzamiento HN/X) | **ALTO** — campaña 30 días con **NFTs de Supporter** (sin token ERC-20); 0% entrada, 2.5% al retirar | **LANZAR EN ENE 2027** junto con demo video + Show HN |
| **Giveth + Octant Epoch 14+** (`giveth.io` / `octant.build`) | **ETH / USDC multi-chain líquido** | Giveth **ABIERTO** (0% fee); Octant E14 próximo | $2K–$15K (Giveth QF) / $10K–$40K+ (Octant) | **ALTO** — bien público MIT, local-first, privacidad (Octant E13 fue de privacidad; pide Giveth Verified) | **REGISTRAR Y VERIFICAR ESTA SEMANA** |
| **Drips Network + Drips Wave** (`drips.network`) | **USDC líquido** (sprints 7d) + streams ERC-20 | **ABIERTO HOY** | Continuo / pools Stellar & Filecoin | **MEDIO-ALTO** — `FUNDING.json` toma 5 min; Wave paga USDC por PRs fusionados en repos aprobados | **SUBIR `FUNDING.json` HOY** + postular repo a Wave |
| **Avalanche Team1 Builder Grants** (`build.avax.network/grants`) | USDC o AVAX *(verificar liquidez)* | **ABIERTO** | Mini **$10K** / Accelerator **$30K** | **MEDIO-ALTO** (requiere valor Avalanche: ej. `AVAXSKILLS` / guardrails MCP) | **PROPONER MINI GRANT $10K** |
| **Stellar Community Fund (SCF)** (`communityfund.stellar.org`) | **XLM líquido** (valuado en USD al desembolso por hito) | SCF #46 cerró nov 9 (resultados dic 18, $3.2M). **Vigilar SCF #47 (Q1 2027)** | Kickstart **$15K** / Build Award hasta **$150K** (3–4 meses) | **MUY ALTO** — requiere integración real Stellar/Soroban | **PREPARAR BUILD AWARD $45K–$60K** (Windows ConPTY + Soroban/USDC agent guard) |
| **Celo Prezenti — Frontier Pool** (`prezenti.xyz`) | **USDm líquido** (stablecoin) | **Cerró el 29-dic-2026** (hace 2 días). Preparar **Season 4** | **$15,000+ USDm** | **MUY ALTO** — pide literal *"AI-native developer tooling + agent-to-agent transactions + ERC-8004"* | **PREPARAR PARA SEASON 4 (Q1 2027)** |
| **Solana Foundation Grants** (`solana.org/grants-funding`) | USDC / SOL (hitos) | **ABIERTO (rolling)** (Superteam microgrants pausados dic 19) | $10K–$50K | **MEDIO** — solo si agregas integración Solana/Anchor + `x402` Solana | Opcional si priorizas ecosistema Solana |
| **Geyser.fund** (`geyser.fund`) | **BTC Lightning líquido** | **ABIERTO HOY** | $1K–$15K | **MEDIO** — 0% fee con nodo propio / 5% hosted; bueno para comunidad soberanía/privacidad | Complemento opcional al lanzamiento |
| **Polar.sh + GitHub Sponsors** | Fiat (payout México vía Stripe Express) | **ABIERTO HOY** | $500–$5K/mes recurrente | **CRÍTICO EN PARALELO** — captura al ~80% de devs HN/GitHub que pagan con tarjeta | Mantener activo junto a rieles crypto |
| **DESCARTAR:** Gitcoin GG25, Optimism Retro S9, Arbitrum Questbook S3, EF ESP, NLnet, Clanker/memecoin | — | Pausados / cerrados / descalificados | $0 | Bajo / dañino (NLnet prohíbe IA y exige EU; EF ESP sin propuestas abiertas; memecoin mata marca devtool) | **OMITIR** |

---

## 3. Costos Duros Verificados (2026, Developer Individual en México)

| Rubro | Costo Real Verificado | Fuente / Trampa Detectada |
|---|---|---|
| **Apple Developer Program** (iOS + TestFlight + macOS Notarization) | **$99 USD / año** | Individual en México **NO requiere D-U-N-S** (solo INE/pasaporte; muestra tu nombre legal como Seller). Solo Org requiere D-U-N-S. |
| **Google Play Developer** (opcional si quieres Play Store) | **$25 USD (pago único)** | Sin cuota anual; personal solo pide ID. |
| **Microsoft Store** (distribución Windows MSIX) | **$0 USD (GRATIS)** | Microsoft eliminó la cuota única de $19 para individuales en ~200 mercados. |
| **Windows Code Signing — Azure Artifact Signing** | ~~$9.99/mes~~ (**BLOQUEADO en México**) | **Trampa detectada:** Public Trust para individuales está restringido a residentes de **EE.UU. y Canadá**. |
| **Windows Code Signing — SignPath Foundation (MIT OSS)** | **$0 USD (GRATIS)** | Certificado HSM en GitHub Actions para proyectos MIT públicos; muestra *"SignPath Foundation"* como publisher y limpia SmartScreen. |
| **Windows Code Signing — Certum SimplySign (publisher propio)** | **~$137 USD / año** (~€139–209 directo) | Alternativa si quieres publisher propio sin USB físico (cloud HSM). SSL.com eSigner sube a ~$369/año ($129 + $20/mes). |
| **CI/CD Multi-OS (GitHub Actions Linux + macOS + Windows)** | **$0 USD (GRATIS e ilimitado)** | Runners estándar en **repositorios públicos** son gratis e ilimitados (runners *larger* sí se cobran). |
| **Hardware de QA (solo si no lo tienes)** | **$0 – $1,000 USD (único)** | Equipo macOS para builds iOS/macOS; contemplar ~$500 iPhone usado de pruebas + ~$500 mini-PC/licencia Windows 11 si hace falta. |
| **Infra web/docs/releases (dominio + R2)** | **~$150 USD / año** | Web estática en Cloudflare Pages ($0) + R2 bucket releases + dominio. |

---

## 4. Cuánto Pedir: Presupuesto Modular y Auditable

Calibrado a tarifas que aprueban comités Web3 para ingeniería senior Rust + Flutter (**$85–$100/h**; referencias de mercado: senior tooling $80–$150/h, evitando tanto tarifas subvaloradas como sumas globales sin desglose).

### Paquete 1 — Core Completo: Public OSS + iOS v1 + Windows UI/WSL2 + 6m Mantenimiento = **$48,000 USD**
*(El paquete de mayor tasa de aprobación; entregable en ~11 semanas de desarrollo + 6 meses de soporte)*

| Hito | Entregables Verificables (PRs / Binarios / Tests) | Esfuerzo | Presupuesto (USD) |
|---|---|---|---|
| **M1: Public OSS Hardening, Security & i18n** | Parchear los 6 pendientes de `SECURITY.md`, resolver `gtk3` archivado (`notifyd`), i18n completo EN/ES en Flutter, GitHub Actions CI (Linux/macOS/Android), signing real Android + macOS notarizado + Linux `.deb`/AppImage, video 90s + screenshots + `CONTRIBUTING.md` | 3 sem (120 h @ $90) | **$10,800** |
| **M2: App iOS Nativa v1 (TestFlight → App Store)** | Desacoplar `flutter_pty` en iOS, completar `AppDelegate.swift` (`pickFile`, `prepareMediaPlayback`, `watchRunning`), `PrivacyInfo.xcprivacy`, entitlements, cumplimiento Guideline 4.2.7, QA en iPhone físico, publicación App Store | 4 sem (160 h @ $90) | **$14,400** |
| **M3: Cliente Windows Nativo (Flutter UI) + WSL2 1-Click** | Target `mobile/windows/`, audio/clipboard Win32, terminal pane vía WebSocket/`wsl.exe`, instalador MSIX/Inno firmado (SignPath/Certum), publicación Microsoft Store, instalador WSL2 en 1 comando + QA Windows 11 limpio | 4 sem (160 h @ $90) | **$14,400** |
| **M4: Costos Duros + 6 Meses Mantenimiento LTS** | Hard costs ($1,400: Apple Dev $99, Play $25, Certum opcional $150, dominio/R2 $125, hardware QA ~$1,000) + 6 meses mantenimiento (12 h/mes × 6 × $90 = $6,480: compatibilidad upstream Claude/Codex/Gemini CLI, releases mensuales firmados, soak tests 24h, triage) + contingencia $520 | 6 meses (72 h + hard costs) | **$8,400** |
| **TOTAL PAQUETE 1** | **4 plataformas (Linux, macOS, Android, iOS) + Windows (UI nativo/WSL2) + 6m LTS** | **~512 h + hard costs** | **$48,000** |

### Paquete 2 — Expansión Full Native: Windows 100% Nativo (Sin WSL2) + iOS v2 + 12m LTS = **+$62,000 USD** *(Total Combinado: **$110,000 USD**)*

| Hito | Entregables Verificables | Esfuerzo | Presupuesto (USD) |
|---|---|---|---|
| **M5: Daemon Rust 100% Nativo Windows (ConPTY sin WSL2)** | Trait `SessionBackend` abstrayendo las 1,273 llamadas a `tmux`, multiplexor persistente en Rust sobre Windows ConPTY (`portable-pty`), port de 434 sitios Unix/`nix`/UDS/`/proc` a Win32 (Named Pipes, Job Objects, Windows Services, WinRT Toasts), suite E2E Windows sin WSL2 | 13 sem (520 h @ $95) | **$49,400** |
| **M6: iOS v2 (Push Relay Opt-in) + Meses 7–12 LTS + Security Audit** | Relay APNs stateless opt-in/self-hostable para alertas iOS en background (40 h = $3,600) + 6 meses adicionales LTS (60 h = $5,400) + revisión de seguridad externa / bug bounty pool ($3,600) | 6 meses (100 h + audit) | **$12,600** |
| **TOTAL FULL (P1 + P2)** | **5 plataformas 100% nativas sin WSL2 + 12 meses de mantenimiento + auditoría** | **~1,132 h + costos** | **$110,000** |

### Cómo Dividir el Pedido para Maximizar Aprobación (Sin Duplicar Hitos)
*Nota de integridad y Karma GAP: cada fondeador cubre un hito distinto y transparente.*

| Fuente Líquida | Monto a Pedir | Hito que Financia | Moneda |
|---|---|---|---|
| **1. Circle Developer Grants** *(enviar en enero)* | **$20,000** | **M2 (App iOS v1)** + módulo `AskCard` Circle Agent Wallet / `x402` USDC Guard | **USDC líquido** |
| **2. Juicebox v5 (Base) + Giveth + Polar.sh** *(lanzamiento público)* | **$15,000 – $20,000** | **M1 (Hardening, Security, EN/ES i18n, CI/CD)** + Hard costs + 6m mantenimiento base | **USDC / ETH líquido** (+ fiat) |
| **3. Avalanche Team1 Mini Grant** | **$10,000** | **M3 (Windows Native Flutter UI + WSL2)** + guardrails MCP Avalanche | **USDC / AVAX** |
| **4. Stellar SCF #47 (Q1 2027)** **o Celo Prezenti S4** | **$50,000 – $60,000** (SCF) / **$20,000** (Prezenti) | **M5 (Daemon Rust 100% Nativo Windows ConPTY)** + integración Soroban/Stellar USDC + **M6 (Meses 7–12 LTS)** | **XLM líquido** / **USDm líquido** |
| **5. Mantenimiento perpetuo (Año 2+)** | $1,500–$3,000/mes equivalente | **Octant Epoch 14+** (ETH) + **Giveth QF** + **Drips Wave** (USDC) + **GitHub Sponsors / Polar.sh** | **ETH / USDC líquido** |

---

## 5. Claim Verification Table

| # | Claim | Primary Source (URL) | Date / Version | Independent Confirmation | Refutation Attempt | Status |
|---|---|---|---|---|---|---|
| 1 | **Circle Developer Grants está abierto (rolling), paga $10K–$100K en USDC líquido por hitos (la mayoría $10K–$20K; $25K+ exige tracción) y prioriza *"Agentic economic activity"*.** | [circle.com/grant](https://www.circle.com/grant) (fetch directo) | 2026-12-31 | Citas literales verificadas en fetch: *"$10,000 to $100,000 in USDC... Most grants land between $10,000 and $20,000"*. | Requiere integración real con Circle Developer Platform / Arc / USDC (no financia apps sin integración). | **Verified** |
| 2 | **Celo Prezenti Season 3 (Frontier Pool $15,000+ USDm líquido para AI-native developer tooling & agent economy) cerró el 29-dic-2026.** | [prezenti.xyz](https://www.prezenti.xyz/) (fetch directo) | 2026-12-31 | Texto literal: *"The current round is open until 29th Dec 2026"* y *"$15,000+ USDm"*. | Descartado aplicar hoy; esperar Season 4 en Q1 2027 y preparar cumplimiento ERC-8004/Celo mainnet. | **Verified** |
| 3 | **Stellar Community Fund (SCF) paga hasta $150K en XLM líquido por hitos (Build Award) y ~$15K (Kickstart); SCF #46 anunció resultados el 18-dic-2026.** | [communityfund.stellar.org/awards](https://communityfund.stellar.org/awards) | 2026-12-18 / SCF-46 | Confirmado SCF-45/46 en media del sitio oficial y [web3grant.com](https://web3grant.com/) (36 proyectos, $3.2M en XLM). | Exige KYC/KYB y uso real de Stellar/Soroban; fecha exacta de SCF #47 aún por publicarse. | **Verified** |
| 4 | **Optimism Retro Funding Season 9 está pausado y Arbitrum Questbook DDA S3 concluyó en marzo 2026.** | Optimism Governance / Arbitrum Foundation | 2026 | Confirmado en múltiples fuentes (Blockworks, TheArch, Grants.watch: Trailblazer 1.0 marcado "Program Complete"). | Trailblazer 2.0 existe pero está restringido a agentes DeFi con VibeKit (cap $10K). | **Verified** |
| 5 | **SignPath Foundation ofrece firma de código Windows 100% gratis (HSM + GitHub Actions) para proyectos MIT abiertos.** | [signpath.org](https://signpath.org/) (fetch directo) | 2026-12-31 | Usado por Flameshot, Stellarium, GitExtensions, Pandoc. | Trade-off: el publisher mostrado es *SignPath Foundation*, no tu marca personal. | **Verified** |
| 6 | **Azure Artifact Signing (antes Trusted Signing) cuesta $9.99/mes pero restringe cuentas individuales Public Trust a EE.UU. y Canadá (NO México).** | Microsoft Azure Artifact Signing docs + Klarseal/CostGoat | 2026 | Múltiples fuentes confirman restricción geográfica US/CA para individuales. | Solo disponible en México si aplicas como entidad corporativa en región soportada; usar SignPath o Certum (~$137/año). | **Verified** |
| 7 | **Apple Developer Program cuesta $99/año (sin D-U-N-S para individuales en México), Google Play $25 únicos, Microsoft Store $0 y GitHub Actions standard runners $0 ilimitados en repos públicos.** | [developer.apple.com](https://developer.apple.com/app-store/review/guidelines/) / Microsoft Partner Center / GitHub Billing | 2026 | Confirmado en documentación oficial; Apple Guideline 4.2.7 prohíbe thin clients cloud y exige host propio en LAN. | GitHub "larger runners" sí se cobran en repos públicos; cuenta individual Apple muestra nombre legal personal. | **Verified** |
| 8 | **Juicebox v5 cobra 0% al recibir y 2.5% al enviar pagos a wallets externas; Geyser.fund cobra 0% (nodo propio) o 5% (hosted).** | [docs.juicebox.money/dev/v5/learn/overview/](https://docs.juicebox.money/dev/v5/learn/overview/) | 2026-12-31 | Confirmado en Juice Docs v5 y Geyser docs. | Ninguna plataforma trae descubrimiento orgánico por sí sola; requieren campaña HN/X/Farcaster. | **Verified** |
| 9 | **ComandOS tiene `0` bloques `cfg(windows)`, `1,273` refs a `tmux`, `434` llamadas Unix/`nix`/UDS y `flutter_pty` compilando `fork()`/`execvp()` en iOS.** | Auditoría directa en repositorio `0xjesus/comandos` | 2026-12-31 (`8bd80da8`) | Verificado con citas exactas `file:line` (`Cargo.toml`, `pubspec.yaml:43`, `AppDelegate.swift:26-380`, `SECURITY.md:54-71`). | — | **Verified (Local Codebase)** |

---

## 6. Plan de Ejecución Inmediato (Semanas 1 a 4)

1. **Semana 1 (Cimientos sin costo):**
   - Subir `FUNDING.json` (Drips Network) a `main` y crear perfil de ComandOS en **Giveth** (solicitar verificación inmediata) y **Karma GAP**.
   - Iniciar verificación en **SignPath Foundation** y **Microsoft Partner Center** ($0) + **Apple Developer Program** ($99).
   - Contactar a **Avalanche Team1** para evaluar un Mini Grant de $10K para Windows UI + MCP guardrails.
2. **Semanas 2–3 (Pre-Grant Release Pack):**
   - Parchear los 6 puntos críticos de `SECURITY.md:54-71`.
   - Agregar inglés (`l10n` EN/ES), GitHub Actions CI verde, video demo 90s y screenshots en `README.md`.
   - Construir PoC funcional del **`AskCard` Spending Guard** (`x402` / Circle USDC en Base/Arc testnet) — esto convierte tu aplicación de Circle de "idea" a "producto funcionando".
3. **Semana 4 (Lanzamiento + Aplicaciones en Paralelo):**
   - Enviar solicitud a **Circle Developer Grants** ($18K–$20K USDC líquidos para Guard `AskCard` + App iOS v1).
   - Lanzar campaña 30 días en **Juicebox v5 (Base USDC/ETH, NFTs de Supporter)** + **Giveth** + **Polar.sh** sincronizada con Show HN + X + Farcaster + Reddit.
   - Dejar listo el borrador técnico de **$50K–$60K** (Windows ConPTY puro + Soroban/Stellar USDC + 12m LTS) para el día 1 de **SCF #47** (y versión $20K USDm para **Celo Prezenti Season 4**).

---

## 7. Unverified Gaps & Risks

- **Fechas exactas de apertura Q1 2027:** `SCF #47`, `Celo Prezenti Season 4`, `Octant Epoch 14` y `Base Builder Grants Round 3` aún no publican fecha exacta de apertura (`UNCONFIRMED`). Monitorear semanalmente desde enero 2027.
- **Liquidez exacta de Avalanche Team1 Grants:** No está publicado si el desembolso 2027 de Mini Grants ($10K) es 100% USDC líquido o AVAX con lockup (`UNCONFIRMED` — verificar directamente con Team1).
- **Mantenimiento perpetuo:** Los grants raramente financian mantenimiento puro >6–12 meses sin features nuevas. Planear desde el día 1 ingresos recurrentes paralelos (Polar.sh Pro/Team perks, GitHub Sponsors, Drips Wave, Octant).
- **Fiscalidad en México:** Registrar ingresos en USDC/XLM/ETH por grants OSS y patrocinios (patrocinio de software / donativo / servicios de desarrollo) con contador mexicano antes de convertir montos grandes a MXN vía Bitso.
