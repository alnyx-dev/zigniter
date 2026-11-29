from __future__ import annotations

import ctypes
import json
import os
import platform
from dataclasses import dataclass
from enum import IntEnum
from pathlib import Path
from typing import Any, Callable


class EventType(IntEnum):
    PROGRESS = 1
    STAGE = 2
    GAME_LOG = 3
    EXIT = 4
    ERROR = 5
    AUTH_CODE = 6
    CRASH_REPORT = 7


class ErrorCode(IntEnum):
    OK = 0
    NULL_ENGINE = -1
    INVALID_ARG = -2
    INVALID_INSTANCE_DIR = -3
    INVALID_VERSION_ID = -4
    INVALID_USERNAME = -5
    UUID_ALLOC = -6
    PREPARE_FAILED = -10
    LAUNCH_FAILED = -11
    CANCELED = -13
    MANIFEST_FETCH = -14
    VERSION_NOT_FOUND = -15
    VERSION_NOT_PREPARED = -16
    JAVA_NOT_FOUND = -17
    SHA1_MISMATCH = -18
    SHA256_MISMATCH = -19
    SIZE_MISMATCH = -20
    UNSAFE_PATH = -21
    AUTH_FAILED = -22
    AUTH_DECLINED = -23
    AUTH_EXPIRED = -24
    MINECRAFT_NOT_OWNED = -25
    MINECRAFT_PROFILE_MISSING = -26
    AUTHLIB_INJECTOR_FAILED = -27
    LOADER_VERSION_NOT_FOUND = -28
    INSTANCE_FAILED = -29
    SHA512_MISMATCH = -30
    MRPACK_FAILED = -31
    MODRINTH_FAILED = -32
    CURSEFORGE_FAILED = -33


class AuthProvider(IntEnum):
    OFFLINE = 0
    MICROSOFT = 1
    YGGDRASIL = 2


class ZigniterError(RuntimeError):
    def __init__(self, code: int, message: str = "") -> None:
        self.code = code
        try:
            name = ErrorCode(code).name
        except ValueError:
            name = f"ERR_{code}"
        super().__init__(f"Zigniter {name} ({code}): {message}" if message else f"Zigniter {name} ({code})")


@dataclass(slots=True)
class Event:
    type: EventType
    current: int
    total: int
    code: int
    text: str


@dataclass(slots=True)
class AuthAccount:
    provider: AuthProvider
    username: str
    uuid: str
    access_token: str
    refresh_token: str | None = None
    custom_auth_url: str | None = None
    expires_at: int = 0


class _CEvent(ctypes.Structure):
    _fields_ = [
        ("type", ctypes.c_int),
        ("current", ctypes.c_uint64),
        ("total", ctypes.c_uint64),
        ("code", ctypes.c_int32),
        ("text", ctypes.c_void_p),
        ("text_len", ctypes.c_size_t),
    ]


_EVENT_CALLBACK = ctypes.CFUNCTYPE(None, ctypes.POINTER(_CEvent), ctypes.c_void_p)


class _CConfig(ctypes.Structure):
    _fields_ = [
        ("root_dir", ctypes.c_char_p),
        ("max_concurrent_downloads", ctypes.c_uint32),
        ("on_event", _EVENT_CALLBACK),
        ("userdata", ctypes.c_void_p),
    ]


class _CLaunchOptions(ctypes.Structure):
    _fields_ = [
        ("instance_dir", ctypes.c_char_p),
        ("version_id", ctypes.c_char_p),
        ("username", ctypes.c_char_p),
        ("uuid", ctypes.c_char_p),
        ("access_token", ctypes.c_char_p),
        ("custom_auth_url", ctypes.c_char_p),
        ("ram_mb", ctypes.c_uint32),
        ("java_path", ctypes.c_char_p),
    ]


class _CAuthAccount(ctypes.Structure):
    _fields_ = [
        ("provider", ctypes.c_int),
        ("username", ctypes.c_void_p),
        ("uuid", ctypes.c_void_p),
        ("access_token", ctypes.c_void_p),
        ("refresh_token", ctypes.c_void_p),
        ("custom_auth_url", ctypes.c_void_p),
        ("expires_at", ctypes.c_int64),
    ]


def _default_lib_name() -> str:
    sys_name = platform.system()
    if sys_name == "Windows":
        return "zigniter.dll"
    if sys_name == "Darwin":
        return "libzigniter.dylib"
    return "libzigniter.so"


def _find_library(lib_path: str | os.PathLike[str] | None = None) -> str:
    if lib_path is not None:
        return str(lib_path)
    if env := os.environ.get("ZIGNITER_LIB_PATH"):
        return env
    name = _default_lib_name()
    here = Path(__file__).resolve().parent
    repo_root = here.parents[2]
    candidates = [
        here / name,
        repo_root / "zig-out" / "bin" / name,
        repo_root / "zig-out" / "lib" / name,
    ]
    for cand in candidates:
        if cand.is_file():
            return str(cand)
    return name


_cached_lib: ctypes.CDLL | None = None


def _load_lib(lib_path: str | os.PathLike[str] | None = None) -> ctypes.CDLL:
    global _cached_lib
    if _cached_lib is not None and lib_path is None:
        return _cached_lib

    lib = ctypes.CDLL(_find_library(lib_path))

    lib.zigniter_version.argtypes = []
    lib.zigniter_version.restype = ctypes.c_char_p

    lib.zigniter_free_string.argtypes = [ctypes.c_void_p]
    lib.zigniter_free_string.restype = None

    lib.zigniter_free_auth_account.argtypes = [ctypes.POINTER(_CAuthAccount)]
    lib.zigniter_free_auth_account.restype = None

    lib.zigniter_create.argtypes = [ctypes.POINTER(_CConfig)]
    lib.zigniter_create.restype = ctypes.c_void_p

    lib.zigniter_destroy.argtypes = [ctypes.c_void_p]
    lib.zigniter_destroy.restype = None

    lib.zigniter_cancel.argtypes = [ctypes.c_void_p]
    lib.zigniter_cancel.restype = None

    lib.zigniter_prepare_version.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
    lib.zigniter_prepare_version.restype = ctypes.c_int32

    lib.zigniter_launch.argtypes = [ctypes.c_void_p, ctypes.POINTER(_CLaunchOptions)]
    lib.zigniter_launch.restype = ctypes.c_int32

    lib.zigniter_launch_json.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
    lib.zigniter_launch_json.restype = ctypes.c_int32

    lib.zigniter_list_versions_json.argtypes = [ctypes.c_void_p]
    lib.zigniter_list_versions_json.restype = ctypes.c_void_p

    lib.zigniter_install_modloader.argtypes = [
        ctypes.c_void_p,
        ctypes.c_char_p,
        ctypes.c_char_p,
        ctypes.c_char_p,
        ctypes.POINTER(ctypes.c_void_p),
    ]
    lib.zigniter_install_modloader.restype = ctypes.c_int32

    lib.zigniter_list_modloader_versions_json.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_char_p]
    lib.zigniter_list_modloader_versions_json.restype = ctypes.c_void_p

    lib.zigniter_save_instance_json.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
    lib.zigniter_save_instance_json.restype = ctypes.c_int32

    lib.zigniter_load_instance_json.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
    lib.zigniter_load_instance_json.restype = ctypes.c_void_p

    lib.zigniter_list_instances_json.argtypes = [ctypes.c_void_p]
    lib.zigniter_list_instances_json.restype = ctypes.c_void_p

    lib.zigniter_delete_instance.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
    lib.zigniter_delete_instance.restype = ctypes.c_int32

    lib.zigniter_launch_instance.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_char_p]
    lib.zigniter_launch_instance.restype = ctypes.c_int32

    lib.zigniter_auth_microsoft.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.POINTER(_CAuthAccount)]
    lib.zigniter_auth_microsoft.restype = ctypes.c_int32

    lib.zigniter_auth_microsoft_refresh.argtypes = [
        ctypes.c_void_p,
        ctypes.c_char_p,
        ctypes.c_char_p,
        ctypes.POINTER(_CAuthAccount),
    ]
    lib.zigniter_auth_microsoft_refresh.restype = ctypes.c_int32

    lib.zigniter_auth_yggdrasil.argtypes = [
        ctypes.c_void_p,
        ctypes.c_char_p,
        ctypes.c_char_p,
        ctypes.c_char_p,
        ctypes.POINTER(_CAuthAccount),
    ]
    lib.zigniter_auth_yggdrasil.restype = ctypes.c_int32

    lib.zigniter_auth_yggdrasil_refresh.argtypes = [
        ctypes.c_void_p,
        ctypes.c_char_p,
        ctypes.c_char_p,
        ctypes.c_char_p,
        ctypes.POINTER(_CAuthAccount),
    ]
    lib.zigniter_auth_yggdrasil_refresh.restype = ctypes.c_int32

    lib.zigniter_save_account.argtypes = [
        ctypes.c_void_p,
        ctypes.c_char_p,
        ctypes.POINTER(_CAuthAccount),
        ctypes.c_char_p,
    ]
    lib.zigniter_save_account.restype = ctypes.c_int32

    lib.zigniter_load_account.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.POINTER(_CAuthAccount)]
    lib.zigniter_load_account.restype = ctypes.c_int32

    lib.zigniter_refresh_account.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.POINTER(_CAuthAccount)]
    lib.zigniter_refresh_account.restype = ctypes.c_int32

    lib.zigniter_delete_account.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
    lib.zigniter_delete_account.restype = ctypes.c_int32

    lib.zigniter_list_accounts_json.argtypes = [ctypes.c_void_p]
    lib.zigniter_list_accounts_json.restype = ctypes.c_void_p

    lib.zigniter_find_system_java.argtypes = [ctypes.c_void_p, ctypes.c_uint32]
    lib.zigniter_find_system_java.restype = ctypes.c_void_p

    lib.zigniter_offline_uuid.argtypes = [ctypes.c_char_p]
    lib.zigniter_offline_uuid.restype = ctypes.c_void_p

    lib.zigniter_curseforge_search_json.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
    lib.zigniter_curseforge_search_json.restype = ctypes.c_void_p

    lib.zigniter_curseforge_import_json.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
    lib.zigniter_curseforge_import_json.restype = ctypes.c_void_p

    lib.zigniter_import_mrpack_json.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
    lib.zigniter_import_mrpack_json.restype = ctypes.c_void_p

    lib.zigniter_modrinth_search_json.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
    lib.zigniter_modrinth_search_json.restype = ctypes.c_void_p

    lib.zigniter_modrinth_versions_json.argtypes = [
        ctypes.c_void_p,
        ctypes.c_char_p,
        ctypes.c_char_p,
        ctypes.c_char_p,
    ]
    lib.zigniter_modrinth_versions_json.restype = ctypes.c_void_p

    lib.zigniter_modrinth_install_json.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
    lib.zigniter_modrinth_install_json.restype = ctypes.c_void_p

    lib.zigniter_list_instance_mods_json.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
    lib.zigniter_list_instance_mods_json.restype = ctypes.c_void_p

    lib.zigniter_remove_instance_mod.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_char_p]
    lib.zigniter_remove_instance_mod.restype = ctypes.c_int32

    lib.zigniter_diagnose_crash_json.argtypes = [ctypes.c_char_p, ctypes.c_int32, ctypes.c_uint32]
    lib.zigniter_diagnose_crash_json.restype = ctypes.c_void_p

    if lib_path is None:
        _cached_lib = lib
    return lib


def _enc(value: str | None) -> bytes | None:
    return None if value is None else value.encode("utf-8")


def _take_owned_str(lib: ctypes.CDLL, ptr: int | None) -> str | None:
    if not ptr:
        return None
    try:
        return ctypes.string_at(ptr).decode("utf-8")
    finally:
        lib.zigniter_free_string(ptr)


def _take_account(lib: ctypes.CDLL, raw: _CAuthAccount) -> AuthAccount:
    try:
        return AuthAccount(
            provider=AuthProvider(raw.provider),
            username=ctypes.string_at(raw.username).decode("utf-8") if raw.username else "",
            uuid=ctypes.string_at(raw.uuid).decode("utf-8") if raw.uuid else "",
            access_token=ctypes.string_at(raw.access_token).decode("utf-8") if raw.access_token else "",
            refresh_token=ctypes.string_at(raw.refresh_token).decode("utf-8") if raw.refresh_token else None,
            custom_auth_url=ctypes.string_at(raw.custom_auth_url).decode("utf-8") if raw.custom_auth_url else None,
            expires_at=int(raw.expires_at),
        )
    finally:
        lib.zigniter_free_auth_account(ctypes.byref(raw))


def library_version(lib_path: str | os.PathLike[str] | None = None) -> str:
    lib = _load_lib(lib_path)
    return lib.zigniter_version().decode("utf-8")


def offline_uuid(username: str, lib_path: str | os.PathLike[str] | None = None) -> str:
    lib = _load_lib(lib_path)
    res = _take_owned_str(lib, lib.zigniter_offline_uuid(_enc(username)))
    if res is None:
        raise ZigniterError(ErrorCode.INVALID_USERNAME, "Empty username")
    return res


def diagnose_crash(
    log_text: str,
    exit_code: int = 1,
    ram_mb: int = 4096,
    lib_path: str | os.PathLike[str] | None = None,
) -> dict[str, Any]:
    lib = _load_lib(lib_path)
    raw = _take_owned_str(lib, lib.zigniter_diagnose_crash_json(_enc(log_text), exit_code, ram_mb))
    if raw is None:
        raise ZigniterError(ErrorCode.INVALID_ARG, "Failed to diagnose crash text")
    return json.loads(raw)


class Engine:
    def __init__(
        self,
        root_dir: str | os.PathLike[str],
        *,
        max_concurrent_downloads: int = 16,
        on_event: Callable[[Event], None] | None = None,
        lib_path: str | os.PathLike[str] | None = None,
    ) -> None:
        self._lib = _load_lib(lib_path)
        self._last_error = ""
        self._user_cb = on_event

        def _trampoline(ev_ptr: Any, _userdata: Any) -> None:
            ev = ev_ptr.contents
            text = ctypes.string_at(ev.text, ev.text_len).decode("utf-8", errors="replace") if ev.text and ev.text_len else ""
            if ev.type == EventType.ERROR and text:
                self._last_error = text
            if self._user_cb is not None:
                self._user_cb(Event(EventType(ev.type), ev.current, ev.total, ev.code, text))

        self._c_cb = _EVENT_CALLBACK(_trampoline)
        cfg = _CConfig(
            root_dir=os.fspath(root_dir).encode("utf-8"),
            max_concurrent_downloads=max_concurrent_downloads,
            on_event=self._c_cb,
            userdata=None,
        )
        self._handle = self._lib.zigniter_create(ctypes.byref(cfg))
        if not self._handle:
            raise ZigniterError(ErrorCode.INVALID_ARG, "Failed to create ZigniterEngine")

    def __enter__(self) -> Engine:
        return self

    def __exit__(self, *_: object) -> None:
        self.close()

    def close(self) -> None:
        if getattr(self, "_handle", None):
            self._lib.zigniter_destroy(self._handle)
            self._handle = None

    def __del__(self) -> None:
        self.close()

    def _require_handle(self) -> int:
        if not self._handle:
            raise ZigniterError(ErrorCode.NULL_ENGINE, "Engine is closed")
        return self._handle

    def _check(self, code: int) -> None:
        if code != 0:
            raise ZigniterError(code, self._last_error)

    def cancel(self) -> None:
        if self._handle:
            self._lib.zigniter_cancel(self._handle)

    def prepare_version(self, version_id: str = "latest") -> None:
        self._last_error = ""
        self._check(self._lib.zigniter_prepare_version(self._require_handle(), _enc(version_id)))

    def launch(
        self,
        instance_dir: str | os.PathLike[str],
        version_id: str,
        username: str,
        *,
        uuid: str | None = None,
        access_token: str | None = None,
        custom_auth_url: str | None = None,
        ram_mb: int = 4096,
        java_path: str | None = None,
    ) -> None:
        self._last_error = ""
        opts = _CLaunchOptions(
            instance_dir=os.fspath(instance_dir).encode("utf-8"),
            version_id=_enc(version_id),
            username=_enc(username),
            uuid=_enc(uuid),
            access_token=_enc(access_token),
            custom_auth_url=_enc(custom_auth_url),
            ram_mb=ram_mb,
            java_path=_enc(java_path),
        )
        self._check(self._lib.zigniter_launch(self._require_handle(), ctypes.byref(opts)))

    def launch_json(self, options: dict[str, Any]) -> None:
        self._last_error = ""
        payload = json.dumps(options).encode("utf-8")
        self._check(self._lib.zigniter_launch_json(self._require_handle(), payload))

    def list_versions(self) -> dict[str, Any]:
        self._last_error = ""
        raw = _take_owned_str(self._lib, self._lib.zigniter_list_versions_json(self._require_handle()))
        if raw is None:
            raise ZigniterError(ErrorCode.MANIFEST_FETCH, self._last_error)
        return json.loads(raw)

    def install_modloader(self, loader: str, minecraft_version: str, loader_version: str | None = None) -> str:
        self._last_error = ""
        out_id = ctypes.c_void_p()
        code = self._lib.zigniter_install_modloader(
            self._require_handle(),
            _enc(loader),
            _enc(minecraft_version),
            _enc(loader_version),
            ctypes.byref(out_id),
        )
        self._check(code)
        res = _take_owned_str(self._lib, out_id.value)
        if res is None:
            raise ZigniterError(ErrorCode.PREPARE_FAILED, "Missing loader version id")
        return res

    def list_modloader_versions(self, loader: str, minecraft_version: str) -> list[dict[str, Any]]:
        self._last_error = ""
        raw = _take_owned_str(
            self._lib,
            self._lib.zigniter_list_modloader_versions_json(
                self._require_handle(),
                _enc(loader),
                _enc(minecraft_version),
            ),
        )
        if raw is None:
            raise ZigniterError(ErrorCode.LOADER_VERSION_NOT_FOUND, self._last_error)
        return json.loads(raw)

    def save_instance(self, config: dict[str, Any]) -> None:
        self._last_error = ""
        self._check(self._lib.zigniter_save_instance_json(self._require_handle(), json.dumps(config).encode("utf-8")))

    def load_instance(self, name: str) -> dict[str, Any]:
        self._last_error = ""
        raw = _take_owned_str(self._lib, self._lib.zigniter_load_instance_json(self._require_handle(), _enc(name)))
        if raw is None:
            raise ZigniterError(ErrorCode.INSTANCE_FAILED, self._last_error)
        return json.loads(raw)

    def list_instances(self) -> list[dict[str, Any]]:
        self._last_error = ""
        raw = _take_owned_str(self._lib, self._lib.zigniter_list_instances_json(self._require_handle()))
        if raw is None:
            raise ZigniterError(ErrorCode.INSTANCE_FAILED, self._last_error)
        return json.loads(raw)

    def delete_instance(self, name: str) -> None:
        self._last_error = ""
        self._check(self._lib.zigniter_delete_instance(self._require_handle(), _enc(name)))

    def launch_instance(self, name: str, overrides: dict[str, Any] | None = None) -> None:
        self._last_error = ""
        payload = json.dumps(overrides).encode("utf-8") if overrides is not None else None
        self._check(self._lib.zigniter_launch_instance(self._require_handle(), _enc(name), payload))

    def auth_microsoft(self, client_id: str | None = None) -> AuthAccount:
        self._last_error = ""
        out = _CAuthAccount()
        self._check(self._lib.zigniter_auth_microsoft(self._require_handle(), _enc(client_id), ctypes.byref(out)))
        return _take_account(self._lib, out)

    def auth_microsoft_refresh(self, refresh_token: str, client_id: str | None = None) -> AuthAccount:
        self._last_error = ""
        out = _CAuthAccount()
        self._check(
            self._lib.zigniter_auth_microsoft_refresh(
                self._require_handle(),
                _enc(refresh_token),
                _enc(client_id),
                ctypes.byref(out),
            )
        )
        return _take_account(self._lib, out)

    def auth_yggdrasil(self, server_url: str, username: str, password: str) -> AuthAccount:
        self._last_error = ""
        out = _CAuthAccount()
        self._check(
            self._lib.zigniter_auth_yggdrasil(
                self._require_handle(),
                _enc(server_url),
                _enc(username),
                _enc(password),
                ctypes.byref(out),
            )
        )
        return _take_account(self._lib, out)

    def auth_yggdrasil_refresh(
        self,
        server_url: str,
        access_token: str,
        client_token: str | None = None,
    ) -> AuthAccount:
        self._last_error = ""
        out = _CAuthAccount()
        self._check(
            self._lib.zigniter_auth_yggdrasil_refresh(
                self._require_handle(),
                _enc(server_url),
                _enc(access_token),
                _enc(client_token),
                ctypes.byref(out),
            )
        )
        return _take_account(self._lib, out)

    def save_account(self, account_name: str, account: AuthAccount, client_id: str | None = None) -> None:
        self._last_error = ""
        u_b = account.username.encode("utf-8")
        id_b = account.uuid.encode("utf-8")
        at_b = account.access_token.encode("utf-8")
        rt_b = account.refresh_token.encode("utf-8") if account.refresh_token else None
        url_b = account.custom_auth_url.encode("utf-8") if account.custom_auth_url else None
        raw = _CAuthAccount(
            provider=int(account.provider),
            username=ctypes.cast(ctypes.c_char_p(u_b), ctypes.c_void_p).value,
            uuid=ctypes.cast(ctypes.c_char_p(id_b), ctypes.c_void_p).value,
            access_token=ctypes.cast(ctypes.c_char_p(at_b), ctypes.c_void_p).value,
            refresh_token=ctypes.cast(ctypes.c_char_p(rt_b), ctypes.c_void_p).value if rt_b else None,
            custom_auth_url=ctypes.cast(ctypes.c_char_p(url_b), ctypes.c_void_p).value if url_b else None,
            expires_at=account.expires_at,
        )
        self._check(
            self._lib.zigniter_save_account(
                self._require_handle(),
                _enc(account_name),
                ctypes.byref(raw),
                _enc(client_id),
            )
        )

    def load_account(self, account_name: str) -> AuthAccount:
        self._last_error = ""
        out = _CAuthAccount()
        self._check(self._lib.zigniter_load_account(self._require_handle(), _enc(account_name), ctypes.byref(out)))
        return _take_account(self._lib, out)

    def refresh_account(self, account_name: str) -> AuthAccount:
        self._last_error = ""
        out = _CAuthAccount()
        self._check(self._lib.zigniter_refresh_account(self._require_handle(), _enc(account_name), ctypes.byref(out)))
        return _take_account(self._lib, out)

    def delete_account(self, account_name: str) -> None:
        self._last_error = ""
        self._check(self._lib.zigniter_delete_account(self._require_handle(), _enc(account_name)))

    def list_accounts(self) -> list[str]:
        self._last_error = ""
        raw = _take_owned_str(self._lib, self._lib.zigniter_list_accounts_json(self._require_handle()))
        if raw is None:
            raise ZigniterError(ErrorCode.AUTH_FAILED, self._last_error)
        return json.loads(raw)

    def curseforge_search(self, options: dict[str, Any] | None = None) -> dict[str, Any]:
        """Search the CurseForge catalog."""
        self._last_error = ""
        payload = json.dumps(options or {}).encode("utf-8")
        raw = _take_owned_str(self._lib, self._lib.zigniter_curseforge_search_json(self._require_handle(), payload))
        if raw is None:
            raise ZigniterError(ErrorCode.CURSEFORGE_FAILED, self._last_error)
        return json.loads(raw)

    def curseforge_import(self, options: dict[str, Any]) -> dict[str, Any]:
        """Import a CurseForge ZIP or return the files needed to complete it manually."""
        self._last_error = ""
        payload = json.dumps(options).encode("utf-8")
        raw = _take_owned_str(self._lib, self._lib.zigniter_curseforge_import_json(self._require_handle(), payload))
        if raw is None:
            raise ZigniterError(ErrorCode.CURSEFORGE_FAILED, self._last_error)
        return json.loads(raw)

    def import_mrpack(self, options: dict[str, Any]) -> dict[str, Any]:
        self._last_error = ""
        raw = _take_owned_str(
            self._lib,
            self._lib.zigniter_import_mrpack_json(self._require_handle(), json.dumps(options).encode("utf-8")),
        )
        if raw is None:
            raise ZigniterError(ErrorCode.MRPACK_FAILED, self._last_error)
        return json.loads(raw)

    def modrinth_search(self, options: dict[str, Any] | None = None) -> dict[str, Any]:
        self._last_error = ""
        payload = json.dumps(options or {}).encode("utf-8")
        raw = _take_owned_str(self._lib, self._lib.zigniter_modrinth_search_json(self._require_handle(), payload))
        if raw is None:
            raise ZigniterError(ErrorCode.MODRINTH_FAILED, self._last_error)
        return json.loads(raw)

    def modrinth_versions(
        self,
        project: str,
        game_version: str | None = None,
        loader: str | None = None,
    ) -> list[dict[str, Any]]:
        self._last_error = ""
        raw = _take_owned_str(
            self._lib,
            self._lib.zigniter_modrinth_versions_json(
                self._require_handle(),
                _enc(project),
                _enc(game_version),
                _enc(loader),
            ),
        )
        if raw is None:
            raise ZigniterError(ErrorCode.MODRINTH_FAILED, self._last_error)
        return json.loads(raw)

    def modrinth_install(self, options: dict[str, Any]) -> dict[str, Any]:
        self._last_error = ""
        raw = _take_owned_str(
            self._lib,
            self._lib.zigniter_modrinth_install_json(self._require_handle(), json.dumps(options).encode("utf-8")),
        )
        if raw is None:
            raise ZigniterError(ErrorCode.MODRINTH_FAILED, self._last_error)
        return json.loads(raw)

    def list_instance_mods(self, instance_name: str) -> list[dict[str, Any]]:
        self._last_error = ""
        raw = _take_owned_str(
            self._lib,
            self._lib.zigniter_list_instance_mods_json(self._require_handle(), _enc(instance_name)),
        )
        if raw is None:
            raise ZigniterError(ErrorCode.INSTANCE_FAILED, self._last_error)
        return json.loads(raw)

    def remove_instance_mod(self, instance_name: str, target: str) -> None:
        self._last_error = ""
        self._check(self._lib.zigniter_remove_instance_mod(self._require_handle(), _enc(instance_name), _enc(target)))

    def find_system_java(self, major_version: int = 25) -> str | None:
        return _take_owned_str(self._lib, self._lib.zigniter_find_system_java(self._require_handle(), major_version))