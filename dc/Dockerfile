FROM ubuntu:24.04

# Samba as an Active Directory domain controller, plus tools to look inside the database
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        samba samba-ad-dc samba-ad-provision krb5-user winbind ldb-tools smbclient \
    && rm -rf /var/lib/apt/lists/*

COPY entrypoint.sh seed.sh users.csv /opt/dc/
RUN chmod +x /opt/dc/*.sh

EXPOSE 389 636
CMD ["/opt/dc/entrypoint.sh"]
