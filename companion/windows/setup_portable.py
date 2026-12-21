"""Prepare the optional local voice runtime in a private environment."""

import argparse
from pathlib import Path
import subprocess
import sys


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--voice", action="store_true", required=True)
    parser.parse_args()
    if sys.version_info[:2] != (3, 12):
        parser.error("Install 64-bit Python 3.12 before preparing the portable package")
    subprocess.run([sys.executable, "-B", str(Path(__file__).with_name("prepare_voice.py"))], check=True)


if __name__ == "__main__":
    main()
