"""
NSA (Network Survey Assistant) - a terminal UI around nmap ping sweeps.

See README.md for setup and usage.
"""

import datetime
import difflib
import glob
import os
import re
import shutil
import subprocess
import sys
import threading

import npyscreen

SCAN_DIR = 'scans'


class ScanError(Exception):
    pass


def parse_targets(target):
    """Split a target string into nmap arguments, refusing anything that looks like an nmap option."""
    targets = target.split()
    if not targets:
        raise ScanError("No target given")
    for t in targets:
        if t.startswith('-'):
            raise ScanError(f"Invalid target: {t}")
    return targets


def ping_sweep(targets):
    """Run `nmap -sn -n -v` on targets and return one line per host: '<ip> [host up]' or '<ip> [host down]'."""
    proc = subprocess.run(['nmap', '-sn', '-n', '-v', *targets], capture_output=True, text=True)
    if proc.returncode != 0:
        raise ScanError(proc.stderr.strip() or f"nmap exited with code {proc.returncode}")
    hosts = []
    for line in proc.stdout.splitlines():
        if line.startswith('Nmap scan report for '):
            hosts.append(line[len('Nmap scan report for '):])
        elif line.startswith('Host is up') and hosts:
            hosts[-1] += ' [host up]'
    if not hosts and proc.stderr.strip():
        # e.g. "Failed to resolve ..." - nmap still exits 0 in this case
        raise ScanError(proc.stderr.strip())
    return hosts


def up_hosts(hosts):
    return [line.split(' ')[0] for line in hosts if line.endswith('[host up]')]


def scan_dir_for(target):
    """Each target gets its own directory so diffs never compare scans of different targets."""
    safe = re.sub(r'[^A-Za-z0-9.-]+', '_', target.strip()).strip('.')
    return os.path.join(SCAN_DIR, safe or '_')


def scan_numbers(directory):
    numbers = []
    for path in glob.glob(os.path.join(directory, 'scan_*.txt')):
        match = re.fullmatch(r'scan_(\d+)\.txt', os.path.basename(path))
        if match:
            numbers.append(int(match.group(1)))
    return sorted(numbers)


def scan_path(directory, number):
    return os.path.join(directory, f'scan_{number}.txt')


class Datastore:
    def __init__(self):
        self.target = ""
        self.discovered_hosts = []


class NSAApp(npyscreen.NPSAppManaged):
    def onStart(self):
        self.datastore = Datastore()
        self.scan_form = None
        self.main_form = self.addForm("MAIN", MainForm, name="Network Survey Assistant")
        self.diff_form = self.addForm("DIFF", DiffForm, name="Diff")
        self.live_form = self.addForm("LIVE", LiveForm, name="Live Monitor")


class MainForm(npyscreen.Form):
    def create(self):
        self.target = self.add(npyscreen.TitleText, name="Target", value=' '.join(sys.argv[1:]))

    def afterEditing(self):
        self.parentApp.datastore.target = self.target.value.strip()
        self.parentApp.datastore.discovered_hosts = []
        if self.parentApp.scan_form:
            self.parentApp.removeForm('SCAN')
        self.parentApp.scan_form = self.parentApp.addForm("SCAN", ScanForm, name="Scan")
        self.parentApp.switchForm('SCAN')


class ScanForm(npyscreen.Form):
    def create(self):
        self.directory = None
        self.number = None
        self.initial_scan_done = False
        self.wg_result = self.add(npyscreen.MultiLineEdit, value="", max_height=3, editable=False)
        self.add(npyscreen.ButtonPress, name='Scan Again', when_pressed_function=self.scan)
        self.add(npyscreen.ButtonPress, name='Show Diff', when_pressed_function=self.switch_to_diff)
        self.add(npyscreen.ButtonPress, name='Live', when_pressed_function=self.switch_to_live)
        self.wg_discovered_hosts = self.add(
            npyscreen.TitleMultiSelect,
            max_height=-2, value=[], name="Discovered Hosts",
            values=self.parentApp.datastore.discovered_hosts,
            scroll_exit=True)

    def beforeEditing(self):
        # Only scan automatically on arrival from the main form, not when returning from Diff/Live.
        if not self.initial_scan_done:
            self.initial_scan_done = True
            self.name = f"Scan for {self.parentApp.datastore.target}"
            self.scan()

    def afterEditing(self):
        # The Diff/Live buttons have already chosen the next form; only OK falls back to MAIN.
        if self.parentApp.NEXT_ACTIVE_FORM == 'SCAN':
            self.parentApp.setNextForm('MAIN')

    def set_status(self, text):
        self.wg_result.value = text
        self.DISPLAY()

    def scan(self):
        target = self.parentApp.datastore.target
        self.set_status(f"Scanning {target}... CTRL-C to stop.")
        try:
            hosts = ping_sweep(parse_targets(target))
        except ScanError as e:
            self.set_status(f"Scan failed: {e}")
            return
        except KeyboardInterrupt:
            self.set_status("Scan interrupted")
            return

        self.directory = scan_dir_for(target)
        os.makedirs(self.directory, exist_ok=True)
        numbers = scan_numbers(self.directory)
        self.number = numbers[-1] + 1 if numbers else 1
        filename = scan_path(self.directory, self.number)
        with open(filename, 'w') as f:
            f.write(''.join(line + '\n' for line in hosts))

        discovered = up_hosts(hosts)
        self.parentApp.datastore.discovered_hosts = discovered
        self.wg_discovered_hosts.values = discovered
        self.wg_discovered_hosts.value = []
        self.name = f"Scan for {target} - {filename}"
        self.set_status(f"Scan complete: {len(discovered)} of {len(hosts)} hosts up. Saved to {filename}")

    def switch_to_diff(self):
        self.parentApp.diff_form.directory = self.directory
        self.parentApp.diff_form.number = self.number
        self.parentApp.switchForm('DIFF')

    def switch_to_live(self):
        selected = [self.wg_discovered_hosts.values[i] for i in self.wg_discovered_hosts.value]
        self.parentApp.live_form.targets = selected
        self.parentApp.switchForm('LIVE')


class DiffForm(npyscreen.Form):
    def create(self):
        self.directory = None
        self.number = None
        self.wg_result = self.add(npyscreen.Pager, values=[])

    def beforeEditing(self):
        self.wg_result.values = self.diff_lines()
        self.wg_result.start_display_at = 0

    def afterEditing(self):
        self.parentApp.switchForm('SCAN')

    def diff_lines(self):
        self.name = "Diff"
        if self.number is None:
            return ["No scan to compare yet."]
        current = scan_path(self.directory, self.number)
        earlier = [n for n in scan_numbers(self.directory) if n < self.number]
        if not earlier:
            return [f"No earlier scan of this target to compare {current} with."]
        previous = scan_path(self.directory, earlier[-1])
        self.name = f"Difference between {previous} and {current}"
        with open(previous) as f:
            old = f.read().splitlines()
        with open(current) as f:
            new = f.read().splitlines()
        diff = list(difflib.unified_diff(old, new, previous, current, n=0, lineterm=''))
        return diff or ["No changes."]


class LiveMonitor(threading.Thread):
    """Re-runs a ping sweep of `targets` in the background until stopped."""

    def __init__(self, targets, interval=1):
        super().__init__(daemon=True)
        self.targets = targets
        self.interval = interval
        self._stop_event = threading.Event()
        self._lock = threading.Lock()
        self._hosts = []
        self._updated = None
        self._error = None

    def run(self):
        while not self._stop_event.is_set():
            try:
                hosts, error = ping_sweep(self.targets), None
            except ScanError as e:
                hosts, error = None, str(e)
            with self._lock:
                if hosts is not None:
                    self._hosts = hosts
                    self._updated = datetime.datetime.now()
                self._error = error
            self._stop_event.wait(self.interval)

    def stop(self):
        self._stop_event.set()

    def snapshot(self):
        with self._lock:
            return list(self._hosts), self._updated, self._error


class LiveForm(npyscreen.Form):
    def create(self):
        # Tenths of a second; drives while_waiting(). Set here because Form.__init__ overwrites a class attribute.
        self.keypress_timeout = 10
        self.targets = []
        self.monitor = None
        self.wg_status = self.add(npyscreen.FixedText, value="", editable=False)
        self.wg_hosts = self.add(npyscreen.Pager, values=[])

    def beforeEditing(self):
        self.name = "Live Monitor - press OK to stop"
        if not self.targets:
            self.wg_status.value = "No hosts selected. Select hosts under Discovered Hosts with Space first."
            self.wg_hosts.values = []
            return
        self.wg_status.value = f"Monitoring {len(self.targets)} host(s)..."
        self.wg_hosts.values = [f"{t} [waiting]" for t in self.targets]
        self.monitor = LiveMonitor(self.targets)
        self.monitor.start()

    def while_waiting(self):
        if not self.monitor:
            return
        hosts, updated, error = self.monitor.snapshot()
        if error:
            self.wg_status.value = f"Error: {error}"
        elif updated:
            self.wg_status.value = f"Last update {updated:%H:%M:%S}"
            self.wg_hosts.values = hosts
        self.display()

    def afterEditing(self):
        if self.monitor:
            self.monitor.stop()
            self.monitor = None
        self.parentApp.switchForm('SCAN')


def main():
    if shutil.which('nmap') is None:
        sys.exit("nmap not found. Install it first (e.g. `sudo pacman -S nmap` or `sudo apt install nmap`).")
    NSAApp().run()


if __name__ == '__main__':
    main()
