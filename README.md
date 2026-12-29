# Torware

One-click Tor Bridge/Relay node setup and management tool with live TUI dashboard, WebTunnel bridge, Snowflake proxy, Lantern Unbounded proxy, Telegram proxy, and Telegram notifications.

[![Tests](https://github.com/SamNet-dev/torware/actions/workflows/test.yml/badge.svg)](https://github.com/SamNet-dev/torware/actions/workflows/test.yml)
![License](https://img.shields.io/badge/license-MIT-blue.svg)
![Platform](https://img.shields.io/badge/platform-Linux-green.svg)
![Tor](https://img.shields.io/badge/Tor-supported-purple.svg)

<p align="center">
  <a href="https://packetspan.com">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/SamNet-dev/SamNet-dev/main/assets/packetspan-dark.png">
      <img src="https://raw.githubusercontent.com/SamNet-dev/SamNet-dev/main/assets/packetspan-light.png" width="640" alt="PacketSpan: learn networking with free CCNA labs in your browser">
    </picture>
  </a>
  <br>
  <sub>From the maker of Torware: <a href="https://packetspan.com">packetspan.com</a> &nbsp;·&nbsp; <a href="https://packetspan.com/fa">نسخه فارسی</a></sub>
</p>

## Screenshots

| Main Menu | Live Dashboard | Settings |
|:---------:|:--------------:|:--------:|
| ![Main Menu](torware-mainmenu.png) | ![Live Stats](torware-livestats.png) | ![Settings](torware-settings.png) |

## Quick Install

```bash
curl -sL https://raw.githubusercontent.com/SamNet-dev/torware/main/torware.sh | sudo bash
```

That's it. The installer will:
- Detect your OS (Ubuntu, Debian, Fedora, CentOS, Arch, Alpine, etc.)
- Install Docker if not already present
- Walk you through an interactive setup wizard
- Start your Tor relay in Docker with auto-restart on boot

## Features

### Relay Types
- **Bridge (obfs4)** — Hidden entry point for censored users. IP not publicly listed. Safest option. *(Default)*
- **Bridge (WebTunnel)** — A bridge that looks like a normal HTTPS website. Often works where obfs4 is blocked. Needs a domain name.
- **Middle Relay** — Routes encrypted traffic within the Tor network. IP is publicly listed but no exit traffic.
- **Exit Relay** — Final hop to the internet. Requires understanding of legal implications. Full warning and confirmation during setup.

### WebTunnel Bridge
Some censors block everything that looks like random data, and with it obfs4. A [WebTunnel](https://community.torproject.org/relay/setup/webtunnel/) bridge hides inside a real HTTPS website:
- Runs alone or next to your other bridges and proxies (menu option `w`, or `torware webtunnel`)
- Needs a domain or subdomain whose DNS A record is the IP of your server, and the TCP ports 80 and 443
- Torware starts a small web server ([Caddy](https://caddyserver.com/)) that gets its certificate from Let's Encrypt by itself. Visitors are not logged.
- Visitors see your own pages if you put them in `/opt/torware/webtunnel/site`, and "404" otherwise. Only the secret path leads to the bridge.
- Already have a web server on port 443? Torware shows the lines to add to nginx.
- Tor can give the bridge to people who ask, or you keep it private and share the bridge line yourself
- Only for x86_64 servers: the Tor Project has no image for other CPUs yet

### Reachability Test
`torware reachable` tells you whether people can connect to your server. It connects to the public IP of your server through the Tor network, from three random places in the world, and tests every port that your setup needs. If one is closed, it says what to open. Each of these Tor exits sees one connection to your IP and port, like from any visitor. The test runs only when you start it.

### Live TUI Dashboard
Real-time terminal dashboard with 5-second refresh:
- Active circuits and connections
- Bandwidth (download/upload) with totals
- CPU and RAM usage of Torware and of the whole system
- Client countries (24-hour unique clients for bridges)
- Data cap usage (if configured)
- Snowflake proxy stats

### Snowflake WebRTC Proxy
Run a Snowflake proxy alongside your relay to help censored users connect via WebRTC:
- No port forwarding needed (WebRTC handles NAT traversal)
- Configurable CPU and memory limits
- Live connection and traffic stats on the dashboard
- Independent start/stop from the main relay

### Unbounded Proxy (Lantern)
Run Lantern's Unbounded volunteer WebRTC proxy to help censored users through a second circumvention network:
- Built from source automatically during setup (takes a few minutes the first time)
- Live and all-time connection tracking
- Independent management from the menu or CLI
- No port forwarding needed (WebRTC)

### Multi-Container Support
Run up to 5 Tor containers simultaneously:
- Each container gets unique ORPort and ControlPort
- Per-container bandwidth, relay type, and resource limits
- Different relay types per container. Do not run a bridge and a public relay on the same IP: the public listing gives the bridge away. Torware warns you about this.
- Two or more public relays are declared as one family (`MyFamily`), as Tor asks
- Add/remove containers from the management menu

### MTProxy (Telegram Proxy)
Run a Telegram proxy ([mtg](https://github.com/9seconds/mtg)) to help censored users access Telegram:
- FakeTLS obfuscation (traffic disguised as HTTPS)
- QR code and link generation for easy sharing
- Get the proxy details and QR code from your Telegram bot. The bot never sends proxy links as text, because Telegram bans bots for that.
- Configurable port, domain, CPU/memory limits
- Connection limits and geo-blocking options
- Host networking for reliable performance

### Telegram Notifications
- Setup wizard with guided BotFather integration
- Periodic status reports (configurable interval + start hour)
- Bot commands: `/tor_status`, `/tor_peers`, `/tor_uptime`, `/tor_containers`, `/tor_snowflake`, `/tor_unbounded`, `/tor_webtunnel`, `/tor_mtproxy`, `/tor_mtproxy_qr`, `/tor_start_N`, `/tor_stop_N`, `/tor_restart_N`, `/tor_help`
- Get the MTProxy details and QR code from the bot
- Alerts for high CPU, high RAM, all containers down, or zero connections
- Daily and weekly summary reports
- Only the chat that you confirm during setup can give commands
- The bot can also be used for commands only, without automatic messages
- Bot commands need `python3` (installed by the setup wizard)

### Background Traffic Tracker
- Reads traffic and connections from Tor's ControlPort every 30 seconds
- Countries come from Tor's own GeoIP database. No IP address is stored or sent anywhere.
- Traffic per country is an estimate: Tor only reports totals, which are divided by the number of connections
- Totals, hourly traffic and availability are kept on disk
- Runs as a systemd service (or OpenRC/SysVinit)

### Health Check & Doctor
`torware health` checks the relays and proxies:
- Docker daemon status
- Container state and restart count
- ControlPort connectivity and cookie authentication
- Data volume integrity
- Network mode verification
- Relay fingerprint validation
- Connection to the Tor network
- WebTunnel: website, certificate and the way to the bridge
- Snowflake, Unbounded and MTProxy containers and their metrics

`torware doctor` checks the whole system: disk, RAM, CPU, Docker, images, internet, DNS, open ports, settings file and backups.

### About & Learn
Built-in educational section covering:
- What is Tor and how it works
- Bridge, Middle, and Exit relay explanations
- Snowflake proxy details
- How Tor circuits work (with ASCII diagram)
- Dashboard metrics explained
- Legal and safety considerations
- Port forwarding guide for home users

## CLI Commands

```
torware start           Start everything (relays and proxies), apply changed settings
torware stop            Stop everything (relays and proxies)
torware restart         Recreate and start everything
torware update          Update Torware and its Docker images
torware status          Show relay and proxy status
torware dashboard       Open live TUI dashboard
torware stats           Open advanced statistics
torware peers           Show live connections by country
torware graphs          Traffic per hour, last 24 hours
torware logs            View container logs
torware health          Check the relays and proxies
torware doctor          Check the whole system (disk, Docker, network, ports)
torware reachable       Test from outside whether people can reach this server
torware fingerprint     Show relay fingerprint(s)
torware bridge-line     Show bridge line(s) for sharing
torware snowflake       Snowflake proxy status
torware unbounded       Unbounded proxy status
torware webtunnel       WebTunnel bridge status, settings and bridge line
torware mtproxy         MTProxy (Telegram) status, link and actions
torware backup          Backup Tor identity keys
torware restore         Restore from backup
torware uninstall       Remove Torware and containers
torware menu            Open interactive menu
torware help            Show help
torware version         Show version
```

Or just run `torware` with no arguments to open the interactive menu.

## Requirements

- **OS**: Linux (Ubuntu, Debian, Fedora, CentOS, RHEL, Arch, Alpine, openSUSE, Raspbian)
- **RAM**: 512 MB minimum (1 GB+ recommended for multiple containers)
- **Docker**: Installed automatically if not present
- **Ports**: 9001 TCP (ORPort), and for a bridge also 9100 TCP (obfs4). WebTunnel uses 80 and 443 TCP. They must be open in the firewall, and forwarded if behind NAT
- **Root**: Required for Docker and system service management

## Port Forwarding (Home Users)

If running from home behind a router, you must forward these ports:

| Port | Protocol | Purpose |
|------|----------|---------|
| 9001 | TCP | Tor ORPort |
| 9100 | TCP | obfs4 pluggable transport (bridges only) |
| 80, 443 | TCP | WebTunnel (only if enabled) |
| 8443 | TCP | MTProxy (only if enabled) |

Each further container uses the next number: container 2 has ORPort 9002 and obfs4 port 9101.

Log into your router (usually `192.168.1.1` or `10.0.0.1`), find **Port Forwarding**, and add these TCP forwards to your server's local IP. Then check them with `sudo torware reachable`.

Snowflake and Unbounded do **not** need port forwarding — WebRTC handles NAT traversal automatically.

## Docker Images

| Relay Type | Image |
|------------|-------|
| Bridge (obfs4) | `thetorproject/obfs4-bridge:0.26` |
| Bridge (WebTunnel) | `thetorproject/webtunnel-bridge:latest`, and `caddy:2.11.9-alpine` as web server |
| Middle/Exit Relay | `osminogin/tor-simple:0.4.9.18` |
| Snowflake Proxy | `thetorproject/snowflake-proxy:latest` |
| Unbounded Proxy | `torware/unbounded-widget:latest` (built from source) |
| MTProxy (Telegram) | `nineseconds/mtg:2.3.0` |

## File Structure

```
/opt/torware/
├── settings.conf              # Configuration
├── torware                    # Management script (symlinked to /usr/local/bin/torware)
├── torware-tracker.sh         # Background traffic tracker (generated)
├── torware-telegram.sh        # Telegram bot (generated, if set up)
├── mtproxy/config.toml        # MTProxy configuration (generated, if enabled)
├── webtunnel/                 # Web server of the WebTunnel bridge (if enabled)
│   ├── Caddyfile              # Generated
│   └── site/                  # Your own web pages (optional)
├── backups/                   # Tor identity key backups
├── relay_stats/               # Tracker data
│   ├── cumulative_data        # Country|InBytes|OutBytes (estimate)
│   ├── traffic_totals         # All traffic since installation
│   ├── bandwidth_history      # Traffic per hour
│   ├── uptime_log             # Running containers over time
│   └── tracker_snapshot       # Current connections per country
└── containers/                # Per-container torrc files
    ├── relay-1/torrc
    ├── relay-2/torrc
    └── ...
```

## Configuration

All settings are stored in `/opt/torware/settings.conf`. Change them in the menu, or edit the file and run `sudo torware start`: it recreates only the containers whose settings changed. Each line must look like `KEY='value'`. If a line cannot be read, Torware says which one and changes nothing.

Key settings:
- `RELAY_TYPE` — bridge, middle, or exit
- `NICKNAME` — your relay's nickname on the Tor network
- `CONTACT_INFO` — contact address. It is **published** with your relay, so use one that you can share
- `BANDWIDTH` — bandwidth rate limit (Mbit/s), -1 for unlimited
- `CONTAINER_COUNT` — number of Tor containers (1-5)
- `DATA_CAP_GB` — monthly data cap for each relay (GB, upload and download together), 0 for unlimited
- `SNOWFLAKE_ENABLED` — true/false
- `SNOWFLAKE_COUNT` — number of Snowflake proxies (1-2)
- `SNOWFLAKE_CPUS_N` / `SNOWFLAKE_MEMORY_N` — resource limits per Snowflake proxy
- `UNBOUNDED_ENABLED` — true/false
- `UNBOUNDED_CPUS` / `UNBOUNDED_MEMORY` — Unbounded resource limits
- `WEBTUNNEL_ENABLED` — true/false
- `WEBTUNNEL_DOMAIN` — domain that points to this server
- `WEBTUNNEL_PATH` — secret path of the bridge (made for you). It is part of the bridge line.
- `WEBTUNNEL_WEB` — `caddy` (Torware runs the web server) or `own` (yours passes the path to `WEBTUNNEL_PORT` on localhost, default 15000)
- `WEBTUNNEL_PUBLISH` — true: Tor gives the bridge to people who ask. false: only you share it.
- `WEBTUNNEL_CPUS` / `WEBTUNNEL_MEMORY` — WebTunnel resource limits
- `MTPROXY_ENABLED` — true/false
- `MTPROXY_PORT` — Telegram proxy port (default: 8443)
- `MTPROXY_DOMAIN` — FakeTLS domain (default: cloudflare.com)
- `MTPROXY_CPUS` / `MTPROXY_MEMORY` — MTProxy resource limits

Per-container overrides: `RELAY_TYPE_N`, `BANDWIDTH_N`, `ORPORT_N`, `PT_PORT_N`, `CPUS_N`, `MEMORY_N`, `EXIT_POLICY_N` (where N is the container index).

A container that changes between bridge and public relay gets a new identity, so that the old bridge cannot be linked to the public relay. The old keys are saved in `backups/`.

## Update

```bash
sudo torware update
```

This updates Torware and its Docker images. Settings, relay identities and statistics are kept. From v1.1 or older, run the install command again and choose **Update Torware**.

## Unattended Install

Without a terminal the installer asks nothing. A first install uses the defaults (one bridge and one Snowflake proxy); with `--force` on an installed system it keeps the current settings.

```bash
sudo bash torware.sh --force
```

## Uninstall

```bash
sudo torware uninstall
```

This will stop and remove containers, remove the services, volumes and configuration. You can keep the key backups.

## Contributing

Contributions are welcome. Please open an issue or pull request on GitHub.

Every change is tested by GitHub Actions on eight Linux versions, with the real Docker images, and with a real installation. Before you send a pull request, run the quick tests. They need no root and change nothing on your computer:

```bash
bash tests/unit.sh
```

## License

This project is licensed under the MIT License. See [LICENSE](LICENSE) for details.

## Changelog

### v1.2 — Reliability Update
New:
- **WebTunnel bridge** — A Tor bridge that looks like a normal HTTPS website, for places where obfs4 is blocked
- **Reachability test** — `torware reachable` connects to your server from outside and tells you which ports are closed
- **Safer Telegram messages** — The bot sends the MTProxy details and a QR code, and no proxy links, which can get a bot banned
- **Automatic tests** — Every change is tested on GitHub before you get it

A full audit of every function, with fixes all over the script. The most important ones:
- **Current Tor versions** — obfs4 bridge image 0.26, relay image 0.4.9.18 and mtg 2.3.0
- **Middle and exit relays** — Clean start on every host, `MyFamily` for relays of the same operator, checked exit policies
- **Clean shutdown** — Tor now gets the stop signal, so it saves its state and tells its peers
- **Start only what changed** — `torware start` recreates only containers whose settings or image changed. `torware stop` stops the proxies too.
- **MTProxy** — Is now started by the installer (it was only marked as enabled). Real FakeTLS domains, geo-blocking and secret changes work.
- **Settings file** — Written safely (a full disk cannot destroy it), and never reset when it contains a mistake
- **Backup & restore** — Damaged or wrong backups are refused. The current identity is saved before a restore, a change of type and the removal of a container.
- **Tracker** — Rewritten: correct totals after restarts, much less CPU, and it no longer stores IP addresses of peers. Files from older versions that contain them are deleted.
- **Telegram bot** — Rewritten: answers at once, works in groups, only for the confirmed chat, correct alerts and summaries
- **Dashboard** — No flicker, correct numbers, fits small terminals, always restores the terminal on exit
- **More new commands** — `torware doctor`, `torware graphs`, `torware update`
- **Correct exit codes** for scripts, and an unattended install

### v1.1 — Feature Patch
- **MTProxy (Telegram Proxy)** — Run an official Telegram proxy to help censored users access Telegram
  - FakeTLS obfuscation (traffic looks like HTTPS to cloudflare.com, google.com, etc.)
  - Host networking mode for reliable DNS resolution
  - Prometheus metrics for accurate traffic monitoring
  - QR code generation for easy sharing
  - Telegram bot integration: send proxy link & QR via `/tor_mtproxy` command
  - Menu option to send link via Telegram after setup or changes
  - Port change warnings (alerts when proxy URL changes)
  - Security settings: connection limits, geo-blocking by country
  - CLI command: `torware mtproxy`
  - Setup wizard integration (standalone or as add-on)
- **Lantern Unbounded Proxy** — Run Lantern's Unbounded volunteer WebRTC proxy alongside your relay to help censored users access the internet through a second censorship-circumvention network
  - Built from source during Docker image creation (pinned to production-compatible commit)
  - Live and all-time connection tracking on the dashboard
  - Full menu management: start, stop, restart, disable, change resources, remove
  - Telegram bot command: `/tor_unbounded`
  - CLI command: `torware unbounded`
  - Health check integration
  - Setup wizard integration (standalone or as add-on to any relay type)
  - About & Learn section explaining Unbounded/Lantern
- **Docker images pinned** — Relay and MTProxy images use specific version tags for reproducibility
- **Security improvements**
  - Sanitized settings file loading (explicit parsing instead of bash source)
  - Bash 4.2+ requirement for safer variable handling
  - Health checks for all containers (Tor relays, Snowflake, Unbounded, MTProxy)
- **Structured JSON logging** — Optional JSON log format for integration with log aggregators (`LOG_FORMAT=json`)
- **Centralized configuration** — New CONFIG array for cleaner state management
- **Dashboard optimizations**
  - Parallel data fetching for faster refresh
  - All graphs limited to top 5 for better screen fit
  - MTProxy stats integrated into all dashboard views
- **Compact advanced stats** — Merged upload/download country tables into a single combined traffic table
- **Container details alignment** — Fixed table alignment when container names are long
- **View Logs** menu now includes Unbounded and MTProxy containers

### v1.0.1 — Feature Patch
- Fixed dashboard uptime showing N/A
- Added Snowflake traffic to dashboard totals
- Capped Snowflake CPU limit to available cores
- Increased relay startup check to 3 retries (15s total)
- Fixed bridge line fingerprint replacement and PT port
- Fixed bridge line parsing skipping blank lines
- Fixed startup false failure, live map overflow
- Added Snowflake advanced stats section

### v1.0.0
- Initial release with Bridge, Middle, and Exit relay support
- Live TUI dashboard with 5-second refresh
- Snowflake WebRTC proxy support
- Multi-container support (up to 5)
- Telegram bot notifications and commands
- Background traffic tracker with country-level stats
- Health check
- Built-in About & Learn educational section
- CLI commands for all operations
- Auto-install on Ubuntu, Debian, Fedora, CentOS, Arch, Alpine, and more

## Acknowledgments

- [The Tor Project](https://www.torproject.org/) for building and maintaining the Tor network
- [Snowflake](https://snowflake.torproject.org/) for the WebRTC pluggable transport
- [WebTunnel](https://gitlab.torproject.org/tpo/anti-censorship/pluggable-transports/webtunnel) for the HTTPS pluggable transport
- [Lantern](https://lantern.io/) for the Unbounded censorship-circumvention proxy
- All Tor relay operators who keep the network running

---

<div dir="rtl">

## فارسی

### تورویر (Torware) چیست؟

تورویر یک ابزار خط فرمان برای راه‌اندازی و مدیریت نودهای شبکه تور (Tor) است. با یک دستور ساده، می‌توانید یک بریج (Bridge)، رله میانی (Middle Relay) یا رله خروجی (Exit Relay) تور را روی سرور خود راه‌اندازی کنید.

### نصب سریع

<div dir="ltr">

```bash
curl -sL https://raw.githubusercontent.com/SamNet-dev/torware/main/torware.sh | sudo bash
```

</div>

### انواع رله

- **بریج (Bridge)** — نقطه ورود مخفی برای کاربرانی که در کشورهای سانسورشده هستند. آدرس IP شما عمومی نمی‌شود. **امن‌ترین گزینه.** (پیش‌فرض)
- **بریج وب‌تانل (WebTunnel)** — بریجی که شبیه یک وب‌سایت معمولی HTTPS است و اغلب جایی که obfs4 مسدود است هم کار می‌کند. به یک دامنه نیاز دارد.
- **رله میانی (Middle Relay)** — ترافیک رمزنگاری‌شده را در شبکه تور مسیریابی می‌کند. آدرس IP شما عمومی است اما ترافیک خروجی ندارید.
- **رله خروجی (Exit Relay)** — آخرین گام به اینترنت. نیاز به درک مسائل حقوقی دارد.

### ویژگی‌ها

- **داشبورد زنده** — نمایش لحظه‌ای مدارها، پهنای باند، مصرف CPU/RAM و کشور کاربران
- **پروکسی اسنوفلیک (Snowflake)** — کمک به کاربران سانسورشده از طریق WebRTC بدون نیاز به Port Forwarding
- **پروکسی آنباندد (Unbounded/Lantern)** — اجرای پروکسی داوطلبانه لنترن برای کمک به کاربران سانسورشده از طریق شبکه دوم ضد سانسور
- **پروکسی MTProxy (تلگرام)** — اجرای پروکسی تلگرام (mtg) برای کمک به کاربران سانسورشده برای دسترسی به تلگرام
  - پنهان‌سازی FakeTLS (ترافیک شبیه HTTPS به نظر می‌رسد)
  - تولید QR کد و لینک برای اشتراک‌گذاری آسان
  - دریافت مشخصات پروکسی و QR کد از ربات تلگرام. ربات هیچ‌وقت لینک پروکسی را به صورت متن نمی‌فرستد، چون تلگرام چنین ربات‌هایی را مسدود می‌کند
- **بریج وب‌تانل (WebTunnel)** — بریج داخل یک وب‌سایت واقعی HTTPS پنهان می‌شود (گزینه `w` در منو یا دستور `torware webtunnel`)
  - یک دامنه یا زیردامنه لازم است که به IP سرور شما اشاره کند، و پورت‌های 80 و 443 TCP
  - گواهی HTTPS به صورت خودکار از Let's Encrypt گرفته می‌شود
  - صفحات وب خودتان را در `/opt/torware/webtunnel/site` بگذارید تا وب‌سایت واقعی به نظر برسد
  - فقط برای سرورهای x86_64
- **تست دسترسی از بیرون** — دستور `torware reachable` از طریق شبکه تور به سرور شما وصل می‌شود و می‌گوید کدام پورت‌ها بسته هستند
- **چند کانتینر** — تا ۵ کانتینر تور همزمان با انواع مختلف رله
- **اعلان‌های تلگرام** — گزارش وضعیت خودکار و دستورات ربات
- **بررسی سلامت** — دستور `torware health` رله‌ها و پروکسی‌ها را بررسی می‌کند و `torware doctor` کل سیستم را
- **آموزش داخلی** — توضیح کامل شبکه تور، انواع رله‌ها و مسائل حقوقی

### پیش‌نیازها

- **سیستم‌عامل**: لینوکس (اوبونتو، دبیان، فدورا، سنت‌اواس، آرچ، آلپاین و...)
- **رم**: حداقل ۵۱۲ مگابایت (۱ گیگابایت یا بیشتر توصیه می‌شود)
- **داکر**: در صورت نبودن، به صورت خودکار نصب می‌شود
- **پورت‌ها**: 9001 TCP و برای بریج 9100 TCP — باید در فایروال باز باشند و اگر پشت NAT هستید باید Port Forward کنید

### Port Forwarding (کاربران خانگی)

اگر از خانه و پشت روتر اجرا می‌کنید، باید این پورت‌ها را Forward کنید:

| پورت | پروتکل | کاربرد |
|------|---------|--------|
| 9001 | TCP | پورت اصلی تور (ORPort) |
| 9100 | TCP | انتقال obfs4 (فقط برای بریج) |
| 80, 443 | TCP | وب‌تانل (فقط اگر فعال باشد) |
| 8443 | TCP | پروکسی MTProxy (فقط اگر فعال باشد) |

وارد تنظیمات روتر شوید (معمولا `192.168.1.1` یا `10.0.0.1`)، بخش **Port Forwarding** را پیدا کنید و این پورت‌های TCP را به IP محلی سرور خود Forward کنید. سپس با دستور `sudo torware reachable` آن‌ها را آزمایش کنید.

اسنوفلیک نیازی به Port Forwarding **ندارد** — WebRTC به صورت خودکار از NAT عبور می‌کند.

### خط بریج (Bridge Line)

بعد از راه‌اندازی، خط بریج شما ممکن است چند ساعت تا ۱-۲ روز طول بکشد تا در دسترس قرار بگیرد. تور باید مراحل زیر را طی کند:
1. بوت‌استرپ کامل و تست دسترسی ORPort
2. انتشار توصیفگر به مرجع بریج
3. اضافه شدن به BridgeDB برای توزیع

می‌توانید پیشرفت را با گزینه **Health Check** (شماره ۸ در منو) بررسی کنید.

### چرا بریج اجرا کنیم؟

میلیون‌ها نفر در کشورهایی مانند ایران، چین، روسیه و بسیاری دیگر از کشورها، به دلیل سانسور اینترنت قادر به دسترسی آزاد به اطلاعات نیستند. با اجرای یک بریج تور، شما به این افراد کمک می‌کنید تا:

- به اینترنت آزاد دسترسی پیدا کنند
- اخبار واقعی را بخوانند
- با خانواده و دوستان خود در خارج از کشور ارتباط برقرار کنند
- از حریم خصوصی خود محافظت کنند

**هر بریج مهم است.** حتی یک بریج کوچک با پهنای باند محدود می‌تواند به ده‌ها نفر کمک کند.

### به‌روزرسانی

<div dir="ltr">

```bash
sudo torware update
```

</div>

تنظیمات، هویت رله‌ها و آمار حفظ می‌شوند. اگر نسخه ۱.۱ یا قدیمی‌تر دارید، دستور نصب را دوباره اجرا کنید و گزینه **Update Torware** را انتخاب کنید.

### تاریخچه تغییرات

#### نسخه ۱.۲ — به‌روزرسانی پایداری
- **بریج وب‌تانل (WebTunnel)** — بریج توری که شبیه یک وب‌سایت معمولی HTTPS است، برای جاهایی که obfs4 مسدود است
- **تست دسترسی از بیرون** — دستور `torware reachable` می‌گوید آیا کاربران می‌توانند به سرور شما وصل شوند
- **پیام‌های امن‌تر تلگرام** — ربات به جای لینک پروکسی، مشخصات و QR کد می‌فرستد تا مسدود نشود
- **آزمایش خودکار** — هر تغییر در گیت‌هاب به صورت خودکار آزمایش می‌شود
- بررسی کامل همه توابع اسکریپت و رفع خطاها
- نسخه‌های جدید تور: ایمیج بریج 0.26، ایمیج رله 0.4.9.18 و mtg 2.3.0
- پروکسی MTProxy اکنون هنگام نصب واقعا اجرا می‌شود
- دستور `torware start` فقط کانتینرهایی را که تنظیماتشان تغییر کرده دوباره می‌سازد و `torware stop` پروکسی‌ها را هم متوقف می‌کند
- فایل تنظیمات دیگر با پر شدن دیسک یا اشتباه در آن از بین نمی‌رود
- پشتیبان‌گیری و بازیابی امن‌تر کلیدها
- ردیاب ترافیک بازنویسی شد و دیگر آدرس IP کاربران را ذخیره نمی‌کند
- ربات تلگرام بازنویسی شد: پاسخ فوری و فقط برای گفتگوی تاییدشده
- داشبورد بدون پرش تصویر و مناسب برای ترمینال‌های کوچک
- دستورات جدید: `torware doctor`، `torware graphs` و `torware update`

#### نسخه ۱.۱ — وصله ویژگی
- **پروکسی MTProxy (تلگرام)** — اجرای پروکسی رسمی تلگرام برای کمک به کاربران سانسورشده
  - پنهان‌سازی FakeTLS (ترافیک شبیه HTTPS به cloudflare.com یا google.com به نظر می‌رسد)
  - حالت شبکه host برای رفع مشکلات DNS
  - متریک‌های Prometheus برای نظارت دقیق ترافیک
  - تولید QR کد برای اشتراک‌گذاری آسان
  - ارسال لینک و QR کد از طریق ربات تلگرام با دستور `/tor_mtproxy`
  - هشدار هنگام تغییر پورت (اطلاع‌رسانی تغییر URL پروکسی)
  - تنظیمات امنیتی: محدودیت اتصال، مسدودسازی جغرافیایی
  - دستور خط فرمان: `torware mtproxy`
- **پروکسی آنباندد (Unbounded/Lantern)** — اجرای پروکسی داوطلبانه WebRTC لنترن در کنار رله تور برای کمک به کاربران سانسورشده از طریق شبکه دوم ضد سانسور
  - ساخت از سورس‌کد هنگام ایجاد ایمیج داکر (قفل شده روی کامیت سازگار با سرور اصلی)
  - نمایش اتصالات زنده و کل اتصالات در داشبورد
  - مدیریت کامل از منو: شروع، توقف، ری‌استارت، غیرفعال‌سازی، تغییر منابع، حذف
  - دستور ربات تلگرام: `/tor_unbounded`
  - دستور خط فرمان: `torware unbounded`
- **قفل نسخه ایمیج‌های داکر** — همه ایمیج‌ها از تگ نسخه خاص استفاده می‌کنند (بدون `:latest`)
- **بهبودهای امنیتی**
  - بارگذاری امن فایل تنظیمات (پارس صریح به جای source بش)
  - نیاز به بش ۴.۲ به بالا برای مدیریت امن متغیرها
  - بررسی سلامت برای همه کانتینرها
- **لاگ JSON ساختاریافته** — فرمت اختیاری JSON برای یکپارچه‌سازی با سیستم‌های جمع‌آوری لاگ
- **بهینه‌سازی داشبورد**
  - واکشی موازی داده‌ها برای بازخوانی سریع‌تر
  - محدود شدن نمودارها به ۵ مورد برتر
  - یکپارچه‌سازی آمار MTProxy در تمام نماها
- **فشرده‌سازی آمار پیشرفته** — ادغام جداول آپلود/دانلود کشورها در یک جدول واحد
- **منوی مشاهده لاگ** شامل کانتینر آنباندد و MTProxy

#### نسخه ۱.۰.۱ — وصله ویژگی
- رفع نمایش N/A برای آپتایم در داشبورد
- اضافه شدن ترافیک اسنوفلیک به مجموع داشبورد
- محدود شدن CPU اسنوفلیک به هسته‌های موجود
- افزایش تلاش بررسی راه‌اندازی رله به ۳ بار (۱۵ ثانیه)
- رفع خط بریج: جایگزینی فینگرپرینت و استفاده از پورت PT
- رفع پارس خط بریج: رد کردن خطوط خالی
- رفع خطای نادرست شروع، سرریز نقشه زنده
- اضافه شدن بخش آمار پیشرفته اسنوفلیک

#### نسخه ۱.۰.۰
- انتشار اولیه با پشتیبانی از بریج، رله میانی و رله خروجی
- داشبورد زنده TUI با بازخوانی ۵ ثانیه‌ای
- پشتیبانی از پروکسی اسنوفلیک WebRTC
- پشتیبانی از چند کانتینر (تا ۵)
- اعلان‌ها و دستورات ربات تلگرام
- ردیاب ترافیک پس‌زمینه با آمار سطح کشور
- بررسی سلامت
- بخش آموزشی داخلی
- دستورات خط فرمان برای تمام عملیات
- نصب خودکار روی اوبونتو، دبیان، فدورا، سنت‌اواس، آرچ، آلپاین و بیشتر

### مجوز

این پروژه تحت مجوز MIT منتشر شده است. فایل [LICENSE](LICENSE) را ببینید.

</div>
## 💖 Support

If this project helps you, consider supporting continued development:

**[samnet.dev/donate](https://www.samnet.dev/donate/)**

