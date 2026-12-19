#!/bin/bash
# Test data, so the audit script has something to find.
set -e

BASE=$(ldbsearch -H /var/lib/samba/private/sam.ldb -s base -b "" defaultNamingContext | awk '/^defaultNamingContext/ {print $2}')
# One random password for the test users, made on the first start and never printed or saved.
# Hex has only lower case letters and digits, so "Lab-" adds an upper case letter and a symbol,
# because Samba wants three kinds of characters in a password.
USER_PASSWORD="Lab-$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"

# Lock an account after 5 wrong passwords, for 30 minutes
samba-tool domain passwordsettings set --account-lockout-threshold=5 --account-lockout-duration=30 --reset-account-lockout-after=30

# One OU per department
for ou in Sales Finance IT HR Warehouse; do
    samba-tool ou create "OU=$ou,$BASE"
done

# Users from users.csv
tail -n +2 /opt/dc/users.csv | while IFS=, read -r username first last department ou; do
    samba-tool user create "$username" "$USER_PASSWORD" \
        --given-name="$first" --surname="$last" --department="$department" \
        --userou="OU=$ou"
done

# Things that should show up in the audit
samba-tool user disable swalczak                       # left the company
samba-tool user disable lpawlak                        # long sick leave
samba-tool user setexpiry jzajac --noexpiry            # IT colleague who "did not want to change it"
samba-tool user setexpiry mkrol --noexpiry
samba-tool group addmembers "Domain Admins" jzajac,rmazur

# A service account with a password that never expires and admin rights, a classic finding
samba-tool user create svc_backup "$USER_PASSWORD" --description="Backup job" --userou="OU=IT"
samba-tool user setexpiry svc_backup --noexpiry
samba-tool group addmembers "Domain Admins" svc_backup

# Log in once as some users, so they have a last logon date.
# The rest never logged in.
for u in anowak pwisniewski ewojcik tkaminski jzajac mkrol rmazur bdudek gsikora dbaran svc_backup; do
    ldbsearch -H ldap://localhost -U "$u%$USER_PASSWORD" -s base -b "" >/dev/null
done

# A fresh lab has no old logins, so move the last logon back by hand for three users.
# lastLogonTimestamp is in Windows file time: 100 ns steps since 1601-01-01.
for u in tkaminski gsikora dbaran; do
    dn=$(ldbsearch -H /var/lib/samba/private/sam.ldb "(sAMAccountName=$u)" dn | awk '/^dn: / {print substr($0, 5)}')
    days_ago=$(( 100 + RANDOM % 80 ))
    filetime=$(( ($(date +%s) - days_ago * 86400 + 11644473600) * 10000000 ))
    ldbmodify -H /var/lib/samba/private/sam.ldb <<EOF
dn: $dn
changetype: modify
replace: lastLogonTimestamp
lastLogonTimestamp: $filetime
EOF
done

echo "Test data ready"
