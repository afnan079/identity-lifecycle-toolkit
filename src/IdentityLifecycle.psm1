Set-StrictMode -Version Latest

function New-SamAccountName {
    <# .SYNOPSIS Builds a unique logon name: first initial + surname, max 20 characters. #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$GivenName,
        [Parameter(Mandatory)][string]$Surname,
        [string[]]$Existing = @()
    )
    # Decompose accents (José -> Jose) and then drop anything that is not a letter or digit.
    $clean = {
        param($text)
        ($text.Normalize([Text.NormalizationForm]::FormD) -replace '[^A-Za-z0-9]', '').ToLowerInvariant()
    }
    $first = & $clean $GivenName
    $last = & $clean $Surname
    if (-not $first -or -not $last) { throw "Cannot build a logon name from '$GivenName $Surname'." }

    $base = $first.Substring(0, 1) + $last
    $candidate = $base.Substring(0, [Math]::Min(20, $base.Length))
    $n = 2
    while ($Existing -contains $candidate) {
        # sAMAccountName is limited to 20 characters, so trim before adding the suffix.
        $candidate = $base.Substring(0, [Math]::Min(20 - "$n".Length, $base.Length)) + $n
        $n++
    }
    $candidate
}

function New-TemporaryPassword {
    <# .SYNOPSIS Random password with every character class, from a cryptographic RNG. #>
    [CmdletBinding()]
    param([ValidateRange(12, 64)][int]$Length = 16)
    # Look-alikes (0/O, 1/l/I) are left out because these get read over the phone.
    $sets = 'ABCDEFGHJKLMNPQRSTUVWXYZ', 'abcdefghijkmnpqrstuvwxyz', '23456789', '!@#$%*?-'
    $all = -join $sets
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    $next = {
        param([int]$max)
        # Rejection sampling avoids modulo bias.
        $limit = 256 - (256 % $max)
        $b = [byte[]]::new(1)
        do { $rng.GetBytes($b) } while ($b[0] -ge $limit)
        $b[0] % $max
    }
    try {
        $chars = [Collections.Generic.List[char]]::new()
        foreach ($s in $sets) { $chars.Add($s[(& $next $s.Length)]) }
        while ($chars.Count -lt $Length) { $chars.Add($all[(& $next $all.Length)]) }
        for ($i = $chars.Count - 1; $i -gt 0; $i--) {
            $j = & $next ($i + 1)
            $chars[$i], $chars[$j] = $chars[$j], $chars[$i]
        }
        -join $chars
    }
    finally { $rng.Dispose() }
}

function Import-HrFeed {
    <# .SYNOPSIS Loads the HR CSV and rejects the whole file if any row is unsafe to act on. #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)]$RoleMap
    )
    $rows = @(Import-Csv -Path $Path)
    if ($rows.Count -eq 0) { throw 'HR feed is empty. Refusing to continue.' }
    $required = 'EmployeeId', 'GivenName', 'Surname', 'Department', 'Title', 'Status'
    $missing = @($required | Where-Object { $_ -notin $rows[0].PSObject.Properties.Name })
    if ($missing) { throw "HR feed is missing columns: $($missing -join ', ')" }

    $problems = [Collections.Generic.List[string]]::new()
    $seen = @{}
    foreach ($r in $rows) {
        if (-not $r.EmployeeId) { $problems.Add("Row for '$($r.GivenName) $($r.Surname)' has no EmployeeId"); continue }
        if ($seen[$r.EmployeeId]) { $problems.Add("EmployeeId $($r.EmployeeId) appears more than once") }
        $seen[$r.EmployeeId] = $true
        if ($r.Status -notin 'Active', 'Terminated') { $problems.Add("$($r.EmployeeId): unknown status '$($r.Status)'") }
        if (-not $RoleMap.Departments.PSObject.Properties[$r.Department]) {
            $problems.Add("$($r.EmployeeId): department '$($r.Department)' is not in the role map")
        }
    }
    if ($problems.Count) { throw "HR feed rejected:`n - $($problems -join "`n - ")" }
    $rows
}

function Get-LifecyclePlan {
    <#
    .SYNOPSIS
    Compares HR data with the directory and returns the joiner, mover and leaver actions needed.
    .DESCRIPTION
    Reads only. Accounts missing from the feed are reported as orphans and never disabled automatically.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object[]]$HrFeed,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Directory,
        [Parameter(Mandatory)]$RoleMap
    )
    $byId = @{}
    foreach ($u in $Directory) { if ($u.EmployeeId) { $byId[$u.EmployeeId] = $u } }
    $names = [Collections.Generic.List[string]]::new()
    foreach ($u in $Directory) { $names.Add($u.SamAccountName) }
    # Only groups named in the role map are managed. Anything else was granted by hand and is left alone.
    $managed = @($RoleMap.Departments.PSObject.Properties.Value | ForEach-Object { $_.Groups } | Sort-Object -Unique)
    $baseline = @($RoleMap.BaselineGroups)

    foreach ($person in $HrFeed) {
        $user = $byId[$person.EmployeeId]
        $role = $RoleMap.Departments.PSObject.Properties[$person.Department].Value
        $target = @($baseline + $role.Groups | Sort-Object -Unique)
        $action = [ordered]@{
            Action = $null; EmployeeId = $person.EmployeeId; SamAccountName = $null
            DisplayName = "$($person.GivenName) $($person.Surname)"
            GivenName = $person.GivenName; Surname = $person.Surname
            Department = $person.Department; Title = $person.Title; TargetOU = $role.OU
            AddGroups = @(); RemoveGroups = @(); Reason = ''
        }
        if ($person.Status -eq 'Active' -and -not $user) {
            $sam = New-SamAccountName $person.GivenName $person.Surname -Existing $names
            $names.Add($sam)
            $action.Action = 'Joiner'; $action.SamAccountName = $sam
            $action.AddGroups = $target; $action.Reason = 'Active in HR, no account found'
        }
        elseif ($person.Status -eq 'Active' -and -not $user.Enabled) {
            $action.Action = 'Review'; $action.SamAccountName = $user.SamAccountName
            $action.Reason = 'Active in HR but account is disabled. Confirm rehire or leave before enabling.'
        }
        elseif ($person.Status -eq 'Active') {
            $current = @($user.Groups)
            $add = @($target | Where-Object { $_ -notin $current })
            $remove = @($current | Where-Object { $_ -in $managed -and $_ -notin $target })
            $moved = $user.Department -ne $person.Department -or $user.Title -ne $person.Title
            if (-not ($moved -or $add -or $remove)) { continue }
            $action.Action = 'Mover'; $action.SamAccountName = $user.SamAccountName
            $action.AddGroups = $add; $action.RemoveGroups = $remove
            $action.Reason = if ($user.Department -ne $person.Department) { "$($user.Department) -> $($person.Department)" }
                             elseif ($moved) { "Title change: $($user.Title) -> $($person.Title)" }
                             else { 'Group membership drifted from role' }
        }
        elseif ($user -and $user.Enabled) {
            $action.Action = 'Leaver'; $action.SamAccountName = $user.SamAccountName
            $action.TargetOU = $RoleMap.DisabledOU
            $action.RemoveGroups = @($user.Groups); $action.Reason = 'Terminated in HR, account still enabled'
        }
        else { continue }
        [pscustomobject]$action
    }

    $hrIds = @($HrFeed.EmployeeId)
    foreach ($u in $Directory) {
        if ($u.Enabled -and $u.EmployeeId -notin $hrIds) {
            [pscustomobject][ordered]@{
                Action = 'Review'; EmployeeId = $u.EmployeeId; SamAccountName = $u.SamAccountName
                DisplayName = $u.SamAccountName; GivenName = ''; Surname = ''
                Department = $u.Department; Title = $u.Title; TargetOU = ''
                AddGroups = @(); RemoveGroups = @(); Reason = 'Enabled account with no HR record (orphan)'
            }
        }
    }
}

function Assert-LifecycleSafety {
    <# .SYNOPSIS Stops a run that would disable an implausible number of people (e.g. a truncated HR export). #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Plan,
        [Parameter(Mandatory)][int]$EnabledCount,
        [ValidateRange(1, 100)][int]$MaxLeaverPercent = 20
    )
    $leavers = @($Plan | Where-Object Action -eq 'Leaver').Count
    if ($EnabledCount -gt 0 -and (100 * $leavers / $EnabledCount) -gt $MaxLeaverPercent) {
        throw "Safety stop: plan disables $leavers of $EnabledCount accounts (limit $MaxLeaverPercent%). Check the HR export."
    }
}

function Get-DirectorySnapshot {
    <# .SYNOPSIS Reads users under one OU from Active Directory (needs the RSAT ActiveDirectory module). #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$SearchBase)
    Get-ADUser -Filter * -SearchBase $SearchBase -Properties EmployeeID, Department, Title, MemberOf | ForEach-Object {
        [pscustomobject]@{
            EmployeeId = $_.EmployeeID; SamAccountName = $_.SamAccountName; Enabled = $_.Enabled
            Department = $_.Department; Title = $_.Title
            Groups = @($_.MemberOf | ForEach-Object { ($_ -split ',')[0] -replace '^CN=' })
        }
    }
}

function Invoke-LifecyclePlan {
    <# .SYNOPSIS Applies a plan to Active Directory. Supports -WhatIf. One failure does not stop the rest. #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Plan,
        [Parameter(Mandatory)]$RoleMap
    )
    foreach ($a in $Plan) {
        $result = 'Skipped'; $detail = $a.Reason; $temp = $null
        if ($a.Action -ne 'Review' -and $PSCmdlet.ShouldProcess($a.SamAccountName, "$($a.Action): $($a.Reason)")) {
            try {
                switch ($a.Action) {
                    'Joiner' {
                        $temp = New-TemporaryPassword
                        $secure = [Security.SecureString]::new()
                        foreach ($c in $temp.ToCharArray()) { $secure.AppendChar($c) }
                        $new = @{
                            Name = "$($a.DisplayName) ($($a.SamAccountName))"; DisplayName = $a.DisplayName
                            GivenName = $a.GivenName; Surname = $a.Surname; SamAccountName = $a.SamAccountName
                            UserPrincipalName = "$($a.SamAccountName)@$($RoleMap.UpnSuffix)"
                            EmployeeID = $a.EmployeeId; Department = $a.Department; Title = $a.Title
                            Path = $a.TargetOU; AccountPassword = $secure
                            ChangePasswordAtLogon = $true; Enabled = $true
                        }
                        New-ADUser @new -ErrorAction Stop
                    }
                    'Mover' {
                        Set-ADUser -Identity $a.SamAccountName -Department $a.Department -Title $a.Title -ErrorAction Stop
                    }
                    'Leaver' {
                        # Disable first: if a later step fails, access is already cut off.
                        Disable-ADAccount -Identity $a.SamAccountName -ErrorAction Stop
                    }
                }
                foreach ($g in $a.RemoveGroups) {
                    Remove-ADGroupMember -Identity $g -Members $a.SamAccountName -Confirm:$false -ErrorAction Stop
                }
                foreach ($g in $a.AddGroups) {
                    Add-ADGroupMember -Identity $g -Members $a.SamAccountName -ErrorAction Stop
                }
                if ($a.Action -ne 'Joiner') {
                    $dn = (Get-ADUser -Identity $a.SamAccountName -ErrorAction Stop).DistinguishedName
                    Move-ADObject -Identity $dn -TargetPath $a.TargetOU -ErrorAction Stop
                }
                $result = 'Success'
            }
            catch { $result = 'Failed'; $detail = $_.Exception.Message }
        }
        [pscustomobject]@{
            Time = (Get-Date).ToString('s'); Action = $a.Action; SamAccountName = $a.SamAccountName
            Result = $result; Detail = $detail; TemporaryPassword = $temp
        }
    }
}

Export-ModuleMember -Function New-SamAccountName, New-TemporaryPassword, Import-HrFeed, Get-LifecyclePlan,
    Assert-LifecycleSafety, Get-DirectorySnapshot, Invoke-LifecyclePlan
