# Architecture

Usrmanage manages **local UNIX accounts** on OpenWrt without RADIUS/LDAP. One shared CLI implements mutations; LuCI reaches it only through rpcd.

## Components

| Piece | Path | Role |
|-------|------|------|
| CLI | `/usr/sbin/usrmanage` | Operator + rpcd entrypoint |
| Library | `/usr/lib/usrmanage/usrmanage-lib.sh` | Validation, registry, audit, lock, account tools |
| Registry | `/etc/usrmanage/users` | Managed-user set |
| Sudoers | `/etc/sudoers.d/usrmanage` | `%wheel` → full sudo (password required) |
| Audit | `/var/log/usrmanage/audit.log` + syslog tag `usrmanage` | Operational events |
| rpcd | `/usr/libexec/rpcd/usrmanage` | ubus object `usrmanage` |
| LuCI view | `view/system/usrmanage` | System → User Management |

## Privilege boundary

```mermaid
flowchart TB
  subgraph untrusted [Callers]
    WebView[LuCI read ACL]
    WebManage[LuCI write ACL]
    ShellUser[Non-root shell]
    ShellRoot[Root shell]
  end
  subgraph boundary [Boundary]
    ACL[rpcd ACL]
    Rpcd[rpcd plugin]
    CLI[usrmanage CLI]
    Lock[exclusive flock]
  end
  subgraph core [Trusted core]
    Lib[usrmanage-lib]
    Reg[registry]
    Audit[audit log]
  end
  WebView --> ACL
  WebManage --> ACL
  ACL --> Rpcd --> CLI
  ShellUser -->|"protected reads fail"| CLI
  ShellRoot --> CLI
  CLI --> Lock --> Lib
  Lib --> Reg
  Lib --> Audit
```

## Roles

| Role | UNIX | App access |
|------|------|------------|
| readonly | UID ≥ 1000, not in `wheel` | View users and audit via the LuCI read ACL when web login is enabled |
| admin | in `wheel` + sudo | Full manage (LuCI write ACL / root CLI) |

**Admin = full root via sudo** by design (`%wheel ALL=(ALL:ALL) ALL`, no NOPASSWD).

## Managed set

Only users listed in the registry are managed. Mutators refuse unmanaged targets. Last-admin protection counts **managed** users currently in `wheel`.

If an add fails, rollback can purge a home created during that attempt. It preserves any home that was present when account creation began, including retained homes that Shadow's `useradd -m` accepts.

## Removal sequence

1. Policy checks (managed, not last admin, not system)
2. Revoke LuCI sessions + remove owned rpcd login (fail-closed; inside the tx snapshot)
3. Remove the registry entry inside the transaction
4. Lock account
5. Terminate user processes (best-effort)
6. Remove from `wheel`
7. Delete account with `userdel` or the manual fallback. Home removal requires `--purge-home`
8. Audit `remove` / `fail` / `denied`

## Package migrations

Owned LuCI ACL migrations run from scripts in `/etc/uci-defaults/`. OpenWrt keeps a script that exits nonzero for a later retry, even when `default_postinst()` reports successful package installation. Do not move this work into a package post-install hook to force failure.

Run `usrmanage doctor` after an upgrade. A `luci_migration_revoke` error means session cleanup is pending or its queue is inaccessible. Check `usrmanage audit` for `luci_login_migrate_observer` and `luci_login_migrate_revoke` failures. Once rpcd and ubus are healthy, let OpenWrt retry the retained defaults script at boot and run `usrmanage doctor` again.

## Passwords

- CLI: TTY or `--password-fd` (never argv)
- LuCI: password may traverse ubus JSON once → rpcd pipes to CLI `--password-fd 0`
- Never written to audit/syslog/errors
- Hardened deployments: HTTPS for LuCI (see [security.md](../security.md))

## Related

- [CLI and API](cli-and-api.md)
- [Threat model](../threat-model.md)
- [Security](../security.md)
- [Security audit ledger](../security-review.md)
