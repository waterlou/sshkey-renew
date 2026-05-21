# sshkey-renew

Automate SSH key rotation across multiple servers with safety nets.

## Usage

### Interactive mode

```bash
./sshkey-renew.sh
```

### CLI-arg mode

```bash
./sshkey-renew.sh -k id_ed25519 -s user@host1 -s user@host2
./sshkey-renew.sh -k ~/.ssh/my_key -s "web1 web2 web3"
```

Options:

| Flag | Description |
|------|-------------|
| `-k, --key <key>` | SSH key to renew (filename in `~/.ssh/` or absolute path) |
| `-s, --server <host>` | Target server(s); can be repeated or space-separated |
| `-p, --passphrase <pw>` | Passphrase for the new key (⚠️ visible in `ps`). Auto-loads into ssh-agent. |
| `-o, --old-passphrase <pw>` | Passphrase for the old key. Temporarily decrypted for step 6. |
| `-y, --yes` | Non-interactive mode. Requires `-k`. Without `-s`, runs local-only. |
| `-h, --help` | Show help |

If `-k` or `-s` are omitted, the corresponding interactive prompts appear.
Leave the server prompt empty for local-only mode (rotate key locally, print
public key with manual deployment instructions).

Interactive 11-step workflow:

1. Select an existing SSH key from `~/.ssh/`
2. Enter one or more target servers (`user@host[:port]`)
3. Connectivity test — unreachable servers are skipped
4. Confirm you have contingency SSH sessions open
5. Old key renamed with timestamp, new key generated (ed25519, passphrase prompted)
6. Per server: remote `authorized_keys` backed up, old key removed, new key added
7. Access test with the new key
8. On failure: auto-restore backup; if that fails, print manual fix commands
9. Update ssh-agent (remove old key, add new key)
10. Remove remote backup files on confirmation
11. Report saved to `~/.ssh/renew-<timestamp>.log`

## Requirements

- Bash 4+
- `ssh`, `ssh-keygen`, `ssh-add`, `scp`
- `ssh-agent` (optional — agent update step is skipped if unavailable)

## Safety

- Local keys are **never deleted** — old key is renamed with a `.bak` timestamp suffix
- Remote `authorized_keys` is backed up before modification
- Automatic recovery restores the remote backup if the new key fails
- Manual recovery instructions printed if automation fails
