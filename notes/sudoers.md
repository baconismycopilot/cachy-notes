# Passwordless systemctl for the game wrapper

The wrapper stops/starts system services as a normal user, so sudo must not
prompt for a password (a prompt hangs the game launch).

## Setup

```bash
sudo visudo -f /etc/sudoers.d/gaming-services
```

Wildcard rule (any system service, convenient):

```
yourusername ALL=(root) NOPASSWD: /usr/bin/systemctl stop *, /usr/bin/systemctl start *
```

Or explicit per-service (tighter):

```
yourusername ALL=(root) NOPASSWD: /usr/bin/systemctl stop ollama, /usr/bin/systemctl start ollama
```

## Notes

- Path must match exactly (`which systemctl` → `/usr/bin/systemctl`).
- Wildcard still can't `disable`, `mask`, or edit units.
- Test: `sudo systemctl stop ollama` — no password prompt = good.
- User services (`systemctl --user`) need no sudo at all.
