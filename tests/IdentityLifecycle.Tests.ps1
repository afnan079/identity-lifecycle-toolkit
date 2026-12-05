Describe 'IdentityLifecycle' {
    BeforeAll {
        $root = Split-Path $PSScriptRoot
        # Stand-ins so Mock works on machines without the RSAT ActiveDirectory module.
        foreach ($c in 'New-ADUser','Set-ADUser','Get-ADUser','Disable-ADAccount','Remove-ADGroupMember','Add-ADGroupMember','Move-ADObject') {
            Set-Item "function:global:$c" ([scriptblock]::Create('[CmdletBinding(SupportsShouldProcess)] param($Identity,$Members,$TargetPath,$Name,$DisplayName,$GivenName,$Surname,$SamAccountName,$UserPrincipalName,$EmployeeID,$Department,$Title,$Path,$AccountPassword,$ChangePasswordAtLogon,$Enabled)'))
        }
        Import-Module "$root/src/IdentityLifecycle.psm1" -Force
        $map = Get-Content "$root/config/role-map.json" -Raw | ConvertFrom-Json
        $feed = @(Import-HrFeed "$root/samples/hr-feed.csv" $map)
        $dir = @(Get-Content "$root/samples/directory.json" -Raw | ConvertFrom-Json)
        $plan = @(Get-LifecyclePlan $feed $dir $map)
    }

    Context 'Logon names' {
        It 'strips accents' { New-SamAccountName 'José' 'Núñez' | Should -Be 'jnunez' }
        It 'resolves collisions' { New-SamAccountName Dan Whitfield -Existing dwhitfield, dwhitfield2 | Should -Be 'dwhitfield3' }
        It 'stays within 20 characters with a suffix' {
            $long = New-SamAccountName Al 'Montgomery-Featherstonehaugh'
            $long.Length | Should -Be 20
            (New-SamAccountName Al 'Montgomery-Featherstonehaugh' -Existing $long).Length | Should -Be 20
        }
    }

    Context 'Temporary passwords' {
        It 'always contains every character class' {
            1..200 | ForEach-Object {
                $p = New-TemporaryPassword
                ($p.Length -eq 16 -and $p -cmatch '[A-Z]' -and $p -cmatch '[a-z]' -and $p -match '\d' -and $p -match '[^A-Za-z0-9]') | Should -Be $true
            }
        }
    }

    Context 'Planning' {
        It 'creates joiners with role groups' {
            $j = $plan | Where-Object EmployeeId -eq 1008
            $j.Action | Should -Be 'Joiner'
            $j.AddGroups -contains 'GG-Helpdesk-PwdReset' | Should -Be $true
        }
        It 'removes old department access from movers but keeps hand-granted groups' {
            $m = $plan | Where-Object EmployeeId -eq 1002
            $m.Action | Should -Be 'Mover'
            $m.RemoveGroups | Should -Be 'GG-Marketing-RW'
        }
        It 'detects group drift with no department change' {
            ($plan | Where-Object EmployeeId -eq 1004).RemoveGroups | Should -Be 'GG-Finance-RW'
        }
        It 'strips all groups from leavers' {
            $l = $plan | Where-Object EmployeeId -eq 1003
            $l.Action | Should -Be 'Leaver'
            @($l.RemoveGroups).Count | Should -Be 3
        }
        It 'flags orphans and disabled-but-active accounts for a person to review' {
            ($plan | Where-Object EmployeeId -eq 1006).Action | Should -Be 'Review'
            ($plan | Where-Object EmployeeId -eq 1007).Action | Should -Be 'Review'
        }
        It 'produces nothing for a user who already matches' {
            @($plan | Where-Object EmployeeId -eq 1001).Count | Should -Be 0
        }
    }

    Context 'Safety' {
        It 'stops a mass-disable' {
            $bad = 1..5 | ForEach-Object { [pscustomobject]@{ Action = 'Leaver' } }
            { Assert-LifecycleSafety -Plan $bad -EnabledCount 10 } | Should -Throw
        }
        It 'rejects a feed with an unknown department' {
            $f = Join-Path ([IO.Path]::GetTempPath()) 'bad-feed.csv'
            "EmployeeId,GivenName,Surname,Department,Title,Status`n1,A,B,Nope,X,Active" | Set-Content $f
            { Import-HrFeed $f $map } | Should -Throw
        }
        It 'makes no directory changes under -WhatIf' {
            Mock -ModuleName IdentityLifecycle New-ADUser {}
            Mock -ModuleName IdentityLifecycle Disable-ADAccount {}
            Invoke-LifecyclePlan $plan $map -WhatIf | Out-Null
            Assert-MockCalled New-ADUser -ModuleName IdentityLifecycle -Times 0 -Exactly
            Assert-MockCalled Disable-ADAccount -ModuleName IdentityLifecycle -Times 0 -Exactly
        }
        It 'keeps going and records the error when one account fails' {
            Mock -ModuleName IdentityLifecycle Disable-ADAccount { throw 'Access denied' }
            Mock -ModuleName IdentityLifecycle Get-ADUser { [pscustomobject]@{ DistinguishedName = 'CN=x' } }
            Mock -ModuleName IdentityLifecycle New-ADUser {}
            $r = @(Invoke-LifecyclePlan $plan $map -Confirm:$false)
            ($r | Where-Object SamAccountName -eq praman).Result | Should -Be 'Failed'
            @($r | Where-Object Result -eq 'Success').Count | Should -Be 4
        }
    }
}
