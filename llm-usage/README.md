# LLM Usage — Desktop Widget для Noctalia (Umbriel)

Единый desktop widget для Noctalia Shell, отображающий **оставшиеся лимиты** всех подключённых ИИ-провайдеров в одном виджете с **обязательным прокси-транспортом** (полный перенос сетевой и прокси-логики из `kde-ai-usage-widget`):

- **Codex (ChatGPT / OpenCode)** — оставшийся процент 5-часового и недельного лимитов (`opencode auth export openai` → `https://chatgpt.com/backend-api/wham/usage`).
- **Synthetic (synthetic.new)** — 5-часовой лимит запросов, недельный бюджет токенов, поиск и legacy-поля (`opencode auth export synthetic` → `https://api.synthetic.new/v2/quotas`).
- **Google AI Pro (Antigravity CLI `agy`)** — 5-часовой и недельный лимиты Gemini и Claude + GPT (`agy -p /usage --output-format json` с обязательной передачей `GRPC_PROXY` / `HTTPS_PROXY` / `ALL_PROXY` и `GRPC_ENABLE_HTTP_PROXY=1`).
- **OpenRouter** — остаток кредитов в `$` и процент расхода (`https://openrouter.ai/api/v1/credits` с Management Key из KWallet).

## Сеть и безопасность

- **Только через прокси**: все HTTP/HTTPS-запросы идут через собственный клиент [transport.py](backend/transport.py) (HTTP CONNECT или SOCKS5 с разрешением DNS на стороне прокси, `ATYP=0x03`). Системный прокси и прямое подключение полностью отключены.
- **Allowlist endpoint'ов**: разрешены только `chatgpt.com/backend-api/wham/usage`, `api.synthetic.new/v2/quotas`, `openrouter.ai/api/v1/credits`, `daily-cloudcode-pa.googleapis.com/v1internal:loadCodeAssist` и OAuth-endpoint'ы `auth.openai.com`.
- **Защита от утечек**: перенаправления `3xx` блокируются, TLS-проверка включена, тайм-аут 30 с (90 с для `agy`), лимит ответа 1 МиБ, токены и ключи не логируются и не передаются в аргументах командной строки.
- **Совместимость с KWallet**: используется та же папка `KDE AI Usage` и те же ключи (`proxy-<sha256>` и `openrouter-api-key-v1`), что и в `kde-ai-usage-widget`.

## Установка и включение

1. Подключите плагин в локальную директорию плагинов Noctalia:
   ```bash
   mkdir -p ~/.local/share/noctalia/plugins
   ln -sfn /home/shdwsl/Projects/umbriel-llm-usage ~/.local/share/noctalia/plugins/llm-usage
   ```
2. Включите плагин:
   ```bash
   noctalia msg plugins enable shdwsl/llm-usage
   ```
3. Откройте настройки плагина в Noctalia и укажите **тип, адрес и порт прокси** (и при необходимости логин).
4. Добавьте виджет на рабочий стол:
   ```bash
   noctalia msg desktop-widgets-edit
   ```
5. Для сохранения пароля прокси или OpenRouter Management Key в KWallet и проверки прокси нажмите иконку ключа на виджете (или выполните `noctalia msg panel-toggle shdwsl/llm-usage:secrets`).

## Тесты

```bash
python3 -m unittest discover -s tests -v
noctalia plugins lint /home/shdwsl/Projects/umbriel-llm-usage
```
