import { ChildProcessWithoutNullStreams, spawn } from "node:child_process";
import { EventEmitter } from "node:events";
import { existsSync } from "node:fs";
import path from "node:path";

export type LoaderKind = "fabric" | "quilt" | "forge" | "neoforge";
export type ProjectType = "mod" | "resourcepack" | "shader" | "modpack";
export type ZigniterEventKind =
  | "progress"
  | "stage"
  | "game_log"
  | "exit"
  | "error"
  | "auth_code"
  | "crash_report";

export interface ZigniterEvent {
  type: ZigniterEventKind;
  current: number;
  total: number;
  code: number;
  text: string;
}

export interface CrashDiagnosis {
  exit_code: number;
  category: string;
  summary: string;
  suggestion: string;
  crash_report_path?: string;
  evidence?: string;
}

export interface ImportedPackFile {
  path: string;
  origin: "download" | "manual" | "override";
  sha512?: string;
  size: number;
  url?: string;
  project_id?: number;
  file_id?: number;
}

export interface ModpackBaseline {
  provider: "modrinth" | "curseforge";
  name: string;
  version: string;
  minecraft_version: string;
  project_id?: number;
  files: ImportedPackFile[];
}

export interface InstanceConfig {
  name: string;
  version_id: string;
  modloader?: { type: LoaderKind; version: string };
  ram_mb?: number;
  java_path?: string;
  jvm_args?: string[];
  game_args?: string[];
  window_width?: number;
  window_height?: number;
  account_name?: string;
  pack?: ModpackBaseline;
}

export interface LaunchOptions {
  instance_dir: string;
  version_id: string;
  username: string;
  uuid?: string;
  access_token?: string;
  custom_auth_url?: string;
  ram_mb?: number;
  java_path?: string;
  jvm_args?: string[];
  game_args?: string[];
  window_width?: number;
  window_height?: number;
  offline?: boolean;
}

export interface LaunchOverrides {
  version_id?: string;
  username?: string;
  uuid?: string;
  access_token?: string;
  custom_auth_url?: string;
  ram_mb?: number;
  java_path?: string;
  jvm_args?: string[];
  game_args?: string[];
  window_width?: number;
  window_height?: number;
  account_name?: string;
  offline?: boolean;
}

export interface AuthAccount {
  provider: "offline" | "microsoft" | "yggdrasil";
  username: string;
  uuid: string;
  access_token: string;
  refresh_token?: string;
  custom_auth_url?: string;
  expires_at: number;
}

export interface MrpackImportOptions {
  mrpack_path: string;
  instance_name?: string;
  include_optional?: boolean;
  ram_mb?: number;
  account_name?: string;
  overwrite?: boolean;
}

export interface MrpackImportResult {
  instance_name: string;
  version_id: string;
  minecraft_version: string;
  loader_kind?: LoaderKind;
  loader_version?: string;
  files_downloaded: number;
  files_skipped: number;
  overrides_copied: number;
}

export interface CurseForgeSearchOptions {
  api_key?: string;
  query?: string;
  project_type?: ProjectType | null;
  game_version?: string;
  loader?: LoaderKind;
  limit?: number;
  offset?: number;
}

export interface CurseForgeSearchResponse {
  data: {
    id: number;
    gameId: number;
    name: string;
    slug: string;
    summary: string;
    downloadCount: number;
    classId?: number;
    links: { websiteUrl?: string };
    allowModDistribution?: boolean;
  }[];
  pagination: { index: number; pageSize: number; resultCount: number; totalCount: number };
}

export interface CurseForgeImportOptions extends Omit<MrpackImportOptions, "mrpack_path"> {
  archive_path: string;
  api_key?: string;
}

export interface CurseForgeManualFile {
  project_id: number;
  file_id: number;
  filename?: string;
  destination: string;
  destination_kind: "file" | "folder";
  website_url: string;
  sha1?: string;
  size?: number;
}

export type CurseForgeImportResult = {
  instance_name: string;
  minecraft_version: string;
  files_downloaded: number;
  files_skipped: number;
  overrides_copied: number;
} & ({
  status: "manual_download_required";
  version_id?: never;
  loader?: never;
  manual_files: CurseForgeManualFile[];
} | {
  status: "imported";
  version_id: string;
  loader?: { type: LoaderKind; version: string };
  manual_files: [];
});

export interface ModrinthSearchOptions {
  query?: string;
  project_type?: ProjectType | null;
  game_version?: string;
  loader?: LoaderKind;
  limit?: number;
  offset?: number;
  index?: string;
}

export interface ModrinthSearchHit {
  project_id: string;
  slug: string;
  title: string;
  description: string;
  project_type: string;
  downloads: number;
  icon_url?: string;
  versions: string[];
  categories: string[];
}

export interface ModrinthSearchResponse {
  hits: ModrinthSearchHit[];
  offset: number;
  limit: number;
  total_hits: number;
}

export interface ModrinthVersion {
  id: string;
  project_id: string;
  name: string;
  version_number: string;
  version_type: string;
  date_published: string;
  game_versions: string[];
  loaders: string[];
}

export interface ModrinthInstallOptions {
  instance_name: string;
  project: string;
  version_id?: string;
  project_type?: ProjectType;
  game_version?: string;
  loader?: LoaderKind;
  include_optional?: boolean;
}

export interface InstalledMod {
  project_id: string;
  version_id: string;
  version_number: string;
  project_type: ProjectType;
  filename: string;
  sha1?: string;
  sha512?: string;
  size: number;
  dependencies: string[];
}

export interface ModrinthInstallResult {
  installed: InstalledMod[];
  downloaded: number;
  skipped: number;
}

export interface ModloaderVersion {
  version: string;
  stable: boolean;
}

export class ZigniterRpcError extends Error {
  readonly code: number;
  readonly errorName?: string;

  constructor(code: number, message: string, errorName?: string) {
    super(errorName ? `${message} (${errorName}, code ${code})` : `${message} (code ${code})`);
    this.code = code;
    this.errorName = errorName;
  }
}

export interface ZigniterClientOptions {
  rootDir: string;
  binaryPath?: string;
}

function resolveBinary(explicit?: string): string {
  if (explicit) return explicit;
  if (process.env.ZIGNITER_BIN) return process.env.ZIGNITER_BIN;
  const exe = process.platform === "win32" ? "zigniter.exe" : "zigniter";
  const local = path.resolve(process.cwd(), "zig-out", "bin", exe);
  return existsSync(local) ? local : exe;
}

export class ZigniterClient extends EventEmitter {
  private readonly proc: ChildProcessWithoutNullStreams;
  private nextId = 1;
  private buffer = "";
  private closed = false;
  private readonly pending = new Map<
    number,
    { resolve: (value: any) => void; reject: (err: Error) => void }
  >();

  constructor(options: ZigniterClientOptions) {
    super();
    const bin = resolveBinary(options.binaryPath);
    this.proc = spawn(bin, ["rpc", "--root", options.rootDir], {
      stdio: ["pipe", "pipe", "pipe"],
    });
    this.proc.stdout.setEncoding("utf8");
    this.proc.stdout.on("data", (chunk: string) => this.onData(chunk));
    this.proc.stderr.setEncoding("utf8");
    this.proc.stderr.on("data", (chunk: string) => {
      this.emit("stderr", chunk);
    });
    this.proc.on("exit", (code) => {
      this.closed = true;
      const err = new Error(`zigniter rpc exited with code ${code ?? -1}`);
      for (const [, waiter] of this.pending) {
        waiter.reject(err);
      }
      this.pending.clear();
      this.emit("rpc_exit", code);
    });
  }

  private onData(chunk: string): void {
    this.buffer += chunk;
    while (true) {
      const nl = this.buffer.indexOf("\n");
      if (nl === -1) break;
      const line = this.buffer.slice(0, nl).trim();
      this.buffer = this.buffer.slice(nl + 1);
      if (line.length === 0) continue;

      let msg: any;
      try {
        msg = JSON.parse(line);
      } catch {
        continue;
      }

      if (msg.method === "event" && msg.params) {
        const ev = msg.params as ZigniterEvent;
        this.emit("event", ev);
        this.emit(ev.type, ev);
        continue;
      }

      if (typeof msg.id === "number") {
        const waiter = this.pending.get(msg.id);
        if (!waiter) continue;
        this.pending.delete(msg.id);
        if (msg.error) {
          waiter.reject(
            new ZigniterRpcError(msg.error.code, msg.error.message, msg.error.data?.error)
          );
        } else {
          waiter.resolve(msg.result);
        }
      }
    }
  }

  call<T = unknown>(method: string, params?: Record<string, unknown>): Promise<T> {
    if (this.closed) {
      return Promise.reject(new Error("ZigniterClient is closed"));
    }
    const id = this.nextId++;
    const payload = JSON.stringify({ jsonrpc: "2.0", id, method, params: params ?? {} });
    return new Promise<T>((resolve, reject) => {
      this.pending.set(id, { resolve, reject });
      this.proc.stdin.write(`${payload}\n`);
    });
  }

  ping(): Promise<{ pong: boolean; version: string }> {
    return this.call("ping");
  }

  cancel(): Promise<{ canceled: boolean }> {
    return this.call("cancel");
  }

  async shutdown(): Promise<void> {
    if (this.closed) return;
    try {
      await this.call("shutdown");
    } finally {
      this.proc.stdin.end();
    }
  }

  offlineUuid(username: string): Promise<{ uuid: string }> {
    return this.call("offline_uuid", { username });
  }

  findSystemJava(major = 25): Promise<{ path: string | null }> {
    return this.call("java.find", { major });
  }

  listVersions(): Promise<Record<string, unknown>> {
    return this.call("versions.list");
  }

  prepareVersion(versionId = "latest"): Promise<{ ok: boolean }> {
    return this.call("prepare", { version_id: versionId });
  }

  launch(options: LaunchOptions): Promise<{ ok: boolean }> {
    return this.call("launch", options as unknown as Record<string, unknown>);
  }

  listModloaderVersions(loader: LoaderKind, gameVersion: string): Promise<ModloaderVersion[]> {
    return this.call("loaders.list", { loader, game_version: gameVersion });
  }

  installModloader(
    loader: LoaderKind,
    gameVersion: string,
    loaderVersion?: string
  ): Promise<{ id: string; loader_version: string }> {
    return this.call("loaders.install", {
      loader,
      game_version: gameVersion,
      loader_version: loaderVersion ?? null,
    });
  }

  saveInstance(config: InstanceConfig): Promise<{ ok: boolean }> {
    return this.call("instance.save", config as unknown as Record<string, unknown>);
  }

  loadInstance(name: string): Promise<InstanceConfig> {
    return this.call("instance.load", { name });
  }

  listInstances(): Promise<InstanceConfig[]> {
    return this.call("instance.list");
  }

  deleteInstance(name: string): Promise<{ ok: boolean }> {
    return this.call("instance.delete", { name });
  }

  launchInstance(name: string, overrides?: LaunchOverrides): Promise<{ ok: boolean }> {
    return this.call("instance.launch", { name, ...(overrides ?? {}) });
  }

  authMicrosoft(clientId?: string): Promise<AuthAccount> {
    return this.call("auth.ms", { client_id: clientId ?? null });
  }

  authMicrosoftRefresh(refreshToken: string, clientId?: string): Promise<AuthAccount> {
    return this.call("auth.ms_refresh", { refresh_token: refreshToken, client_id: clientId ?? null });
  }

  authYggdrasil(serverUrl: string, username: string, password: string): Promise<AuthAccount> {
    return this.call("auth.yggdrasil", { server_url: serverUrl, username, password });
  }

  authYggdrasilRefresh(
    serverUrl: string,
    accessToken: string,
    clientToken?: string
  ): Promise<AuthAccount> {
    return this.call("auth.yggdrasil_refresh", {
      server_url: serverUrl,
      access_token: accessToken,
      client_token: clientToken ?? null,
    });
  }

  saveAccount(accountName: string, account: AuthAccount, clientId?: string): Promise<{ ok: boolean }> {
    return this.call("account.save", { account_name: accountName, ...account, client_id: clientId ?? null });
  }

  loadAccount(accountName: string): Promise<AuthAccount> {
    return this.call("account.load", { account_name: accountName });
  }

  refreshAccount(accountName: string): Promise<{ updated: boolean; account: AuthAccount }> {
    return this.call("account.refresh", { account_name: accountName });
  }

  listAccounts(): Promise<string[]> {
    return this.call("account.list");
  }

  deleteAccount(accountName: string): Promise<{ ok: boolean }> {
    return this.call("account.delete", { account_name: accountName });
  }

  searchCurseForge(options: CurseForgeSearchOptions = {}): Promise<CurseForgeSearchResponse> {
    return this.call("curseforge.search", options as unknown as Record<string, unknown>);
  }

  importCurseForge(options: CurseForgeImportOptions): Promise<CurseForgeImportResult> {
    return this.call("curseforge.import", options as unknown as Record<string, unknown>);
  }

  importMrpack(options: MrpackImportOptions): Promise<MrpackImportResult> {
    return this.call("mrpack.import", options as unknown as Record<string, unknown>);
  }

  searchModrinth(options: ModrinthSearchOptions = {}): Promise<ModrinthSearchResponse> {
    return this.call("modrinth.search", options as unknown as Record<string, unknown>);
  }

  listModrinthVersions(
    project: string,
    gameVersion?: string,
    loader?: LoaderKind
  ): Promise<ModrinthVersion[]> {
    return this.call("modrinth.versions", {
      project,
      game_version: gameVersion ?? null,
      loader: loader ?? null,
    });
  }

  installModrinthProject(options: ModrinthInstallOptions): Promise<ModrinthInstallResult> {
    return this.call("modrinth.install", options as unknown as Record<string, unknown>);
  }

  listInstanceMods(instanceName: string): Promise<InstalledMod[]> {
    return this.call("modrinth.list", { instance_name: instanceName });
  }

  removeInstanceMod(instanceName: string, target: string): Promise<{ ok: boolean }> {
    return this.call("modrinth.remove", { instance_name: instanceName, target });
  }

  analyzeCrash(logText: string, exitCode = 1, ramMb = 4096): Promise<CrashDiagnosis> {
    return this.call("diagnostics.analyze", { log_text: logText, exit_code: exitCode, ram_mb: ramMb });
  }
}