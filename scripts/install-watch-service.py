#!/usr/bin/env python3
"""Install the receiver in this user's GUI login domain; run without sudo."""
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys


def service_config(home, repo, node):
    logs = home / 'Library/Logs/CXNotes'
    return {
        'Label': 'com.cx.cxnotes-watch-receiver',
        'ProgramArguments': ['/usr/bin/python3', str(repo / 'scripts/watch-receiver.py'), node],
        'WorkingDirectory': str(repo),
        'EnvironmentVariables': {
            'PATH': f'{home}/.local/bin:{Path(node).parent}:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin',
            'PYTHONUNBUFFERED': '1',
        },
        'RunAtLoad': True,
        'KeepAlive': True,
        'ThrottleInterval': 15,
        'ExitTimeOut': 30,
        'LimitLoadToSessionType': 'Aqua',
        'StandardOutPath': str(logs / 'watch-receiver.log'),
        'StandardErrorPath': str(logs / 'watch-receiver-error.log'),
    }


def main():
    if sys.platform != 'darwin' or os.getuid() == 0:
        raise RuntimeError('Run as the logged-in macOS user, without sudo.')
    node = shutil.which('node')
    if not node:
        raise RuntimeError('Node is unavailable on PATH.')
    home = Path.home()
    repo = Path(__file__).resolve().parent.parent
    config = service_config(home, repo, node)
    target = f'gui/{os.getuid()}/{config["Label"]}'
    if subprocess.run(['/bin/launchctl', 'print', target], stdout=subprocess.DEVNULL,
                      stderr=subprocess.DEVNULL).returncode == 0:
        raise RuntimeError('Service already loaded. Unload it before reinstalling.')
    # Do not change the existing tailnet Serve configuration or other services.
    (home / 'Library/Logs/CXNotes').mkdir(parents=True, exist_ok=True)
    agents = home / 'Library/LaunchAgents'
    agents.mkdir(parents=True, exist_ok=True)
    destination = agents / f'{config["Label"]}.plist'
    temporary = destination.with_suffix('.plist.tmp')
    temporary.write_bytes(plistlib.dumps(config))
    temporary.chmod(0o600)
    temporary.replace(destination)
    subprocess.run(['/bin/launchctl', 'enable', target], check=True)
    subprocess.run(['/bin/launchctl', 'bootstrap', f'gui/{os.getuid()}', str(destination)], check=True)
    print(f'Installed {config["Label"]}; starts at login and restarts on exit.')


if __name__ == '__main__':
    try:
        main()
    except (OSError, RuntimeError, subprocess.CalledProcessError) as error:
        print(str(error), file=sys.stderr)
        sys.exit(1)
