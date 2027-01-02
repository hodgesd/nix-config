# KVM access policy (Tailscale)

**Status: live since 2027-01-02.** The policy lives in the
[admin console](https://login.tailscale.com/admin/acls); nothing in this repo
deploys it, so change both together.

The rack's KVM is a keyboard and screen on every machine in it, so only the
phone, the iPad and the Macs (`mbp`, `m5`, `mini`, `air`) should be able to open
it. Everything else on the tailnet keeps the access it has today.

This covers the tailnet only. Access over the LAN is up to the UniFi firewall.

## Policy

Replace the `*_IP` placeholders with Tailscale IPv4 addresses
(`tailscale status`).

```jsonc
{
  "tagOwners": {
    // Merge into the existing tagOwners.
    "tag:kvm": ["autogroup:admin"],
  },

  "hosts": {
    // The only devices that may open the KVM. Use each one's Tailscale IPv4.
    "kvm-phone": "PHONE_IP",
    "kvm-ipad":  "IPAD_IP",
    "kvm-mbp":   "MBP_IP",
    "kvm-m5":    "M5_IP",
    "kvm-mini":  "MINI_IP",
    "kvm-air":   "AIR_IP",
  },

  // Replaces the allow-all rule. Rules only ever add access, so leaving the
  // old rule in place would make these two do nothing.
  "grants": [
    {
      // Everything except the KVM keeps the access it has today. tag:kvm is
      // missing from src on purpose: a compromised KVM can't start a
      // connection to anything else on the tailnet.
      // A new tag reaches nothing until it is added to both lists.
      "src": [
        "autogroup:member", "tag:homelab", "tag:infra", "tag:podcast",
        "192.168.8.0/24", // behind the travel router
      ],
      "dst": [
        "autogroup:member", "tag:homelab", "tag:infra", "tag:podcast",
        "192.168.8.0/24",
        "autogroup:internet", // the nixos-infra exit node
      ],
      "ip": ["*"],
    },
    {
      // The KVM is a keyboard and screen on every machine in the rack.
      // kvm-mini also lets in the T3 agent that runs on the mini.
      "src": ["kvm-phone", "kvm-ipad", "kvm-mbp", "kvm-m5", "kvm-mini", "kvm-air"],
      "dst": ["tag:kvm"],
      "ip":  ["*"],
    },
  ],

  // Checked on every save: the console rejects a policy that fails one.
  "tests": [
    {"src": "kvm-phone", "accept": ["tag:kvm:443", "tag:homelab:443", "tag:podcast:443"]},
    {"src": "kvm-ipad",  "accept": ["tag:kvm:443"]},
    {"src": "kvm-mbp",   "accept": ["tag:kvm:443", "tag:homelab:22"]},
    {"src": "kvm-m5",    "accept": ["tag:kvm:443"]},
    {"src": "kvm-mini",  "accept": ["tag:kvm:443"]},
    {"src": "kvm-air",   "accept": ["tag:kvm:443"]},
    // nixos-infra and its sidecars: Hermes runs there.
    {"src": "tag:homelab", "accept": ["kvm-m5:11434"], "deny": ["tag:kvm:443", "tag:kvm:22"]},
    {"src": "tag:podcast", "deny": ["tag:kvm:443"]},
    // t3-code: agents run there.
    {"src": "T3CODE_IP", "accept": ["tag:homelab:443", "kvm-mbp:22"], "deny": ["tag:kvm:443", "tag:kvm:22"]},
    {"src": "tag:kvm",   "deny": ["kvm-mbp:22", "tag:homelab:443"]},
  ],
}
```

## Apply from scratch

Do this at `mbp` or `m5`, with the KVM open in a tab.

1. Copy the current policy somewhere safe.
2. Sign `air` back in to Tailscale first if its login has expired, then use the
   address it shows.
3. Merge in `tagOwners` and `hosts`, then save.
4. Machines → `glkvm` → Edit ACL tags → `tag:kvm`. It should still open.
5. Replace the allow-all rule (an `acls` or `grants` entry with `*` for source
   and destination) with the two grants, add `tests`, then save. Leave `ssh`,
   `nodeAttrs` and the other tags alone. If the policy has narrower rules
   too, check that none of them reaches the KVM.

## Check

- From the phone on cellular: the KVM opens and shows video.
- From `t3-code` and `nixos-infra`: `nc -zvw3 glkvm 443` times out.
- Gatus stays green, and the podcast feed still loads.

If one of the allowed devices is re-added to the tailnet, it gets a new
address and loses the KVM until `hosts` is updated.

## Undo

Put the saved policy back. The KVM can keep its tag.
