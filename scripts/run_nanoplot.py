#!/usr/bin/env python3
"""Run NanoPlot with an installed browser, including Linux ARM64 Chromium."""
from __future__ import annotations

import argparse
import importlib
import os
from pathlib import Path
import shutil
import sys


def installed_browser() -> Path | None:
    configured = os.environ.get("BROWSER_PATH")
    if configured:
        candidate = Path(configured).expanduser()
        if not candidate.is_file() or not os.access(candidate, os.X_OK):
            raise ValueError(f"BROWSER_PATH is not an executable file: {candidate}")
        return candidate.resolve()
    for name in ("chromium", "chromium-browser", "google-chrome", "google-chrome-stable", "chrome"):
        candidate = shutil.which(name)
        if candidate:
            return Path(candidate).resolve()
    candidate = Path("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
    if candidate.is_file() and os.access(candidate, os.X_OK):
        return candidate
    return None


def run(arguments: list[str], install_chrome: bool = True):
    browser = installed_browser()
    if browser is None and install_chrome:
        try:
            from choreographer.cli._cli_utils import get_chrome_sync
            browser = Path(get_chrome_sync()).resolve()
        except Exception as error:
            # Preserve NanoPlot's existing HTML/statistics fallback outside desktop.
            print(f"Chrome setup skipped: {error}", flush=True)

    import plotly.io as pio
    original_get_chrome = pio.get_chrome
    original_argv = sys.argv
    original_browser = os.environ.get("BROWSER_PATH")
    try:
        if browser is not None:
            os.environ["BROWSER_PATH"] = str(browser)
            # NanoPlot invokes Plotly's downloader even when Chromium is installed.
            # Return the selected executable for those calls; Kaleido still performs
            # the real rendering through BROWSER_PATH. Scope this to this process.
            pio.get_chrome = lambda *args, **kwargs: browser
            print(f"WINGS NanoPlot browser: {browser}", flush=True)
        sys.argv = ["NanoPlot", *arguments]
        return importlib.import_module("nanoplot.NanoPlot").main()
    finally:
        pio.get_chrome = original_get_chrome
        sys.argv = original_argv
        if original_browser is None:
            os.environ.pop("BROWSER_PATH", None)
        else:
            os.environ["BROWSER_PATH"] = original_browser


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--install-chrome", choices=("true", "false"), default="true")
    parser.add_argument("nanoplot_args", nargs=argparse.REMAINDER)
    args = parser.parse_args(argv)
    forwarded = args.nanoplot_args
    if forwarded[:1] == ["--"]:
        forwarded = forwarded[1:]
    return run(forwarded, install_chrome=args.install_chrome == "true")


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, ValueError) as error:
        raise SystemExit(f"NanoPlot browser setup failed: {error}")
