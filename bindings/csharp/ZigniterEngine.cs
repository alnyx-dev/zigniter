using System.Runtime.InteropServices;

namespace Zigniter;

public sealed record ZigniterEvent(
    ZigniterEventType Type,
    ulong Current,
    ulong Total,
    int Code,
    string Text
);

public sealed record AuthAccount(
    ZigniterAuthProvider Provider,
    string Username,
    string Uuid,
    string AccessToken,
    string? RefreshToken = null,
    string? CustomAuthUrl = null,
    long ExpiresAt = 0
);

public sealed class ZigniterException(ZigniterErrorCode errorCode, string? message = null)
    : Exception(string.IsNullOrEmpty(message) ? $"Zigniter error: {errorCode} ({(int)errorCode})" : $"{errorCode} ({(int)errorCode}): {message}")
{
    public ZigniterErrorCode ErrorCode { get; } = errorCode;
}

public sealed class ZigniterEngine : IDisposable
{
    private IntPtr _handle;
    private readonly NativeEventCallback _callbackDelegate;
    private GCHandle _callbackHandle;
    private readonly Action<ZigniterEvent>? _userCallback;
    private string? _lastError;

    public ZigniterEngine(string rootDir, uint maxConcurrentDownloads = 16, Action<ZigniterEvent>? onEvent = null)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(rootDir);
        _userCallback = onEvent;
        _callbackDelegate = HandleNativeEvent;
        _callbackHandle = GCHandle.Alloc(_callbackDelegate);

        IntPtr rootPtr = Marshal.StringToCoTaskMemUTF8(rootDir);
        try
        {
            var cfg = new NativeConfig
            {
                RootDir = rootPtr,
                MaxConcurrentDownloads = maxConcurrentDownloads,
                OnEvent = Marshal.GetFunctionPointerForDelegate(_callbackDelegate),
                Userdata = IntPtr.Zero,
            };
            _handle = NativeMethods.zigniter_create(ref cfg);
            if (_handle == IntPtr.Zero)
            {
                _callbackHandle.Free();
                throw new ZigniterException(ZigniterErrorCode.InvalidArg, "Failed to initialize ZigniterEngine.");
            }
        }
        finally
        {
            Marshal.ZeroFreeCoTaskMemUTF8(rootPtr);
        }
    }

    public static string Version =>
        Marshal.PtrToStringUTF8(NativeMethods.zigniter_version()) ?? "0.6.0";

    public static string OfflineUuid(string username) =>
        TakeOwnedString(NativeMethods.zigniter_offline_uuid(username))
        ?? throw new ZigniterException(ZigniterErrorCode.InvalidUsername);

    public static string DiagnoseCrashJson(string logText, int exitCode = 1, uint ramMb = 4096) =>
        TakeOwnedString(NativeMethods.zigniter_diagnose_crash_json(logText, exitCode, ramMb))
        ?? throw new ZigniterException(ZigniterErrorCode.InvalidArg);

    private void HandleNativeEvent(ref NativeEvent ev, IntPtr userdata)
    {
        string text = ev.Text != IntPtr.Zero && ev.TextLen > 0
            ? Marshal.PtrToStringUTF8(ev.Text, checked((int)ev.TextLen)) ?? string.Empty
            : string.Empty;

        if (ev.Type == ZigniterEventType.Error && text.Length > 0)
            _lastError = text;

        _userCallback?.Invoke(new ZigniterEvent(ev.Type, ev.Current, ev.Total, ev.Code, text));
    }

    private IntPtr RequireHandle()
    {
        ObjectDisposedException.ThrowIf(_handle == IntPtr.Zero, this);
        return _handle;
    }

    private void ThrowIfError(int code)
    {
        if (code != 0)
            throw new ZigniterException((ZigniterErrorCode)code, _lastError);
    }

    private static string? TakeOwnedString(IntPtr ptr)
    {
        if (ptr == IntPtr.Zero) return null;
        try
        {
            return Marshal.PtrToStringUTF8(ptr);
        }
        finally
        {
            NativeMethods.zigniter_free_string(ptr);
        }
    }

    private static AuthAccount TakeAuthAccount(ref NativeAuthAccount raw)
    {
        try
        {
            return new AuthAccount(
                raw.Provider,
                Marshal.PtrToStringUTF8(raw.Username) ?? string.Empty,
                Marshal.PtrToStringUTF8(raw.Uuid) ?? string.Empty,
                Marshal.PtrToStringUTF8(raw.AccessToken) ?? string.Empty,
                Marshal.PtrToStringUTF8(raw.RefreshToken),
                Marshal.PtrToStringUTF8(raw.CustomAuthUrl),
                raw.ExpiresAt
            );
        }
        finally
        {
            NativeMethods.zigniter_free_auth_account(ref raw);
        }
    }

    public void Cancel()
    {
        if (_handle != IntPtr.Zero)
            NativeMethods.zigniter_cancel(_handle);
    }

    public void PrepareVersion(string versionId = "latest")
    {
        _lastError = null;
        ThrowIfError(NativeMethods.zigniter_prepare_version(RequireHandle(), versionId));
    }

    public void Launch(
        string instanceDir,
        string versionId,
        string username,
        string? uuid = null,
        string? accessToken = null,
        string? customAuthUrl = null,
        uint ramMb = 4096,
        string? javaPath = null)
    {
        _lastError = null;
        IntPtr instPtr = Marshal.StringToCoTaskMemUTF8(instanceDir);
        IntPtr verPtr = Marshal.StringToCoTaskMemUTF8(versionId);
        IntPtr userPtr = Marshal.StringToCoTaskMemUTF8(username);
        IntPtr uuidPtr = uuid is null ? IntPtr.Zero : Marshal.StringToCoTaskMemUTF8(uuid);
        IntPtr tokPtr = accessToken is null ? IntPtr.Zero : Marshal.StringToCoTaskMemUTF8(accessToken);
        IntPtr urlPtr = customAuthUrl is null ? IntPtr.Zero : Marshal.StringToCoTaskMemUTF8(customAuthUrl);
        IntPtr javaPtr = javaPath is null ? IntPtr.Zero : Marshal.StringToCoTaskMemUTF8(javaPath);
        try
        {
            var opts = new NativeLaunchOptions
            {
                InstanceDir = instPtr,
                VersionId = verPtr,
                Username = userPtr,
                Uuid = uuidPtr,
                AccessToken = tokPtr,
                CustomAuthUrl = urlPtr,
                RamMb = ramMb,
                JavaPath = javaPtr,
            };
            ThrowIfError(NativeMethods.zigniter_launch(RequireHandle(), ref opts));
        }
        finally
        {
            Marshal.ZeroFreeCoTaskMemUTF8(instPtr);
            Marshal.ZeroFreeCoTaskMemUTF8(verPtr);
            Marshal.ZeroFreeCoTaskMemUTF8(userPtr);
            if (uuidPtr != IntPtr.Zero) Marshal.ZeroFreeCoTaskMemUTF8(uuidPtr);
            if (tokPtr != IntPtr.Zero) Marshal.ZeroFreeCoTaskMemUTF8(tokPtr);
            if (urlPtr != IntPtr.Zero) Marshal.ZeroFreeCoTaskMemUTF8(urlPtr);
            if (javaPtr != IntPtr.Zero) Marshal.ZeroFreeCoTaskMemUTF8(javaPtr);
        }
    }

    public void LaunchJson(string optionsJson)
    {
        _lastError = null;
        ThrowIfError(NativeMethods.zigniter_launch_json(RequireHandle(), optionsJson));
    }

    public string ListVersionsJson()
    {
        _lastError = null;
        return TakeOwnedString(NativeMethods.zigniter_list_versions_json(RequireHandle()))
            ?? throw new ZigniterException(ZigniterErrorCode.ManifestFetch, _lastError);
    }

    public string InstallModloader(string loader, string minecraftVersion, string? loaderVersion = null)
    {
        _lastError = null;
        ThrowIfError(NativeMethods.zigniter_install_modloader(
            RequireHandle(), loader, minecraftVersion, loaderVersion, out IntPtr outId));
        return TakeOwnedString(outId)
            ?? throw new ZigniterException(ZigniterErrorCode.PrepareFailed, "Missing installed version id.");
    }

    public string ListModloaderVersionsJson(string loader, string minecraftVersion)
    {
        _lastError = null;
        return TakeOwnedString(NativeMethods.zigniter_list_modloader_versions_json(RequireHandle(), loader, minecraftVersion))
            ?? throw new ZigniterException(ZigniterErrorCode.LoaderVersionNotFound, _lastError);
    }

    public void SaveInstanceJson(string configJson)
    {
        _lastError = null;
        ThrowIfError(NativeMethods.zigniter_save_instance_json(RequireHandle(), configJson));
    }

    public string LoadInstanceJson(string name)
    {
        _lastError = null;
        return TakeOwnedString(NativeMethods.zigniter_load_instance_json(RequireHandle(), name))
            ?? throw new ZigniterException(ZigniterErrorCode.InstanceFailed, _lastError);
    }

    public string ListInstancesJson()
    {
        _lastError = null;
        return TakeOwnedString(NativeMethods.zigniter_list_instances_json(RequireHandle()))
            ?? throw new ZigniterException(ZigniterErrorCode.InstanceFailed, _lastError);
    }

    public void DeleteInstance(string name)
    {
        _lastError = null;
        ThrowIfError(NativeMethods.zigniter_delete_instance(RequireHandle(), name));
    }

    public void LaunchInstance(string name, string? overridesJson = null)
    {
        _lastError = null;
        ThrowIfError(NativeMethods.zigniter_launch_instance(RequireHandle(), name, overridesJson));
    }

    public AuthAccount AuthMicrosoft(string? clientId = null)
    {
        _lastError = null;
        ThrowIfError(NativeMethods.zigniter_auth_microsoft(RequireHandle(), clientId, out var acc));
        return TakeAuthAccount(ref acc);
    }

    public AuthAccount AuthMicrosoftRefresh(string refreshToken, string? clientId = null)
    {
        _lastError = null;
        ThrowIfError(NativeMethods.zigniter_auth_microsoft_refresh(RequireHandle(), refreshToken, clientId, out var acc));
        return TakeAuthAccount(ref acc);
    }

    public AuthAccount AuthYggdrasil(string serverUrl, string username, string password)
    {
        _lastError = null;
        ThrowIfError(NativeMethods.zigniter_auth_yggdrasil(RequireHandle(), serverUrl, username, password, out var acc));
        return TakeAuthAccount(ref acc);
    }

    public AuthAccount AuthYggdrasilRefresh(string serverUrl, string accessToken, string? clientToken = null)
    {
        _lastError = null;
        ThrowIfError(NativeMethods.zigniter_auth_yggdrasil_refresh(RequireHandle(), serverUrl, accessToken, clientToken, out var acc));
        return TakeAuthAccount(ref acc);
    }

    public void SaveAccount(string accountName, AuthAccount account, string? clientId = null)
    {
        _lastError = null;
        IntPtr uPtr = Marshal.StringToCoTaskMemUTF8(account.Username);
        IntPtr idPtr = Marshal.StringToCoTaskMemUTF8(account.Uuid);
        IntPtr atPtr = Marshal.StringToCoTaskMemUTF8(account.AccessToken);
        IntPtr rtPtr = account.RefreshToken is null ? IntPtr.Zero : Marshal.StringToCoTaskMemUTF8(account.RefreshToken);
        IntPtr urlPtr = account.CustomAuthUrl is null ? IntPtr.Zero : Marshal.StringToCoTaskMemUTF8(account.CustomAuthUrl);
        try
        {
            var raw = new NativeAuthAccount
            {
                Provider = account.Provider,
                Username = uPtr,
                Uuid = idPtr,
                AccessToken = atPtr,
                RefreshToken = rtPtr,
                CustomAuthUrl = urlPtr,
                ExpiresAt = account.ExpiresAt,
            };
            ThrowIfError(NativeMethods.zigniter_save_account(RequireHandle(), accountName, ref raw, clientId));
        }
        finally
        {
            Marshal.ZeroFreeCoTaskMemUTF8(uPtr);
            Marshal.ZeroFreeCoTaskMemUTF8(idPtr);
            Marshal.ZeroFreeCoTaskMemUTF8(atPtr);
            if (rtPtr != IntPtr.Zero) Marshal.ZeroFreeCoTaskMemUTF8(rtPtr);
            if (urlPtr != IntPtr.Zero) Marshal.ZeroFreeCoTaskMemUTF8(urlPtr);
        }
    }

    public AuthAccount LoadAccount(string accountName)
    {
        _lastError = null;
        ThrowIfError(NativeMethods.zigniter_load_account(RequireHandle(), accountName, out var acc));
        return TakeAuthAccount(ref acc);
    }

    public AuthAccount RefreshAccount(string accountName)
    {
        _lastError = null;
        ThrowIfError(NativeMethods.zigniter_refresh_account(RequireHandle(), accountName, out var acc));
        return TakeAuthAccount(ref acc);
    }

    public void DeleteAccount(string accountName)
    {
        _lastError = null;
        ThrowIfError(NativeMethods.zigniter_delete_account(RequireHandle(), accountName));
    }

    public string ListAccountsJson()
    {
        _lastError = null;
        return TakeOwnedString(NativeMethods.zigniter_list_accounts_json(RequireHandle()))
            ?? throw new ZigniterException(ZigniterErrorCode.AuthFailed, _lastError);
    }

    public string CurseForgeSearchJson(string optionsJson = "{}")
    {
        _lastError = null;
        return TakeOwnedString(NativeMethods.zigniter_curseforge_search_json(RequireHandle(), optionsJson))
            ?? throw new ZigniterException(ZigniterErrorCode.CurseForgeFailed, _lastError);
    }

    public string CurseForgeImportJson(string optionsJson)
    {
        _lastError = null;
        return TakeOwnedString(NativeMethods.zigniter_curseforge_import_json(RequireHandle(), optionsJson))
            ?? throw new ZigniterException(ZigniterErrorCode.CurseForgeFailed, _lastError);
    }

    public string ImportMrpackJson(string optionsJson)
    {
        _lastError = null;
        return TakeOwnedString(NativeMethods.zigniter_import_mrpack_json(RequireHandle(), optionsJson))
            ?? throw new ZigniterException(ZigniterErrorCode.MrpackFailed, _lastError);
    }

    public string ModrinthSearchJson(string optionsJson = "{}")
    {
        _lastError = null;
        return TakeOwnedString(NativeMethods.zigniter_modrinth_search_json(RequireHandle(), optionsJson))
            ?? throw new ZigniterException(ZigniterErrorCode.ModrinthFailed, _lastError);
    }

    public string ModrinthVersionsJson(string project, string? gameVersion = null, string? loader = null)
    {
        _lastError = null;
        return TakeOwnedString(NativeMethods.zigniter_modrinth_versions_json(RequireHandle(), project, gameVersion, loader))
            ?? throw new ZigniterException(ZigniterErrorCode.ModrinthFailed, _lastError);
    }

    public string ModrinthInstallJson(string optionsJson)
    {
        _lastError = null;
        return TakeOwnedString(NativeMethods.zigniter_modrinth_install_json(RequireHandle(), optionsJson))
            ?? throw new ZigniterException(ZigniterErrorCode.ModrinthFailed, _lastError);
    }

    public string ListInstanceModsJson(string instanceName)
    {
        _lastError = null;
        return TakeOwnedString(NativeMethods.zigniter_list_instance_mods_json(RequireHandle(), instanceName))
            ?? throw new ZigniterException(ZigniterErrorCode.InstanceFailed, _lastError);
    }

    public void RemoveInstanceMod(string instanceName, string target)
    {
        _lastError = null;
        ThrowIfError(NativeMethods.zigniter_remove_instance_mod(RequireHandle(), instanceName, target));
    }

    public string? FindSystemJava(uint majorVersion = 25) =>
        TakeOwnedString(NativeMethods.zigniter_find_system_java(RequireHandle(), majorVersion));

    public void Dispose()
    {
        if (_handle != IntPtr.Zero)
        {
            NativeMethods.zigniter_destroy(_handle);
            _handle = IntPtr.Zero;
        }
        if (_callbackHandle.IsAllocated)
            _callbackHandle.Free();
    }
}