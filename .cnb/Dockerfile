# gaokun3 crDroid 17.0 + Linux 7.4 CNB构建镜像
# 依赖与工具链版本与 gaokun3-dev/crdroid-test-builds 保持一致。
FROM golang:1.26.12 AS cache-builder
RUN CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go install -trimpath -ldflags='-s -w -buildid=' github.com/buchgr/bazel-remote/v2@v2.6.4 \
    && echo "be71e4fea5d443730bfb16b51a0fc28eff64bb15318b13087df40f0d111992b8  /go/bin/bazel-remote" | sha256sum -c -

FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    RUSTUP_HOME=/opt/rust/rustup \
    CARGO_HOME=/opt/rust/cargo

ARG TOOLCHAIN_URL=https://mirrors.edge.kernel.org/pub/tools/crosstool/files/bin/x86_64/12.2.0/x86_64-gcc-12.2.0-nolibc-aarch64-linux.tar.xz
ARG TOOLCHAIN_FALLBACK_URL=https://cdn.kernel.org/pub/tools/crosstool/files/bin/x86_64/12.2.0/x86_64-gcc-12.2.0-nolibc-aarch64-linux.tar.xz
ARG TOOLCHAIN_SHA256=0aebb71e8ab23738e21bbceb48ac7f72976b84c9619a9e1309c3eabd44451ba9
ARG RUST_VERSION=1.99.1
ARG BINDGEN_VERSION=0.73.2

RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates \
        git git-lfs gnupg curl rsync zip unzip zstd lz4 lzop patch bc bison flex gperf \
        build-essential g++-multilib gcc-multilib lib32readline-dev lib32z1-dev zlib1g-dev \
        libncurses-dev lib32ncurses-dev libssl-dev libelf-dev dwarves libxml2 libxml2-utils \
        xsltproc squashfs-tools imagemagick fontconfig python3 python-is-python3 \
        python3-yaml pkg-config cabextract libclang-dev ccache locales \
        bsdextrautils cpio kmod file xz-utils bzip2 xxd perl openssl \
    && locale-gen en_US.UTF-8 \
    && rm -rf /var/lib/apt/lists/*

# 安装 repo 工具
RUN curl -fsSL https://storage.googleapis.com/git-repo-downloads/repo -o /usr/local/bin/repo \
    && chmod 0755 /usr/local/bin/repo

# 安装并校验 kernel.org aarch64 交叉编译器（GCC 12.2.0 nolibc）
RUN mkdir -p /opt/toolchains \
    && (curl -fsSL --retry 3 --connect-timeout 30 "$TOOLCHAIN_URL" -o /tmp/toolchain.tar.xz \
        || curl -fsSL --retry 3 --connect-timeout 30 "$TOOLCHAIN_FALLBACK_URL" -o /tmp/toolchain.tar.xz) \
    && echo "${TOOLCHAIN_SHA256}  /tmp/toolchain.tar.xz" | sha256sum -c - \
    && tar -xf /tmp/toolchain.tar.xz -C /opt/toolchains \
    && rm -f /tmp/toolchain.tar.xz

# 安装 Rust 工具链与 bindgen-cli（Linux 7.4 Rust Binder 所需）
RUN mkdir -p "$RUSTUP_HOME" "$CARGO_HOME" \
    && curl -fsSL --retry 3 https://static.rust-lang.org/rustup/dist/x86_64-unknown-linux-gnu/rustup-init -o /tmp/rustup-init \
    && curl -fsSL --retry 3 https://static.rust-lang.org/rustup/dist/x86_64-unknown-linux-gnu/rustup-init.sha256 -o /tmp/rustup-init.sha256 \
    && echo "$(cut -d' ' -f1 /tmp/rustup-init.sha256)  /tmp/rustup-init" | sha256sum -c - \
    && chmod 0755 /tmp/rustup-init \
    && /tmp/rustup-init -y -q --no-modify-path --profile minimal \
        --default-toolchain "$RUST_VERSION" -c rust-src -c rustfmt \
    && "${CARGO_HOME}/bin/cargo" install --locked --root "$CARGO_HOME" "bindgen-cli@${BINDGEN_VERSION}" \
    && rm -f /tmp/rustup-init /tmp/rustup-init.sha256

ENV PATH="/opt/toolchains/gcc-12.2.0-nolibc/aarch64-linux/bin:/opt/rust/cargo/bin:${PATH}"

RUN git config --global user.name "gaokun-android-ci" \
    && git config --global user.email "ci@noreply.cnb.cool" \
    && git config --global color.ui false \
    && git config --global advice.detachedHead false \
    && git lfs install --skip-repo

COPY --from=cache-builder /go/bin/bazel-remote /usr/local/bin/bazel-remote
