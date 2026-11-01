# NSA (Network Survey Assistant)

A small terminal UI around `nmap` ping sweeps. Scan a network, see which hosts are up, compare against the previous scan, and live-monitor selected hosts.

Only scan networks you own or are authorized to scan.

## Requirements

- Python 3
- [nmap](https://nmap.org) on your `PATH` (`sudo pacman -S nmap`, `sudo apt install nmap`, `brew install nmap`, ...)

## Setup

```sh
python3 -m venv env
source env/bin/activate        # fish: source env/bin/activate.fish
pip install -r requirements.txt
```

## Usage

```sh
python scanner.py [TARGET ...]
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
| **Main** | Enter the target, then select OK to scan. |
| **Scan** | Runs the scan and lists the hosts that are up. **Scan Again** rescans and saves a new file. **Show Diff** compares the latest scan with the previous one. **Live** monitors the hosts you ticked (Space) under *Discovered Hosts*. OK returns to Main. |
| **Diff** | Unified diff of the previous and current scan of the same target (`+` = new line, `-` = gone). |
| **Live** | Re-pings the selected hosts every second and shows up/down status. OK stops monitoring. |

Ctrl-C interrupts a scan that is still running.

### Scan files

Each scan is saved to `scans/<target>/scan_N.txt` in the directory you run from. There is one line per host, for example `192.168.1.10 [host up]`. Because each target has its own directory, diffs always compare scans of the same target. Delete the `scans/` directory to start fresh.
