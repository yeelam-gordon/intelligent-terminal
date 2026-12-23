// Copyright (c) Microsoft Corporation.
// Licensed under the MIT license.

use std::{io, path::Path};

use serde_json::{json, Map, Value};

use super::{
    copilot_package::{read_value, CopilotPackage},
    copilot_repoint::{plan_repoint, Repoint},
    copilot_rpc::CopilotRpc,
    home_dir, paths_equivalent, try_hook_mutation_mutex, MARKETPLACE_NAME, PLUGIN_NAME,
};

const MAP: &str = "extraKnownMarketplaces";

pub(super) fn repair() {
    match repair_for_current_user() {
        Ok(true) => {
            tracing::info!(target: "copilot_hooks", "repaired the packaged Copilot marketplace")
        }
        Ok(false) => {}
        Err(error) => tracing::debug!(
            target: "copilot_hooks",
            reason = ?error.kind(),
            "Copilot marketplace servicing did not complete"
        ),
    }
}

fn repair_for_current_user() -> io::Result<bool> {
    if !crate::cli::native_agent::hooks_allowed("copilot") {
        return Ok(false);
    }
    let Some(package) = CopilotPackage::registered() else {
        return Ok(false);
    };
    if !package.contains_worker(&std::env::current_exe()?) {
        return Ok(false);
    }
    let Some(destination) = package.catalog() else {
        return Ok(false);
    };
    let Some(profile) = std::env::var_os("COPILOT_HOME")
        .map(std::path::PathBuf::from)
        .or_else(|| home_dir().map(|home| home.join(".copilot")))
        .filter(|home| home.is_absolute() && home.is_dir())
    else {
        return Ok(false);
    };
    let settings = profile.join("settings.json");
    let Some(initial) = read_user_map(&settings) else {
        return Ok(false);
    };
    if !matches!(
        plan_repoint(&initial, &initial, &destination, |old| package
            .owns_older_catalog(old)),
        Repoint::Replace { .. }
    ) {
        return Ok(false);
    }
    // The guard covers WTA callers only; Copilot owns the actual conditional
    // write against other provider processes. Never wait for another writer.
    let Some(_guard) = try_hook_mutation_mutex() else {
        return Ok(false);
    };
    let Ok(exe) = which::which("copilot") else {
        return Ok(false);
    };
    // The updater and master both run this on a blocking thread without
    // holding locks across a scheduler hop. One short deadline covers RPC.
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?;
    let mut command = tokio::process::Command::new(exe);
    command.current_dir(&destination);
    runtime.block_on(repair_with_provider(
        command,
        &settings,
        &destination,
        &initial,
        |old| package.owns_older_catalog(old),
        || {
            CopilotPackage::registered().as_ref() == Some(&package)
                && crate::cli::native_agent::hooks_allowed("copilot")
        },
    ))
}

async fn repair_with_provider(
    command: tokio::process::Command,
    settings: &Path,
    destination: &Path,
    initial: &Map<String, Value>,
    is_owned: impl FnOnce(&Path) -> bool,
    still_eligible: impl FnOnce() -> bool,
) -> io::Result<bool> {
    let mut rpc = CopilotRpc::connect(command).await?;
    let paths = rpc.call("user.settings.getPaths", json!({})).await?;
    if !paths["userSettings"]
        .as_str()
        .is_some_and(|path| paths_equivalent(Path::new(path), settings))
    {
        return Ok(false);
    }
    let policy = rpc.call("managedSettings.resolve", json!({})).await?;
    if !unmanaged(&policy) {
        return Ok(false);
    }
    let observed = rpc.call("user.settings.get", json!({})).await?;
    let Some(observed) = observed["settings"][MAP]["value"].as_object() else {
        return Ok(false);
    };
    let Some(raw) = read_value(settings) else {
        return Ok(false);
    };
    let Some(latest) = raw[MAP].as_object() else {
        return Ok(false);
    };
    let enabled_before = raw.get("enabledPlugins");
    if latest != initial || !still_eligible() {
        return Ok(false);
    }
    let Repoint::Replace { expected, updated } =
        plan_repoint(latest, observed, destination, is_owned)
    else {
        return Ok(false);
    };

    // This does not replace the map. Copilot compares the old entry in
    // its transaction and merges the new one, preserving unrelated entries.
    let result = rpc
        .call(
            "user.settings.update",
            json!({
                "key": MAP,
                "value": { (MARKETPLACE_NAME): &updated },
                "ifFieldsMatch": { (MARKETPLACE_NAME): expected },
            }),
        )
        .await?;
    if result["applied"].as_bool() == Some(false) {
        return Ok(false);
    }
    if result["applied"].as_bool() != Some(true)
        || result["value"][MARKETPLACE_NAME] != updated
        || !read_value(settings).is_some_and(|readback| {
            readback[MAP].get(MARKETPLACE_NAME) == Some(&updated)
                && readback.get("enabledPlugins") == enabled_before
        })
    {
        return Err(unverified());
    }
    let catalog = rpc
        .call(
            "plugins.marketplaces.browse",
            json!({"name": MARKETPLACE_NAME}),
        )
        .await?;
    if !catalog["plugins"].as_array().is_some_and(|plugins| {
        plugins
            .iter()
            .any(|entry| entry["name"].as_str() == Some(PLUGIN_NAME))
    }) {
        return Err(unverified());
    }
    Ok(true)
}

fn read_user_map(settings: &Path) -> Option<Map<String, Value>> {
    read_value(settings)?
        .as_object_mut()?
        .remove(MAP)?
        .as_object()
        .cloned()
}

fn unmanaged(policy: &Value) -> bool {
    let resolved = &policy["resolved"];
    let Some(settings) = resolved["settings"].as_object() else {
        return false;
    };
    // The device/runtime supplies an unrelated remote-control default. Do
    // not infer that other, unknown policy controls are unrelated as well.
    settings.keys().all(|key| key == "remoteControl")
        && resolved.get("managedKeys").is_none_or(|keys| {
            keys.as_array()
                .is_some_and(|keys| keys.iter().all(|key| key.as_str() == Some("remoteControl")))
        })
        && not_set(resolved.get("failClosed"))
        && not_set(resolved.get("policyHelperConfigured"))
        && not_set(policy["permissionsContext"].get("failClosed"))
        && policy.get("errorMessage").is_none_or(Value::is_null)
}

fn not_set(flag: Option<&Value>) -> bool {
    flag.is_none_or(|value| value.is_null() || value.as_bool() == Some(false))
}

fn unverified() -> io::Error {
    io::Error::new(
        io::ErrorKind::InvalidData,
        "uncertain Copilot marketplace state",
    )
}

#[cfg(test)]
#[path = "copilot_servicing_tests.rs"]
mod tests;
