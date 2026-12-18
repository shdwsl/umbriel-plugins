"""KWallet D-Bus secret store compatible with kde-ai-usage-widget.

Reads and writes passwords in KWallet's network wallet under folder
"KDE AI Usage", using the exact same entry keys (`proxy-<sha256>`,
`openrouter-api-key-v1`, `codex-device-tokens-v1-<profile>`).
"""

from __future__ import annotations

from typing import Optional

WALLET_FOLDER = "KDE AI Usage"
APP_ID = "umbriel-llm-usage"


class SecretStoreError(Exception):
    """Raised when KWallet cannot be opened or accessed."""


class KWalletSecretStore:
    def __init__(self, folder: str = WALLET_FOLDER, app_id: str = APP_ID) -> None:
        self._folder = folder
        self._app_id = app_id

    def _open_wallet(self):
        try:
            import dbus  # type: ignore
        except ImportError as exc:
            raise SecretStoreError("Python D-Bus module is not installed.") from exc

        try:
            bus = dbus.SessionBus()
            proxy = bus.get_object("org.kde.kwalletd6", "/modules/kwalletd6")
            iface = dbus.Interface(proxy, "org.kde.KWallet")
            wallet_name = str(iface.networkWallet())
            handle = int(iface.open(wallet_name, dbus.Int64(0), self._app_id))
            if handle < 0:
                raise SecretStoreError("KWallet rejected open request.")
            if not bool(iface.hasFolder(handle, self._folder, self._app_id)):
                iface.createFolder(handle, self._folder, self._app_id)
            return iface, handle
        except SecretStoreError:
            raise
        except Exception as exc:
            raise SecretStoreError(f"KWallet D-Bus error: {exc}") from exc

    def read(self, key: str) -> Optional[str]:
        iface, handle = self._open_wallet()
        try:
            if not bool(iface.hasEntry(handle, self._folder, key, self._app_id)):
                return ""
            value = iface.readPassword(handle, self._folder, key, self._app_id)
            return str(value)
        finally:
            try:
                iface.close(handle, False, self._app_id)
            except Exception:
                pass

    def write(self, key: str, value: str) -> bool:
        iface, handle = self._open_wallet()
        try:
            rc = int(iface.writePassword(handle, self._folder, key, value, self._app_id))
            return rc == 0
        finally:
            try:
                iface.close(handle, False, self._app_id)
            except Exception:
                pass
