use agglayer_elf_build::ProgramBuilder;

const SP1_GUEST_DOCKER_TAG: &str =
    "v6.10.0@sha256:d731d3c40e4e74f606b5203d2d54fca4ee398b00a023d23cc6a6506709af4905";

pub fn main() -> eyre::Result<()> {
    color_eyre::install()?;
    ProgramBuilder::new("crates/pessimistic-proof-program")?
        .docker_tag(SP1_GUEST_DOCKER_TAG)
        .run()?;
    Ok(())
}
