FROM debian:trixie-slim@sha256:a29215f6a35e51e22adffa17f89e9d2ef06214e64a2bad10d765c46aea49f11f AS build
ARG TARGETARCH
ARG ZIG_OPTIMIZE=ReleaseFast
# SHA-256 of the official Zig 0.16.0 Linux tarballs: the `shasum` of the
# `x86_64-linux` and `aarch64-linux` entries under "0.16.0" in
# https://ziglang.org/download/index.json. Update them together with the version
# in the URL below; a mismatch fails the build before the toolchain is unpacked.
ARG ZIG_SHA256_X86_64=70e49664a74374b48b51e6f3fdfbf437f6395d42509050588bd49abe52ba3d00
ARG ZIG_SHA256_AARCH64=ea4b09bfb22ec6f6c6ceac57ab63efb6b46e17ab08d21f69f3a48b38e1534f17
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl xz-utils libcurl4-openssl-dev pkg-config \
    && case "$TARGETARCH" in \
         amd64) arch=x86_64; zig_sha256="$ZIG_SHA256_X86_64" ;; \
         arm64) arch=aarch64; zig_sha256="$ZIG_SHA256_AARCH64" ;; \
         *) echo "unsupported TARGETARCH: $TARGETARCH" >&2; exit 1 ;; \
       esac \
    && curl -fsSL "https://ziglang.org/download/0.16.0/zig-${arch}-linux-0.16.0.tar.xz" -o /tmp/zig.tar.xz \
    && echo "${zig_sha256}  /tmp/zig.tar.xz" | sha256sum -c - \
    && tar -xJf /tmp/zig.tar.xz -C /opt \
    && rm -f /tmp/zig.tar.xz \
    && ln -s "/opt/zig-${arch}-linux-0.16.0/zig" /usr/local/bin/zig \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY gateway/ .
RUN zig build -Doptimize=${ZIG_OPTIMIZE} -Dcpu=baseline

FROM debian:trixie-slim@sha256:a29215f6a35e51e22adffa17f89e9d2ef06214e64a2bad10d765c46aea49f11f
RUN apt-get update && apt-get upgrade -y && apt-get install -y --no-install-recommends ca-certificates curl libcurl4t64 && rm -rf /var/lib/apt/lists/*
COPY --from=build /src/zig-out/bin/kosmoy-gateway /usr/local/bin/kosmoy-gateway
COPY LICENSE NOTICE /usr/share/licenses/kosmoy/
COPY --from=build /opt/zig-*/LICENSE /usr/share/licenses/zig/LICENSE
USER 65532:65532
ENTRYPOINT ["kosmoy-gateway"]
