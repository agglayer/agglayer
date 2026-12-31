use std::path::Path;

use agglayer_config::{assert_toml_snapshot, Config};
use pretty_assertions::assert_eq;

#[test]
fn max_rpc_request_size() {
    let input = "./tests/fixtures/valide_config/max_rpc_request_size.toml";

    let config = Config::try_load(Path::new(input)).unwrap();

    assert_toml_snapshot!(config);

    assert_eq!(config.rpc.max_request_body_size, 100 * 1024 * 1024);
}

#[test]
fn grpc_max_decoding_message_size() {
    let input = "./tests/fixtures/valide_config/grpc_max_decoding_message_size.toml";

    let config = Config::try_load(Path::new(input)).unwrap();

    assert_toml_snapshot!(config);

    assert_eq!(config.grpc.max_decoding_message_size, 100 * 1024 * 1024);
}

#[test]
fn succinct_cluster_config_round_trips() -> Result<(), Box<dyn std::error::Error>> {
    let config: Config = toml::from_str(
        r#"
        [succinct-cluster]
        48 = "https://private.example/"
        "#,
    )?;
    assert!(!config.succinct_cluster.is_empty());
    assert_eq!(
        config
            .succinct_cluster
            .get(&48)
            .map(|endpoint| endpoint.as_str()),
        Some("https://private.example/")
    );
    assert_eq!(
        toml::from_str::<Config>(&toml::to_string(&config)?)?,
        config
    );
    Ok(())
}

#[rstest::rstest]
#[case::metadata("metadata-db-path")]
#[case::pending("pending-db-path")]
#[case::state("state-db-path")]
#[case::epochs("epochs-db-path")]
#[case::debug("debug-db-path")]
fn custom_storage_path_round_trips(#[case] key: &str) -> Result<(), Box<dyn std::error::Error>> {
    let config: Config = toml::from_str(&format!(
        "[storage]\ndb-path = \"/data/agglayer\"\n{key} = \"/ssd/custom\""
    ))?;
    assert_eq!(
        toml::from_str::<Config>(&toml::to_string(&config)?)?,
        config
    );
    Ok(())
}

#[test]
fn succinct_cluster_rejects_invalid_entries() {
    for entry in [
        r#"unknown = "https://cluster.example/""#,
        r#"-1 = "https://cluster.example/""#,
        r#"4294967296 = "https://cluster.example/""#,
        r#"48 = "not-a-url""#,
        r#"default = "https://default.example/""#,
    ] {
        assert!(
            toml::from_str::<Config>(&format!("[succinct-cluster]\n{entry}")).is_err(),
            "{entry}"
        );
    }
}

#[test]
fn succinct_cluster_mtls_config_round_trips() -> Result<(), Box<dyn std::error::Error>> {
    let config: Config = toml::from_str(
        r#"
        [succinct-cluster-mtls."https://private.example:8443/"]
        cert-path = "/secrets/mtls/cert.pem"
        key-path = "/secrets/mtls/key.pem"
        "#,
    )?;
    let mtls = config
        .succinct_cluster_mtls
        .get(&"https://private.example:8443/".parse()?)
        .ok_or("missing mTLS entry")?;
    assert_eq!(mtls.cert_path, Path::new("/secrets/mtls/cert.pem"));
    assert_eq!(mtls.key_path, Path::new("/secrets/mtls/key.pem"));
    assert_eq!(
        toml::from_str::<Config>(&toml::to_string(&config)?)?,
        config
    );
    Ok(())
}

#[test]
fn stale_sendtx_sections_are_accepted_and_ignored() {
    // `full-node-rpcs`, `l2` and `rate-limiting` only configured the removed
    // `interop_sendTx` flow. Deployed configuration files still carry them,
    // so they must keep loading; they are dropped from the parsed config.
    let input = "./tests/fixtures/valide_config/stale_sendtx_sections.toml";

    let config = Config::try_load(Path::new(input)).unwrap();

    assert_eq!(
        config.stale_sendtx_sections_warning().as_deref(),
        Some(
            "Ignoring deprecated config section(s) '[full-node-rpcs]', '[l2]', '[rate-limiting]': \
             they only configured the removed 'interop_sendTx' flow"
        )
    );
    let rendered = toml::to_string(&config).unwrap();
    for key in ["full-node-rpcs", "[l2]", "rate-limiting"] {
        assert!(
            !rendered.contains(key),
            "{key} must not be re-serialized:\n{rendered}"
        );
    }
}
