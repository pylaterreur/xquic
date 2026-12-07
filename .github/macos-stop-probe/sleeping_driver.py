"""Run a stop case's busy mode with flood processes that never send.

usage: sleeping_driver.py <dir of the case module> <module> <build> <mode>

As the reviewer did: the case's flood() is replaced by a function that
sleeps, then the case's main() runs. Exit status 0 means the busy case
passed without any datagram sent.
"""
import importlib
import signal
import sys
from pathlib import Path


def sleeping(*_args):
    """Send nothing until terminated."""
    signal.pause()


if __name__ == "__main__":
    sys.path.insert(0, sys.argv[1])
    case = importlib.import_module(sys.argv[2])
    case.flood = sleeping
    case.main(Path(sys.argv[3]).resolve(), sys.argv[4])
    print("DRIVER: busy case PASSED with sleeping flood processes")
