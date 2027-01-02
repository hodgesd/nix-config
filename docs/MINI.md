# mini — updates, restarts and remote unlock

The mini runs unattended, but FileVault stops it at an unlock screen after
most restarts. Until someone unlocks it **and** logs in, the Hermes bridges,
Whisper, the bill mover and Tailscale are down. What it runs, and why there is
no auto-login: `hosts/darwin/mini/default.nix`.

Each command says which machine it runs on. `192.168.1.193` is the mini's LAN
address; it comes from DHCP, so check it in UniFi if nothing answers.

## Update macOS

Do it at the rack, and never the night before a trip: the restart can stop at
the unlock screen.

1. **mini**, System Settings → General → Software Update: **Beta Updates** is
   **Off**. Then install the update.
2. Log in and let it reach the desktop. The 27.3.1 update came back with the
   disk already unlocked, so Screen Sharing from a Mac on the LAN was enough.
   Don't count on that: be ready to type the password at the mini.
3. Run [the checks](#check-it-is-back). Tailscale can take several minutes to
   return after the login (about 6 on 2027-01-02, updating to 27.3.1).
4. **mini**, Software Update → ⓘ beside Automatic Updates: turn off installing
   macOS updates. The 27.3.1 update had switched it back on.

Automatic installs should stay off: one could restart the mini into the unlock
screen with nobody there. New macOS versions then only arrive when you do this.

## Restart without an update

On **mbp**. This restarts the mini right away and skips the FileVault screen
once. It does not log in, so the bridges stay down until you do:

```bash
ssh -t derrickhodges@mini sudo fdesetup authrestart
```

Then log in over Screen Sharing: `open vnc://derrickhodges@192.168.1.193` at
home, or steps 1, 3 and 4 below from away. Finish with
[the checks](#check-it-is-back).

## Unlock it remotely

**Not tested on a locked mini.** Try it at the rack before relying on it. On
2027-01-02 the jump and the tunnel worked from `mbp` with the mini already
unlocked.

Tailscale is not running yet at the unlock screen, so go through
`nixos-infra`, which is on the same LAN. macOS 26 and later can
[unlock FileVault over SSH](https://support.apple.com/guide/security/sec8447f5049/web)
when Remote Login is on, as it is here (`man apple_ssh_and_filevault`).

All on **mbp**:

1. Get past Tailscale's browser check, if it prints a link:
   ```bash
   ssh hodgesd@nixos-infra-1 true
   ```
2. Unlock the disk with the mini account's password. Keys don't work yet,
   because they are on the locked disk. It disconnects you once unlocked.
   ```bash
   ssh -J hodgesd@nixos-infra-1 -o HostKeyAlias=mini -o StrictHostKeyChecking=yes -o UserKnownHostsFile=~/.ssh/known_hosts derrickhodges@192.168.1.193
   ```
   The options make it refuse a machine that isn't the mini, because our SSH
   config skips that check for LAN addresses. If it refuses, don't type the
   password; use the KVM.
3. Wait a few minutes, then open a tunnel and leave it running:
   ```bash
   ssh -N -L 5901:192.168.1.193:5900 hodgesd@nixos-infra-1
   ```
4. In a second window, log in on the mini's screen. This is what starts
   Tailscale and the bridges; the SSH unlock alone does not.
   ```bash
   open vnc://derrickhodges@localhost:5901
   ```

If that fails, use the KVM. Its keyboard works at the mini's desktop; the
FileVault screen is not tested.

## Check it is back

On **mbp**. Expect `401` from both bridges (up, and asking for a token) and
`200` from the calendar check:

```bash
for p in 8321/mcp/ 8322/mcp/ 8322/healthz; do curl -s -o /dev/null -m 20 -w "$p %{http_code}\n" https://mini.jaguar-duckbill.ts.net:$p; done
```

- **`000`:** not reachable yet. Check that someone has logged in, then give
  Tailscale a few minutes.
- **`503` from `8322/healthz`:** the bridge can't read the calendar. macOS is
  probably waiting on a permission prompt on the mini's screen. See
  [phase-4.md](hermes/phase-4.md).

## Sharing settings

Set by hand in System Settings → General → Sharing; Nix does not manage them.

| Setting | Should be | Why |
|---|---|---|
| Remote Login | on | deploys, and the remote unlock above |
| Screen Sharing | on, only Derrick's account | macOS permission prompts can only be answered on screen |
| Remote Management | off | adds Apple Remote Desktop's port (3283), which nothing here uses |

Remote Login and Screen Sharing answer on the LAN as well as the tailnet.
