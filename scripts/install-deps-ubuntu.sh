#!/usr/bin/env bash
# Install the toolchain on Ubuntu 24.04 (GitHub Actions runner or a container).
# Pinned: Verilator 5.054 (built from source; Ubuntu's 5.020 lacks parts of the
# constrained randomization used in tb/tb_mvu.sv) and Renode 1.17.1 (portable).
set -euo pipefail

PREFIX=${PREFIX:-$HOME/tools}
VERILATOR_TAG=${VERILATOR_TAG:-v5.054}
RENODE_VERSION=${RENODE_VERSION:-1.17.1}
SUDO=$([ "$(id -u)" = 0 ] && echo "" || echo sudo)

$SUDO apt-get update -q
DEBIAN_FRONTEND=noninteractive $SUDO apt-get install -y -q --no-install-recommends \
    build-essential ca-certificates cmake curl git python3 python3-venv \
    gcc-riscv64-unknown-elf libsystemc-dev z3 yosys \
    autoconf bison flex help2man libfl-dev zlib1g-dev ccache perl \
    libicu-dev libgtk-3-0 >/dev/null

mkdir -p "$PREFIX"

if ! "$PREFIX/verilator/bin/verilator" --version 2>/dev/null | grep -q "${VERILATOR_TAG#v}"; then
    git clone -q --depth 1 --branch "$VERILATOR_TAG" https://github.com/verilator/verilator.git \
        "$PREFIX/verilator-src"
    (cd "$PREFIX/verilator-src" && autoconf && ./configure -q --prefix="$PREFIX/verilator" \
        && make -s -j"$(nproc)" && make -s install)
fi

if [ ! -x "$PREFIX/renode-$RENODE_VERSION/renode" ]; then
    curl -sSL -o "$PREFIX/renode.tar.gz" \
        "https://github.com/renode/renode/releases/download/v$RENODE_VERSION/renode-$RENODE_VERSION.linux-portable.tar.gz"
    mkdir -p "$PREFIX/renode-$RENODE_VERSION"
    tar -xzf "$PREFIX/renode.tar.gz" -C "$PREFIX/renode-$RENODE_VERSION" --strip-components=1
fi

python3 -m venv "$PREFIX/venv-renode"
"$PREFIX/venv-renode/bin/pip" install -q -r "$PREFIX/renode-$RENODE_VERSION/tests/requirements.txt"

echo "tools ready in $PREFIX"
