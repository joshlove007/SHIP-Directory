# syntax=docker/dockerfile:1

# SHIP Directory: a Samba Active Directory domain controller and the SHIP broker in one image, set up for a home lab.
# The broker is built from the public SHIP repository (SHIP_REF, main by default), so nothing here is a binary nobody can read.

# 1. The SHIP broker for Linux. The SDK runs on the build machine and cross-publishes for the target architecture.
FROM --platform=$BUILDPLATFORM mcr.microsoft.com/dotnet/sdk:11.0 AS broker
ARG TARGETARCH
ARG SHIP_REPO=https://github.com/joshlove007/SHIP.git
# A branch, a tag or a commit of the SHIP repository. main moves, so pass a release tag to pin what a release carries; no SHIP
# release has the Linux broker yet. The commit that was built is kept in /usr/share/ship-directory/ship-commit.txt.
ARG SHIP_REF=main
# Set by the release build, for example 1.6.0. Without it the project's own version is used.
ARG SHIP_VERSION=
RUN apt-get update \
 && apt-get install -y --no-install-recommends git ca-certificates \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /src
RUN git init -q . \
 && git remote add origin "$SHIP_REPO" \
 && git fetch -q --depth 1 origin "$SHIP_REF" \
 && git checkout -q FETCH_HEAD \
 && git rev-parse HEAD > /ship-commit.txt
RUN rid="linux-x64"; if [ "$TARGETARCH" = "arm64" ]; then rid="linux-arm64"; fi \
 && dotnet publish src/Ship.Broker.Linux/Ship.Broker.Linux.csproj -c Release -r "$rid" --self-contained \
      -o /out -p:PublishSingleFile=true -p:EnableCompressionInSingleFile=true \
      -p:SourceRevisionId="$(cat /ship-commit.txt)" ${SHIP_VERSION:+-p:Version="$SHIP_VERSION"} \
 && mv /out/Ship.Broker.Linux /out/ship-broker

# 2. The image: Samba AD DC plus the broker, on the .NET runtime dependencies (OpenSSL, ICU, zlib).
FROM mcr.microsoft.com/dotnet/runtime-deps:11.0
ARG VCS_REF=unknown
ARG SHIP_DIRECTORY_VERSION=dev
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      samba samba-ad-provision samba-dsdb-modules samba-vfs-modules python3-samba winbind krb5-user \
      ldb-tools ldap-utils smbclient bind9-dnsutils openssl acl attr jq tini procps iproute2 util-linux tzdata ca-certificates \
 && if apt-cache show samba-ad-dc >/dev/null 2>&1; then apt-get install -y --no-install-recommends samba-ad-dc; fi \
 && rm -rf /var/lib/apt/lists/* \
 && useradd --system --uid 10001 --user-group --home-dir /data/broker --no-create-home --shell /usr/sbin/nologin ship-broker \
 && mkdir -p /opt/ship-broker /usr/local/lib/ship-directory /usr/share/ship-directory

COPY --from=broker /out/ship-broker /opt/ship-broker/ship-broker
COPY --from=broker /ship-commit.txt /usr/share/ship-directory/ship-commit.txt
COPY docker/bin/ /usr/local/bin/
COPY docker/lib/ /usr/local/lib/ship-directory/
COPY shared/ /usr/share/ship-directory/
RUN chmod 0755 /usr/local/bin/ship-directory /usr/local/bin/ship-broker /opt/ship-broker/ship-broker \
 && chmod 0644 /usr/local/lib/ship-directory/*.sh \
 && echo "$SHIP_DIRECTORY_VERSION" > /usr/share/ship-directory/version

ENV SD_PROFILE=apps \
    DOTNET_BUNDLE_EXTRACT_BASE_DIR=/tmp/.net \
    DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=0

LABEL org.opencontainers.image.title="SHIP Directory" \
      org.opencontainers.image.description="A Samba AD directory and the SHIP broker in one container, for home labs" \
      org.opencontainers.image.source="https://github.com/joshlove007/SHIP-Directory" \
      org.opencontainers.image.revision="$VCS_REF" \
      org.opencontainers.image.version="$SHIP_DIRECTORY_VERSION"

# Everything that must survive a restart is under /data: Samba's database, the certificates, the broker's state, the secrets.
VOLUME /data
# The default profile publishes only LDAP (389) and LDAPS (636). The full domain controller profile adds DNS, Kerberos,
# SMB, RPC and the global catalog: see compose.full-dc.yaml.
EXPOSE 389 636

HEALTHCHECK --interval=30s --timeout=15s --start-period=180s --retries=3 CMD ["/usr/local/bin/ship-directory", "health"]
ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/ship-directory"]
CMD ["run"]
