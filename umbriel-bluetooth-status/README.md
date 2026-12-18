# Bluetooth Status — desktop-виджет для Noctalia (Umbriel)

Desktop-виджет Noctalia, который показывает заряд подключённых Bluetooth-устройств
в стиле виджета «Аккумуляторы» из iOS: кольцо заряда, иконка устройства по центру
и оставшийся процент под кольцом.

![Виджет в демо-режиме](screenshot.webp)

## Возможности

- Кольцо заряда для каждого подключённого устройства: заполнение по часовой
  стрелке, скруглённые концы, иконка устройства внутри.
- Процент заряда под кольцом, опционально — название устройства.
- Иконки по типу устройства: наушники, TWS-вкладыши, колонка, мышь, клавиатура,
  геймпад, телефон, планшет, ноутбук, часы, ТВ и т. д.
- Цвет кольца меняется на «низкий заряд» ниже настраиваемого порога.
- Данные из BlueZ (`org.bluez.Device1` + `org.bluez.Battery1`) через `busctl`.
- Резервный источник — UPower для устройств, у которых заряд есть только там.
- Опционально добавляет беспроводную USB-периферию из UPower (мыши, клавиатуры,
  гарнитуры через USB-приёмник).
- Пустые состояния: Bluetooth выключен, нет адаптера, нет подключённых устройств,
  ошибка чтения BlueZ.
- Автоскрытие пустого виджета, ограничение количества колец, сортировка по типу,
  заряду или названию.

## Требования

- Noctalia с поддержкой `plugin_api = 55` (Noctalia 5.6+; нужен `ui.ring`).
- Запущенный `bluetoothd` (BlueZ) и `busctl` из systemd.
- UPower — опционально, для резервного чтения заряда и USB-периферии.

## Установка

```bash
mkdir -p ~/.local/share/noctalia/plugins
ln -sfn ~/Projects/umbriel-bluetooth-status \
  ~/.local/share/noctalia/plugins/umbriel-bluetooth-status

noctalia msg plugins enable shdwsl/umbriel-bluetooth-status
```

Затем добавьте виджет на рабочий стол:

```bash
noctalia msg desktop-widgets-edit
```

Выберите тип **Bluetooth Status → devices**, поставьте его на монитор и выйдите
из редактора (`Escape` / **Done**).

## Настройки

Настройки внешнего вида открываются в инспекторе desktop-виджета; интервал
обновления — в **Settings → Plugins → Bluetooth Status**.

| Ключ | По умолчанию | Описание |
| --- | --- | --- |
| `refresh_seconds` | `15` | Как часто перечитывать устройства, в секундах |
| `show_title` | `false` | Заголовок «Аккумуляторы» над кольцами |
| `show_names` | `false` | Название устройства под процентом |
| `show_without_battery` | `false` | Показывать подключённые устройства без данных о заряде |
| `hide_when_empty` | `false` | Скрывать виджет, когда нет устройств с зарядом |
| `ring_size` | `64` | Диаметр кольца, логические px |
| `ring_thickness` | `5` | Толщина кольца, логические px |
| `icon_size` | `26` | Размер иконки внутри кольца |
| `percent_size` | `15` | Размер процента |
| `name_size` | `11` | Размер названия устройства |
| `low_threshold` | `20` | Порог низкого заряда, % |
| `color` | `primary` | Цвет заполнения кольца |
| `low_color` | `error` | Цвет кольца и процента при низком заряде |
| `track_color` | `surface_container_highest` | Цвет незаполненной части кольца |
| `icon_color` | `on_surface` | Цвет иконки |
| `sort` | `kind` | Порядок: `kind`, `battery`, `name` |
| `max_devices` | `0` | Максимум колец; `0` — все |
| `include_usb_peripherals` | `false` | Добавлять периферию из UPower без Bluetooth |

### Точные цвета iOS

По умолчанию кольцо следует палитре Noctalia (`primary` / `error`). Если нужны
классические зелёный и красный из iOS, задайте в настройках виджета:

```toml
[desktop_widgets.widget.bluetooth_devices.settings]
color       = "#34C759"
low_color   = "#FF3B30"
track_color = "#34C75933"
icon_color  = "#FFFFFF"
```

## Проверка и отладка

```bash
# принудительно обновить данные
noctalia msg plugin shdwsl/umbriel-bluetooth-status:devices all refresh

# посмотреть состояние в логе
noctalia msg plugin shdwsl/umbriel-bluetooth-status:devices all status

# включить/выключить демо-устройства (iPhone, наушники, часы)
noctalia msg plugin shdwsl/umbriel-bluetooth-status:devices all demo on
noctalia msg plugin shdwsl/umbriel-bluetooth-status:devices all demo off
```

Клик по виджету также обновляет данные.

## Как читаются данные

1. `busctl --system --json=short call org.bluez / org.freedesktop.DBus.ObjectManager GetManagedObjects`
2. Из `org.bluez.Device1` берутся только `Connected = true`: адрес, `Alias`,
   `Icon`. `org.bluez.Battery1.Percentage` даёт заряд.
3. Если у подключённого устройства нет `Battery1`, виджет читает дерево UPower
   и сопоставляет устройства по `NativePath` (адрес Bluetooth) или `Model`.
4. При `include_usb_peripherals = true` в список добавляются периферийные
   устройства UPower, не найденные в BlueZ.

Устройство исчезает из виджета, когда BlueZ сообщает `Connected = false`:
у большинства устройств заряд перестаёт публиковаться в отключённом состоянии.

## Структура

```
plugin.toml        манифест и схема настроек
desktop.luau       отрисовка колец и пустых состояний
lib/bluez.luau     чтение BlueZ/UPower, классификация устройств, сортировка
translations/      en + ru
screenshot.webp    пример в демо-режиме
```

## Лицензия

MIT
