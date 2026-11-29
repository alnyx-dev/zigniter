# Zigniter 0.6.0

Zigniter is a headless engine for Minecraft: Java Edition launchers. It downloads and verifies game files, manages Java runtimes, installs mod loaders, and starts the game in an isolated instance directory. Use it as a CLI, a native Zig module, or a C ABI library for a launcher written in another language.

- Launch vanilla Minecraft or install Fabric, Quilt, Forge, and NeoForge.
- Import Modrinth `.mrpack` and CurseForge `.zip` modpacks. Search both catalogs and install Modrinth projects with automatic dependency resolution.
- Share assets, libraries, version metadata, and Java runtimes across instances. Keep each instance's mods, saves, and settings in its own directory.
- Sign in with Microsoft device code authentication or a Yggdrasil provider such as Ely.by.
- Receive progress, actionable crash diagnostics, game output, and process exit codes through the event callback or the JSON-RPC 2.0 server (`zigniter rpc`).

## Download Zigniter 0.6.0

[Get the release archives](https://github.com/alnyx-dev/zigniter/releases/tag/v0.6.0) for Windows, Linux, or macOS on x64 or ARM64. Each archive includes the CLI, C header, and shared and static libraries. Verify your archive against `SHA256SUMS.txt` on the release page. Extract it and run the executable from `bin/` to use the CLI without installing Zig.

[Read the documentation](https://alnyx-dev.github.io/zigniter/) for setup, examples, and the API reference.

## Build from source

Use Zig 0.17.1. Zigniter can provision the Java runtime required by the game during preparation.

```
zig build
zig build test
```

The CLI is installed to `zig-out/bin/`. The C header is installed to `zig-out/include/`, and the library is installed to `zig-out/bin/` or `zig-out/lib/` depending on the platform. The default build produces a shared library. Pass `-Dlinkage=static` for a static library.

## Launch Minecraft

Run the built executable directly on Windows so the game inherits your normal system environment. These examples use PowerShell. On Linux and macOS, replace `.\zig-out\bin\zigniter.exe` with `./zig-out/bin/zigniter`.

```powershell
.\zig-out\bin\zigniter.exe versions release
.\zig-out\bin\zigniter.exe prepare 1.12.2
.\zig-out\bin\zigniter.exe launch 1.12.2 --username Steve --instance ".zigniter-data/instances/Vanilla 1.12.2"
.\zig-out\bin\zigniter.exe launch latest --username Steve
.\zig-out\bin\zigniter.exe java 25
```

`versions [release|snapshot|all]` lists Minecraft versions from the Mojang manifest and defaults to `release`. `prepare [version]` downloads and verifies the game files and prepares Java. The default version is `latest`, which selects the latest release. Use `snapshot` for the latest snapshot. `launch [version]` prepares the game before starting it. Pass `--offline` to use already prepared files and skip account refresh.

Java selection during launch follows this order.

1. The executable specified with `--java <path>` or `LaunchOptions.java_path`.
2. A managed runtime in `<root>/runtimes/<component>/`.
3. A compatible system Java installation found in `JAVA_HOME`, `PATH`, or a standard OS directory.

The `java [major]` command checks system installations and defaults to Java 25. `--ram <MB>` sets the maximum JVM heap and defaults to 4096 MB. `--root <dir>` selects the shared cache and defaults to `.zigniter-data`. Run `zigniter --help` for all options.

### Sign in

```powershell
.\zig-out\bin\zigniter.exe auth ms --save main
.\zig-out\bin\zigniter.exe auth refresh --account main
.\zig-out\bin\zigniter.exe auth list
.\zig-out\bin\zigniter.exe launch latest --account main
```

For Yggdrasil, use `auth yggdrasil <url> --username <name> --password-stdin --save <account>` and supply the password on standard input. Use `auth list` to inspect saved accounts and `auth delete <name>` to remove one. Launch with `--account <account>` to use the saved account. Zigniter loads authlib-injector when the account uses a custom Yggdrasil server.

## Install a mod loader

```powershell
.\zig-out\bin\zigniter.exe loaders forge 1.20.1
.\zig-out\bin\zigniter.exe install fabric 26.3
.\zig-out\bin\zigniter.exe install quilt 1.21.11
.\zig-out\bin\zigniter.exe install forge 1.12.2 --loader 14.23.5.2859
.\zig-out\bin\zigniter.exe install neoforge 26.3
```

`loaders <loader> <game-version>` lists available loader versions with their stability channel (`stable` or `beta`). For Forge, it queries Forge Maven metadata and marks the recommended build as `stable`, falling back to Forge promotions if Maven metadata is unavailable.

`install` prints the installed version ID to standard output. Use that ID with `launch` or `instance create`. Pass `--loader <version>` to pin a loader release. By default, Fabric, Quilt, and NeoForge prefer the newest available stable release. Forge prefers its recommended release and falls back to its latest release.

For a pinned Quilt release, Zigniter reuses a valid local profile and verifies its dependencies. Without a pin, Zigniter checks Quilt Meta and can fall back to a suitable cached profile after a transient network failure.

## Manage instances

```powershell
.\zig-out\bin\zigniter.exe instance create "Fabric 26.3" 26.3 --modloader fabric --ram 4096 --width 1280 --height 720
.\zig-out\bin\zigniter.exe instance list
.\zig-out\bin\zigniter.exe instance info "Fabric 26.3"
.\zig-out\bin\zigniter.exe instance launch "Fabric 26.3" --offline --ram 6144
.\zig-out\bin\zigniter.exe instance delete "Fabric 26.3"
```

`instance create <name> [version]` saves the profile. With `--modloader`, it also installs the loader and records the resulting version ID. `instance list` prints one name and version ID per line, separated by a tab. `instance info <name>` prints the saved profile JSON, and `instance delete <name>` removes the instance directory. Launch options override the saved settings, including Java, memory, resolution, account, and arguments. Repeat `--jvm-arg` or `--game-arg` to pass multiple arguments.

Each profile is stored in `<root>/instances/<name>/zigniter.instance.json`. Only `name` and `version_id` are required. This Fabric profile also sets the loader version, memory limit, and window size.

```json
{
  "name": "Fabric 26.3",
  "version_id": "fabric-loader-0.20.1-26.3",
  "modloader": { "type": "fabric", "version": "0.20.1" },
  "ram_mb": 4096,
  "window_width": 1280,
  "window_height": 720,
  "jvm_args": [],
  "game_args": []
}
```

Use the version ID printed by the installer if it selects a different loader release. Additional optional fields are `java_path` and `account_name`.

## Modrinth modpacks and catalog

```powershell
.\zig-out\bin\zigniter.exe mrpack import "Fabulously.Optimized.mrpack" --ram 4096
.\zig-out\bin\zigniter.exe mod search sodium --game 1.21.1 --modloader fabric --limit 5
.\zig-out\bin\zigniter.exe mod versions sodium --game 1.21.1 --modloader fabric
.\zig-out\bin\zigniter.exe mod install "Fabric 26.3" lithium
.\zig-out\bin\zigniter.exe mod list "Fabric 26.3"
.\zig-out\bin\zigniter.exe mod remove "Fabric 26.3" lithium
```

`mrpack import <file.mrpack>` reads `modrinth.index.json`, resolves the Minecraft version and mod loader (`fabric-loader`, `quilt-loader`, `forge`, `neoforge`), downloads client-compatible files with SHA-1 and SHA-512 verification, extracts `overrides/` and `client-overrides/` safely, and writes the instance profile.

`mod install <instance> <project>` detects the instance's Minecraft version and loader, resolves transitive `required` dependencies (and `optional` dependencies with `--with-optional`) while rejecting incompatible dependencies, and tracks installed items in `<instance>/zigniter.mods.json`.

## CurseForge catalog and modpacks

Set `CURSEFORGE_API_KEY` in the launcher environment or pass `api_key` in the SDK options. The key is used for CurseForge API metadata requests. [Apply for a CurseForge API key](https://support.curseforge.com/support/solutions/articles/9000208346-about-the-curseforge-api-and-how-to-apply-for-a-key).

```powershell
.\zig-out\bin\zigniter.exe curseforge search "Create" --type mod --game 1.20.1 --modloader forge
.\zig-out\bin\zigniter.exe curseforge search "Better Minecraft" --type modpack
.\zig-out\bin\zigniter.exe curseforge import .\pack.zip --name MyPack --no-optional
```

The importer reads `manifest.json`, installs the specified Minecraft version and loader, verifies CurseForge files by SHA-1 and size, and applies the archive's overrides. Referenced mods, resource packs, and shaders go into `mods/`, `resourcepacks/`, and `shaderpacks/`.

If the CLI exits with code 2, open the CurseForge link for each reported file and follow the destination printed by the importer.

1. For a file destination, save the download at the exact path shown. The importer checks its SHA-1 and size against CurseForge metadata.
2. For a staging directory, place exactly one file in the appropriate `mods/`, `resourcepacks/`, or `shaderpacks/` subdirectory. The project and file IDs identify the download if CurseForge withholds metadata. Files without an upstream checksum are recorded with their locally computed SHA-512.
3. Rerun the same import command. Importing over an existing instance requires `--overwrite`, and archive overrides can replace files at matching paths.

Successful imports from either provider record a `pack` baseline in `zigniter.instance.json`. It contains the pack source and version, plus each imported file's path, origin, size, and SHA-512 hash. Existing instance profiles continue to load without a baseline.

The catalog supports `mod`, `modpack`, `resourcepack`, and `shader` searches. Combine the `--modloader` filter with `--game`. The CLI accepts up to 50 results with `--limit`.

| Interface | Search | Import |
| --- | --- | --- |
| Zig and TypeScript | `searchCurseForge` | `importCurseForge` |
| Python | `curseforge_search` | `curseforge_import` |
| C# | `CurseForgeSearchJson` | `CurseForgeImportJson` |
| JSON-RPC | `curseforge.search` | `curseforge.import` |
| C ABI | `zigniter_curseforge_search_json` | `zigniter_curseforge_import_json` |

Import results report `status` as `imported` or `manual_download_required`. In the latter case, `manual_files` provides the project ID, file ID, website link, destination, and whether the destination is a file or a staging folder.

See the [CurseForge API reference](https://docs.curseforge.com/rest-api/) for API access and filters.

## JSON-RPC 2.0 server

Run `zigniter rpc --root <dir>` to communicate over line-delimited JSON-RPC 2.0 (`stdin`/`stdout`). Long-running commands execute asynchronously so `cancel` and `shutdown` respond immediately, while engine events stream as `{"jsonrpc":"2.0","method":"event","params":{...}}` notifications.

### Forge 1.12.2 on Windows

If Forge hangs at the splash screen or reports an OpenGL error as the splash closes, set `enabled=false` in `config/splash.properties` inside the affected instance. This is a per-instance Forge setting.

### Language bindings

Ready-to-use bindings are located under `bindings/`:

- **Python** (`bindings/python/`): zero-dependency `ctypes` wrapper around `libzigniter` / `zigniter.dll`.
- **TypeScript** (`bindings/typescript/`): typed Node/Electron/Tauri client over `zigniter rpc`.
- **C#** (`bindings/csharp/`): .NET 8 `[LibraryImport]` P/Invoke wrapper for `zigniter`.

## Embed Zigniter

### Zig API

Import the `zigniter` module with `@import("zigniter")` and create an `Engine` with a thread-safe allocator. Call `prepareVersion` and `launch` for direct launches, and `findSystemJava` to probe system runtimes. Use `installModloader` and `listModloaderVersions` for loader management, `saveInstance`, `loadInstance`, `listInstances`, `deleteInstance`, and `launchInstance` for named profiles, and `saveAccount`, `loadAccount`, `listAccounts`, `deleteAccount`, and `refreshAccount` for saved credentials. Release returned loader results, lists, accounts, and loaded profiles with their cleanup methods.

### C ABI

Include [`zigniter.h`](include/zigniter.h) and link against Zigniter. This example prepares and launches vanilla Minecraft and reports the result as the program's exit status.

```c
#include "zigniter.h"
#include <stdio.h>
#include <stdlib.h>

static void on_event(const ZigniterEvent *event, void *userdata) {
    if (event->type == ZIGNITER_EVENT_EXIT) {
        int32_t *game_exit = userdata;
        *game_exit = event->code;
    } else if (event->type == ZIGNITER_EVENT_ERROR && event->text_len > 0) {
        fwrite(event->text, 1, event->text_len, stderr);
        fputc('\n', stderr);
    }
}

int main(void) {
    int32_t game_exit = -1;
    const ZigniterConfig config = {
        .root_dir = ".zigniter-data",
        .on_event = on_event,
        .userdata = &game_exit,
    };
    ZigniterEngine *engine = zigniter_create(&config);
    if (engine == NULL) return EXIT_FAILURE;

    int32_t result = zigniter_prepare_version(engine, "latest");
    if (result == ZIGNITER_OK) {
        const ZigniterLaunchOptions options = {
            .instance_dir = ".zigniter-data/instances/default",
            .version_id = "latest",
            .username = "Steve",
        };
        result = zigniter_launch(engine, &options);
    }

    zigniter_destroy(engine);
    return result == ZIGNITER_OK && game_exit == 0 ? EXIT_SUCCESS : EXIT_FAILURE;
}
```

- `zigniter_launch_json` performs a direct launch using a JSON object instead of `ZigniterLaunchOptions`. It requires `instance_dir`, `version_id`, and `username`, and also accepts `uuid`, `access_token`, `custom_auth_url`, `ram_mb`, `java_path`, `jvm_args`, `game_args`, `window_width`, `window_height`, and `offline` (preparing the version automatically when `offline` is `false`).
- `zigniter_install_modloader` can return an owned version ID through `out_version_id`. `zigniter_list_modloader_versions_json` returns an array of objects with `version` and `stable` fields.
- `zigniter_save_instance_json`, `zigniter_load_instance_json`, `zigniter_list_instances_json`, and `zigniter_delete_instance` manage profiles in the format above. `zigniter_launch_instance` takes `NULL` (or `""`) to use saved settings or a JSON object with launch overrides. Accepted fields are `version_id`, `ram_mb`, `java_path`, `jvm_args`, `game_args`, `window_width`, `window_height`, `account_name`, `username`, `uuid`, `access_token`, `custom_auth_url`, and `offline`.
- `zigniter_save_account`, `zigniter_load_account`, `zigniter_refresh_account`, `zigniter_delete_account`, and `zigniter_list_accounts_json` manage saved accounts under `<root>/accounts/`.
- `zigniter_import_mrpack_json`, `zigniter_modrinth_search_json`, `zigniter_modrinth_versions_json`, `zigniter_modrinth_install_json`, `zigniter_list_instance_mods_json`, and `zigniter_remove_instance_mod` expose `.mrpack` import and Modrinth catalog/dependency management.
- `zigniter_diagnose_crash_json` classifies crash logs and reports into structured JSON; live crashes during launch emit `ZIGNITER_EVENT_CRASH_REPORT` automatically.
- `zigniter_find_system_java` locates a compatible system Java executable, `zigniter_offline_uuid` computes a deterministic offline UUID v3 for a username, and `zigniter_version` returns the static `"0.6.0"` version string (do not free `zigniter_version()`).
- Release owned strings with `zigniter_free_string` and account data with `zigniter_free_auth_account`. Event text is valid for the duration of the callback and uses `text_len` for its byte length.
- Serialize operations on each engine handle. `zigniter_cancel` can be called from another thread while an operation is active. A successful launch call reports that the process ran to completion. Read `ZIGNITER_EVENT_EXIT.code` for the game's exit status.

## Architecture

| Path | Responsibility |
| --- | --- |
| [`src/root.zig`](src/root.zig) | Public Zig module |
| [`src/c_api.zig`](src/c_api.zig) | C ABI, event forwarding, and host environment |
| [`src/cli/main.zig`](src/cli/main.zig) | CLI commands and options |
| [`src/core/engine.zig`](src/core/engine.zig) | Version preparation, shared cache, cancellation, and events |
| [`src/core/mojang.zig`](src/core/mojang.zig) | Mojang manifests, profile inheritance, Maven coordinates, and launch rules |
| [`src/core/http.zig`](src/core/http.zig) and [`downloader.zig`](src/core/downloader.zig) | HTTP retries, concurrent downloads, integrity checks, and atomic writes |
| [`src/core/java.zig`](src/core/java.zig) | Mojang and Eclipse Adoptium runtimes and system Java detection |
| [`src/core/auth.zig`](src/core/auth.zig) | Microsoft and Yggdrasil authentication |
| [`src/core/runner.zig`](src/core/runner.zig) | JVM arguments, classpath, and process output |
| [`src/core/instance.zig`](src/core/instance.zig) and [`modloaders/`](src/core/modloaders/) | Named profiles and loader installers |
| [`src/core/mrpack.zig`](src/core/mrpack.zig) and [`modrinth.zig`](src/core/modrinth.zig) | `.mrpack` modpack importer, Modrinth catalog, and dependency resolver |
| [`src/core/curseforge.zig`](src/core/curseforge.zig) and [`pack.zig`](src/core/pack.zig) | CurseForge search and ZIP import, shared override extraction, and pack file tracking |
| [`src/core/diagnostics.zig`](src/core/diagnostics.zig) | Log ring buffer and actionable crash diagnostics |
| [`src/core/rpc.zig`](src/core/rpc.zig) | NDJSON JSON-RPC 2.0 server |

The downloader verifies checksums and sizes when the provider supplies them. For libraries without a checksum it checks file presence and verifies size when available. Extracted native libraries are reused when their cache stamp matches.

## Cross-compile

```sh
zig build -Dtarget=x86_64-windows -Doptimize=ReleaseFast
zig build -Dtarget=x86_64-linux-gnu -Doptimize=ReleaseFast
zig build -Dtarget=aarch64-linux-gnu -Doptimize=ReleaseFast
zig build -Dtarget=aarch64-macos -Doptimize=ReleaseFast
```

## Release history and roadmap

| Release | Scope |
| --- | --- |
| 0.1 | Vanilla launching, file validation, and native library extraction |
| 0.2 | Managed Java runtimes and system Java discovery |
| 0.3 | Microsoft and Yggdrasil authentication |
| 0.4.0 | Fabric, Quilt, Forge, NeoForge, and named instances |
| 0.5.0 | `.mrpack` imports, Modrinth catalog & dependencies, crash diagnostics, JSON-RPC, and Python/TypeScript/C# bindings |
| 0.6.0 | CurseForge catalog and ZIP import, manual download workflow, per-file baselines for CurseForge and Modrinth packs, and interactive JSON-RPC fixes |
