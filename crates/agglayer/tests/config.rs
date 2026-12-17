use assert_cmd::Command;

#[test]
fn config_display() -> eyre::Result<()> {
    let mut cmd = Command::cargo_bin("agglayer")?;
    cmd.args(["config", "--base-dir", "/tmp/agglayer-test"]);

    let output = cmd.assert().success();

    let result = std::str::from_utf8(&output.get_output().stdout)?;

    insta::assert_snapshot!(sanitize_config_folder_path(result));

    Ok(())
}

#[test]
fn validate_config_fails_on_a_missing_file() -> eyre::Result<()> {
    let mut cmd = Command::cargo_bin("agglayer")?;
    let missing = std::path::Path::new(env!("CARGO_TARGET_TMPDIR")).join("missing/agglayer.toml");
    cmd.args(["validate-config", "--path"]).arg(missing);

    let output = cmd.assert().code(1).stdout("");
    let stderr = &output.get_output().stderr;
    assert!(
        stderr.starts_with(b"Unable to read the configuration file:"),
        "{output}"
    );

    Ok(())
}

pub fn sanitize_config_folder_path(cmd_out: &str) -> String {
    let dir = dirs::config_dir().unwrap().join("agglayer");
    cmd_out.replace(
        dir.to_str().expect("Unable to transform config dir"),
        "/tmp/agglayer-test",
    )
}
