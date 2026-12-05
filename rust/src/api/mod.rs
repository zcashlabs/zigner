pub mod simple;
pub mod vizor;

/// Dart can call exactly these Rust functions through FRB; none of them takes
/// or returns a seed or vault payload (those run only through JNI).
#[cfg(test)]
mod binding_allowlist {
    const RUST: &[&str] = &[
        "simple__create_demo_signature",
        "simple__init_app",
        "simple__inspect_demo_request",
        "vizor__clear_review_session",
        "vizor__inspect_vizor_batch",
        "vizor__receive_vizor_ur_part",
        "vizor__reset_vizor_scan",
    ];
    // In the generator's declaration order.
    const DART: &[&str] = &[
        "crateApiVizorClearReviewSession",
        "crateApiSimpleCreateDemoSignature",
        "crateApiSimpleInitApp",
        "crateApiSimpleInspectDemoRequest",
        "crateApiVizorInspectVizorBatch",
        "crateApiVizorReceiveVizorUrPart",
        "crateApiVizorResetVizorScan",
    ];
    const FORBIDDEN: &[&str] = &[
        "seed",
        "Seed",
        "vault",
        "Vault",
        "from_payload",
        "FromPayload",
        "export",
        "Export",
        "signVizor",
        "sign_vizor",
        "SignedBatch",
        // The viewing keys stay in Rust; Dart receives labels only.
        "view_key",
        "ViewKey",
        "viewKey",
        "ivk",
        "Ivk",
    ];

    fn section<'a>(text: &'a str, start: &str) -> &'a str {
        let body = &text[text.find(start).unwrap_or_else(|| panic!("{start}"))..];
        &body[..body.find("\n}").unwrap()]
    }

    fn names(text: &str, prefix: &str, suffix: &str) -> Vec<String> {
        let mut out = text
            .match_indices(prefix)
            .map(|(index, _)| {
                let rest = &text[index + prefix.len()..];
                rest[..rest.find(suffix).unwrap()].to_owned()
            })
            .collect::<Vec<_>>();
        out.sort();
        out
    }

    #[test]
    fn rust_dispatchers_list_exactly_the_allowlist() {
        let generated = include_str!("../frb_generated.rs");
        let mut all = Vec::new();
        for dispatcher in [
            "fn pde_ffi_dispatcher_primary_impl(",
            "fn pde_ffi_dispatcher_sync_impl(",
        ] {
            let body = section(generated, dispatcher);
            for forbidden in FORBIDDEN {
                assert!(
                    !body.contains(forbidden),
                    "{dispatcher} mentions {forbidden}"
                );
            }
            all.extend(names(body, "wire__crate__api__", "_impl("));
        }
        all.sort();
        assert_eq!(all, RUST);
    }

    #[test]
    fn dart_api_lists_exactly_the_allowlist() {
        let generated = include_str!("../../../lib/src/rust/frb_generated.dart");
        let body = section(generated, "abstract class RustLibApi extends BaseApi {");
        for forbidden in FORBIDDEN {
            assert!(!body.contains(forbidden), "RustLibApi mentions {forbidden}");
        }
        let methods = body
            .split(|c: char| !c.is_ascii_alphanumeric())
            .filter(|word| word.starts_with("crateApi"))
            .map(str::to_owned)
            .collect::<Vec<_>>();
        assert_eq!(methods, DART);
    }
}
