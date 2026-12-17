// Copyright (c) Microsoft Corporation.
// Licensed under the MIT license.

use jsonc_parser::{ast::Value, parse_to_ast, CollectOptions, ParseOptions};
use serde::{Deserialize, Serialize};

use crate::{policy::Version, Result};

#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
pub(crate) struct Pending {
    pub(crate) parent_full_name: String,
    pub(crate) directory: String,
    pub(crate) version: Version,
    state: PendingState,
}

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
enum PendingState {
    Verified,
    Ready,
    Consumed,
}

impl Pending {
    pub(crate) fn verified(
        _parent_full_name: String,
        _directory: String,
        _version: Version,
        trust: Result<()>,
    ) -> Result<Self> {
        trust?;
        Err("automatic stage publication not implemented".into())
    }

    pub(crate) fn arm(&mut self, _consent: bool) {}

    pub(crate) fn claim(&mut self, _consent: bool, _full_name: &str, _installed: Version) -> bool {
        false
    }
}

pub fn opted_in(settings: &str) -> bool {
    let options = ParseOptions {
        allow_comments: true,
        allow_trailing_commas: true,
        allow_loose_object_property_names: false,
        allow_missing_commas: false,
        allow_single_quoted_strings: false,
        allow_hexadecimal_numbers: false,
        allow_unary_plus_numbers: false,
        allow_bare_decimal_point_numbers: false,
        allow_non_finite_numbers: false,
        allow_extended_string_escapes: false,
    };
    let settings = settings.strip_prefix('\u{feff}').unwrap_or(settings);
    let Ok(result) = parse_to_ast(settings, &CollectOptions::default(), &options) else {
        return false;
    };
    let Some(Value::Object(root)) = result.value else {
        return false;
    };
    let mut keys = root
        .properties
        .iter()
        .filter(|prop| prop.name.as_str() == "automaticallyInstallUpdates");
    matches!(keys.next().map(|prop| &prop.value), Some(Value::BooleanLit(value)) if value.value)
        && keys.next().is_none()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pending_stage_requires_verification_and_fresh_consent_for_one_claim() {
        let installed = Version([1, 0, 0, 0]);
        let newer = Version([1, 1, 0, 0]);
        let make = |trust| Pending::verified("installed".into(), "stage".into(), newer, trust);
        assert!(make(Err("signature rejected".into())).is_err());
        let mut pending = make(Ok(())).unwrap();
        assert!(!pending.claim(true, "installed", installed), "unarmed");

        pending.arm(true);
        assert!(!pending.claim(true, "different installation", installed));
        assert!(!pending.claim(true, "installed", newer), "not newer");
        assert!(!pending.claim(false, "installed", installed), "opted out");
        assert!(!pending.claim(true, "installed", installed), "not rearmed");

        pending.arm(true);
        assert!(pending.claim(true, "installed", installed));
        pending.arm(true);
        assert!(!pending.claim(true, "installed", installed), "already used");
        assert_eq!(pending.version, newer, "still reusable by manual update");
    }

    #[test]
    fn only_a_single_explicit_root_boolean_grants_consent() {
        assert!(opted_in(
            "\u{feff}{ // Settings is JSON with comments\n \"automaticallyInstallUpdates\": true, }"
        ));
        for settings in [
            "",
            "{}",
            r#"{"checkForUpdates": true}"#,
            r#"{"automaticallyInstallUpdates": false}"#,
            r#"{"automaticallyInstallUpdates": "true"}"#,
            r#"{"automaticallyInstallUpdates": 1}"#,
            r#"{"profiles": {"defaults": {"automaticallyInstallUpdates": true}}}"#,
            r#"{"automaticallyInstallUpdates": false, "automaticallyInstallUpdates": true}"#,
            r#"{"automaticallyInstallUpdates": true, "\u0061utomaticallyInstallUpdates": true}"#,
            r#"{"automaticallyInstallUpdates": true} {}"#,
            r#"{"automaticallyInstallUpdates": true, broken"#,
        ] {
            assert!(!opted_in(settings), "incorrectly granted consent: {settings}");
        }
    }
}
