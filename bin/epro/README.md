# SlowDNS server by ePro Dev Team (HTTP Custom)

`slowdns-linux-amd64` is the SlowDNS server ePro Dev Team (the makers of
HTTP Custom) released for **HTTP Custom v8.1.5.942**: Telegram channel
`@ePro_Dev_Team`, post 173 (2026-11-26), file `slowdns-linux-amd64.tar.gz`.
HTTP Custom 8.x no longer connects to upstream dnstt (it stays at "DNSTT
connecting"); this server answers it, and it still takes upstream dnstt's
command line and key files (`-udp`, `-privkey-file`, `-gen-key`), so the
panel's keys and nameserver stay as they are.

| File | sha256 |
|------|--------|
| `slowdns-linux-amd64` | `4a455c89e219cc7d045beaf425f3870a023056bbe593aeb9be55f2f2948f98b7` |

Where it came from: Telegram files cannot be fetched without a Telegram
account, so this copy is the one KedaiVPN/dynamic bundled from that post
(commit `bba2c2d`, "update binary to HC v8.1.5.942 release", 2026-11-27,
same checksum pinned in its `slowdns.sh`). Its earlier copy of the
8.0.10.914 package matches the archive checksum KedaiVPN recorded for it.

It is closed source and UPX-packed (amd64 only). The panel therefore runs
it as a throwaway user (systemd `DynamicUser`) that cannot read the panel's
files; the private key reaches it as a systemd credential, and its only
privilege is binding udp/53 (`slowdns-setup`). arm64 servers keep upstream
dnstt (`bin/dnstt/`).

The checksum is pinned in `scripts/lib/common.sh` and `install.sh`
(`asset_sha256`); a file that does not match is never installed.
