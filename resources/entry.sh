#!/bin/bash
# =============================================================================
# docker-fog entrypoint
#
# Runs on every container start:
#   1. Restore the default database and /images into empty volumes, and write
#      the runtime settings (addresses, passwords) into .fogsettings.
#   2. Run the FOG installer when needed:
#        - empty PKI volume     : full install, new CA, iPXE rebuilt with it
#        - new container, or FOG version changed since the last install:
#          re-install keeping the CA (schema update, iPXE / secure boot files
#          regenerated from the PKI volume)
#   3. Inject runtime settings into the FOG config files and the database.
#   4. Start supervisord, the NFS server of choice, then the FOG services.
#
# Environment (see README.md):
#   HOST_NAME, HOST_ADDRESS, INTERFACE_NAME,
#   WEB_PASSWORD, MYSQL_PASSWORD, STORAGE_PASSWORD, USE_UNFS3
# =============================================================================
set -e

FOG_SETTINGS="/opt/fog/.fogsettings"
FOG_CONFIG="/var/www/fog/commons/config.class.php"
FOG_SSH_PHP="/var/www/fog/src/Net/FOGSSH.php"
FOG_WEB_OTHER="/var/www/html/fog/management/other"
FOG_VHOST="/etc/apache2/sites-available/001-fog.conf"
SUPERVISOR_CONF="/etc/supervisor/conf.d/supervisord.conf"
# In the container layer: present once this container went through an install
CONTAINER_MARKER="/opt/fog/.docker-fog-configured"
# In the pki volume: FOG version of the last install made with this PKI
VERSION_MARKER="/etc/fog/pki/.docker-fog-version"
# FOG's SSH key (used to reach storage nodes), kept in the pki volume
FOG_SSH_KEY_DIR="/etc/fog/ssh"
PKI_SSH_KEY_DIR="/etc/fog/pki/ssh"
# Port of the internal sshd (see resources/sshd.conf)
LOCAL_SSH_PORT=2222

INTERFACE_NAME="${INTERFACE_NAME:-eth0}"

log() {
    echo "[docker-fog] $*"
}

# Escape a value for a single-quoted SQL string
sql_escape() {
    local v="${1//\\/\\\\}"
    printf '%s' "${v//\'/\'\'}"
}

# Replace the network placeholders of .fogsettings with the runtime values.
# Idempotent: once replaced, the placeholders are gone.
apply_network_settings() {
    sed -i \
        -e "s/0.0.0.0/${HOST_ADDRESS}/g" \
        -e "s/docker-fog-hostname/${HOST_NAME}/g" \
        -e "s/eth0/${INTERFACE_NAME}/g" \
        "$FOG_SETTINGS"
}

# The installer (and FOG itself) reach the web server through HOST_NAME: if it
# does not resolve from inside the container, point it to the loopback.
if ! getent hosts "${HOST_NAME}" >/dev/null 2>&1; then
    log "${HOST_NAME} does not resolve, adding it to /etc/hosts"
    echo "127.0.0.1 ${HOST_NAME}" >> /etc/hosts
fi

# -----------------------------------------------------------------------------
# 1. Seed empty volumes and write the runtime settings (mariadb not running)
# -----------------------------------------------------------------------------
if [ -z "$(ls -A /var/lib/mysql)" ]; then
    log "empty database volume, restoring default fog database..."
    tar -zxf /root/fog_default.sql.tar.gz -C /
fi

IMAGES_SEEDED=
if [ -z "$(ls -A /images)" ]; then
    log "empty images volume, restoring default images directory..."
    tar -zxf /root/images.tar.gz -C /
    IMAGES_SEEDED=1
fi

log "setting /images permissions"
mkdir -p /images/dev
chown fogproject:www-data /images /images/dev
chmod 775 /images /images/dev
# The recursive pass can be slow on big image stores: only when needed
if [ -n "$IMAGES_SEEDED" ] || [ -n "$(find /images -maxdepth 2 \( ! -user fogproject -o ! -group www-data \) -print -quit)" ]; then
    chown -R fogproject:www-data /images
    chmod -R 775 /images
fi

# Settings are written before the installer runs: a re-install must reach the
# existing database with the current password. perl is used for passwords so
# that any character is taken literally (single quotes escaped for bash, the
# installer sources this file).
log "updating fog settings"
apply_network_settings
export DOCKER_FOG_DB_PWD="${MYSQL_PASSWORD//\'/\'\\\'\'}"
export DOCKER_FOG_STORAGE_PWD="${STORAGE_PASSWORD//\'/\'\\\'\'}"
perl -0pi -e 's/\Q#docker-fog-db-pwd#\E/$ENV{DOCKER_FOG_DB_PWD}/g; s/\Q#docker-fog-storage-pwd#\E/$ENV{DOCKER_FOG_STORAGE_PWD}/g; s/FOG_installed=0/FOG_installed=1/g;' "$FOG_SETTINGS"

# -----------------------------------------------------------------------------
# 2. FOG installer
# -----------------------------------------------------------------------------
INSTALL_ARGS=
if [ -z "$(ls -A /etc/fog/pki)" ]; then
    log "empty pki, running fog installer (new CA)..."
    INSTALL_ARGS="--recreate-CA"
elif [ ! -f "$CONTAINER_MARKER" ]; then
    log "new container, running fog installer (keeping the CA)..."
elif [ "$(cat "$VERSION_MARKER" 2>/dev/null)" != "$FOG_VERSION" ]; then
    log "fog version changed, running fog installer (keeping the CA)..."
else
    INSTALL_ARGS=skip
fi

# FOG's SSH key is not part of the image: restore this deployment's key from
# the pki volume (the installer generates one if there is none)
if [ -f "$PKI_SSH_KEY_DIR/fog_ssh_key" ] && [ ! -f "$FOG_SSH_KEY_DIR/fog_ssh_key" ]; then
    log "restoring fog ssh key"
    mkdir -p "$FOG_SSH_KEY_DIR"
    cp -p "$PKI_SSH_KEY_DIR/fog_ssh_key" "$PKI_SSH_KEY_DIR/fog_ssh_key.pub" "$FOG_SSH_KEY_DIR/"
    chown root:www-data "$FOG_SSH_KEY_DIR" "$FOG_SSH_KEY_DIR"/fog_ssh_key*
    chmod 0750 "$FOG_SSH_KEY_DIR"
    chmod 0640 "$FOG_SSH_KEY_DIR/fog_ssh_key"
fi

if [ "$INSTALL_ARGS" != skip ]; then
    # Make sure the installer can log in with the current database password
    /etc/init.d/mariadb start
    mysql -uroot -e "ALTER USER IF EXISTS 'fogmaster'@'localhost' IDENTIFIED BY '$(sql_escape "${MYSQL_PASSWORD}")';"
    cd "/root/fogproject-${FOG_VERSION}"
    # shellcheck disable=SC2086
    bin/installfog.sh \
        --autoaccept \
        --hostname "${HOST_NAME:-fog}" \
        --netboot-proto https \
        --install-mode embed-ca \
        --rebuild-ipxe-with-my-ca \
        $INSTALL_ARGS
    cd /
    # The installer started its own instances of these services (outside of
    # supervisord, which is not running yet): stop them so supervisord can
    # bind the ports. systemctl is a no-op stub here, use the init scripts.
    # "|| true": a service that is already stopped must not abort (set -e).
    log "stopping services started by the installer..."
    for svc in php8.4-fpm apache2 tftpd-hpa vsftpd mariadb; do
        "/etc/init.d/${svc}" stop || true
    done
    echo "$FOG_VERSION" > "$VERSION_MARKER"
    touch "$CONTAINER_MARKER"
fi

if [ -f "$FOG_SSH_KEY_DIR/fog_ssh_key" ] && [ ! -f "$PKI_SSH_KEY_DIR/fog_ssh_key" ]; then
    log "saving fog ssh key to the pki volume"
    mkdir -p "$PKI_SSH_KEY_DIR"
    chmod 0700 "$PKI_SSH_KEY_DIR"
    cp -p "$FOG_SSH_KEY_DIR/fog_ssh_key" "$FOG_SSH_KEY_DIR/fog_ssh_key.pub" "$PKI_SSH_KEY_DIR/"
fi

# -----------------------------------------------------------------------------
# 3. Runtime configuration
# -----------------------------------------------------------------------------
# Safety net, normally already done by the installer: the client certificates
# are published in the web tree, which is not a volume. Make sure they match
# the pki volume.
log "publishing client certificates"
mkdir -p "$FOG_WEB_OTHER/ssl"
cp -f /etc/fog/pki/root/ca/.fogCA.pem "$FOG_WEB_OTHER/ca.cert.pem"
openssl x509 -outform der -in "$FOG_WEB_OTHER/ca.cert.pem" -out "$FOG_WEB_OTHER/ca.cert.der"
cp -f /etc/fog/pki/client/leaf/.srvpublic.crt "$FOG_WEB_OTHER/ssl/srvpublic.crt"
if [ -f /etc/fog/pki/agent/agent-ca-bundle.pem ]; then
    cp -f /etc/fog/pki/agent/agent-ca-bundle.pem "$FOG_WEB_OTHER/agent-ca-bundle.pem"
fi
chown -R www-data:www-data "$FOG_WEB_OTHER"

# Same for the apache vhost, generated at build time with a placeholder hostname
if [ -f "$FOG_VHOST" ]; then
    sed -i "s/docker-fog-hostname/${HOST_NAME}/g" "$FOG_VHOST"
fi

log "fixing tftpboot address"
sed -i "s/0.0.0.0/${HOST_NAME}/g" /tftpboot/default.ipxe

log "setting fogproject system user password"
printf '%s:%s\n' 'fogproject' "${STORAGE_PASSWORD}" | chpasswd

# FOG reaches its storage nodes over SSH (image moves, file deletion, logs...).
# For this server, it must use the container sshd, which listens on
# 127.0.0.1:LOCAL_SSH_PORT only (port 22 is often taken by the host sshd in
# host networking mode): patch FOGSSH::connect() accordingly. Other storage
# nodes are not affected. Re-applied on every start (the installer restores
# the original file, HOST_NAME / HOST_ADDRESS may change).
log "routing local fog ssh connections to 127.0.0.1:${LOCAL_SSH_PORT}"
export DOCKER_FOG_SSH_HOSTS="'127.0.0.1', 'localhost', '${HOST_NAME,,}', '${HOST_ADDRESS}'"
export DOCKER_FOG_SSH_PORT="$LOCAL_SSH_PORT"
perl -pi -e 's{^(\s*)(?:if \(in_array\(strtolower.*?/\* docker-fog \*/ )?(\$this->_link = ssh2_connect\(\$host, \$port\);)}{$1if (in_array(strtolower((string)\$host), [$ENV{DOCKER_FOG_SSH_HOSTS}], true)) { \$host = "127.0.0.1"; \$port = $ENV{DOCKER_FOG_SSH_PORT}; } /* docker-fog */ $2}' "$FOG_SSH_PHP"
grep -q '/\* docker-fog \*/' "$FOG_SSH_PHP" || log "WARNING: could not patch $FOG_SSH_PHP, ssh to the local node will fail"

# sshd host keys are not part of the image: generate the missing ones
ssh-keygen -A >/dev/null

log "updating fog web config"
# perl is used for passwords so that any character is taken literally
perl -0pi -e 's/\Q#docker-fog-storage-pwd#\E/$ENV{STORAGE_PASSWORD}/g;' "$FOG_CONFIG"
perl -0pi -e 's/\Q#docker-fog-db-pwd#\E/$ENV{MYSQL_PASSWORD}/g;' "$FOG_CONFIG"
sed -i \
    -e "s/'TFTP_HOST', \"0.0.0.0\"/'TFTP_HOST', \"${HOST_ADDRESS}\"/g" \
    -e "s/'STORAGE_HOST', \"0.0.0.0\"/'STORAGE_HOST', \"${HOST_NAME}\"/g" \
    -e "s/'WEB_HOST', \"0.0.0.0\"/'WEB_HOST', \"${HOST_NAME}\"/g" \
    -e "s/'WOL_HOST', \"0.0.0.0\"/'WOL_HOST', \"${HOST_ADDRESS}\"/g" \
    -e "s/'UDPCAST_STARTINGPORT', 63100/'UDPCAST_STARTINGPORT', \"55000\"/g" \
    -e "s/eth0/${INTERFACE_NAME}/g" \
    "$FOG_CONFIG"

# -----------------------------------------------------------------------------
# 4. Services
# -----------------------------------------------------------------------------
log "starting supervisord"
supervisord -c "$SUPERVISOR_CONF" &
SUPERVISOR_PID=$!

# docker stop: bash as PID 1 ignores SIGTERM, forward it to supervisord, which
# stops every program in reverse priority order (mariadb last), then exit.
shutdown() {
    log "stopping..."
    kill -TERM "$SUPERVISOR_PID" 2>/dev/null || true
    wait "$SUPERVISOR_PID" || true
    log "stopped"
    exit 0
}
trap shutdown TERM INT
until supervisorctl pid >/dev/null 2>&1; do sleep 0.5; done

# NFS: /images is exported read-only (deploy), /images/dev read-write (capture)
FOG_UID=$(id -u fogproject)
WWW_GID=33 # www-data
if [ "$USE_UNFS3" = true ]; then
    log "starting unfs3 (userland nfs server)"
    cat > /etc/exports <<EOF
/images (ro,root_squash,anonuid=${FOG_UID},anongid=${WWW_GID})
/images/dev (rw,root_squash,anonuid=${FOG_UID},anongid=${WWW_GID})
EOF
    supervisorctl start unfsd
else
    log "starting nfs-kernel-server"
    cat > /etc/exports <<EOF
/images *(ro,sync,no_wdelay,subtree_check,insecure_locks,root_squash,anonuid=${FOG_UID},anongid=${WWW_GID},fsid=0)
/images/dev *(rw,async,no_wdelay,subtree_check,root_squash,anonuid=${FOG_UID},anongid=${WWW_GID},fsid=1)
EOF
    supervisorctl start rpc-statd
    supervisorctl start nfs-kernel-server
fi

# Database values depending on the runtime environment
log "waiting for mariadb"
until mysqladmin ping --silent >/dev/null 2>&1; do sleep 0.5; done

SQL_DB_PWD=$(sql_escape "${MYSQL_PASSWORD}")
SQL_STORAGE_PWD=$(sql_escape "${STORAGE_PASSWORD}")

log "updating fog database"
mysql -hlocalhost -uroot -e "ALTER USER 'fogmaster'@'localhost' IDENTIFIED BY '${SQL_DB_PWD}';"
mysql -hlocalhost -uroot -D fog -e "
UPDATE globalSettings SET settingValue = '${HOST_ADDRESS}'       WHERE settingKey = 'FOG_TFTP_HOST';
UPDATE globalSettings SET settingValue = '${HOST_NAME}'          WHERE settingKey = 'FOG_WEB_HOST';
UPDATE globalSettings SET settingValue = '${SQL_STORAGE_PWD}'    WHERE settingKey = 'FOG_TFTP_FTP_PASSWORD';
UPDATE globalSettings SET settingValue = '${INTERFACE_NAME}'     WHERE settingKey = 'FOG_UDPCAST_INTERFACE';
UPDATE globalSettings SET settingValue = '${INTERFACE_NAME}'     WHERE settingKey = 'FOG_NFS_ETH_MONITOR';
UPDATE globalSettings SET settingValue = '${INTERFACE_NAME}'     WHERE settingKey = 'FOG_WOL_INTERFACE';
UPDATE globalSettings SET settingValue = '55000'                 WHERE settingKey = 'FOG_UDPCAST_STARTINGPORT';
UPDATE globalSettings SET settingValue = '55000'                 WHERE settingKey = 'FOG_MULTICAST_PORT_OVERRIDE';
UPDATE nfsGroupMembers SET ngmHostname  = '${HOST_NAME}'         WHERE ngmID = 1;
UPDATE nfsGroupMembers SET ngmPass      = '${SQL_STORAGE_PWD}'   WHERE ngmID = 1;
UPDATE nfsGroupMembers SET ngmInterface = '${INTERFACE_NAME}'    WHERE ngmID = 1;
UPDATE nfsGroups SET ngTrustedCIDRs = ''                         WHERE ngTrustedCIDRs = '0.0.0.0/16';
"

# Web UI password: stored with password_hash() (as FOG does), and only
# rewritten when it does not match WEB_PASSWORD anymore
CURRENT_HASH=$(mysql -hlocalhost -uroot -D fog -N -e "SELECT uPass FROM users WHERE uName = 'fog';")
if ! CURRENT_HASH="$CURRENT_HASH" php -r 'exit(password_verify((string)getenv("WEB_PASSWORD"), (string)getenv("CURRENT_HASH")) ? 0 : 1);'; then
    log "updating web ui password"
    NEW_HASH=$(php -r 'echo password_hash((string)getenv("WEB_PASSWORD"), PASSWORD_DEFAULT);')
    mysql -hlocalhost -uroot -D fog -e "UPDATE users SET uPass = '$(sql_escape "$NEW_HASH")' WHERE uName = 'fog';"
fi

# FOG daemons need the database, so they are started last (autostart=false)
log "starting fog services"
for svc in \
    fog-image-replicator \
    fog-image-size \
    fog-multicast-manager \
    fog-ping-hosts \
    fog-snapin-hash \
    fog-snapin-replicator \
    fog-task-scheduler \
    fog-agent-release-sync \
    fog-file-deleter \
    fog-plugin-runner \
    fog-retention-runner
do
    supervisorctl start "$svc" || true
done

log "all done, fog is ready"
wait "$SUPERVISOR_PID"
