# Standalone container image for running `kiln server`. Workers and clients run the same program, not this image.
FROM fedora:44 AS build
RUN dnf install -y --setopt=install_weak_deps=False clang lld git tar gzip findutils diffutils && dnf clean all
ARG BLOOD_VERSION=0.0.26
RUN curl -fsSL "https://raw.githubusercontent.com/anomalyco/blood/v$BLOOD_VERSION/tools/install/install.sh" -o /tmp/install.sh \
    && sh /tmp/install.sh --version "$BLOOD_VERSION"
ENV PATH="/root/.blood/bin:$PATH"
WORKDIR /src
COPY package.blood package.lock ./
RUN blood pkg fetch
COPY . .
RUN blood build -o /kiln

FROM fedora:44
COPY --from=build /kiln /usr/local/bin/kiln
USER 1000
CMD ["kiln", "server"]
