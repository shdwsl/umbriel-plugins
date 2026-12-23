# LLM Usage — Desktop Widget for Noctalia (Umbriel)

A unified desktop widget for Noctalia Shell that displays the **remaining limits** of all connected AI providers in a single widget, with **mandatory proxy transport** (networking and proxy logic fully ported from `kde-ai-usage-widget`):

- **Codex (ChatGPT / OpenCode)** — remaining percentage of the 5-hour and weekly limits (`opencode auth export openai` → `https://chatgpt.com/backend-api/wham/usage`).
- **Synthetic (synthetic.new)** — 5-hour request limit, weekly token budget, search, and legacy fields (`opencode auth export synthetic` → `https://api.synthetic.new/v2/quotas`).
- **Google AI Pro (Antigravity CLI `agy`)** — 5-hour and weekly limits for Gemini and Claude + GPT (`agy -p /usage --output-format json`, with `GRPC_PROXY` / `HTTPS_PROXY` / `ALL_PROXY` and `GRPC_ENABLE_HTTP_PROXY=1` always set).
- **OpenCode Go** — remaining percentage and reset countdowns for the 5-hour rolling, weekly, and monthly limits (`https://opencode.ai/inference/go/v1/usage`, using a KWallet API key or automatic discovery from `pi` / OpenCode).
- **OpenRouter** — remaining credits in `$` and percentage spent (`https://openrouter.ai/api/v1/credits` using a Management Key from KWallet).

## Network and security

- **Proxy only**: all HTTP/HTTPS requests go through the custom [transport.py](backend/transport.py) client (HTTP CONNECT or SOCKS5 with proxy-side DNS resolution, `ATYP=0x03`). System proxies and direct connections are completely disabled.
- **Endpoint allowlist**: only `chatgpt.com/backend-api/wham/usage`, `api.synthetic.new/v2/quotas`, `opencode.ai/inference/go/v1/usage`, `openrouter.ai/api/v1/credits`, `daily-cloudcode-pa.googleapis.com/v1internal:loadCodeAssist`, and the `auth.openai.com` OAuth endpoints are allowed.
- **Leak prevention**: `3xx` redirects are blocked, TLS verification is enabled, the timeout is 30 seconds (90 seconds for `agy`), responses are limited to 1 MiB, and tokens and keys are neither logged nor passed as command-line arguments.
- **KWallet compatibility**: uses the same `KDE AI Usage` folder and keys (`proxy-<sha256>`, `opencode-go-api-key-v1`, and `openrouter-api-key-v1`) as `kde-ai-usage-widget`.

## Installation and activation

1. Link the plugin into Noctalia's local plugin directory:
   ```bash
   mkdir -p ~/.local/share/noctalia/plugins
   ln -sfn /home/shdwsl/Projects/umbriel-llm-usage ~/.local/share/noctalia/plugins/llm-usage
   ```
2. Enable the plugin:
   ```bash
   noctalia msg plugins enable shdwsl/llm-usage
   ```
3. Open the plugin settings in Noctalia and specify the **proxy type, host, and port** (and a username if necessary).
4. Add the widget to the desktop:
   ```bash
   noctalia msg desktop-widgets-edit
   ```
5. To save the proxy password or OpenRouter Management Key in KWallet and test the proxy, click the key icon on the widget (or run `noctalia msg panel-toggle shdwsl/llm-usage:secrets`).

## Tests

```bash
python3 -m unittest discover -s tests -v
noctalia plugins lint /home/shdwsl/Projects/umbriel-llm-usage
```
