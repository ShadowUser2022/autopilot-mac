[English](README.md) · **Українська** · [Архітектурний пітч для Google Antigravity](docs/GOOGLE_ANTIGRAVITY_PITCH.md)

# Autopilot SkyDive — Відкритий macOS-агент для Google Antigravity

> [!IMPORTANT]
> **TL;DR:** Нативний Swift-агент керування macOS (`v0.4` відкритий прототип) зі **світним другим курсором**, **векторними стрілками-виносками**, розміткою **Set-of-Marks (`AX + Vision OCR`)**, захистом **Touch ID** та готовим плагіном для **Google Antigravity**. Безкоштовно (`MIT`), без прив'язки до однієї моделі, працює на **macOS 13+** по всьому світу (без підписок за \$200/міс та регіональних блокувань).

- 🟢 **Подвійний візуальний шар (Дія + Підказка):** Світний орб-курсор плавно рухається поверх вікон і не заважає твоїй фізичній миші, а криві векторні стрілки з підписом (`autopilot_annotate`) підсвічують потрібну кнопку без кліку.
- 🟢 **Нативний плагін для Google Antigravity (`plugins/autopilot-skydive`):** Сам піднімає `Autopilot.app` у фоні (`open -g`), ізолює багатокрокову задачу в окремому субагенті або `autopilot_run_task` і повертає у головний чат лише чистий підсумок у 3 рядки.
- 🟢 **3 слоти мозків:** `1. Claude CLI` (підписка) · `2. Antigravity CLI` (підписка) · `3. Custom (1 рядок)` для безкоштовної локальної `ollama:qwen2.5vl:7b`, OpenAI-сумісних API (`OpenRouter / Gemini / OpenAI` з ключами в **macOS Keychain**) або будь-якого CLI.
- 🟡 **Пріоритет людини (`UserYieldMonitor`):** У режимі `SkyDive Flow` достатньо поворухнути реальною мишею чи трекпадом — агент миттєво стає на паузу; під час роботи його можна коригувати голосом або текстом.
- 🔴 **Детермінований захист у Swift (`Guard.swift`):** Старт за замовчуванням у `Dry-run`; миттєвий стоп `Esc×2` / `⌥ Esc`; обов'язковий `Touch ID` для небезпечних дій (`delete`, `send`, `publish`, `trash`); паролі й оплати заблоковані в коді.

## Що потрібно встановити

Додаток збирається і без цього, але голос і стандартний (локальний) мозок не працюють, доки це не встановлено.

- **Xcode Command Line Tools** (`xcode-select --install`) та `python3` для MCP-моста.
- **Голос:** [whisper.cpp](https://github.com/ggml-org/whisper.cpp), зібраний у `~/whisper.cpp`, з моделлю `small` (потрібен `brew install cmake`):
  ```bash
  git clone https://github.com/ggml-org/whisper.cpp ~/whisper.cpp
  cd ~/whisper.cpp && cmake -B build && cmake --build build -j --config Release
  sh ./models/download-ggml-model.sh small
  ```
- **Стандартний локальний мозок:** [Ollama](https://ollama.com) (`brew install ollama`) та `ollama pull llama3.1:8b-instruct-q8_0` (команди) і `ollama pull qwen2.5vl:3b` (питання про екран). Не потрібно, якщо в **Settings > Models** обрано Claude, Antigravity або Custom API.

## Швидкий старт за 1 хвилину (macOS 13+)

```bash
git clone https://github.com/ShadowUser2022/autopilot-mac.git
cd autopilot-mac
chmod +x scripts/install.sh
./scripts/install.sh
```

1. Відкрий `dist/Autopilot.app` і надай дозволи **Accessibility** та **Screen Recording** у **System Settings > Privacy & Security**.
2. В іконці меню-бару (`◎`) -> **Mode** обери `Dry-run (preview)` (за замовчуванням), `Step-by-step (Enter)` або `SkyDive Flow`.
3. Дай команду в **Antigravity** (*«Покажи стрілкою кнопку Export»* або *«У Safari відкрий Downloads»*) чи користуйся автономно голосом/текстом (`⌥ Space` / `⌥ Return`).

<details>
<summary>🏗️ Архітектура та ізольований контекст для Antigravity</summary>

1. **Чистий головний чат:** Antigravity передає десктоп-задачу одноразовому `flash`-субагенту (або викликає `autopilot_run_task(goal, context, app)`), не засмічуючи головний тред деревами кнопок і скріншотами.
2. **Локальний міст (`127.0.0.1:8765`):** `scripts/autopilot_mcp.py` спілкується через loopback JSON (з токеном, який новий при кожному запуску, файл 0600) із `ControlServer.swift` і сам запускає `Autopilot.app` (`open -g`), якщо додаток ще не відкритий.
3. **Гібридний зір (`Agent.swift`):** Обмежений за часом (`2.5 с` / `650` вузлів) обхід Accessibility + відкритих `AXMenu` поєднується з локальним Apple Vision OCR та Set-of-Marks (`[1..N]` рамки в оперативній пам'яті через `ScreenCaptureKit`).
4. **Повні руки (`ActionRunner.swift`):** `click`, `double_click`, `right_click`, `hover`, `drag`, `scroll`, Unicode `type` і клавішні комбінації з міткою `syntheticTag` (`0x4150_4D43`), щоб `UserYieldMonitor` не плутав рухи агента з твоєю рукою.

</details>

<details>
<summary>🧰 Довідник 7 MCP-інструментів (autopilot-skydive)</summary>

- `autopilot_status` — Перевірка стану, активного мозку, прав `axTrusted` / `screenAccess` та `executionMode` (автозапуск `Autopilot.app` за потреби).
- `autopilot_observe` — Зчитати клікабельні Accessibility і Vision OCR елементи цільової програми (`app` опційно) з номерами та координатами.
- `autopilot_som` — Зняти Set-of-Marks (`[1..N]`) JPEG у пам'яті та підсвітити рамки на екрані на `4.5 с`.
- `autopilot_annotate` — Намалювати криву векторну стрілку, рамку та підпис поверх елемента (`x, y` або `pick`) без руху миші.
- `autopilot_act` — Виконати `click`, `double_click`, `right_click`, `hover`, `drag`, `scroll`, `type` або `key` крізь `Guard.swift` та обраний `ExecutionMode`.
- `autopilot_run_task` — Виконати багатокрокову задачу всередині `Autopilot.app` з ізольованим `context` та закріпленим `app`, повернувши єдиний JSON-звіт.
- `autopilot_stop` — Негайно зупинити виконання, прибрати оверлеї та сховати курсор.

</details>

<details>
<summary>🧠 3 слоти мозків та приклади для 1 рядка Custom</summary>

Налаштовується в **Settings > Models** (`Claude`, `Antigravity` або `Custom`) з перевіркою кнопкою **Test**:

- **Локальна Ollama (безкоштовно, приватно):** `ollama:qwen2.5vl:7b`
- **OpenRouter / Cloud API (ключ у macOS Keychain):** `https://openrouter.ai/api/v1 | google/gemini-2.5-flash`
- **Локальний OpenAI-сумісний сервер (LM Studio / vLLM):** `http://127.0.0.1:1234/v1 | qwen2.5-vl-7b`
- **API зі змінної середовища:** `https://api.openai.com/v1 | gpt-4.1-mini | env:OPENAI_API_KEY`
- **Сторонній CLI за підпискою:** `cli: codex exec --skip-git-repo-check`

API-ключі зберігаються виключно в **macOS Keychain** (`KeychainStore.swift`) або `env:VAR_NAME` — ніколи в `settings.json` чи git.

- Ключ у Keychain прив'язаний до сервера, для якого його збережено (схема, хост, порт). Ключ зі старішої версії використовується лише після кнопки **Use saved key** у Settings.
- Віддалені сервери мають бути `https://`; звичайний `http://` працює тільки для `127.0.0.1` / `localhost`.
- Команда `cli:` запускається лише після кнопки **Allow** для неї в Settings.

</details>

<details>
<summary>🧪 Збірка з вихідного коду та перевірка безпеки</summary>

```bash
./scripts/build_app.sh
~/.local/bin/autopilot-mcp status
~/.local/bin/autopilot-mcp selftest
agy plugin validate plugins/autopilot-skydive --strict
```

</details>

---
Створив **Анатолій Петров** (Motion Designer & Technical Artist · Україна) · [MIT License](LICENSE)
