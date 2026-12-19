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
Locked                     1

Check                  User          Name                Department Detail
-----                  ----          ----                ---------- ------
Admin group member     jzajac        Jakub Zając         IT         Domain Admins
Admin group member     svc_backup                                   Domain Admins
Disabled               swalczak      Szymon Walczak      Warehouse  still in OU Warehouse
Locked                 kzielinska    Katarzyna Zielińska Sales      locked at 18:38 until 19:08
No logon for 90+ days  dbaran        Dorota Baran        Warehouse  last logon 2026-08-19 (121 days ago)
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
```

Make a `.env` file with a random password for the domain Administrator. The command does not print the password. In Git Bash or on Linux:

```bash
echo "ADMIN_PASSWORD=Lab-$(openssl rand -hex 16)" > .env
```

In PowerShell:

```powershell
$b = New-Object byte[] 16; [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($b)
"ADMIN_PASSWORD=Lab-" + (($b | ForEach-Object { $_.ToString('x2') }) -join '') | Set-Content .env -Encoding ascii
```

The random part is hex, so it has only lower case letters and digits. `Lab-` adds an upper case letter and a symbol, because Samba wants three kinds of characters in a password. The password is set only when the domain is created. If you make a new `.env` later, start again with `docker compose down -v`.

Start the domain controller:

```bash
docker compose up -d --build
docker compose logs -f dc  # wait for "Test data ready", about a minute
```

This creates the domain `CORP.EXAMPLE.COM` with OUs for 5 departments and the users from `dc/users.csv`. LDAP (port 389) and LDAPS (port 636) are published only on `127.0.0.1`, not on the network.

### 2. Run the audit

In Windows PowerShell, in the repo folder. The first line reads the Administrator password from `.env` without printing it:

```powershell
$pass = ConvertTo-SecureString (Get-Content .env -Raw | ConvertFrom-StringData).ADMIN_PASSWORD -AsPlainText -Force
.\Get-AdAccountAudit.ps1 -Credential (New-Object System.Management.Automation.PSCredential('CORP\administrator', $pass))
```

Against a real domain, change the server and base DN. Without `-Credential` the script asks for a login:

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

- gives all test users one random password, which is not printed or saved anywhere, because nobody needs it after the script
- disables 2 accounts (`swalczak`, `lpawlak`) and leaves them in their department OUs
- sets "password never expires" on 2 IT users and on a `svc_backup` service account
- adds 2 IT users and `svc_backup` to Domain Admins
- logs in once as most users, so they get a last logon date
- moves the last logon date back by 100 to 180 days for 3 users with `ldbmodify`, because a fresh lab has no old logins

## Security choices

This is a home lab, not a certified or audited system. I used CIS Controls v8.1, NIST CSF 2.0 and ISO/IEC 27001:2022 (Annex A) as a checklist, starting with basic cyber hygiene (CIS IG1). In NIST terms this lab is about Protect.

| What I did | Why this way | Based on |
|---|---|---|
| A command writes a random 36 character Administrator password to `.env` and does not print it. The test users get a random password at the first start, which is never printed or saved | Before, the test user password was written in `seed.sh` and `.env.example` had a ready admin password, so every copy of the lab had the same passwords and anyone who read the repo knew them | CIS 5.2, NIST PR.AA-01, ISO A.5.17 |
| LDAP and LDAPS are published only on `127.0.0.1` | A domain controller open on every network card would let other devices on the network try passwords against it | CIS 12.2, NIST PR.IR-01, ISO A.8.22 |
| Failed logins (wrong password, locked account) are written to `docker compose logs dc` | With the default log level Samba does not log them, so nobody would see password guessing until accounts start getting locked | CIS 8.2, NIST PR.PS-04, ISO A.8.15 |
| The audit lists accounts with no logon for 90+ days, accounts never used, disabled accounts left in department OUs and direct members of admin groups | Forgotten accounts are easy to misuse because nobody notices when they log in, and the list of admins should be short and known | CIS 5.1, CIS 5.3, ISO A.5.16 |
| The image is `ubuntu:24.04` (LTS, supported until May 2029), and Samba comes from Ubuntu's security updates when the image is built | An end of life base would keep known holes in Samba, and the domain controller is the most important server in a domain | CIS 2.2, NIST PR.PS-02, ISO A.8.8 |

The container keeps one extra Linux capability, `SYS_ADMIN`. When `samba-tool domain provision` creates the domain, it saves Windows permissions for the sysvol share in the `security.NTACL` attribute of the files, and Linux lets only processes with `SYS_ADMIN` write attributes in the `security` namespace. Without it, creating the domain fails.

**Not covered here:** a separate read-only account for the audit (the lab uses the domain Administrator from `.env`), LDAPS in the script (it talks plain LDAP on port 389, so against a real domain controller the results cross the network without TLS), backups of the domain (it is test data, and `docker compose down -v` with `up` builds it again), running the container without `SYS_ADMIN`.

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
