#ifndef ZIGNITER_H
#define ZIGNITER_H

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ZigniterEngine ZigniterEngine;

typedef enum {
    ZIGNITER_EVENT_PROGRESS  = 1,
    ZIGNITER_EVENT_STAGE     = 2,
    ZIGNITER_EVENT_GAME_LOG  = 3,       // stdout/stderr line from the game or a Java installer processor
    ZIGNITER_EVENT_EXIT      = 4,
    ZIGNITER_EVENT_ERROR        = 5,
    ZIGNITER_EVENT_AUTH_CODE    = 6,    // Microsoft device code JSON: {"verification_uri","user_code","expires_in","interval"}
    ZIGNITER_EVENT_CRASH_REPORT = 7     // Crash diagnosis JSON: {"exit_code","category","summary","suggestion","crash_report_path","evidence"}
} ZigniterEventType;

typedef enum {
    ZIGNITER_OK                              = 0,
    ZIGNITER_ERR_NULL_ENGINE                 = -1,
    ZIGNITER_ERR_INVALID_ARG                 = -2,
    ZIGNITER_ERR_INVALID_INSTANCE_DIR        = -3,
    ZIGNITER_ERR_INVALID_VERSION_ID          = -4,
    ZIGNITER_ERR_INVALID_USERNAME            = -5,
    ZIGNITER_ERR_UUID_ALLOC                  = -6,
    ZIGNITER_ERR_PREPARE_FAILED              = -10,
    ZIGNITER_ERR_LAUNCH_FAILED               = -11,
    // -12 is reserved for ABI compatibility.
    ZIGNITER_ERR_CANCELED                    = -13,
    ZIGNITER_ERR_MANIFEST_FETCH              = -14,
    ZIGNITER_ERR_VERSION_NOT_FOUND           = -15,
    ZIGNITER_ERR_VERSION_NOT_PREPARED        = -16,
    ZIGNITER_ERR_JAVA_NOT_FOUND              = -17,
    ZIGNITER_ERR_SHA1_MISMATCH               = -18,
    ZIGNITER_ERR_SHA256_MISMATCH             = -19,
    ZIGNITER_ERR_SIZE_MISMATCH               = -20,
    ZIGNITER_ERR_UNSAFE_PATH                 = -21,
    ZIGNITER_ERR_AUTH_FAILED                 = -22,
    ZIGNITER_ERR_AUTH_DECLINED               = -23,
    ZIGNITER_ERR_AUTH_EXPIRED                = -24,
    ZIGNITER_ERR_MINECRAFT_NOT_OWNED         = -25,
    ZIGNITER_ERR_MINECRAFT_PROFILE_MISSING   = -26,
    ZIGNITER_ERR_AUTHLIB_INJECTOR_FAILED     = -27,
    ZIGNITER_ERR_LOADER_VERSION_NOT_FOUND   = -28,
    ZIGNITER_ERR_INSTANCE_FAILED            = -29,
    ZIGNITER_ERR_SHA512_MISMATCH            = -30,
    ZIGNITER_ERR_MRPACK_FAILED              = -31,
    ZIGNITER_ERR_MODRINTH_FAILED            = -32,
    ZIGNITER_ERR_CURSEFORGE_FAILED          = -33
} ZigniterErrorCode;

typedef enum {
    ZIGNITER_AUTH_OFFLINE   = 0,
    ZIGNITER_AUTH_MICROSOFT = 1,
    ZIGNITER_AUTH_YGGDRASIL = 2
} ZigniterAuthProvider;

typedef struct {
    ZigniterAuthProvider provider;
    char* username;
    char* uuid;
    char* access_token;
    char* refresh_token;    // Microsoft refresh_token or Yggdrasil clientToken (may be NULL)
    char* custom_auth_url;  // Resolved Yggdrasil API URL for authlib-injector (may be NULL)
    int64_t expires_at;     // Unix timestamp in seconds (0 if unknown / non-expiring)
} ZigniterAuthAccount;

typedef struct {
    ZigniterEventType type;
    uint64_t current;
    uint64_t total;
    int32_t code;                      // exit_code or ZigniterErrorCode
    const char* text;                  // Valid only during the callback. Use text_len for the byte length.
    size_t text_len;
} ZigniterEvent;

typedef void (*ZigniterEventCallback)(const ZigniterEvent* event, void* userdata);

typedef struct {
    const char* root_dir;              // Shared cache for assets, libraries, and runtimes.
    uint32_t max_concurrent_downloads; // 0 selects the default of 16.
    ZigniterEventCallback on_event;
    void* userdata;
} ZigniterConfig;

typedef struct {
    const char* instance_dir;          // isolated instance directory (mods, saves, config)
    const char* version_id;            // Also accepts "latest" and "snapshot".
    const char* username;
    const char* uuid;                  // NULL or "" -> auto-generates standard Offline UUID v3
    const char* access_token;          // NULL, "" or "0" -> offline/legacy mode
    const char* custom_auth_url;       // Yggdrasil / Ely.by URL -> injects authlib-injector (-javaagent)
    uint32_t ram_mb;                   // 0 selects the default of 4096 MB.
    const char* java_path;             // explicit java/java.exe path (NULL = auto-detect)
} ZigniterLaunchOptions;

// Thread-safety:
// - Do not invoke engine operations concurrently on the same ZigniterEngine*.
// - zigniter_cancel() is safe to call from any thread while an operation is in progress,
//   but must not race with zigniter_destroy().
// - on_event callbacks may be invoked from internal worker threads; never call zigniter_destroy()
//   from inside a callback.
// - zigniter_launch() returns ZIGNITER_OK (0) if the game process spawned and terminated; inspect
//   ZIGNITER_EVENT_EXIT.code for the game's exit code.
ZigniterEngine* zigniter_create(const ZigniterConfig* config);
void zigniter_destroy(ZigniterEngine* engine);

int32_t zigniter_prepare_version(ZigniterEngine* engine, const char* version_id);
int32_t zigniter_launch(ZigniterEngine* engine, const ZigniterLaunchOptions* opts);
void zigniter_cancel(ZigniterEngine* engine);

// Authentication (caller frees out_account via zigniter_free_auth_account)
int32_t zigniter_auth_microsoft(
    ZigniterEngine* engine,
    const char* client_id,             // NULL or "" -> default public client ID
    ZigniterAuthAccount* out_account
);
int32_t zigniter_auth_microsoft_refresh(
    ZigniterEngine* engine,
    const char* refresh_token,
    const char* client_id,             // NULL or "" -> default public client ID
    ZigniterAuthAccount* out_account
);
int32_t zigniter_auth_yggdrasil(
    ZigniterEngine* engine,
    const char* server_url,            // e.g. "https://ely.by" or custom Yggdrasil root
    const char* username,
    const char* password,
    ZigniterAuthAccount* out_account
);
int32_t zigniter_auth_yggdrasil_refresh(
    ZigniterEngine* engine,
    const char* server_url,
    const char* access_token,
    const char* client_token,          // may be NULL
    ZigniterAuthAccount* out_account
);
void zigniter_free_auth_account(ZigniterAuthAccount* account);

// Loader names are "fabric", "quilt", "forge" or "neoforge".
// Pass NULL or "" for loader_version to select the default. out_version_id may be NULL.
// If provided, out_version_id receives an owned string on success and NULL on failure.
int32_t zigniter_install_modloader(
    ZigniterEngine* engine,
    const char* loader,
    const char* minecraft_version,
    const char* loader_version,
    char** out_version_id
);
char* zigniter_list_modloader_versions_json(ZigniterEngine* engine, const char* loader, const char* minecraft_version);

// Profiles live in <root>/instances/<name>/zigniter.instance.json.
// config_json requires name and version_id. See Readme.md for the profile and override fields.
int32_t zigniter_save_instance_json(ZigniterEngine* engine, const char* config_json);
char* zigniter_load_instance_json(ZigniterEngine* engine, const char* name);
char* zigniter_list_instances_json(ZigniterEngine* engine);
int32_t zigniter_launch_instance(ZigniterEngine* engine, const char* name, const char* overrides_json);

const char* zigniter_version(void);

// Direct launch using JSON options (supports jvm_args, game_args, window_width, window_height, offline).
// Required JSON fields: instance_dir, version_id, username. When offline is false, prepares the version first.
int32_t zigniter_launch_json(ZigniterEngine* engine, const char* options_json);

// Account persistence under <root>/accounts/<account_name>.json
int32_t zigniter_save_account(
    ZigniterEngine* engine,
    const char* account_name,
    const ZigniterAuthAccount* account,
    const char* client_id              // NULL or "" -> default public client ID
);
int32_t zigniter_load_account(
    ZigniterEngine* engine,
    const char* account_name,
    ZigniterAuthAccount* out_account
);
int32_t zigniter_refresh_account(
    ZigniterEngine* engine,
    const char* account_name,
    ZigniterAuthAccount* out_account
);
int32_t zigniter_delete_account(ZigniterEngine* engine, const char* account_name);
char* zigniter_list_accounts_json(ZigniterEngine* engine);

int32_t zigniter_delete_instance(ZigniterEngine* engine, const char* name);

// Imports a .mrpack archive into an instance.
// options_json requires "mrpack_path"; optional fields: "instance_name", "include_optional", "ram_mb", "account_name", "overwrite".
// Returns an owned JSON summary (caller frees via zigniter_free_string) or NULL on error.
char* zigniter_import_mrpack_json(ZigniterEngine* engine, const char* options_json);

// CurseForge operations use CURSEFORGE_API_KEY or an explicit "api_key".
// Import requires "archive_path" and returns "manual_download_required" with steps when needed.
// Free non-NULL results with zigniter_free_string.
char* zigniter_curseforge_search_json(ZigniterEngine* engine, const char* options_json);
char* zigniter_curseforge_import_json(ZigniterEngine* engine, const char* options_json);

// Modrinth catalog & instance mod management (caller frees returned strings via zigniter_free_string).
// search options_json fields: "query", "project_type", "game_version", "loader", "limit", "offset", "index".
char* zigniter_modrinth_search_json(ZigniterEngine* engine, const char* options_json);
char* zigniter_modrinth_versions_json(ZigniterEngine* engine, const char* project, const char* game_version, const char* loader);
// install options_json requires "instance_name" and "project"; optional: "version_id", "project_type", "game_version", "loader", "include_optional".
char* zigniter_modrinth_install_json(ZigniterEngine* engine, const char* options_json);
char* zigniter_list_instance_mods_json(ZigniterEngine* engine, const char* instance_name);
int32_t zigniter_remove_instance_mod(ZigniterEngine* engine, const char* instance_name, const char* target);

// Analyzes log/crash-report text and returns a JSON diagnosis string (caller frees via zigniter_free_string).
char* zigniter_diagnose_crash_json(const char* log_text, int32_t exit_code, uint32_t ram_mb);

// Utilities (caller frees returned strings via zigniter_free_string).
char* zigniter_find_system_java(ZigniterEngine* engine, uint32_t major_version);
char* zigniter_offline_uuid(const char* username);

// Release returned strings and out_version_id via zigniter_free_string.
char* zigniter_list_versions_json(ZigniterEngine* engine);
void zigniter_free_string(char* str);

#ifdef __cplusplus
}
#endif
#endif
