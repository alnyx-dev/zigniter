using System.Reflection;
using System.Runtime.InteropServices;

namespace Zigniter;

public enum ZigniterEventType
{
    Progress = 1,
    Stage = 2,
    GameLog = 3,
    Exit = 4,
    Error = 5,
    AuthCode = 6,
    CrashReport = 7,
}

public enum ZigniterErrorCode
{
    Ok = 0,
    NullEngine = -1,
    InvalidArg = -2,
    InvalidInstanceDir = -3,
    InvalidVersionId = -4,
    InvalidUsername = -5,
    UuidAlloc = -6,
    PrepareFailed = -10,
    LaunchFailed = -11,
    Canceled = -13,
    ManifestFetch = -14,
    VersionNotFound = -15,
    VersionNotPrepared = -16,
    JavaNotFound = -17,
    Sha1Mismatch = -18,
    Sha256Mismatch = -19,
    SizeMismatch = -20,
    UnsafePath = -21,
    AuthFailed = -22,
    AuthDeclined = -23,
    AuthExpired = -24,
    MinecraftNotOwned = -25,
    MinecraftProfileMissing = -26,
    AuthlibInjectorFailed = -27,
    LoaderVersionNotFound = -28,
    InstanceFailed = -29,
    Sha512Mismatch = -30,
    MrpackFailed = -31,
    ModrinthFailed = -32,
    CurseForgeFailed = -33,
}

public enum ZigniterAuthProvider
{
    Offline = 0,
    Microsoft = 1,
    Yggdrasil = 2,
}

[StructLayout(LayoutKind.Sequential)]
internal struct NativeEvent
{
    public ZigniterEventType Type;
    public ulong Current;
    public ulong Total;
    public int Code;
    public IntPtr Text;
    public nuint TextLen;
}

[UnmanagedFunctionPointer(CallingConvention.Cdecl)]
internal delegate void NativeEventCallback(ref NativeEvent ev, IntPtr userdata);

[StructLayout(LayoutKind.Sequential)]
internal struct NativeConfig
{
    public IntPtr RootDir;
    public uint MaxConcurrentDownloads;
    public IntPtr OnEvent;
    public IntPtr Userdata;
}

[StructLayout(LayoutKind.Sequential)]
internal struct NativeLaunchOptions
{
    public IntPtr InstanceDir;
    public IntPtr VersionId;
    public IntPtr Username;
    public IntPtr Uuid;
    public IntPtr AccessToken;
    public IntPtr CustomAuthUrl;
    public uint RamMb;
    public IntPtr JavaPath;
}

[StructLayout(LayoutKind.Sequential)]
internal struct NativeAuthAccount
{
    public ZigniterAuthProvider Provider;
    public IntPtr Username;
    public IntPtr Uuid;
    public IntPtr AccessToken;
    public IntPtr RefreshToken;
    public IntPtr CustomAuthUrl;
    public long ExpiresAt;
}

internal static partial class NativeMethods
{
    private const string LibName = "zigniter";

    static NativeMethods()
    {
        NativeLibrary.SetDllImportResolver(typeof(NativeMethods).Assembly, ResolveLibrary);
    }

    private static IntPtr ResolveLibrary(string libraryName, Assembly assembly, DllImportSearchPath? searchPath)
    {
        if (!string.Equals(libraryName, LibName, StringComparison.Ordinal))
            return IntPtr.Zero;

        var env = Environment.GetEnvironmentVariable("ZIGNITER_LIB_PATH");
        if (!string.IsNullOrWhiteSpace(env) && NativeLibrary.TryLoad(env, out var envHandle))
            return envHandle;

        string fileName = OperatingSystem.IsWindows() ? "zigniter.dll"
            : OperatingSystem.IsMacOS() ? "libzigniter.dylib"
            : "libzigniter.so";

        string[] candidates =
        [
            Path.Combine(AppContext.BaseDirectory, fileName),
            Path.Combine(Directory.GetCurrentDirectory(), "zig-out", "bin", fileName),
            Path.Combine(Directory.GetCurrentDirectory(), "zig-out", "lib", fileName),
        ];

        foreach (var path in candidates)
        {
            if (File.Exists(path) && NativeLibrary.TryLoad(path, out var handle))
                return handle;
        }

        return IntPtr.Zero;
    }

    [LibraryImport(LibName)]
    internal static partial IntPtr zigniter_version();

    [LibraryImport(LibName)]
    internal static partial IntPtr zigniter_create(ref NativeConfig config);

    [LibraryImport(LibName)]
    internal static partial void zigniter_destroy(IntPtr engine);

    [LibraryImport(LibName)]
    internal static partial void zigniter_cancel(IntPtr engine);

    [LibraryImport(LibName, StringMarshalling = StringMarshalling.Utf8)]
    internal static partial int zigniter_prepare_version(IntPtr engine, string versionId);

    [LibraryImport(LibName)]
    internal static partial int zigniter_launch(IntPtr engine, ref NativeLaunchOptions opts);

    [LibraryImport(LibName, StringMarshalling = StringMarshalling.Utf8)]
    internal static partial int zigniter_launch_json(IntPtr engine, string optionsJson);

    [LibraryImport(LibName)]
    internal static partial IntPtr zigniter_list_versions_json(IntPtr engine);

    [LibraryImport(LibName, StringMarshalling = StringMarshalling.Utf8)]
    internal static partial int zigniter_install_modloader(
        IntPtr engine, string loader, string minecraftVersion, string? loaderVersion, out IntPtr outVersionId);

    [LibraryImport(LibName, StringMarshalling = StringMarshalling.Utf8)]
    internal static partial IntPtr zigniter_list_modloader_versions_json(
        IntPtr engine, string loader, string minecraftVersion);

    [LibraryImport(LibName, StringMarshalling = StringMarshalling.Utf8)]
    internal static partial int zigniter_save_instance_json(IntPtr engine, string configJson);

    [LibraryImport(LibName, StringMarshalling = StringMarshalling.Utf8)]
    internal static partial IntPtr zigniter_load_instance_json(IntPtr engine, string name);

    [LibraryImport(LibName)]
    internal static partial IntPtr zigniter_list_instances_json(IntPtr engine);

    [LibraryImport(LibName, StringMarshalling = StringMarshalling.Utf8)]
    internal static partial int zigniter_delete_instance(IntPtr engine, string name);

    [LibraryImport(LibName, StringMarshalling = StringMarshalling.Utf8)]
    internal static partial int zigniter_launch_instance(IntPtr engine, string name, string? overridesJson);

    [LibraryImport(LibName, StringMarshalling = StringMarshalling.Utf8)]
    internal static partial int zigniter_auth_microsoft(IntPtr engine, string? clientId, out NativeAuthAccount outAccount);

    [LibraryImport(LibName, StringMarshalling = StringMarshalling.Utf8)]
    internal static partial int zigniter_auth_microsoft_refresh(
        IntPtr engine, string refreshToken, string? clientId, out NativeAuthAccount outAccount);

    [LibraryImport(LibName, StringMarshalling = StringMarshalling.Utf8)]
    internal static partial int zigniter_auth_yggdrasil(
        IntPtr engine, string serverUrl, string username, string password, out NativeAuthAccount outAccount);

    [LibraryImport(LibName, StringMarshalling = StringMarshalling.Utf8)]
    internal static partial int zigniter_auth_yggdrasil_refresh(
        IntPtr engine, string serverUrl, string accessToken, string? clientToken, out NativeAuthAccount outAccount);

    [LibraryImport(LibName)]
    internal static partial void zigniter_free_auth_account(ref NativeAuthAccount account);

    [LibraryImport(LibName, StringMarshalling = StringMarshalling.Utf8)]
    internal static partial int zigniter_save_account(
        IntPtr engine, string accountName, ref NativeAuthAccount account, string? clientId);

    [LibraryImport(LibName, StringMarshalling = StringMarshalling.Utf8)]
    internal static partial int zigniter_load_account(IntPtr engine, string accountName, out NativeAuthAccount outAccount);

    [LibraryImport(LibName, StringMarshalling = StringMarshalling.Utf8)]
    internal static partial int zigniter_refresh_account(IntPtr engine, string accountName, out NativeAuthAccount outAccount);

    [LibraryImport(LibName, StringMarshalling = StringMarshalling.Utf8)]
    internal static partial int zigniter_delete_account(IntPtr engine, string accountName);

    [LibraryImport(LibName)]
    internal static partial IntPtr zigniter_list_accounts_json(IntPtr engine);

    [LibraryImport(LibName, StringMarshalling = StringMarshalling.Utf8)]
    internal static partial IntPtr zigniter_import_mrpack_json(IntPtr engine, string optionsJson);

    [LibraryImport(LibName, StringMarshalling = StringMarshalling.Utf8)]
    internal static partial IntPtr zigniter_curseforge_search_json(IntPtr engine, string optionsJson);

    [LibraryImport(LibName, StringMarshalling = StringMarshalling.Utf8)]
    internal static partial IntPtr zigniter_curseforge_import_json(IntPtr engine, string optionsJson);

    [LibraryImport(LibName, StringMarshalling = StringMarshalling.Utf8)]
    internal static partial IntPtr zigniter_modrinth_search_json(IntPtr engine, string optionsJson);

    [LibraryImport(LibName, StringMarshalling = StringMarshalling.Utf8)]
    internal static partial IntPtr zigniter_modrinth_versions_json(
        IntPtr engine, string project, string? gameVersion, string? loader);

    [LibraryImport(LibName, StringMarshalling = StringMarshalling.Utf8)]
    internal static partial IntPtr zigniter_modrinth_install_json(IntPtr engine, string optionsJson);

    [LibraryImport(LibName, StringMarshalling = StringMarshalling.Utf8)]
    internal static partial IntPtr zigniter_list_instance_mods_json(IntPtr engine, string instanceName);

    [LibraryImport(LibName, StringMarshalling = StringMarshalling.Utf8)]
    internal static partial int zigniter_remove_instance_mod(IntPtr engine, string instanceName, string target);

    [LibraryImport(LibName, StringMarshalling = StringMarshalling.Utf8)]
    internal static partial IntPtr zigniter_diagnose_crash_json(string logText, int exitCode, uint ramMb);

    [LibraryImport(LibName)]
    internal static partial IntPtr zigniter_find_system_java(IntPtr engine, uint majorVersion);

    [LibraryImport(LibName, StringMarshalling = StringMarshalling.Utf8)]
    internal static partial IntPtr zigniter_offline_uuid(string username);

    [LibraryImport(LibName)]
    internal static partial void zigniter_free_string(IntPtr ptr);
}