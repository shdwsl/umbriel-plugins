# shdwsl's Umbriel / Noctalia plugins

Персональный plugin source для [Noctalia](https://github.com/noctalia-dev/noctalia-shell), используемого вместе с Umbriel.

## Плагины

| ID | Описание |
| --- | --- |
| `shdwsl/llm-usage` | Оставшиеся лимиты Codex, Synthetic, Google AI Pro, OpenCode Go и OpenRouter |
| `shdwsl/umbriel-bluetooth-status` | Заряд подключённых Bluetooth-устройств на рабочем столе |
| `shdwsl/action-status` | Запущенные и недавно завершённые пайплайны Gitea Actions и GitHub Actions по всем репозиториям |

## Установка из GitHub

```bash
noctalia msg plugins source add shdwsl git https://github.com/shdwsl/umbriel-plugins.git
noctalia msg plugins enable shdwsl/llm-usage
noctalia msg plugins enable shdwsl/umbriel-bluetooth-status
noctalia msg plugins enable shdwsl/action-status
```

Обновление source и включённых плагинов:

```bash
noctalia msg plugins update shdwsl
```

Те же действия доступны в **Settings → Plugins → Add source**. После включения desktop-виджеты добавляются через `noctalia msg desktop-widgets-edit`.

## Локальная разработка

Вместо git source можно подключить этот checkout напрямую:

```bash
noctalia msg plugins source add shdwsl-dev path ~/Projects/umbriel-plugins
noctalia msg plugins list
```

`path` source не клонируется и не изменяется Noctalia. Изменения `.luau` подхватываются автоматически; после изменения `plugin.toml` перезагрузите конфигурацию shell.

> Если те же ID установлены через `~/.local/share/noctalia/plugins/`, встроенный `local` source имеет более высокий приоритет и будет показываться в `plugins list` как `[local]`. Для проверки именно этого source уберите соответствующие локальные symlink'и.

## Структура source

```text
catalog.toml                         # индекс, обязателен и должен быть закоммичен
llm-usage/
  plugin.toml                       # id = "shdwsl/llm-usage"
  ...
umbriel-bluetooth-status/
  plugin.toml                       # id = "shdwsl/umbriel-bluetooth-status"
  ...
tools/update_catalog.py
```

Имя директории должно совпадать с частью ID после `/`. Симлинки, submodule'ы и ссылки на отдельные plugin-репозитории не заменяют файлы внутри source: Noctalia экспортирует директорию плагина из git-ревизии этого репозитория.

## Синхронизация с отдельными репозиториями

Плагины добавлены через `git subtree`, поэтому их история сохранена, а разработку можно вести либо здесь, либо в исходных репозиториях.

Забрать изменения из отдельных репозиториев (рабочее дерево должно быть чистым):

```bash
git subtree pull --prefix=llm-usage \
  git@github.com:shdwsl/umbriel-llm-usage.git main

git subtree pull --prefix=umbriel-bluetooth-status \
  git@github.com:shdwsl/umbriel-bluetooth-status.git main
```

После изменений обновите индекс и проверьте весь source:

```bash
python3 tools/update_catalog.py
python3 tools/update_catalog.py --check
noctalia plugins lint .
```

При выпуске новой версии измените `version` в соответствующем `plugin.toml`, затем повторно сгенерируйте `catalog.toml`. Generator также добавляет `[[plugin.release]]` для найденных в git-истории более старых уровней Plugin API.

Если разработка велась в монорепозитории, изменения можно отправить обратно:

```bash
git subtree push --prefix=llm-usage \
  git@github.com:shdwsl/umbriel-llm-usage.git main

git subtree push --prefix=umbriel-bluetooth-status \
  git@github.com:shdwsl/umbriel-bluetooth-status.git main
```

## Публикация этого source

После создания репозитория `shdwsl/umbriel-plugins` на GitHub:

```bash
git remote add origin git@github.com:shdwsl/umbriel-plugins.git
git push -u origin main
```
