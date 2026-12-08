# =============================================================================
# docker-fog - FOG Project imaging server in a single container
#
# Build strategy:
#   1. Install every package the FOG installer needs (so it never calls apt).
#   2. Build unfs3, a userland NFS server (no privileged mode required).
#   3. Run the FOG installer once at build time with placeholder settings.
#   4. Strip the generated PKI and snapshot the default database and /images.
#
# At start, entry.sh restores the default database and /images into empty
# volumes, re-runs the installer with the real host settings when needed
# (empty PKI: new CA; new container or FOG version: keeping the CA), then
# starts everything through supervisord.
# =============================================================================
FROM debian:trixie-slim

ARG DEBIAN_FRONTEND=noninteractive
ARG UNFS3_VERSION=0.11.0
# FOG release tag, override with `--build-arg FOG_VERSION=...`
ARG FOG_VERSION=1.6.1

LABEL org.opencontainers.image.title="docker-fog" \
      org.opencontainers.image.description="FOG Project imaging server in a single container" \
      org.opencontainers.image.version="${FOG_VERSION}" \
      org.opencontainers.image.source="https://github.com/Cpasjuste/docker-fog"

# FOG_VERSION is kept at runtime (entry.sh needs the sources path).
# HOST_ADDRESS / INTERFACE_NAME are defaults, overridden at run / compose time.
ENV FOG_VERSION=${FOG_VERSION} \
    HOST_ADDRESS=0.0.0.0 \
    INTERFACE_NAME=eth0

# -----------------------------------------------------------------------------
# System packages
#   - container tooling : nano iproute2 iputils-ping sysv-rc-conf supervisor
#   - systemd + systemd-timesyncd : installed so that later package installs
#     never replace our fake /usr/bin/systemctl (see resources/systemctl)
#   - kmod : modprobe, needed by nfs-kernel-server
#   - autoconf bison flex pkg-config libtirpc-dev : unfs3 build dependencies
#   - the remaining packages are the exact list the FOG installer expects
#     (keep in sync with FOG_packages in resources/fogsettings)
# -----------------------------------------------------------------------------
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        apt-transport-https ca-certificates \
        nano iproute2 iputils-ping sysv-rc-conf supervisor \
        systemd systemd-timesyncd kmod lsb-release \
        autoconf bison flex pkg-config libtirpc-dev \
        apache2 attr bc build-essential cpp curl efitools g++ gawk gcc gcc-aarch64-linux-gnu \
        genisoimage git gzip htmldoc isolinux jq lftp libapache2-mod-php libc6 libcurl4t64 \
        liblzma-dev m4 mariadb-client mariadb-server net-tools nfs-kernel-server openssh-server \
        php php-bcmath php-cli php-curl php-fpm php-gd php-json php-ldap php-mbstring php-mysql php8.4-ssh2 \
        sbsigntool sudo tar tftpd-hpa tftp-hpa unzip vsftpd wget zlib1g \
    && rm -rf /var/lib/apt/lists/*

# -----------------------------------------------------------------------------
# unfs3: userland NFS server (used when USE_UNFS3=true)
# -----------------------------------------------------------------------------
RUN cd /tmp \
    && wget -q https://github.com/unfs3/unfs3/releases/download/unfs3-${UNFS3_VERSION}/unfs3-${UNFS3_VERSION}.tar.gz \
    && tar -zxf unfs3-${UNFS3_VERSION}.tar.gz \
    && cd unfs3-${UNFS3_VERSION} \
    && ./configure && make && make install \
    && rm -rf /tmp/unfs3-${UNFS3_VERSION} /tmp/unfs3-${UNFS3_VERSION}.tar.gz

# -----------------------------------------------------------------------------
# FOG sources (kept in /root, the installer is re-run on first container start)
# Installer patches:
#   - the internet connectivity check is removed so the installer works offline
#   - the server address check (FOG >= 1.6.1) is disabled: when the configured
#     ip is not on a local interface (build placeholder 0.0.0.0, HOST_ADDRESS in
#     bridge mode), it silently switches to the container ip and rewrites the
#     certificate SANs. The address is managed by entry.sh instead.
# -----------------------------------------------------------------------------
RUN wget -q https://github.com/FOGProject/fogproject/archive/refs/tags/${FOG_VERSION}.tar.gz \
    && tar -zxf ${FOG_VERSION}.tar.gz -C /root \
    && rm ${FOG_VERSION}.tar.gz \
    && sed -i \
        -e 's/checkInternetConnection//g' \
        -e 's/^checkServerAddress$/: # checkServerAddress disabled by docker-fog/' \
        /root/fogproject-${FOG_VERSION}/bin/installfog.sh \
    && if grep -q '^checkServerAddress' /root/fogproject-${FOG_VERSION}/bin/installfog.sh; then \
        echo "ERROR: checkServerAddress could not be disabled"; exit 1; \
    fi

# -----------------------------------------------------------------------------
# Container plumbing
# -----------------------------------------------------------------------------
# There is no systemd in the container: replace systemctl by a no-op stub so
# the FOG installer can "manage" services. The real binary is kept aside.
RUN mv /usr/bin/systemctl /usr/bin/systemctl.stock
COPY --chmod=755 resources/systemctl /usr/bin/systemctl

# The FOG installer refers to the MariaDB init script as "mysql"
RUN ln -sf /etc/init.d/mariadb /etc/init.d/mysql

# Pre-seeded installer answers. Placeholders (0.0.0.0, eth0, docker-fog-hostname,
# #docker-fog-*#) are replaced by entry.sh at runtime.
COPY resources/fogsettings /opt/fog/.fogsettings
RUN sed -i "s/#docker-fog-version#/${FOG_VERSION}/g" /opt/fog/.fogsettings

# -----------------------------------------------------------------------------
# Build-time FOG install
# Installs the web UI, services, database schema, TFTP files... Secrets created
# by the installer are deleted right after, so that every deployment gets its
# own (generated on first start): the PKI, FOG's SSH key and the sshd host keys.
# -----------------------------------------------------------------------------
# The installer checks the web server through the hostname, so it must
# resolve: use the build container hostname (/etc/hosts is read-only during a
# build), then turn it into the docker-fog-hostname placeholder.
RUN BUILD_HOSTNAME="$(cat /proc/sys/kernel/hostname)" \
    && cd /root/fogproject-${FOG_VERSION} \
    && bin/installfog.sh \
        --autoaccept \
        --hostname "${BUILD_HOSTNAME}" \
        --netboot-proto https \
        --install-mode embed-ca \
        --no-rebuild-ipxe-with-my-ca \
    && sed -i "s/${BUILD_HOSTNAME}/docker-fog-hostname/g" \
        /opt/fog/.fogsettings /etc/apache2/sites-available/001-fog.conf \
    && rm -rf /etc/fog/pki \
    && rm -f /etc/fog/ssh/fog_ssh_key /etc/fog/ssh/fog_ssh_key.pub \
        /etc/ssh/ssh_host_* /home/fogproject/.ssh/authorized_keys

# Snapshot the pristine database and /images, restored by entry.sh when the
# corresponding volumes are mounted empty
RUN tar -czf /root/fog_default.sql.tar.gz /var/lib/mysql \
    && tar -czf /root/images.tar.gz /images

# -----------------------------------------------------------------------------
# Runtime files, not used by the installer: copied last so that editing them
# only rebuilds these layers (the FOG install above stays cached)
# -----------------------------------------------------------------------------
# supervisord runs every service in the foreground (see supervisord.conf)
COPY resources/supervisord.conf /etc/supervisor/conf.d/supervisord.conf
COPY --chmod=755 resources/entry.sh /usr/bin/entry.sh
# internal sshd on 127.0.0.1:2222 (see sshd.conf)
COPY resources/sshd.conf /etc/ssh/sshd_config.d/docker-fog.conf

# Documentation only, see README.md for details (host networking ignores this)
#   443 https | 21 ftp | 69/udp tftp | 111 rpcbind | 2049 nfs | 20048 mountd (unfs3)
EXPOSE 443 21 69/udp 111 2049 20048

# The first start of a new container runs the installer (a few minutes)
HEALTHCHECK --interval=30s --timeout=5s --start-period=10m \
    CMD wget --spider --quiet --no-check-certificate https://127.0.0.1/ || exit 1

ENTRYPOINT ["/usr/bin/entry.sh"]
