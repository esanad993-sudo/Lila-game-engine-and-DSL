# LILA engine canonical build environment (sourced, not executed)
# Usage: . /home/z/my-project/scripts/env.sh
export RUSTUP_HOME=/home/z/my-project/.toolchains/rustup
export CARGO_HOME=/home/z/my-project/.toolchains/cargo
export CARGO_TARGET_DIR=/home/z/my-project/.toolchains/target
# Toolchain bin comes FIRST so the real rustc driver (which resolves
# ../lib relative to itself) always wins over any cargo-side copies.
export PATH="/home/z/my-project/.toolchains/rustup/toolchains/1.100.0-x86_64-unknown-linux-gnu/bin:/home/z/my-project/.toolchains/cargo/bin:/home/z/my-project/.toolchains/zig-x86_64-linux-0.16.0:$PATH"
export LILA_ROOT=/home/z/my-project/lila_src/lila_engine
