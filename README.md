# Windows 11 Toolbox

A read-only health report for a Windows 11 PC: one window, every card, no install and no admin rights.

Double-click the exe. In a few seconds you get the state of the machine: hardware, disks and volumes, battery health, memory, graphics, drivers with error codes, sensors, network adapters, DNS, live path and traffic, Wi-Fi detail, processes, and the event-log findings that explain what went wrong. Press "Save report" and you get a single HTML file you can send to someone.

## Download

Take `Win11Toolbox.exe` from [Releases](https://github.com/yehuda1988/win11-toolbox/releases/latest) and double-click it. Everything is inside: the window, the collector and the report writer. Nothing to install. The launcher keeps a small log, its WebView2 profile and any reports you save under `%LOCALAPPDATA%\Win11Toolbox`; it adds nothing to Program Files and changes no registry setting.

The binaries on the Releases page are built by GitHub Actions from this repository, and every release note carries the SHA256 of the exe it ships.

Prefer to run the source? Download the repository and run `Start.bat` (window) or `Start-CLI.bat` (console). That path needs PowerShell 5.1, which ships with Windows 11, and the WebView2 runtime, which also ships with Windows 11.

## What it checks

- **This PC**: model, serial, BIOS, uptime, install date, logged-on user, admin state.
- **Status by area**: a traffic-light summary of the subsystems below, so the problem area is visible before you read anything.
- **Collection problems**: any check that failed and why, instead of a silently empty card.
- **Volumes and physical disks**: size, free space, file system, health, bus, media type, and which disk each volume sits on. Volumes without a drive letter are hidden by default, with a switch in Settings.
- **CPU, motherboard and BIOS**: model, cores, clock, board, BIOS version and date.
- **Battery**: design capacity against current full charge, wear, cycle count, charge state.
- **Memory modules**: size, speed, manufacturer, part number, slot.
- **Graphics cards**: model, driver version and date, memory.
- **Devices with an error code**: the problem devices Windows itself flags, with the code in plain words.
- **Sensors**: temperatures and fan speeds when the machine exposes them.
- **Startup**: how long the last boot took, when Windows started, and the applications, services and drivers that delayed it, from the Windows boot performance log. That log needs admin rights to read; without them the card says so instead of guessing.
- **Network**: adapters, addresses, gateway, DNS servers, per-process connections and listening ports, live network traffic, and a Wi-Fi card with SSID, band, channel, signal, link speed, security and standard.
- **Live path**: continuous route checks to a target you choose, so a flapping link shows up as it happens, plus a full `tracert` on demand.
- **Speed test**: one button, download rate in Mbps, measured over ten seconds against Cloudflare. Nothing is sent to any account.
- **Reachability**: a checklist of world services (Google, YouTube, Facebook, Instagram, WhatsApp, Microsoft, Apple, Cloudflare, GitHub, Netflix, Telegram, TikTok) where you pick which ones to test and get reachable or no answer with a time.
- **Display**: resolution, refresh rate, scaling.
- **Processes**: top processes by CPU and memory.
- **Listening ports**: every TCP and UDP port the PC accepts connections on, the program that owns it, and whether it is reachable from the network or only from this PC.
- **Findings**: the plain-language summary of what looks wrong, including crashes and critical event-log entries from the window it states on the card.

## Read-only by design

The tool reads. It changes no setting, installs nothing, deletes nothing, and needs no administrator rights. Everything it collects goes into the report file you ask for. Every scan makes three short outbound checks on its own: a ping to the default gateway, a DNS lookup for www.microsoft.com, and a TCP connection to 1.1.1.1:443. The full route (tracert), the speed test and the reachability checklist only run when you start them. The speed test downloads up to 25 MB from Cloudflare's public speed endpoint (speed.cloudflare.com) and reports the download rate; the checklist opens a TCP connection to port 443 of the services you tick.

## Requirements

- Windows 11 (Windows 10 1809 or later also works)
- PowerShell 5.1, included in Windows
- WebView2 runtime, included in Windows 11
- No administrator rights

## Build from source

The exe is built by the GitHub Actions workflow in `.github/workflows/ci.yml` with `dotnet publish` on `build/src/Win11Toolbox.csproj`. The project embeds `Win11Toolbox.ps1` and `ui/index.html`, so the exe is a single self-contained file. Build it the same way locally with the .NET SDK 8; the result runs on the .NET Framework that ships with Windows.

`sample-report.html` in this repository is a report produced by the current code against mock data, so you can see the output without running anything.

## Command line

- `Win11Toolbox.exe` opens the window.
- `Win11Toolbox.exe /report` writes the HTML report without opening a window.
- `Start-CLI.bat` runs the collector in a console window.

## Privacy

The tool has no telemetry, no accounts, no cloud and no update channel. The report is written locally to the folder next to the exe, or wherever you point it, and it is yours to send or delete.

## License

MIT. See [LICENSE](LICENSE).
