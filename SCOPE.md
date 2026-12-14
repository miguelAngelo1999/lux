# SCOPE — `lux`

## Owns
- Cross-platform desktop proxy client (Flutter UI + Go `lux-core` / `launcher` + macOS/Windows installers & Sparkle/WinSparkle appcasts).
- Local loopback HTTP/SOCKS proxy (`127.0.0.1:1090`) forwarding authenticated requests to house/cloud Squid (`:8082`), handling credential storage, OS proxy autoconfig, and client telemetry.
- Windows service/elevation fallback and network-reconnect resilience.

## Explicitly Does NOT Own
- Server-side Squid ACLs, `squid-lists`, `ufdbGuard`, or OpenSWG content/modesty filtering (`openswg`, `squid-lists`).
- House firewall / `nftables` or `mac_free` bypasses (`fleet-config`, `proxy-worker`).
- iOS/iPadOS WireGuard/IKEv2 profiles and MDM enrollment (`addigy-api-ops`, `nimbus-ikev2-ops`).
