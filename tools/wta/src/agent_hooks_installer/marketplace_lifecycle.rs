// Copyright (c) Microsoft Corporation.
// Licensed under the MIT license.

//! One-shot hook lifecycle. Only an owned, dependent-free marketplace may
//! be unregistered; restoring it requires a confirmed cleanup receipt.

use std::{
    collections::BTreeMap,
    fs, io,
    io::Read,
    os::windows::{
        ffi::OsStringExt,
        io::{AsRawHandle, FromRawHandle, OwnedHandle},
    },
    path::{Path, PathBuf},
    process::Stdio,
    time::Duration,
};

use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};
use tokio::{
    io::AsyncReadExt,
    process::Command,
    time::{timeout_at, Instant},
};
use windows_sys::Win32::{
    Foundation::{
        ERROR_INSUFFICIENT_BUFFER, ERROR_INVALID_PARAMETER, FILETIME, INVALID_HANDLE_VALUE,
        WAIT_OBJECT_0,
    },
    Storage::Packaging::Appx::GetPackageFamilyName,
    System::{
        Diagnostics::ToolHelp::{
            CreateToolhelp32Snapshot, Process32FirstW, Process32NextW, PROCESSENTRY32W,
            TH32CS_SNAPPROCESS,
        },
        Threading::{
            GetProcessTimes, OpenProcess, QueryFullProcessImageNameW, WaitForSingleObject,
            PROCESS_QUERY_LIMITED_INFORMATION,
        },
    },
};

use super::{
    copilot_package::local_app_data, paths_equivalent, provider_marketplaces,
    try_hook_mutation_mutex, CliKind, MARKETPLACE_NAME, PLUGIN_NAME,
};
use crate::{cli::args::HookLifecycleAction, protocol::acp::process::ProcessJob};

const KINDS: [CliKind; 3] = [CliKind::Copilot, CliKind::Claude, CliKind::Codex];
const OFFICIAL: &str = "Microsoft.IntelligentTerminal_8wekyb3d8bbwe";
const DEV: &str = "IntelligentTerminal_rd9vj3e6a2mbr";
const LIMIT: u64 = 4 * 1024 * 1024;
const BUDGET: Duration = Duration::from_secs(12);

#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
struct Owner {
    pid: u32,
    start: u64,
    family: String,
    image: PathBuf,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
struct Receipt {
    profile: PathBuf,
    source: PathBuf,
    // Missing until the provider confirms cleanup; an interrupted or
    // inconclusive mutation is never evidence to re-enable anything.
    after: Option<Snapshot>,
}

#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
struct Snapshot {
    fingerprint: String,
    preference: Option<bool>,
    registered: bool,
}

#[derive(Debug, Default, Deserialize, Serialize)]
struct State {
    latest: Option<(u64, bool)>,
    owners: BTreeMap<u32, Owner>,
    pending: BTreeMap<String, Receipt>,
}

fn accepted_family(family: &str) -> bool {
    family.eq_ignore_ascii_case(OFFICIAL) || family.eq_ignore_ascii_case(DEV)
}

fn invalid() -> io::Error {
    io::Error::other("uncertain hook lifecycle state")
}

fn state_path() -> Option<PathBuf> {
    Some(local_app_data()?.join(r"IntelligentTerminal\HookLifecycle\state-v1.json"))
}

pub(super) fn try_setup_lease() -> Option<fs::File> {
    let path = state_path()?;
    fs::create_dir_all(path.parent()?).ok()?;
    try_lease(&path).ok()
}

fn try_lease(path: &Path) -> io::Result<fs::File> {
    use std::os::windows::fs::OpenOptionsExt;
    fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .share_mode(0)
        .open(path.with_extension("lock"))
}

fn bytes(path: &Path) -> io::Result<Option<Vec<u8>>> {
    let file = match fs::File::open(path) {
        Ok(file) => file,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e),
    };
    let mut out = Vec::new();
    file.take(LIMIT + 1).read_to_end(&mut out)?;
    if out.len() as u64 > LIMIT {
        return Err(invalid());
    }
    Ok(Some(out))
}

fn load(path: &Path) -> io::Result<State> {
    match bytes(path)? {
        Some(raw) => serde_json::from_slice(&raw).map_err(Into::into),
        None => Ok(State::default()),
    }
}

fn save(path: &Path, state: &State) -> io::Result<()> {
    let temp = path.with_extension(format!("{}.tmp", uuid::Uuid::new_v4()));
    let result = (|| {
        let mut file = fs::OpenOptions::new()
            .create_new(true)
            .write(true)
            .open(&temp)?;
        serde_json::to_writer(&mut file, state)?;
        file.sync_all()?;
        drop(file);
        fs::rename(&temp, path)
    })();
    if result.is_err() {
        let _ = fs::remove_file(temp);
    }
    result
}

pub(super) fn ordinary_setup_allowed(kind: CliKind) -> bool {
    !KINDS.contains(&kind)
        || state_path().is_some_and(|path| {
            load(&path).is_ok_and(|state| {
                state.pending.get(kind.name()).is_none_or(|pending| {
                    active_profile(kind)
                        .is_some_and(|active| !paths_equivalent(&active, &pending.profile))
                })
            })
        })
}

fn is_allowed(kind: CliKind, allowed: &[String]) -> bool {
    host_allows(kind, allowed) && crate::cli::native_agent::hooks_allowed(kind.name())
}

fn host_allows(kind: CliKind, allowed: &[String]) -> bool {
    allowed.is_empty()
        || allowed
            .iter()
            .any(|id| id.trim().eq_ignore_ascii_case(kind.name()))
}

pub(crate) fn run(
    action: HookLifecycleAction,
    pid: u32,
    start: u64,
    allowed: &[String],
    sessions_off: bool,
) {
    crate::protocol::acp::process::configure_child_error_reporting();
    if let Err(error) = run_inner(action, pid, start, allowed, sessions_off) {
        tracing::debug!(target: "agent_hooks", reason = ?error.kind(), "hook lifecycle skipped or incomplete");
    }
}

fn run_inner(
    action: HookLifecycleAction,
    pid: u32,
    start: u64,
    allowed: &[String],
    sessions_off: bool,
) -> io::Result<()> {
    let deadline = Instant::now() + BUDGET;
    // A cross-session file lease protects the ledger. Take the normal WTA
    // mutation lock as well before touching any provider.
    let state_path = state_path().ok_or_else(invalid)?;
    fs::create_dir_all(state_path.parent().ok_or_else(invalid)?)?;
    let mut guard;
    let mut lease;
    loop {
        guard = try_hook_mutation_mutex();
        lease = if guard.is_some() {
            try_lease(&state_path).ok()
        } else {
            None
        };
        if lease.is_some() {
            break;
        }
        drop(guard.take());
        if Instant::now() >= deadline {
            return Ok(());
        }
        std::thread::sleep(Duration::from_millis(30));
    }
    let mut state = load(&state_path)?;
    let worker = std::env::current_exe()?;
    let identity = validate_owner(&state, &worker, pid, start)?;
    let shutting_down = matches!(action, HookLifecycleAction::Shutdown);
    if !accept_intent(&mut state, identity.clone(), shutting_down) {
        return Ok(());
    }
    save(&state_path, &state)?;
    if sessions_off || (shutting_down && other_host_exists(&identity)) {
        return Ok(());
    }
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?;
    runtime.block_on(async {
        for kind in KINDS.into_iter().filter(|kind| is_allowed(*kind, allowed)) {
            let result = timeout_at(deadline, change_provider(
                &state_path, &mut state, &identity, kind, shutting_down,
            )).await;
            match result {
                Ok(Ok(())) => {}
                Ok(Err(error)) => tracing::debug!(target: "agent_hooks", cli = kind.name(), reason = ?error.kind(), "provider lifecycle not completed"),
                Err(_) => break,
            }
        }
    });
    Ok(())
}

fn accept_intent(state: &mut State, owner: Owner, shutdown: bool) -> bool {
    let intent = (owner.start, shutdown);
    if shutdown {
        if state
            .owners
            .get(&owner.pid)
            .is_some_and(|o| o.start == owner.start)
        {
            state.owners.remove(&owner.pid);
        }
    }
    if state.latest.is_some_and(|last| intent <= last) {
        return false;
    }
    if !shutdown {
        state.owners.insert(owner.pid, owner);
        // The latest entry is sufficient for dead-owner validation; the
        // process snapshot, not this ledger, decides whether anyone is live.
        state.owners.retain(|_, entry| entry.start == intent.0);
    }
    state.latest = Some(intent);
    true
}

#[derive(Clone, Copy, Eq, PartialEq)]
enum Installed {
    Enabled,
    Disabled,
    Missing,
}

const PLUGIN: &str = "wt-agent-hooks@wt-local";

fn active_profile(kind: CliKind) -> Option<PathBuf> {
    if kind == CliKind::Copilot {
        crate::runtime_paths::copilot_profile(None)
    } else {
        provider_marketplaces::profile_for(kind, super::home_dir().as_deref())
    }
}

struct Provider {
    kind: CliKind,
    exe: PathBuf,
    profile: PathBuf,
    source: PathBuf,
    #[cfg(test)]
    fixture_env: Option<BTreeMap<std::ffi::OsString, std::ffi::OsString>>,
}

impl Provider {
    async fn call(&self, args: &[&str]) -> io::Result<Vec<u8>> {
        let mut cmd = Command::new(&self.exe);
        #[cfg(test)]
        if let Some(env) = &self.fixture_env {
            cmd.env_clear().envs(env);
        }
        cmd.current_dir(&self.source)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .kill_on_drop(true);
        match self.kind {
            CliKind::Copilot => {
                cmd.env("COPILOT_HOME", &self.profile).args([
                    "--no-auto-update",
                    "--no-auto-login",
                    "--disable-client-telemetry",
                ]);
            }
            CliKind::Claude => {
                cmd.env("CLAUDE_CONFIG_DIR", &self.profile)
                    .env("DISABLE_AUTOUPDATER", "1")
                    .env("CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC", "1");
            }
            CliKind::Codex => {
                cmd.env("CODEX_HOME", &self.profile);
            }
            _ => return Err(invalid()),
        }
        cmd.args(args);
        let (mut child, _job) = ProcessJob::spawn(&mut cmd).map_err(|_| invalid())?;
        let mut out = Vec::new();
        child
            .stdout
            .take()
            .ok_or_else(invalid)?
            .take(LIMIT + 1)
            .read_to_end(&mut out)
            .await?;
        if out.len() as u64 > LIMIT || !child.wait().await?.success() {
            return Err(invalid());
        }
        Ok(out)
    }

    fn snapshot(&self) -> io::Result<Snapshot> {
        let filenames = match self.kind {
            CliKind::Copilot => ["settings.json", "config.json"],
            CliKind::Claude => ["settings.json", r"plugins\known_marketplaces.json"],
            CliKind::Codex => ["config.toml", ""],
            _ => return Err(invalid()),
        };
        let mut hash = Sha256::new();
        let catalog_path = self.source.join(match self.kind {
            CliKind::Copilot => r".github\plugin\marketplace.json",
            CliKind::Claude => r".claude-plugin\marketplace.json",
            CliKind::Codex => r".agents\plugins\marketplace.json",
            _ => return Err(invalid()),
        });
        let manifest = bytes(&catalog_path)?.ok_or_else(invalid)?;
        let catalog: Value = serde_json::from_slice(&manifest)?;
        if catalog["name"] != MARKETPLACE_NAME
            || !matches!(catalog["plugins"].as_array().map(Vec::as_slice), Some([plugin]) if plugin["name"] == PLUGIN_NAME)
        {
            return Err(invalid());
        }
        hash.update(Sha256::digest(&manifest));
        let mut contents = Vec::new();
        for name in filenames.into_iter().filter(|name| !name.is_empty()) {
            let path = self.profile.join(name);
            if let Some(data) = bytes(&path)? {
                hash.update([1]);
                hash.update((data.len() as u64).to_le_bytes());
                hash.update(&data);
                let updated = fs::metadata(path)?
                    .modified()?
                    .duration_since(std::time::UNIX_EPOCH)
                    .map_err(|_| invalid())?;
                hash.update(updated.as_nanos().to_le_bytes());
                contents.push(Some(data));
            } else {
                hash.update([0]);
                contents.push(None);
            }
        }
        let raw = contents[0]
            .as_deref()
            .unwrap_or(if self.kind == CliKind::Codex {
                b""
            } else {
                b"{}"
            });
        let (source, preference) = if self.kind == CliKind::Codex {
            let config: toml::Value =
                toml::from_str(std::str::from_utf8(raw).map_err(|_| invalid())?)
                    .map_err(|_| invalid())?;
            let source = config
                .get("marketplaces")
                .and_then(|v| v.get(MARKETPLACE_NAME))
                .map(|entry| {
                    if entry.get("source_type").and_then(toml::Value::as_str) != Some("local") {
                        return Err(invalid());
                    }
                    entry
                        .get("source")
                        .and_then(toml::Value::as_str)
                        .map(PathBuf::from)
                        .ok_or_else(invalid)
                })
                .transpose()?;
            let flag = config
                .get("plugins")
                .and_then(|v| v.get(PLUGIN))
                .and_then(|v| v.get("enabled"))
                .map(|v| v.as_bool().ok_or_else(invalid))
                .transpose()?;
            (source, flag)
        } else {
            let settings: Value = serde_json::from_slice(raw)?;
            let entry = settings["extraKnownMarketplaces"]
                .get(MARKETPLACE_NAME)
                .map(|row| &row["source"]);
            let source = entry
                .map(|entry| {
                    if entry["source"] != "directory" {
                        return Err(invalid());
                    }
                    entry["path"]
                        .as_str()
                        .map(PathBuf::from)
                        .ok_or_else(invalid)
                })
                .transpose()?;
            if self.kind == CliKind::Claude {
                let registry: Value =
                    serde_json::from_slice(contents[1].as_deref().unwrap_or(b"{}"))?;
                if registry.get(MARKETPLACE_NAME).map(|row| &row["source"]) != entry {
                    return Err(invalid());
                }
            }
            let flag = settings["enabledPlugins"]
                .get(PLUGIN)
                .map(|v| v.as_bool().ok_or_else(invalid))
                .transpose()?;
            if self.kind == CliKind::Copilot {
                if let Some(data) = contents[1].as_deref() {
                    let text = std::str::from_utf8(data).map_err(|_| invalid())?;
                    let config: Value =
                        serde_json::from_str(&super::strip_jsonc_line_comments(text))?;
                    if config["installedPlugins"].as_array().is_some_and(|rows| {
                        rows.iter().any(|row| {
                            row["name"] == PLUGIN_NAME
                                && row["marketplace"] == MARKETPLACE_NAME
                                && row["enabled"] != true
                        })
                    }) {
                        return Err(invalid());
                    }
                }
            }
            (source, flag)
        };
        if source
            .as_deref()
            .is_some_and(|source| !paths_equivalent(source, &self.source))
        {
            return Err(invalid());
        }
        Ok(Snapshot {
            fingerprint: format!("{:x}", hash.finalize()),
            preference,
            registered: source.is_some(),
        })
    }

    async fn plugin(&self) -> io::Result<Installed> {
        let args: &[&str] = if self.kind == CliKind::Codex {
            &[
                "plugin",
                "list",
                "--marketplace",
                MARKETPLACE_NAME,
                "--json",
            ]
        } else {
            &["plugin", "list", "--json"]
        };
        let result: Value = serde_json::from_slice(&self.call(args).await?)?;
        let rows = if self.kind == CliKind::Codex {
            &result["installed"]
        } else {
            &result
        };
        let rows = rows.as_array().ok_or_else(invalid)?;
        let from_catalog = |row: &Value| match self.kind {
            CliKind::Copilot => row["marketplace"] == MARKETPLACE_NAME,
            CliKind::Claude => row["id"]
                .as_str()
                .is_some_and(|id| id.ends_with("@wt-local")),
            CliKind::Codex => row["marketplaceName"] == MARKETPLACE_NAME,
            _ => false,
        };
        let is_ours = |row: &Value| match self.kind {
            CliKind::Copilot => {
                row["name"] == PLUGIN_NAME && row["marketplace"] == MARKETPLACE_NAME
            }
            CliKind::Claude => row["id"] == PLUGIN,
            CliKind::Codex => row["pluginId"] == PLUGIN,
            _ => false,
        };
        if rows.iter().any(|row| from_catalog(row) && !is_ours(row)) {
            return Err(invalid());
        }
        let mut matches = rows.iter().filter(|row| is_ours(row));
        let Some(row) = matches.next() else {
            return Ok(Installed::Missing);
        };
        if matches.next().is_some() || (self.kind == CliKind::Claude && row["scope"] != "user") {
            return Err(invalid());
        }
        if self.kind == CliKind::Copilot
            && (row["source"] != "live"
                || !row["installedFrom"]
                    .as_str()
                    .is_some_and(|path| paths_equivalent(Path::new(path), &self.source)))
        {
            return Err(invalid());
        }
        Ok(if row["enabled"].as_bool().ok_or_else(invalid)? {
            Installed::Enabled
        } else {
            Installed::Disabled
        })
    }

    async fn effective_source_present(&self) -> io::Result<bool> {
        let args: &[&str] = if self.kind == CliKind::Codex {
            &["plugin", "marketplace", "list"]
        } else {
            &["plugin", "marketplace", "list", "--json"]
        };
        let out = self.call(args).await?;
        let path = if self.kind == CliKind::Codex {
            let (registered, path) = super::parse_codex_marketplace_list(
                std::str::from_utf8(&out).map_err(|_| invalid())?,
            );
            if !registered {
                return Ok(false);
            }
            path.ok_or_else(invalid)?
        } else {
            let list: Vec<Value> = serde_json::from_slice(&out)?;
            let mut rows = list.iter().filter(|row| row["name"] == MARKETPLACE_NAME);
            let Some(row) = rows.next() else {
                return Ok(false);
            };
            if rows.next().is_some() || row["managed"].as_bool() == Some(true) {
                return Err(invalid());
            }
            // Copilot versions use either a path field or an object source.
            row["path"]
                .as_str()
                .or_else(|| row["source"]["path"].as_str())
                .or_else(|| {
                    row["source"]
                        .as_str()
                        .and_then(|text| text.strip_prefix("Local: "))
                })
                .ok_or_else(invalid)?
                .to_owned()
        };
        if paths_equivalent(Path::new(&path), &self.source) {
            Ok(true)
        } else {
            Err(invalid())
        }
    }

    async fn assert_source(&self, snapshot: &Snapshot) -> io::Result<()> {
        if self.effective_source_present().await? != snapshot.registered {
            return Err(invalid());
        }
        Ok(())
    }

    async fn unregister(&self, before: &Snapshot) -> io::Result<Snapshot> {
        let args: &[&str] = if self.kind == CliKind::Claude {
            &[
                "plugin",
                "marketplace",
                "remove",
                MARKETPLACE_NAME,
                "--scope",
                "user",
            ]
        } else {
            &["plugin", "marketplace", "remove", MARKETPLACE_NAME]
        };
        self.call(args).await?;
        let after = self.snapshot()?;
        self.assert_source(&after).await?;
        if !after.registered && after.preference == before.preference {
            Ok(after)
        } else {
            Err(invalid())
        }
    }

    async fn register(&self, before: &Snapshot) -> io::Result<Snapshot> {
        let source = self.source.to_str().ok_or_else(invalid)?;
        let args: &[&str] = if self.kind == CliKind::Claude {
            &["plugin", "marketplace", "add", source, "--scope", "user"]
        } else {
            &["plugin", "marketplace", "add", source]
        };
        self.call(args).await?;
        let after = self.snapshot()?;
        self.assert_source(&after).await?;
        if after.registered && after.preference == before.preference {
            Ok(after)
        } else {
            Err(invalid())
        }
    }
}

async fn change_provider(
    path: &Path,
    state: &mut State,
    owner: &Owner,
    kind: CliKind,
    shutdown: bool,
) -> io::Result<()> {
    let key = kind.name();
    if shutdown == state.pending.contains_key(key) {
        return Ok(());
    }
    let profile = active_profile(kind).ok_or_else(invalid)?;
    let root = owner.image.parent().ok_or_else(invalid)?;
    let source = root.join("wt-agent-hooks").join(kind.dir_name());
    // Only the canonical bundle shipped with the verified host may be
    // changed. A manually selected or staged catalog is not this bundle.
    if !super::bundle_manifest_path(kind, &source).is_file() {
        return Ok(());
    }
    let mut provider = Provider {
        kind,
        exe: which::which(kind.name()).map_err(|_| invalid())?,
        profile,
        source,
        #[cfg(test)]
        fixture_env: None,
    };
    if !provider
        .exe
        .extension()
        .and_then(|ext| ext.to_str())
        .is_some_and(|ext| ext.eq_ignore_ascii_case("exe"))
    {
        return Ok(());
    }
    let staging = || {
        local_app_data().map(|local| {
            local
                .join("Packages")
                .join(&owner.family)
                .join(r"LocalCache\Local\IntelligentTerminal")
                .join(super::STAGING_SUBDIR)
                .join(kind.dir_name())
        })
    };
    if kind == CliKind::Claude
        && !shutdown
        && state.pending.get(key).is_some_and(|receipt| {
            staging().is_some_and(|staged| paths_equivalent(&staged, &receipt.source))
        })
    {
        provider.source = staging().ok_or_else(invalid)?;
    }
    let before = match provider.snapshot() {
        Err(_) if kind == CliKind::Claude => {
            // Existing normal Claude setup may register this exact
            // package-private cache. Never create it here or use an override.
            provider.source = staging().ok_or_else(invalid)?;
            if !super::bundle_manifest_path(kind, &provider.source).is_file() {
                return Ok(());
            }
            provider.snapshot()?
        }
        result => result?,
    };
    provider.assert_source(&before).await?;
    let installed = if before.registered {
        provider.plugin().await?
    } else {
        Installed::Missing
    };
    if shutdown {
        if state.pending.contains_key(key)
            || installed != Installed::Enabled
            || before.preference != Some(true)
            || other_host_exists(owner)
            || provider.snapshot()? != before
        {
            return Ok(());
        }
        state.pending.insert(
            key.to_owned(),
            Receipt {
                profile: provider.profile.clone(),
                source: provider.source.clone(),
                after: None,
            },
        );
        save(path, state)?;
        if !crate::cli::native_agent::hooks_allowed(kind.name())
            || other_host_exists(owner)
            || provider.snapshot()? != before
        {
            state.pending.remove(key);
            return save(path, state);
        }
        let args: &[&str] = match kind {
            CliKind::Copilot => &["plugin", "uninstall", PLUGIN],
            CliKind::Claude => &["plugin", "uninstall", PLUGIN, "--scope", "user"],
            CliKind::Codex => &["plugin", "remove", PLUGIN],
            _ => return Err(invalid()),
        };
        provider.call(args).await?;
        let after = provider.snapshot()?;
        let expected = if kind == CliKind::Copilot {
            provider.plugin().await? == Installed::Disabled && after.preference == Some(false)
        } else {
            provider.plugin().await? == Installed::Missing && after.preference.is_none()
        };
        if !expected || !after.registered || provider.snapshot()? != after {
            return Err(invalid());
        }
        state.pending.get_mut(key).ok_or_else(invalid)?.after = Some(after.clone());
        save(path, state)?;
        // A readback of `plugin()` above rejects any other installed member
        // of this catalog, including user-disabled dependents.
        provider.assert_source(&after).await?;
        if other_host_exists(owner)
            || !crate::cli::native_agent::hooks_allowed(kind.name())
            || provider.snapshot()? != after
        {
            return Ok(());
        }
        state.pending.get_mut(key).ok_or_else(invalid)?.after = None;
        save(path, state)?;
        let absent = provider.unregister(&after).await?;
        state.pending.get_mut(key).ok_or_else(invalid)?.after = Some(absent);
        return save(path, state);
    }
    let Some(receipt) = state.pending.get(key) else {
        return Ok(());
    };
    if !paths_equivalent(&provider.profile, &receipt.profile)
        || !paths_equivalent(&provider.source, &receipt.source)
    {
        return Ok(());
    }
    if installed == Installed::Enabled {
        state.pending.remove(key);
        return save(path, state);
    }
    if !crate::cli::native_agent::hooks_allowed(kind.name())
        || !may_restore(receipt, &before, installed)
        || provider.snapshot()? != before
    {
        return Ok(());
    }
    let before_install = if before.registered {
        before
    } else {
        state.pending.get_mut(key).ok_or_else(invalid)?.after = None;
        save(path, state)?;
        if provider.snapshot()? != before {
            return Ok(());
        }
        let registered = provider.register(&before).await?;
        state.pending.get_mut(key).ok_or_else(invalid)?.after = Some(registered.clone());
        save(path, state)?;
        registered
    };
    if !crate::cli::native_agent::hooks_allowed(kind.name())
        || provider.snapshot()? != before_install
    {
        return Ok(());
    }
    let installed = provider.plugin().await?;
    let args: &[&str] = match kind {
        CliKind::Copilot if installed == Installed::Disabled => &["plugin", "enable", PLUGIN],
        CliKind::Copilot => &["plugin", "install", PLUGIN],
        CliKind::Claude => &["plugin", "install", PLUGIN, "--scope", "user"],
        CliKind::Codex => &["plugin", "add", PLUGIN],
        _ => return Err(invalid()),
    };
    if provider.snapshot()? != before_install {
        return Ok(());
    }
    provider.call(args).await?;
    if provider.plugin().await? != Installed::Enabled {
        return Err(invalid());
    }
    state.pending.remove(key);
    save(path, state)
}

fn may_restore(receipt: &Receipt, observed: &Snapshot, installed: Installed) -> bool {
    installed != Installed::Enabled && receipt.after.as_ref() == Some(observed)
}

fn process(pid: u32) -> io::Result<Option<Owner>> {
    // SYNCHRONIZE plus QUERY_LIMITED_INFORMATION; never inherit this handle.
    let handle = unsafe { OpenProcess(0x0010_0000 | PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) };
    if handle.is_null() {
        let error = io::Error::last_os_error();
        return if error.raw_os_error() == Some(ERROR_INVALID_PARAMETER as i32) {
            Ok(None)
        } else {
            Err(error)
        };
    }
    // SAFETY: the successful call transfers one handle.
    let handle = unsafe { OwnedHandle::from_raw_handle(handle) };
    let raw = handle.as_raw_handle();
    if unsafe { WaitForSingleObject(raw, 0) } == WAIT_OBJECT_0 {
        return Ok(None);
    }
    let (mut created, mut exit, mut kernel, mut user) = (
        FILETIME::default(),
        FILETIME::default(),
        FILETIME::default(),
        FILETIME::default(),
    );
    if unsafe { GetProcessTimes(raw, &mut created, &mut exit, &mut kernel, &mut user) } == 0 {
        return Err(io::Error::last_os_error());
    }
    let mut family = [0; 256];
    let mut size = family.len() as u32;
    let code = unsafe { GetPackageFamilyName(raw, &mut size, family.as_mut_ptr()) };
    let family = match code {
        0 => String::from_utf16(
            family
                .get(..size.saturating_sub(1) as usize)
                .ok_or_else(invalid)?,
        )
        .map_err(|_| invalid())?,
        15700 => String::new(), // APPMODEL_ERROR_NO_PACKAGE
        ERROR_INSUFFICIENT_BUFFER => return Err(invalid()),
        _ => return Err(io::Error::from_raw_os_error(code as i32)),
    };
    let mut image = vec![0; 32768];
    let mut len = image.len() as u32;
    if unsafe { QueryFullProcessImageNameW(raw, 0, image.as_mut_ptr(), &mut len) } == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(Some(Owner {
        pid,
        start: u64::from(created.dwHighDateTime) << 32 | u64::from(created.dwLowDateTime),
        family,
        image: std::ffi::OsString::from_wide(&image[..len as usize]).into(),
    }))
}

fn processes() -> io::Result<Vec<PROCESSENTRY32W>> {
    let handle = unsafe { CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0) };
    if handle == INVALID_HANDLE_VALUE {
        return Err(io::Error::last_os_error());
    }
    let handle = unsafe { OwnedHandle::from_raw_handle(handle) };
    let mut entry = PROCESSENTRY32W {
        dwSize: std::mem::size_of::<PROCESSENTRY32W>() as u32,
        ..Default::default()
    };
    if unsafe { Process32FirstW(handle.as_raw_handle(), &mut entry) } == 0 {
        return Err(io::Error::last_os_error());
    }
    let mut rows = vec![entry];
    while unsafe { Process32NextW(handle.as_raw_handle(), &mut entry) } != 0 {
        rows.push(entry);
    }
    Ok(rows)
}

fn other_host_exists(owner: &Owner) -> bool {
    processes().map_or(true, |rows| {
        rows.into_iter().any(|row| {
            let name = String::from_utf16_lossy(&row.szExeFile);
            name.trim_matches('\0')
                .eq_ignore_ascii_case("WindowsTerminal.exe")
                && process(row.th32ProcessID).map_or(true, |p| {
                    p.is_some_and(|p| {
                        (p.pid != owner.pid || p.start != owner.start) && accepted_family(&p.family)
                    })
                })
        })
    })
}

fn validate_owner(state: &State, worker: &Path, pid: u32, start: u64) -> io::Result<Owner> {
    let self_pid = std::process::id();
    let parent_matches = processes()?
        .iter()
        .any(|row| row.th32ProcessID == self_pid && row.th32ParentProcessID == pid);
    if !parent_matches {
        return Err(invalid());
    }
    let this = process(self_pid)?.ok_or_else(invalid)?;
    if !accepted_family(&this.family) || start >= this.start {
        return Err(invalid());
    }
    let expected = worker
        .parent()
        .ok_or_else(invalid)?
        .join("WindowsTerminal.exe");
    resolve_owner(state, &this, &expected, pid, start, process(pid)?)
}

fn resolve_owner(
    state: &State,
    this: &Owner,
    expected: &Path,
    pid: u32,
    start: u64,
    live: Option<Owner>,
) -> io::Result<Owner> {
    let owner = match live {
        Some(owner) if owner.start == start => owner,
        Some(owner) if owner.start < this.start => return Err(invalid()),
        _ => state
            .owners
            .get(&pid)
            .filter(|owner| owner.start == start)
            .cloned()
            .unwrap_or_else(|| {
                // The kernel still identifies the launching PID after exit. The
                // packaged child supplies the family and sibling image boundary.
                Owner {
                    pid,
                    start,
                    family: this.family.clone(),
                    image: expected.to_path_buf(),
                }
            }),
    };
    if owner.family.eq_ignore_ascii_case(&this.family) && paths_equivalent(&owner.image, expected) {
        Ok(owner)
    } else {
        Err(invalid())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn owner(pid: u32, start: u64) -> Owner {
        Owner {
            pid,
            start,
            family: OFFICIAL.into(),
            image: r"Q:\WindowsApps\WindowsTerminal.exe".into(),
        }
    }

    #[test]
    fn startup_after_older_shutdown_wins_even_if_workers_are_reordered() {
        let mut state = State::default();
        assert!(accept_intent(&mut state, owner(10, 100), false));
        assert!(accept_intent(&mut state, owner(11, 101), false));
        assert!(!accept_intent(&mut state, owner(10, 100), true));
        assert_eq!(state.latest, Some((101, false)));
        assert_eq!(state.owners.len(), 1);
        assert!(accept_intent(&mut state, owner(11, 101), true));
        assert!(!accept_intent(&mut state, owner(11, 101), false));
        assert!(state.owners.is_empty());
    }

    #[test]
    fn verified_parent_does_not_need_to_still_be_alive() {
        let worker = owner(20, 200);
        let expected = worker.image.clone();
        let state = State::default();
        assert_eq!(
            resolve_owner(&state, &worker, &expected, 10, 100, None).unwrap(),
            owner(10, 100)
        );
        assert_eq!(
            resolve_owner(&state, &worker, &expected, 10, 100, Some(owner(10, 100))).unwrap(),
            owner(10, 100)
        );
        assert!(resolve_owner(&state, &worker, &expected, 10, 100, Some(owner(10, 150))).is_err());
        assert_eq!(
            resolve_owner(&state, &worker, &expected, 10, 100, Some(owner(10, 210))).unwrap(),
            owner(10, 100)
        );
    }

    #[test]
    fn host_contract_distinguishes_omitted_and_empty_allowlist() {
        use crate::cli::args::{Cli, Command, HooksAction};
        use clap::Parser;
        let parse = |extra: &[&str]| {
            let mut args = vec![
                "wta",
                "hooks",
                "lifecycle",
                "--action",
                "shutdown",
                "--owner-pid",
                "42",
                "--owner-start",
                "133000000000000000",
            ];
            args.extend_from_slice(extra);
            let cli = Cli::try_parse_from(args).unwrap();
            let Some(Command::Hooks {
                action:
                    HooksAction::Lifecycle {
                        action: HookLifecycleAction::Shutdown,
                        owner_pid: 42,
                        owner_start: 133000000000000000,
                        allowed_agent_ids,
                        no_session_management,
                    },
            }) = cli.command
            else {
                panic!("unexpected lifecycle parse")
            };
            (allowed_agent_ids, no_session_management)
        };
        assert!(host_allows(CliKind::Copilot, &parse(&[]).0));
        let (none, sessions_off) = parse(&["--allowed-agent-ids=", "--no-session-management"]);
        assert!(sessions_off);
        assert!(!host_allows(CliKind::Copilot, &none));
        let (some, _) = parse(&["--allowed-agent-ids=claude,codex"]);
        assert!(!host_allows(CliKind::Copilot, &some));
        assert!(host_allows(CliKind::Claude, &some));
    }

    #[test]
    fn ledger_survives_reopen_and_never_promotes_an_interrupted_cleanup() {
        let root =
            std::env::temp_dir().join(format!("wta-lifecycle-test-{}", uuid::Uuid::new_v4()));
        fs::create_dir(&root).unwrap();
        let path = root.join("state-v1.json");
        let mut state = State::default();
        assert!(accept_intent(&mut state, owner(10, 100), true));
        state.pending.insert(
            "claude".into(),
            Receipt {
                profile: "profile".into(),
                source: "source".into(),
                after: None,
            },
        );
        save(&path, &state).unwrap();
        let mut state = load(&path).unwrap();
        assert!(accept_intent(&mut state, owner(11, 101), false));
        let missing = Snapshot {
            fingerprint: "candidate".into(),
            preference: None,
            registered: false,
        };
        assert!(!may_restore(
            &state.pending["claude"],
            &missing,
            Installed::Missing
        ));
        state.pending.get_mut("claude").unwrap().after = Some(missing.clone());
        save(&path, &state).unwrap();
        assert!(may_restore(
            &load(&path).unwrap().pending["claude"],
            &missing,
            Installed::Missing
        ));
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn newer_opt_out_and_interrupted_cleanup_never_restore() {
        let mut receipt = Receipt {
            profile: "profile".into(),
            source: "source".into(),
            after: None,
        };
        let absent = Snapshot {
            fingerprint: "after".into(),
            preference: None,
            registered: false,
        };
        assert!(!may_restore(&receipt, &absent, Installed::Missing));
        receipt.after = Some(absent.clone());
        assert!(may_restore(&receipt, &absent, Installed::Missing));
        assert!(!may_restore(&receipt, &absent, Installed::Enabled));
        let opted_out = Snapshot {
            fingerprint: "newer".into(),
            preference: Some(false),
            registered: true,
        };
        assert!(!may_restore(&receipt, &opted_out, Installed::Disabled));
    }

    #[tokio::test]
    #[ignore = "requires installed native Copilot at WTA_FIXTURE_COPILOT_EXE"]
    async fn real_provider_removes_catalog_and_restores_it_from_confirmed_absence() {
        let exe = PathBuf::from(std::env::var_os("WTA_FIXTURE_COPILOT_EXE").unwrap());
        assert!(exe.is_absolute() && exe.is_file());
        let root =
            std::env::temp_dir().join(format!("wta-lifecycle-provider-{}", uuid::Uuid::new_v4()));
        struct Cleanup(PathBuf);
        impl Drop for Cleanup {
            fn drop(&mut self) {
                let _ = fs::remove_dir_all(&self.0);
            }
        }
        let _cleanup = Cleanup(root.clone());
        let mut env = BTreeMap::new();
        for key in ["SystemRoot", "WINDIR", "ComSpec", "PATH"] {
            if let Some(value) = std::env::var_os(key) {
                env.insert(key.into(), value);
            }
        }
        for key in [
            "HOME",
            "USERPROFILE",
            "APPDATA",
            "LOCALAPPDATA",
            "COPILOT_HOME",
            "COPILOT_CACHE_HOME",
            "TEMP",
            "TMP",
        ] {
            let path = root.join(key);
            fs::create_dir_all(&path).unwrap();
            env.insert(key.into(), path.into_os_string());
        }
        for key in ["HTTP_PROXY", "HTTPS_PROXY"] {
            env.insert(key.into(), "http://127.0.0.1:1".into());
        }
        let make_catalog = |dir: &str, name: &str| {
            let source = root.join(dir);
            fs::create_dir_all(source.join(".github/plugin")).unwrap();
            fs::create_dir_all(source.join(PLUGIN_NAME)).unwrap();
            fs::write(source.join(".github/plugin/marketplace.json"), serde_json::json!({
                "name":name, "owner":{"name":"Fixture"}, "plugins":[{"name":PLUGIN_NAME,"source":"./wt-agent-hooks","description":"No hooks"}]
            }).to_string()).unwrap();
            fs::write(
                source.join(PLUGIN_NAME).join("plugin.json"),
                serde_json::json!({"name":PLUGIN_NAME,"version":"1.0.0","description":"No hooks"})
                    .to_string(),
            )
            .unwrap();
            source
        };
        let provider = Provider {
            kind: CliKind::Copilot,
            exe,
            profile: root.join("COPILOT_HOME"),
            source: make_catalog("owned", MARKETPLACE_NAME),
            fixture_env: Some(env),
        };
        let sibling = make_catalog("sibling", "fixture-sibling");
        tokio::time::timeout(Duration::from_secs(30), async {
            provider
                .call(&["plugin", "marketplace", "add", sibling.to_str().unwrap()])
                .await
                .unwrap();
            let initially_absent = provider.snapshot().unwrap();
            assert!(!initially_absent.registered);
            let registered = provider.register(&initially_absent).await.unwrap();
            assert!(registered.registered);
            provider.call(&["plugin", "install", PLUGIN]).await.unwrap();
            assert!(provider.plugin().await.unwrap() == Installed::Enabled);
            provider
                .call(&["plugin", "uninstall", PLUGIN])
                .await
                .unwrap();
            let disabled = provider.snapshot().unwrap();
            assert_eq!(disabled.preference, Some(false));
            let absent = provider.unregister(&disabled).await.unwrap();
            assert!(!absent.registered);
            assert!(!provider.effective_source_present().await.unwrap());
            assert_eq!(absent.preference, Some(false));
            let receipt = Receipt {
                profile: provider.profile.clone(),
                source: provider.source.clone(),
                after: Some(absent.clone()),
            };
            assert!(may_restore(
                &receipt,
                &provider.snapshot().unwrap(),
                Installed::Missing
            ));
            provider.register(&absent).await.unwrap();
            provider.call(&["plugin", "enable", PLUGIN]).await.unwrap();
            assert!(provider.plugin().await.unwrap() == Installed::Enabled);
            let listings = provider
                .call(&["plugin", "marketplace", "list", "--json"])
                .await
                .unwrap();
            assert!(String::from_utf8_lossy(&listings).contains("fixture-sibling"));
        })
        .await
        .unwrap();
    }
}
