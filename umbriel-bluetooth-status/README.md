# Bluetooth Status — Desktop Widget for Noctalia (Umbriel)

A Noctalia desktop widget that displays the battery level of connected Bluetooth
devices in the style of the iOS Batteries widget: a battery ring, a device icon
in the center, and the remaining percentage below the ring.

![Widget in demo mode](screenshot.webp)

## Features

- A battery ring for each connected device: clockwise fill, rounded ends, and a
  device icon inside.
- Battery percentage below the ring, with an optional device name.
- Device-specific icons: headphones, TWS earbuds, speakers, mice, keyboards,
  gamepads, phones, tablets, laptops, watches, TVs, and more.
- The ring color changes to the low-battery color below a configurable threshold.
- Reads BlueZ data (`org.bluez.Device1` + `org.bluez.Battery1`) through `busctl`.
- Uses UPower as a fallback for devices whose battery level is available only there.
- Optionally adds wireless USB peripherals from UPower (mice, keyboards, and
  headsets connected through a USB receiver).
- Empty states: Bluetooth disabled, no adapter, no connected devices, or a BlueZ
  read error.
- Automatically hides the empty widget, limits the number of rings, and sorts
  devices by type, battery level, or name.

## Requirements

- Noctalia with support for `plugin_api = 55` (Noctalia 5.6+; requires `ui.ring`).
- A running `bluetoothd` (BlueZ) and `busctl` from systemd.
- UPower is optional and provides fallback battery readings and USB peripherals.

## Installation

```bash
mkdir -p ~/.local/share/noctalia/plugins
ln -sfn ~/Projects/umbriel-bluetooth-status \
  ~/.local/share/noctalia/plugins/umbriel-bluetooth-status

noctalia msg plugins enable shdwsl/umbriel-bluetooth-status
```

Then add the widget to the desktop:

```bash
noctalia msg desktop-widgets-edit
```

Select **Bluetooth Status → devices**, place it on a monitor, and exit the
editor (`Escape` / **Done**).

## Settings

Appearance settings are available in the desktop widget inspector; the refresh
interval is available under **Settings → Plugins → Bluetooth Status**.

| Key | Default | Description |
| --- | --- | --- |
| `refresh_seconds` | `15` | How often to reread device data, in seconds |
| `show_title` | `false` | Show the Batteries title above the rings |
| `show_names` | `false` | Show the device name below the percentage |
| `show_without_battery` | `false` | Show connected devices without battery data |
| `hide_when_empty` | `false` | Hide the widget when no devices have battery data |
| `ring_size` | `64` | Ring diameter, in logical pixels |
| `ring_thickness` | `5` | Ring thickness, in logical pixels |
| `icon_size` | `26` | Size of the icon inside the ring |
| `percent_size` | `15` | Percentage font size |
| `name_size` | `11` | Device name font size |
| `low_threshold` | `20` | Low-battery threshold, in percent |
| `color` | `primary` | Ring fill color |
| `low_color` | `error` | Ring and percentage color at low battery |
| `track_color` | `surface_container_highest` | Color of the unfilled part of the ring |
| `icon_color` | `on_surface` | Icon color |
| `sort` | `kind` | Order: `kind`, `battery`, or `name` |
| `max_devices` | `0` | Maximum number of rings; `0` means all |
| `include_usb_peripherals` | `false` | Add non-Bluetooth peripherals from UPower |

### Exact iOS colors

By default, the ring follows the Noctalia palette (`primary` / `error`). To use
the classic green and red colors from iOS, set the following widget settings:

```toml
[desktop_widgets.widget.bluetooth_devices.settings]
color       = "#34C759"
low_color   = "#FF3B30"
track_color = "#34C75933"
icon_color  = "#FFFFFF"
```

## Testing and debugging

```bash
# Force a data refresh
noctalia msg plugin shdwsl/umbriel-bluetooth-status:devices all refresh

# Show the current state in the log
noctalia msg plugin shdwsl/umbriel-bluetooth-status:devices all status

# Enable/disable demo devices (iPhone, headphones, and watch)
noctalia msg plugin shdwsl/umbriel-bluetooth-status:devices all demo on
noctalia msg plugin shdwsl/umbriel-bluetooth-status:devices all demo off
```

Clicking the widget also refreshes its data.

## How data is read

1. `busctl --system --json=short call org.bluez / org.freedesktop.DBus.ObjectManager GetManagedObjects`
2. Only devices with `Connected = true` are taken from `org.bluez.Device1`,
   including their address, `Alias`, and `Icon`. The battery level comes from
   `org.bluez.Battery1.Percentage`.
3. If a connected device has no `Battery1`, the widget reads the UPower device
   tree and matches devices by `NativePath` (Bluetooth address) or `Model`.
4. When `include_usb_peripherals = true`, UPower peripherals not found in BlueZ
   are added to the list.

A device disappears from the widget when BlueZ reports `Connected = false`:
most devices stop publishing their battery level while disconnected.

## Structure

```
plugin.toml        manifest and settings schema
desktop.luau       ring rendering and empty states
lib/bluez.luau     BlueZ/UPower reading, device classification, and sorting
translations/      en + ru
screenshot.webp    demo-mode example
```

## License

MIT
