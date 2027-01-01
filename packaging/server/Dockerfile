# syntax=docker/dockerfile:1
# HoloFlat without a window, with everything it needs to compute scans. See "Docker" in README.md. Built from the top folder
# of the project:
#
#   docker build -t holoflat -f packaging/server/Dockerfile .

ARG UBUNTU=26.04

# There is no COLMAP 4 for Ubuntu. Only the parts HoloFlat uses, for the processor.
FROM ubuntu:$UBUNTU AS colmap
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        build-essential ca-certificates cmake git ninja-build \
        libboost-graph-dev libboost-program-options-dev libceres-dev libeigen3-dev libgoogle-glog-dev \
        libgl-dev libglew-dev libglx-dev libmetis-dev libopengl-dev libsqlite3-dev libsuitesparse-dev \
        libfmt-dev libjpeg-dev libopencolorio-dev libopenexr-dev libpng-dev libtiff-dev robin-map-dev
# Ubuntu puts these files into /usr/share/cmake, where they are not found and point to the wrong folders.
RUN mkdir /usr/lib/x86_64-linux-gnu/cmake/OpenColorIO \
    && mv /usr/share/cmake/OpenColorIO*.cmake /usr/lib/x86_64-linux-gnu/cmake/OpenColorIO/
# OpenImageIO 3.2.3.0. The one of Ubuntu brings 800 MB of other libraries along.
ADD https://github.com/AcademySoftwareFoundation/OpenImageIO.git#3b65ccf4fcc1290e0c7d4088a1999491f2408fa5 /oiio
RUN cmake -S /oiio -B /oiio/build -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/usr/local \
        -DBUILD_SHARED_LIBS=OFF -DCMAKE_POSITION_INDEPENDENT_CODE=ON -DUSE_PYTHON=OFF -DUSE_QT=OFF \
        -DOIIO_BUILD_TOOLS=OFF -DOIIO_BUILD_TESTS=OFF -DBUILD_DOCS=OFF -DINSTALL_DOCS=OFF -DINSTALL_FONTS=OFF \
    && ninja -C /oiio/build install
# COLMAP 4.2.1
ADD https://github.com/colmap/colmap.git#bd1fcf654d2dd8fefa1466999c190a246f83f4b9 /colmap
# The library made above does not say that it needs this one.
RUN echo 'find_package(tsl-robin-map REQUIRED)' > /robin.cmake
RUN cmake -S /colmap -B /colmap/build -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/opt/colmap \
        -DGUI_ENABLED=OFF -DOPENGL_ENABLED=OFF -DCUDA_ENABLED=OFF -DONNX_ENABLED=OFF -DMVS_ENABLED=OFF \
        -DCGAL_ENABLED=OFF -DLSD_ENABLED=OFF -DDOWNLOAD_ENABLED=OFF -DCCACHE_ENABLED=OFF \
        -DCMAKE_PROJECT_TOP_LEVEL_INCLUDES=/robin.cmake \
    && ninja -C /colmap/build install && strip /opt/colmap/bin/colmap

FROM ubuntu:$UBUNTU AS brush
RUN apt-get update && apt-get install -y --no-install-recommends xz-utils
ADD --checksum=sha256:4f0f9a8785d1951c62df26aae247c02c5bba32b00f40b06df4e1c9b867399e20 \
        https://github.com/ArthurBrussee/brush/releases/download/v0.3.0/brush-app-x86_64-unknown-linux-gnu.tar.xz /brush.tar.xz
RUN mkdir /brush && tar -xf /brush.tar.xz -C /brush --strip-components=1

FROM rust:1-trixie AS holoflat
WORKDIR /src
COPY . .
RUN cargo build --release --locked --no-default-features --bin holoflat && strip target/release/holoflat

FROM ubuntu:$UBUNTU
# Mesa holds the Vulkan drivers for Intel and AMD, and one that computes on the processor. The driver of
# NVIDIA comes from the host.
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        libboost-program-options1.90.0 libceres4t64 libgomp1 libgoogle-glog0v6t64 libjpeg-turbo8 libmetis5 \
        libopenblas0-pthread libopencolorio2.5 libopenexr-3-1-30 libpng16-16t64 libsqlite3-0 libtiff6 \
        libwebpdemux2 libwebpmux3 \
        libvulkan1 mesa-vulkan-drivers \
    && rm -rf /var/lib/apt/lists/*
COPY --from=colmap /opt/colmap/bin/colmap /usr/local/bin/
COPY --from=colmap /colmap/COPYING.txt /usr/share/doc/colmap/
COPY --from=colmap /oiio/LICENSE.md /oiio/THIRD-PARTY.md /usr/share/doc/openimageio/
COPY --from=brush /brush/brush_app /usr/local/bin/
COPY --from=brush /brush/LICENSE /usr/share/doc/brush/
COPY --from=holoflat /src/target/release/holoflat /usr/local/bin/
COPY LICENSE /usr/share/doc/holoflat/
# For the driver of NVIDIA: without "graphics" the container gets no Vulkan.
ENV NVIDIA_DRIVER_CAPABILITIES=compute,graphics,utility HOLOFLAT_DATA=/data
WORKDIR /data
VOLUME /data
EXPOSE 47110/tcp 47110/udp
ENTRYPOINT ["holoflat"]
CMD ["serve"]
