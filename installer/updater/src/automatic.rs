// Copyright (c) Microsoft Corporation.
// Licensed under the MIT license.

pub fn opted_in(_settings: &str) -> bool {
    false
}

#[cfg(test)]
mod tests {
    use super::*;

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
