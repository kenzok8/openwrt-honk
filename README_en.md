<p align="center"><img src="docs/site/assets/logo.png" width="96" height="96" alt="Honk"></p>

<h1 align="center">openwrt-honk</h1>

<p align="center">All-in-one transparent proxy for OpenWrt / ImmortalWrt 25.12 (kernel 6.12+, 7-arch APK)<br><b>honk</b> core + <b>Doona</b> web UI + <b>luci-app-honk</b> admin interface</p>

<p align="center">English · <a href="README.md">中文</a></p>

<div align="center">
  <a href="https://github.com/kenzok8/openwrt-honk/releases"><img alt="Release" src="https://img.shields.io/github/v/release/kenzok8/openwrt-honk?style=flat-square&label=release"></a>
  <a href="https://github.com/kenzok8/openwrt-honk/releases"><img alt="Downloads" src="https://img.shields.io/github/downloads/kenzok8/openwrt-honk/total?style=flat-square&label=downloads"></a>
  <a href="https://github.com/kenzok8/openwrt-honk/commits/main"><img alt="Last commit" src="https://img.shields.io/github/last-commit/kenzok8/openwrt-honk/main?style=flat-square"></a>
  <a href="https://github.com/kenzok8/openwrt-honk/stargazers"><img alt="GitHub stars" src="https://img.shields.io/github/stars/kenzok8/openwrt-honk?style=flat-square"></a>
  <a href="https://github.com/kenzok8/openwrt-honk/issues?q=is%3Aissue+is%3Aclosed"><img alt="Closed issues" src="https://img.shields.io/github/issues-closed/kenzok8/openwrt-honk?style=flat-square"></a>
  <a href="https://github.com/kenzok8/openwrt-honk/blob/main/LICENSE"><img alt="License" src="https://img.shields.io/github/license/kenzok8/openwrt-honk?style=flat-square"></a>
</div>

## Screenshots

<table>
<tr>
<td align="center"><b>Overview</b><br><img width="420" src="https://raw.githubusercontent.com/kenzok8/kenzok8/main/screenshot/honk/honk-overview.png"></td>
<td align="center"><b>Configuration</b><br><img width="420" src="https://raw.githubusercontent.com/kenzok8/kenzok8/main/screenshot/honk/honk-configuration.png"></td>
</tr>
<tr>
<td align="center"><b>Maintenance</b><br><img width="420" src="https://raw.githubusercontent.com/kenzok8/kenzok8/main/screenshot/honk/honk-maintenance.png"></td>
<td align="center"><b>Doona core UI</b><br><img width="420" src="https://raw.githubusercontent.com/kenzok8/kenzok8/main/screenshot/honk/honk-doona.png"></td>
</tr>
</table>

## What is this

| Component | Description |
| :--- | :--- |
| **honk** | An eBPF-based transparent proxy core, a Rust rewrite in the style of dae. Traffic is split in kernel space, so direct traffic costs almost nothing — a good fit as the main proxy on a software router |
| **luci-app-honk** | LuCI admin interface: overview, configuration (subscriptions / pasted nodes / dae import), logs, maintenance (Geo data, package updates, config backup, system checks) |
| **Doona** | The core's built-in web UI, installed with the LuCI package to `/usr/share/doona`. Manages nodes, groups, routing, DNS and subscriptions without starting another service |

## Supported targets

| Architecture | Status |
| :--- | :--- |
| `x86_64` | Primary support (software routers) |
| `aarch64_cortex-a53` · `aarch64_cortex-a72` · `aarch64_cortex-a76` · `aarch64_generic` | Supported, ARM64 devices (including Raspberry Pi 5 and other a76 devices) |
| `arm_cortex-a7_neon-vfpv4` · `arm_cortex-a9` | Experimental: the 25.12 kernel meets 6.12, but upstream only ships x86_64 / aarch64, so these are cross-compiled from source and have not been verified on real hardware yet |

- The stable release requires **Linux 6.12+** and targets **OpenWrt / ImmortalWrt 25.12**, shipped as `.apk`; the install script checks the kernel first.
- **24.10** goes through the experimental Linux 6.6 lane, shipped as `.ipk`, kernel 6.6.40+ required — see below.
- Building your own firmware: kernel options, required modules and common build errors are covered in [Build firmware](https://kenzok8.github.io/openwrt-honk/build-firmware.html).

<details>
<summary><b>Experimental Linux 6.6 lane (24.10)</b></summary>

The compatible core is based on the [kernel-floor-6.6 branch of 6106757-lab/honk](https://github.com/6106757-lab/honk/tree/kernel-floor-6.6) and inherits that branch's features and limits. The branch is tracked daily and repackaged only when it moves; the pinned commit and a summary of the OpenWrt integration patches live in [ci/pins-linux66.env](ci/pins-linux66.env), independent of the stable lane.

- Minimum kernel `6.6.40`. Official OpenWrt 24.10.8 (kernel 6.6.144) has passed install, start/stop, reboot, upgrade and real-traffic verification; a successful build on other architectures does not mean they have been verified on hardware.
- The compatible package reuses the same LuCI and Doona; the overview page shows "Linux 6.6 experimental". It needs matching kernel modules plus BTF that is either built into the kernel or an external file matching `uname -r` exactly.
- Releases go out as a separate prerelease (tag follows the package version, e.g. `linux66-2026.11.18.1`) and `openwrt-feed/honk/24.10/<arch>/`, with the opkg index generated and signed by the aggregate workflow; `linux66.yml` tracks the upstream branch daily and builds and publishes on new commits; manual runs only publish when `publish` is checked.
- LuCI one-click upgrades stay within the same lane; cross-lane upgrades are rejected. Config backups cannot be restored across lanes (restore reports `incompatible_core_version`) — move the `node {}` blocks by hand when switching lanes.
- Known limits: UDP session capacity depends on the file-descriptor and memory budget (local testing with `nofile=4096` topped out around 168 sessions; packets drop at the cap and recover as idle sessions are reclaimed); without kprobe BPF in the kernel, UDP kernel-path observation degrades and external BTF cannot make up for it; a continuous rule-reload test in an AArch64 emulated environment showed brief UDP packet loss.

Local build (on a Linux x86_64 build machine):

```bash
CORE_LANE=linux66 CORE_ARCHS=x86_64 bash ci/build-core.sh
python3 ci/prepare-linux66-package.py
```

Core archives and compatibility info go to `artifacts/cache/` and `honk/generated-linux66-*`; the experimental package sources are prepared in `artifacts/linux66-package/`. Copy its `dl/` into the 24.10 SDK's `dl/`, then build `honk` and `luci-app-honk`. This flow is for local verification; no public release version has been assigned to it yet.

Before replacing or removing an experimental package, stop the service in LuCI and confirm it has stopped, then use the package manager.

</details>

## Install

```bash
wget -O - https://cdn.jsdelivr.net/gh/kenzok8/openwrt-honk@main/scripts/install.sh | ash
```

To upgrade, run the same command again. If downloads are slow, use another mirror: replace the final `ash` with `GH_PROXY=https://your-mirror/ ash`.

What gets installed:

- `honk` — honk-core binary + service scripts + default configuration
- `luci-app-honk` — LuCI interface + Chinese translation (built into the main package) + Doona assets
- Geo data comes from `v2ray-geoip` / `v2ray-geosite` and shares `/usr/share/v2ray/` across `honk`, Doona, `daede` and `HonkLoom` (single copy on flash); choose sources and run manual or scheduled updates from the Maintenance page (automatically disables core built-in auto-update to avoid conflicts)

### Uninstall

```bash
wget -O - https://cdn.jsdelivr.net/gh/kenzok8/openwrt-honk@main/scripts/uninstall.sh | ash
```

Config is kept by default; to delete it too, replace the final `ash` with `HONK_PURGE=1 ash`.

## Usage

Initialize the service under LuCI → Services → Honk, run the system check, then start it. The Doona UI only opens once the service is initialized, running, and the API is ready.

A fresh install uses a complete `/etc/honk/config.dae` with `global`, `experimental`, nodes, routing and DNS. The LAN, port and Clash API options on the overview page are only for first-time setup; after initialization, edit the configuration on the config page — starting and repairing never rebuild those fields from old UCI values.

Upgrades keep a modified main config and `system.dae`; users still referencing `system.dae` can preview the merge in the config editor and apply it only after confirming. In one edge case (package installed, setup completed, service never started), the old main config may be replaced by the package default — the `honk` package's upgrade hooks save the old config to `/etc/.honk-preupgrade/` first and write it back unchanged after confirming no core is running; a failed write-back rolls back and logs the error.

Write nodes and subscriptions directly into `/etc/honk/config.dae` (`node { label: 'share-link' }` or `subscription { tag: 'url' }`); they take effect after reloading Honk. Routing, DNS and subscriptions can also be managed in the Doona panel alone.

The Clash API secret lives in its own file, `/etc/honk/secrets.dae`, which the main config only includes. The core decides writability per file: if a file contains a `secret` field in a `native_api` / `clash_api` block (an empty value counts), the whole config becomes read-only to panels, and Doona cannot add subscriptions or nodes. Pasting a config that carries its own secret migrates it automatically, and the first start after an upgrade migrates once as well; the old file is kept at `/etc/honk/config-before-secrets.dae`.

> Management pages and APIs should only be used on a trusted LAN. If LuCI runs over unencrypted HTTP, login credentials and API traffic between the browser and the router have no transport encryption — never expose the admin pages to the internet.

## Dependencies

| Package | Description |
| :--- | :--- |
| `ca-bundle` | CA certificate bundle |
| `ip-full` | Full iproute2, used by the service scripts to bring interfaces up and down |
| `kmod-sched-core` / `kmod-sched-bpf` | eBPF traffic scheduling |
| `kmod-veth` | Virtual Ethernet devices |
| `kmod-nft-queue` | nftables queue |
| `v2ray-geoip` / `v2ray-geosite` | GeoIP / GeoSite routing data |
| `ubus` / `jsonfilter` / `jshn` | Service-script communication and JSON handling |
| `sqlite3-cli` | State database integrity checks |
| `usign` | Update manifest signature verification |
| `coreutils-stat` | File permission checks (`stat -c`) |
| `rpcd` / `luci-base` / `cgi-io` | LuCI runtime dependencies |

See `honk/Makefile` and `luci-app-honk/Makefile` for the full dependency lists.

## Kernel BTF

honk-core is built on CO-RE eBPF and cannot start without BTF. It looks in this order:

| Order | Location | Used by |
| :---: | :--- | :--- |
| 1 | The file set in `HONK_VMLINUX_BTF` | Manual override; if unreadable, startup is refused with no fallback |
| 2 | `/sys/kernel/btf/vmlinux` | Firmware with built-in BTF, e.g. ImmortalWrt |
| 3 | `/usr/lib/debug/boot/vmlinux` | Official OpenWrt, provided by [vmlinux-btf](https://github.com/kenzok8/vmlinux-btf) |

- **Usually automatic**: when neither 2 nor 3 exists, the install script adds the `vmlinux-btf` package for your kernel version.
- **Self-built / snapshot kernels**: no ready-made package; generate your own, see [Kernel & BTF](https://kenzok8.github.io/openwrt-honk/kernel.html) (Chinese).
- **External BTF limitation**: native UDP receive tracing degrades; everything else is unaffected.

## Build & release

- **Pinned inputs**: core and Doona commits and patch digests are locked in [`ci/pins.env`](ci/pins.env).
- **Auto-updates**: upstream is checked daily; a new version is built for all 7 architectures and published only if every build passes.
- **Local builds**: need Linux x86_64 and a case-sensitive filesystem.

```sh
bash scripts/check.sh   # static checks
ci/build-doona.sh       # build Doona
ci/build-core.sh        # cross-compile the core
```

For the toolchain and full flow, see [Build & release](https://kenzok8.github.io/openwrt-honk/development.html) (Chinese).

## Credits

- [honk](https://github.com/daeuniverse/honk) — eBPF transparent proxy core
- [doona](https://github.com/Zakkaus/doona) — core web UI

## License

Original integration files in this repo are GPL-3.0-only. The Honk core and Doona keep their upstream licenses and third-party notices, installed with the software under `/usr/share/licenses/`. Core and Doona commits, patch digests and the actual stage archive hashes are recorded in the provenance file generated at build time.
