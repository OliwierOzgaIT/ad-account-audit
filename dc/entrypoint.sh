#!/bin/bash
set -e

# First start only: create the domain and fill it with test users
if [ ! -f /var/lib/samba/private/sam.ldb ]; then
    echo "Creating domain $REALM"
    rm -f /etc/samba/smb.conf
    samba-tool domain provision \
        --realm="$REALM" \
        --domain="$DOMAIN" \
        --server-role=dc \
        --dns-backend=SAMBA_INTERNAL \
        --adminpass="$ADMIN_PASSWORD"
    cp /var/lib/samba/private/krb5.conf /etc/krb5.conf
    FIRST_RUN=1
fi

# samba runs in the foreground (-i), so start it in the background of this script.
# auth_audit:2 writes every failed login (wrong password, locked account) to the container log.
samba -i --debug-stdout --option="log level = 0 auth_audit:2" &
SAMBA_PID=$!

if [ -n "$FIRST_RUN" ]; then
    # wait until LDAP answers before adding users
    until ldbsearch -H ldap://localhost -U "administrator%$ADMIN_PASSWORD" -s base -b "" >/dev/null 2>&1; do
        sleep 2
    done
    /opt/dc/seed.sh
fi

wait $SAMBA_PID
