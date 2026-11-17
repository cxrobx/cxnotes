#!/usr/bin/env python3
"""Generate matching mobile app icons from the established CXNotes mark.

Run: uv run --with pillow python scripts/make-watch-icons.py
"""
import importlib.util
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location('cxnotes_icon', ROOT / 'scripts/make-icon.py')
icon = importlib.util.module_from_spec(spec)
spec.loader.exec_module(icon)


def main():
    artwork = icon.draw_mobile_icon(1024)
    for target, platform in [('Phone', 'ios'), ('Watch', 'watchos')]:
        catalog = ROOT / 'watch' / target / 'Assets.xcassets'
        app_icon = catalog / 'AppIcon.appiconset'
        app_icon.mkdir(parents=True, exist_ok=True)
        info = {'author': 'xcode', 'version': 1}
        (catalog / 'Contents.json').write_text(json.dumps({'info': info}, indent=2) + '\n')
        artwork.save(app_icon / 'AppIcon.png')
        (app_icon / 'Contents.json').write_text(json.dumps({
            'images': [{'filename': 'AppIcon.png', 'idiom': 'universal',
                        'platform': platform, 'size': '1024x1024'}],
            'info': info,
        }, indent=2) + '\n')
        print(f'{target}: opaque 1024px AppIcon')


if __name__ == '__main__':
    main()
