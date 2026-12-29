# The server for meetings (crates/holo-meet), one file and nothing else. Built from the top folder of the project, or
# straight from GitHub:
#
#   podman build -t holoflat-meet -f packaging/meet/Dockerfile .
#   podman build -t holoflat-meet -f packaging/meet/Dockerfile https://github.com/yJulian/HoloFlat.git

# Compiles on the machine that builds, also for another processor.
FROM --platform=$BUILDPLATFORM docker.io/library/rust:1-alpine AS build
ARG TARGETARCH
# For the C code in ring. Clang compiles for every processor.
RUN apk add --no-cache clang llvm
ENV CC=clang AR=llvm-ar
WORKDIR /src
COPY . .
RUN case "$TARGETARCH" in arm64) cpu=aarch64 ;; amd64) cpu=x86_64 ;; *) echo "not made for $TARGETARCH"; exit 1 ;; esac \
    && rustup target add $cpu-unknown-linux-musl \
    && RUSTFLAGS="-C linker=rust-lld -C target-feature=+crt-static" \
        cargo build --release --locked -p holo-meet --target $cpu-unknown-linux-musl \
    && cp target/$cpu-unknown-linux-musl/release/holo-meet /

FROM scratch
COPY --from=build /holo-meet /
COPY LICENSE /
USER 65534:65534
EXPOSE 47120/tcp 47120/udp
ENTRYPOINT ["/holo-meet"]
