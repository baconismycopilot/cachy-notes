# Letting the game wrapper stop services

The wrapper stops/starts system services as a normal user. That needs an
authorization rule, and it must not prompt — a password prompt inside a Steam
launch has no visible terminal, so the game just hangs.

There is **no systemd unit** that grants this. Stopping a unit you don't own is
an authorization question, and Linux answers it two ways: **sudo** (a sudoers
drop-in) or **polkit** (a rule file). Pick one.

`scripts/install-steam-game.sh` writes either one for you — `--auth sudoers`
(default) or `--auth polkit` — and validates the sudoers file with `visudo`
before installing it. The rest of this note is what it generates, for when you
want to do it by hand or check its work.

## Option 1: sudoers (default)

```bash
sudo visudo -f /etc/sudoers.d/gaming-services
```

Explicit per-service, which is what the installer generates:

```
yourusername ALL=(root) NOPASSWD: /usr/bin/systemctl stop ollama, /usr/bin/systemctl start ollama
yourusername ALL=(root) NOPASSWD: /usr/bin/systemctl stop ollama.service, /usr/bin/systemctl start ollama.service
```

Wildcard instead, if you would rather not maintain the list:

```
yourusername ALL=(root) NOPASSWD: /usr/bin/systemctl stop *, /usr/bin/systemctl start *
```

Notes:

- sudoers matches the **literal command line**, so the rule must match how the
  wrapper invokes it. Both spellings are listed because `stop ollama` and
  `stop ollama.service` are different command lines to sudo.
- Path must match exactly (`which systemctl` → `/usr/bin/systemctl`).
- Wildcard still can't `disable`, `mask`, or edit units.
- Test: `sudo -n systemctl stop ollama` — no password prompt = good. Use `-n`
  when testing, since that is how the wrapper calls it.

## Option 2: polkit

```
/etc/polkit-1/rules.d/49-gaming-services.rules
```

```javascript
polkit.addRule(function(action, subject) {
    var units = ["ollama.service"];
    if (action.id !== "org.freedesktop.systemd1.manage-units") return;
    if (subject.user !== "yourusername") return;
    if (units.indexOf(action.lookup("unit")) < 0) return;

    var verb = action.lookup("verb");
    if (verb === "start" || verb === "stop" || verb === "restart") {
        return polkit.Result.YES;
    }
});
```

With this in place the wrapper calls `systemctl stop ollama` directly, no sudo
at all — so the installer sets `PRIV=()` in the wrapper when you choose it.

Trade-offs against sudoers:

- Matches on the **unit name**, not a command string, so there is no
  `ollama` vs `ollama.service` spelling problem.
- Needs polkit ≥ 106 for JavaScript rules (anything current is fine).
- Fails closed and quietly: a typo means the wrapper's `systemctl stop` is
  denied rather than the whole thing erroring loudly. Check with
  `journalctl -u polkit`.

## Either way

- User services (`systemctl --user`) need no rule at all — you already own them.
- Only grant `start`/`stop` on the units you actually use. Neither option here
  gives away anything else.
