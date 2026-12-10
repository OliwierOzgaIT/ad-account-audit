<#
.SYNOPSIS
    Checks Active Directory user accounts for common problems and saves the list to a CSV file.

.DESCRIPTION
    Talks to the domain controller over LDAP (System.DirectoryServices), so it does not need
    the ActiveDirectory module or RSAT. Read only, it does not change anything in AD.

    Checks:
      - disabled accounts
      - locked accounts
      - passwords that never expire
      - no logon for a long time, or never
      - members of admin groups

.EXAMPLE
    .\Get-AdAccountAudit.ps1 -Server localhost -Credential (Get-Credential CORP\administrator)
#>
param(
    [string]$Server = 'localhost',
    [string]$BaseDN = 'DC=corp,DC=example,DC=com',
    [System.Management.Automation.PSCredential]$Credential,
    [int]$StaleDays = 90,
    [string]$OutputFolder = (Join-Path $PSScriptRoot 'reports')
)

if (-not $Credential) {
    $Credential = Get-Credential -Message 'Account that can read AD, for example CORP\administrator'
}

# userAccountControl flags
$ACCOUNT_DISABLED     = 0x2
$PASSWORD_NEVER_EXPIRES = 0x10000

$adminGroups = 'Domain Admins', 'Enterprise Admins', 'Schema Admins', 'Administrators'

function Get-Searcher([string]$Filter, [string[]]$Properties, [string]$Scope = 'Subtree') {
    $searcher = New-Object System.DirectoryServices.DirectorySearcher($script:root, $Filter)
    $searcher.SearchScope = $Scope
    $searcher.PageSize = 500
    $Properties | ForEach-Object { [void]$searcher.PropertiesToLoad.Add($_) }
    return $searcher
}

# AD keeps dates like lastLogonTimestamp as Windows file time (100 ns steps since 1601)
function ConvertFrom-FileTime($value) {
    if ($null -eq $value -or $value -le 0 -or $value -eq [Int64]::MaxValue) { return $null }
    return [DateTime]::FromFileTime($value)
}

function Get-Ou([string]$dn) {
    # "CN=Anna Nowak,OU=Sales,DC=corp,..." gives "Sales"
    $ou = ($dn -split ',' | Where-Object { $_ -like 'OU=*' } | Select-Object -First 1)
    if ($ou) { return $ou.Substring(3) }
    return '(no OU)'
}

$root = New-Object System.DirectoryServices.DirectoryEntry(
    "LDAP://$Server/$BaseDN", $Credential.UserName, $Credential.GetNetworkCredential().Password)
try {
    $root.RefreshCache()
} catch {
    Write-Error "Cannot connect to $Server as $($Credential.UserName): $($_.Exception.Message)"
    exit 2
}

# How long a lockout lasts in this domain. Stored as a negative number of 100 ns steps.
$domain = (Get-Searcher '(objectClass=domain)' @('lockoutDuration') 'Base').FindOne()
$lockoutDuration = [TimeSpan]::FromTicks([Math]::Abs([Int64]$domain.Properties['lockoutduration'][0]))

$props = 'samaccountname', 'displayname', 'department', 'distinguishedname',
         'useraccountcontrol', 'lockouttime', 'lastlogontimestamp', 'whencreated'
$users = (Get-Searcher '(&(objectCategory=person)(objectClass=user))' $props).FindAll()

$now = Get-Date
$findings = New-Object System.Collections.Generic.List[object]

function Add-Finding($check, $user, $detail) {
    $findings.Add([pscustomobject]@{
        Check      = $check
        User       = $user.Properties['samaccountname'][0]
        Name       = $user.Properties['displayname'][0]
        Department = $user.Properties['department'][0]
        Detail     = $detail
    })
}

foreach ($u in $users) {
    $name = $u.Properties['samaccountname'][0]
    # krbtgt and Guest are built-in accounts that are disabled on purpose
    if ($name -in 'krbtgt', 'Guest') { continue }

    $uac = [int]$u.Properties['useraccountcontrol'][0]
    $disabled = ($uac -band $ACCOUNT_DISABLED) -ne 0

    if ($disabled) {
        Add-Finding 'Disabled' $u ("still in OU " + (Get-Ou $u.Properties['distinguishedname'][0]))
        continue   # the other checks do not matter for a disabled account
    }

    # lockoutTime stays set after the lockout ends, until the next good logon,
    # so check if the lockout is still running
    $lockedAt = ConvertFrom-FileTime $u.Properties['lockouttime'][0]
    if ($lockedAt -and ($lockedAt + $lockoutDuration) -gt $now) {
        Add-Finding 'Locked' $u ("locked at {0:HH:mm} until {1:HH:mm}" -f $lockedAt, ($lockedAt + $lockoutDuration))
    }

    if ($uac -band $PASSWORD_NEVER_EXPIRES) {
        Add-Finding 'Password never expires' $u ''
    }

    $lastLogon = ConvertFrom-FileTime $u.Properties['lastlogontimestamp'][0]
    if (-not $lastLogon) {
        $created = $u.Properties['whencreated'][0]
        Add-Finding 'Never logged in' $u ("created {0:yyyy-MM-dd}" -f $created)
    } elseif (($now - $lastLogon).Days -ge $StaleDays) {
        Add-Finding "No logon for $StaleDays+ days" $u ("last logon {0:yyyy-MM-dd} ({1} days ago)" -f $lastLogon, ($now - $lastLogon).Days)
    }
}

# Direct members of admin groups (nested groups are not expanded).
# One row per user with all their admin groups, otherwise Administrator alone takes 4 rows.
$adminOf = [ordered]@{}
foreach ($groupName in $adminGroups) {
    $group = (Get-Searcher "(&(objectClass=group)(cn=$groupName))" @('member')).FindOne()
    if (-not $group) { continue }
    foreach ($memberDn in $group.Properties['member']) {
        if (-not $adminOf.Contains($memberDn)) { $adminOf[$memberDn] = @() }
        $adminOf[$memberDn] += $groupName
    }
}
foreach ($memberDn in $adminOf.Keys) {
    $member = (Get-Searcher "(distinguishedName=$memberDn)" @('samaccountname', 'displayname', 'department', 'objectclass')).FindOne()
    if ($member -and $member.Properties['objectclass'] -contains 'user') {
        Add-Finding 'Admin group member' $member ($adminOf[$memberDn] -join ', ')
    }
}

# Results
Write-Host ""
Write-Host "AD account audit: $BaseDN on $Server, $($users.Count) user accounts checked"
Write-Host ""
$findings | Group-Object Check | Sort-Object Count -Descending |
    Format-Table @{ n = 'Check'; e = { $_.Name } }, Count -AutoSize
$findings | Sort-Object Check, User | Format-Table Check, User, Name, Department, Detail -AutoSize

if (-not (Test-Path $OutputFolder)) { New-Item -ItemType Directory -Path $OutputFolder | Out-Null }
$csv = Join-Path $OutputFolder ("ad-audit-{0:yyyy-MM-dd_HHmm}.csv" -f $now)
$findings | Sort-Object Check, User | Export-Csv -Path $csv -NoTypeInformation -Encoding UTF8
Write-Host "Saved to $csv"
