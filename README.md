# Identity Lifecycle Toolkit

[![tests](https://github.com/afnan079/identity-lifecycle-toolkit/actions/workflows/tests.yml/badge.svg)](https://github.com/afnan079/identity-lifecycle-toolkit/actions)

Turns an HR export into Active Directory changes for joiners, movers and leavers. You see the full plan before anything is touched.

## Why

When someone changes department, their new access gets added and the old access is often forgotten. When someone leaves, a late ticket leaves the account open. This toolkit compares HR data with the directory and lists every difference.

## Try it without a domain

```powershell
./Invoke-IdentityLifecycle.ps1 -Demo
```

```text
[MOVER] moyelaran - Marketing -> Finance
    + GG-ERP-Users, GG-Finance-RW
    - GG-Marketing-RW
[LEAVER] praman - Terminated in HR, account still enabled
    - GG-AllStaff, GG-VPN-Users, GG-HR-RW
[REVIEW] rmoss - Enabled account with no HR record (orphan)
```

## Use it in a lab domain

Create the OUs and groups named in `config/role-map.json` first. You need the RSAT ActiveDirectory module.

```powershell
./Invoke-IdentityLifecycle.ps1 -HrFeed ./hr.csv -SearchBase 'OU=Staff,DC=lab,DC=local' -Apply -WhatIf
./Invoke-IdentityLifecycle.ps1 -HrFeed ./hr.csv -SearchBase 'OU=Staff,DC=lab,DC=local' -Apply
```

## How it works

```mermaid
flowchart LR
  A[HR export] --> B[Validate every row]
  B --> C[Compare with directory]
  D[Role map] --> C
  C --> E{Over 20% leavers?}
  E -- yes --> F[Stop]
  E -- no --> G[Show plan]
  G --> H[Apply and log]
```

## Design decisions

| Decision | Reason |
| --- | --- |
| One bad row rejects the whole file | A half-processed HR feed is harder to fix than a refused one |
| Stop if more than 20% of accounts would be disabled | A bad export can look like a mass termination |
| Only groups in the role map are removed from movers | Project access granted by hand is not this tool's to revoke |
| Orphans and disabled-but-active users go to review | They could be a contractor, a leave of absence or a rehire |
| Leavers are disabled before anything else | If a later step fails, access is already cut |
| Temporary passwords never reach the log | Logs are kept and shared |

## Tests

14 Pester 4.10.1 tests, run with `Invoke-Pester ./tests`. Active Directory commands are mocked, so the tests need no domain.

## Limits

- On-premises Active Directory only. Entra ID would need Microsoft Graph.
- `EmployeeID` must be filled in on existing accounts, or they show up as orphans.
- Mailboxes, licenses and home folders are out of scope.
