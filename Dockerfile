ARG BASE_IMAGE=mysql:8.4
FROM ${BASE_IMAGE}

# Declared, not assigned; BuildKit supplies it
ARG TARGETARCH
ARG SUPERCRONIC_VERSION=v0.2.33

COPY --from=restic/restic:0.18.0 /usr/bin/restic /usr/local/bin/restic

RUN set -eux; \
    PKGS="util-linux jq tar gzip"; \
    command -v curl >/dev/null || PKGS="$PKGS curl"; \
    if   command -v microdnf >/dev/null; then microdnf install -y $PKGS && microdnf clean all; \
    elif command -v dnf      >/dev/null; then dnf install -y $PKGS && dnf clean all; \
    elif command -v apt-get  >/dev/null; then apt-get update && apt-get install -y --no-install-recommends $PKGS ca-certificates && rm -rf /var/lib/apt/lists/*; \
    elif command -v apk      >/dev/null; then apk add --no-cache $PKGS bash curl; \
    else echo "no supported package manager" >&2; exit 1; fi; \
    command -v flock >/dev/null || { echo "FATAL: flock missing after install" >&2; exit 1; }; \
    command -v curl  >/dev/null || { echo "FATAL: curl missing after install"  >&2; exit 1; }; \
    command -v jq    >/dev/null || { echo "FATAL: jq missing after install"    >&2; exit 1; }

# The official MySQL images ship mysqldump but not mysqlbinlog. It lives in the
# mysql-community-client package, which conflicts with the image's own server
# package, so take the one binary out of the signed RPM of the same version.
RUN set -eux; \
    if command -v mysqldump >/dev/null && ! command -v mysqlbinlog >/dev/null; then \
      rpm --import /etc/pki/rpm-gpg/RPM-GPG-KEY-mysql; \
      ARCH="$(uname -m)"; \
      RPM="mysql-community-client-$(rpm -q --qf '%{VERSION}-%{RELEASE}' mysql-community-server-minimal).${ARCH}.rpm"; \
      REPO="$(sed -n 's|^baseurl=\(.*/mysql-[0-9.]*-community\)/docker/.*|\1|p' /etc/yum.repos.d/*.repo | head -n 1)"; \
      mkdir /tmp/client; cd /tmp/client; \
      curl -fsSO --retry 3 "${REPO}/el/9/${ARCH}/${RPM}"; \
      rpm -K "$RPM" | grep -F 'digests signatures OK'; \
      rpm2archive ./*.rpm; \
      tar xzf ./*.tgz ./usr/bin/mysqlbinlog; \
      install usr/bin/mysqlbinlog /usr/bin/mysqlbinlog; \
      cd /; rm -rf /tmp/client; \
      mysqlbinlog --version; \
    fi

RUN set -eux; \
    case "${TARGETARCH}" in \
      amd64) SHA1=71b0d58cc53f6bd72cf2f293e09e294b79c666d8 ;; \
      arm64) SHA1=e0f0c06ebc5627e43b25475711e694450489ab00 ;; \
      arm)   SHA1=0d3e3da1eeceaa34991d44b48aecfcbb9d9fba5a ;; \
      *) echo "unsupported arch: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    curl -fsSLo /usr/local/bin/supercronic \
      "https://github.com/aptible/supercronic/releases/download/${SUPERCRONIC_VERSION}/supercronic-linux-${TARGETARCH}"; \
    echo "${SHA1}  /usr/local/bin/supercronic" | sha1sum -c -; \
    chmod +x /usr/local/bin/supercronic /usr/local/bin/restic

COPY entrypoint.sh lib.sh backup.sh binlog-stream.sh binlog-upload.sh prune.sh restore.sh /app/
COPY drivers/   /app/drivers/
COPY notifiers/ /app/notifiers/

RUN chmod +x /app/*.sh  /app/drivers/*.sh /app/notifiers/*.sh \
 && mkdir -p /state /cache /app/hooks

ENV DB_ENGINE=mysql \
    NOTIFIER=telegram \
    MIN_INTERVAL_HOURS=10 \
    BACKUP_PAUSED=false \
    RESTIC_CACHE_DIR=/cache/restic

VOLUME ["/state", "/cache"]

ENTRYPOINT ["/app/entrypoint.sh"]
