# AD Account Audit

A PowerShell script that checks Active Directory user accounts for the things that usually come up in an audit or a helpdesk cleanup: disabled accounts left in department OUs, locked accounts, passwords that never expire, people who have not logged in for months, and who is in the admin groups.

To test it without a company domain, the repo also has a small domain controller in Docker (Samba as an AD DC) with 15 test users and a few problems planted on purpose.

## Why LDAP and not Get-ADUser

The `ActiveDirectory` module (`Get-ADUser` and the rest) needs RSAT on the client and AD Web Services on the domain controller. RSAT is not available on Windows Home, and Samba does not have AD Web Services. So the script uses `System.DirectoryServices`, which is built into Windows PowerShell 5.1 and talks plain LDAP. The same attributes exist on a Windows domain controller, but so far I have only tested it with Samba.

The script only reads. It does not change anything in AD.

## What it checks

| Check | How |
|---|---|
| Disabled | `userAccountControl` flag 0x2. Shows the OU, because a disabled account sitting in `OU=Sales` usually means nobody finished the offboarding |
| Locked | `lockoutTime` plus the domain lockout duration is still in the future. Shows when the lockout ends |
| Password never expires | `userAccountControl` flag 0x10000 |
| No logon for 90+ days | `lastLogonTimestamp`. The number of days is a parameter |
| Never logged in | No `lastLogonTimestamp` at all. Shows when the account was created |
| Admin group member | Direct members of Domain Admins, Enterprise Admins, Schema Admins and Administrators, one row per user |

Disabled accounts are skipped in the other checks, so the same person does not show up four times.

## Example output

```
AD account audit: DC=corp,DC=example,DC=com on localhost, 19 user accounts checked

Check                  Count
-----                  -----
Admin group member         4
Never logged in            3
No logon for 90+ days      3
Password never expires     3
Disabled                   2
Locked                     2

Check                  User          Name                Department Detail
-----                  ----          ----                ---------- ------
Admin group member     jzajac        Jakub Zając         IT         Domain Admins
Admin group member     svc_backup                                   Domain Admins
Disabled               swalczak      Szymon Walczak      Warehouse  still in OU Warehouse
Locked                 kzielinska    Katarzyna Zielińska Sales      locked at 00:23 until 00:53
No logon for 90+ days  dbaran        Dorota Baran        Warehouse  last logon 2026-07-26 (132 days ago)
Password never expires svc_backup
...
```

The full list is also saved to `reports/ad-audit-<date>.csv`.

## Run it

### 1. Start the test domain controller

You need Docker with Compose.

```bash
git clone https://github.com/OliwierOzgaIT/ad-account-audit.git
cd ad-account-audit
cp .env.example .env      # set an admin password: at least 8 characters with upper case, lower case and a digit
docker compose up -d --build
docker compose logs -f dc  # wait for "Test data ready", about a minute
```

This creates the domain `CORP.EXAMPLE.COM` with OUs for 5 departments and the users from `dc/users.csv`. LDAP is published only on `localhost`, port 389.

### 2. Run the audit

In Windows PowerShell:

```powershell
.\Get-AdAccountAudit.ps1 -Credential (Get-Credential CORP\administrator)
```

Against a real domain, change the server and base DN:

```powershell
.\Get-AdAccountAudit.ps1 -Server dc01.company.local -BaseDN "DC=company,DC=local" -StaleDays 60
```

A normal domain user can read all of these attributes, so you do not need an admin account for the audit itself.

### 3. Lock an account on purpose

The domain locks an account after 5 wrong passwords for 30 minutes. To see the "Locked" check work:

```powershell
foreach ($i in 1..6) {
    $entry = New-Object System.DirectoryServices.DirectoryEntry('LDAP://localhost/DC=corp,DC=example,DC=com', 'CORP\kzielinska', 'wrong-password')
    try { $entry.RefreshCache() } catch { "try ${i}: wrong password" }
}
```

Then run the audit again.

## The test data

`dc/seed.sh` runs once, when the domain is created. Besides the normal users it:

- disables 2 accounts (`swalczak`, `lpawlak`) and leaves them in their department OUs
- sets "password never expires" on 2 IT users and on a `svc_backup` service account
- adds 2 IT users and `svc_backup` to Domain Admins
- logs in once as most users, so they get a last logon date
- moves the last logon date back by 100 to 180 days for 3 users with `ldbmodify`, because a fresh lab has no old logins

## Problems I ran into

- **My lockout test printed the error message instead of the attempt number.** I wrote the loop with `1..6 | ForEach-Object` and used `$_` inside `catch`. In a `catch` block `$_` is the error, not the current item from the pipeline. A `foreach ($i in 1..6)` loop with its own variable fixed it.
- **The Administrator account took 4 rows** in the admin groups check, one for each group. I changed it to collect the groups per user first and print one row with all the groups.
- **Polish letters looked broken** (`Zaj�c`) when I ran the script from Git Bash. I checked the bytes in the CSV file and they were correct UTF-8, so it was only the console. In a normal PowerShell window the names show up fine.
- **There were no old logons to find.** Every account in a new domain was created a few minutes ago, so "no logon for 90 days" could never show anything. The seed script now moves `lastLogonTimestamp` back by hand with `ldbmodify` for 3 users. It is fake data, but it is the same attribute the script reads in a real domain.

## What I learned

- `userAccountControl` is one number with many flags, and `-band` checks a single flag
- AD stores dates like `lastLogonTimestamp` and `lockoutTime` as Windows file time, and `[DateTime]::FromFileTime()` converts them
- `lastLogonTimestamp` is only updated about every 14 days on purpose, so it is good for "not used for 90 days" but not for "logged in today"
- `lockoutTime` is not cleared when the lockout ends, only after the next good logon, so the script compares it with the domain lockout duration
- How to set up a Samba AD domain controller with `samba-tool` and fill it from a CSV file
