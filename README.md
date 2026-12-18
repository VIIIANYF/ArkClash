<p align="center">
  <img src="docs/assets/readme-hero.webp" alt="ArkClash — Native HarmonyOS NEXT proxy client powered by mihomo and ArkUI, showcasing Dashboard, Tools, and Appearance screens" width="100%">
</p>

<p align="center">
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a>
</p>

<p align="center">
  <a href="https://github.com/VOD-Studio/ArkClash/actions/workflows/ci.yml"><img src="https://github.com/VOD-Studio/ArkClash/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="https://github.com/VOD-Studio/ArkClash/releases/latest"><img src="https://img.shields.io/github/v/release/VOD-Studio/ArkClash?label=release&color=0a59f7" alt="Latest Release"></a>
  <img src="https://img.shields.io/badge/HarmonyOS_NEXT-API_26%2B-111827" alt="HarmonyOS NEXT API 26+">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-GPL--3.0-0a59f7" alt="License: GPL-3.0"></a>
</p>

<p align="center">
  <a href="https://github.com/VOD-Studio/ArkClash/releases/latest">Download</a> ·
  <a href="#quick-start">Quick Start</a> ·
  <a href="#build-from-source">Build from Source</a> ·
  <a href="docs/usage.md">Usage Guide</a> ·
  <a href="docs/architecture.md">Architecture</a>
</p>

---

**ArkClash** is a native proxy client written from the ground up for **HarmonyOS NEXT** — an **ArkTS / ArkUI** frontend paired with the **[mihomo](https://github.com/MetaCubeX/mihomo)** core (Go, cross-compiled to `libclash.so`). With interaction design inspired by [FlClash](https://github.com/chen08209/FlClash), it is built to run faster, leaner, and steadier on real devices.

<table>
  <tr>
    <td width="33%" valign="top">
      <strong>Native Isolation</strong><br>
      The UI process stays strictly UI-only and never loads <code>libclash.so</code>. Core and TUN run inside a dedicated VPN process, exchanging data only through the mihomo controller and app sandbox files.
    </td>
    <td width="33%" valign="top">
      <strong>Light on Battery</strong><br>
      First frames render immediately from cached state while core status syncs asynchronously. Traffic, connections, and logs stream over WebSocket and unsubscribe whenever the page is hidden.
    </td>
    <td width="33%" valign="top">
      <strong>Self-Contained</strong><br>
      Subscriptions, share links, local YAML, Tailscale outbound, rule &amp; JS overrides, per-app allow/blocklists, home-screen service cards, and ZIP/WebDAV backups all live in one app.
    </td>
  </tr>
</table>

## Interface

<p align="center">
  <img src="docs/assets/readme-gallery.webp" alt="ArkClash interface overview: Dashboard, Tools, and Appearance screens" width="100%">
</p>

<p align="center">
  <sub><strong>01 Dashboard</strong> — Live throughput, mode switching, service health &amp; exit inspection · <strong>02 Tools</strong> — Connections, requests, DNS, keep-alive &amp; rules · <strong>03 Appearance</strong> — Light, dark, pure black OLED &amp; custom accents</sub>
</p>

## Features

| Area | Capabilities |
| :--- | :--- |
| **Connections & Nodes** | Select nodes and run latency tests once the core is ready, before starting the VPN · Independent node selection saved per profile · Tailscale outbound, MagicDNS, and exit nodes (long-press a Tailscale node under *Proxies* to sign in via browser) · Automatic reconnect after system process reclamation, connect-on-launch, and background keep-alive (Live View on phone/tablet; compute task preferred on PC / 2-in-1) |
| **Profiles & Rules** | Import via subscription URL, QR scan, album QR, `age`-encrypted subscription, node share links, or local Clash / mihomo YAML · Edit YAML inline or assemble custom profiles · Append rules, JavaScript overrides, local node library, rulesets, filter presets, and proxy group icons |
| **Observability** | Live upload/download rates, connection counters, exit IP lookup, connectivity checks, and app update checks on the Dashboard · Real-time connections, recent requests, DNS queries, and kernel logs under *Tools* · Enable *Proxy alerts* under *Tools → Run* to get notified when the proxy on Home fails a mihomo health check (off by default) |
| **System & Appearance** | Built-in MMDB and GEOSITE with custom download sources and auto-updates · VPN network settings and per-app allow/blocklists via the system app picker · Light, dark, pure black OLED, color styles, and custom accent colors · Local ZIP and WebDAV backup &amp; restore · Home-screen service cards for VPN control, LAN proxy, and cumulative traffic |

## Installation

> [!NOTE]
> Requires **HarmonyOS 7 (API 26) or newer on ARM64**. Builds are distributed through [GitHub Releases](https://github.com/VOD-Studio/ArkClash/releases/latest). Sign the release HAP with a debug profile matching the original bundle name, or rename the bundle ID and build with automatic signing in DevEco Studio.

| Package | Target | Notes |
| :--- | :--- | :--- |
| `ArkClash-<version>-ohos-arm64-unsigned.hap` | Phone / Universal | Sign with a matching bundle ID, certificate, and device debug profile (including `USE_FRAUD_APP_PICKER` and `KEEP_BACKGROUND_RUNNING_SYSTEM`). |
| `ArkClash-<version>-ohos-tablet-2in1-arm64-unsigned.hap` | Tablet / `2in1` | Omits the `phone` declaration and restricted ACL so it can be self-signed without restricted permissions. |

Verify downloads against the matching `SHA256SUMS` file in each release. See [Signing & Installation](docs/usage.md#安装发布包) for step-by-step instructions.

## Quick Start

1. **Authorize VPN** — Open ArkClash and grant the system VPN permission. If previously denied, tap **Start Core** on the *Proxies* tab to retry.
2. **Add a profile** — Open *Profiles*, tap **+** in the top-right corner to import a subscription, share link, or local YAML, then tap the profile card to activate it.
3. **Connect** — Return to *Dashboard* and tap the connect control. Once the status turns active, system traffic routes through the selected outbound mode.

**Home-screen service cards:** Long-press the ArkClash icon on the home screen to add **VPN Control**, **LAN Proxy** (shows the local proxy address for other devices), or **Network Traffic** (cumulative upload/download usage; tap refresh to update, tap the title to open live speeds). Authorize VPN and select a profile in the app first.

For subscriptions, overrides, and advanced tuning, see the [Usage Guide](docs/usage.md#配置与订阅).

## Build from Source

Requires **DevEco Studio** or **Command Line Tools** (HarmonyOS SDK API 26), **Go** (pinned in [`.go-version`](.go-version)), and **Python 3**. Set `HARMONYOS_TOOLS_HOME` when using Command Line Tools, and `OHOS_SDK` if pointing to a separate OpenHarmony SDK for core compilation.

To install on a phone, open the project in DevEco Studio and configure automatic signing under *File → Project Structure → Signing Configs* first (see the [Fork & Environment Setup Guide](docs/agents/fork-setup.md)).

```sh
make geodata   # Download Geo databases bundled into the HAP
make core      # Cross-compile the mihomo core (libclash.so)
make hap       # Package the HAP into dist/
make run       # Install and launch on a connected device
```

Default targets build the ARM64 universal package. Common overrides:

| Flag | Example | Purpose |
| :--- | :--- | :--- |
| `VARIANT=tablet-pc` | `make hap VARIANT=tablet-pc` | Build the tablet / PC (`2in1`) package without `phone` or restricted ACL |
| `ABI=x86_64` | `make core hap run ABI=x86_64` | Build and run for the x86_64 emulator ([notes](docs/adr/0014-x86-emulator-toolchain.md#验证与边界)) |

Run `make help` for the full list of targets.

## Device Verification

Core VPN setup and proxy forwarding are verified on a **HUAWEI Pura 70 Ultra (API 26)**. Public same-device comparison baselines for cold start time, 8-hour standby battery draw, new-connection latency, and 24-hour stability are not yet published.

- [Forwarding verification log](docs/adr/0013-runtime-host-process-evidence.md#验证)
- [Performance measurement methodology](docs/adr/0017-core-ready-without-vpn.md)

## Documentation

Most internal design documents are written in Chinese.

| Document | Contents |
| :--- | :--- |
| [Usage Guide](docs/usage.md) | Release signing, installation, profiles, subscriptions, and advanced settings |
| [Changelog](CHANGELOG.md) | Per-release features and fixes |
| [Architecture](docs/architecture.md) | Process boundaries, connection lifecycle, and directory layering |
| [ADRs](docs/adr/) | Architectural decisions and rationale |
| [CI / CD](docs/ci.md) | Workflows, signing secrets, and release pipeline |
| [AGENTS.md](AGENTS.md) | Engineering conventions shared by humans and AI agents |

## Contributing

Issues and pull requests are welcome — please read [CONTRIBUTING.md](CONTRIBUTING.md) first. Report security vulnerabilities privately following [SECURITY.md](SECURITY.md).

## Acknowledgments

- [mihomo](https://github.com/MetaCubeX/mihomo) — proxy core
- [FlClash v0.9.3](https://github.com/chen08209/FlClash/tree/be84736605527034689c95bf27828ff27d912c5e) — interaction design reference
- [sing-tun](https://github.com/SagerNet/sing-tun) &amp; [gVisor](https://github.com/google/gvisor) — TUN network stack
- [meta-rules-dat](https://github.com/MetaCubeX/meta-rules-dat) — bundled Geo data

## License & Disclaimer

Licensed under [GPL-3.0](LICENSE).

This project is intended solely for studying and researching networking technologies. Please comply with applicable local laws and regulations; users assume all responsibility for how this software is used.

## Star History

<a href="https://www.star-history.com/?repos=VOD-Studio%2FArkClash&type=date&legend=bottom-right">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=VOD-Studio/ArkClash&type=date&theme=dark&legend=bottom-right" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=VOD-Studio/ArkClash&type=date&legend=bottom-right" />
   <img alt="Star History Chart" src="https://api.star-history.com/chart?repos=VOD-Studio/ArkClash&type=date&legend=bottom-right" />
 </picture>
</a>
