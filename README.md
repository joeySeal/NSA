# NSA (Network Survey Assistant)

A small terminal UI around `nmap` ping sweeps. Scan a network, see which hosts are up, compare against the previous scan, and live-monitor selected hosts. It also checks the network of the machine it runs on: links, gateway, internet, DNS, HTTPS and Tailscale.

Only scan networks you own or are authorized to scan.

## Requirements

- Python 3
- [nmap](https://nmap.org) on your `PATH` (`sudo pacman -S nmap`, `sudo apt install nmap`, `brew install nmap`, ...)
- For the network check: Linux with bash, `ip`, `ping`, `curl` and `getent`. It also uses `dig`, `resolvectl`, `iw`, `tailscale` and `jq` if present.

## Setup

```sh
python3 -m venv env
source env/bin/activate        # fish: source env/bin/activate.fish
pip install -r requirements.txt
```

To get the `nsa` command, link it into a directory on your `PATH`. It uses the `env/` above if it exists:

```sh
ln -s "$PWD/nsa" ~/.local/bin/nsa
```

## Usage

```sh
nsa [TARGET ...]        # or: python scanner.py [TARGET ...]
nsa check [NAME ...]    # network check only, without the UI
```

`TARGET` is anything nmap accepts: an IP, a range (`10.0.0.1-50`), a CIDR block (`192.168.1.0/24`) or several of these separated by spaces. If you leave it out, type it into the Target field instead.

Running as root gives more accurate results, because nmap can then use ARP/ICMP instead of TCP connect probes:

```sh
sudo env/bin/python scanner.py 192.168.1.0/24
```

### Screens

Move between widgets with Tab or the arrow keys and press Enter to activate. Select **OK** to leave a screen.

| Screen | What it does |
| --- | --- |
| **Main** | Enter the target, then select OK to scan. **Network Check** checks this machine's own network. |
| **Network Check** | Runs the checks in order. The first layer that fails is usually the cause. **Run Again** repeats them. OK returns to Main. |
| **Scan** | Runs the scan and lists the hosts that are up. **Scan Again** rescans and saves a new file. **Show Diff** compares the latest scan with the previous one. **Live** monitors the hosts you ticked (Space) under *Discovered Hosts*. OK returns to Main. |
| **Diff** | Unified diff of the previous and current scan of the same target (`+` = new line, `-` = gone). |
| **Live** | Re-pings the selected hosts every second and shows up/down status. OK stops monitoring. |

Ctrl-C interrupts a scan that is still running.

### Network check

`nsa check` is read-only and needs no root. Each `NAME` is one more name to resolve. It exits with 0 if nothing failed (warnings are allowed), 1 if a check failed and 2 for wrong usage.

### Scan files

Each scan is saved to `scans/<target>/scan_N.txt` in the directory you run from. There is one line per host, for example `192.168.1.10 [host up]`. Because each target has its own directory, diffs always compare scans of the same target. Delete the `scans/` directory to start fresh.
