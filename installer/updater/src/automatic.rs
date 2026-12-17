// Copyright (c) Microsoft Corporation.
// Licensed under the MIT license.

use jsonc_parser::{ast::Value, parse_to_ast, CollectOptions, ParseOptions};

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
