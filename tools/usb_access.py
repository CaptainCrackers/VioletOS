"""What to say when a phone keeps a computer out (targets/moto-g-play-2024/README.md "USB access").

fogona-host and moto-package end with REFUSED and one of these sentences on standard error.
The Python tools pass it on with `refusal`, or look first with `needed`. The C tools have the
sentences themselves; tools/test_usb_access.py runs them against a pretend phone and compares.
"""
REFUSED = 4

OFF = ("USB access is off. On the phone: Settings, USB access, then Allow. "
       "If it is on already, unlock the phone once.")
LOCKED = "The phone is locked. Unlock it and try again."
PRIVATE = "The phone is showing its passcode pad or a question. Answer it on the phone first."
FINGERS = "Fingerprints are added and removed on the phone: Settings, Fingerprint."
SET_UP = "This phone is already set up or has a key. On the phone: Settings, USB access, then Allow. Then try again."
STARTING = "The phone is still starting. Wait for Home, then try again."
AGAIN = "The phone refused that just now. Try again."
SENTENCES = (OFF, LOCKED, PRIVATE, FINGERS, SET_UP, STARTING, AGAIN)
# A fogona-host from before USB access: all it knows is that the phone stalled.
OLD_HOST = ("The phone refused this. Unlock it, and on the phone: Settings, USB access, then Allow. "
            "Then build fogona-host again, and it says which one it was.")

# Display's word in its status page (runtime/protocol.rs USB_WORD).
TAG, ON, UNLOCKED = 0x55534200, 1, 2


class Refused(RuntimeError):
    """The phone said no; the message says what to do on it."""


def _text(output):
    return output.decode("utf-8", errors="replace") if isinstance(output, bytes) else output or ""


def refusal(code, output):
    """What to do on the phone, if that is why fogona-host or moto-package failed; else None.

    Only ever one of the sentences above, so nothing else of `output` is repeated. No phone
    refuses `status`: when that stalls, the cable or the phone failed."""
    text = _text(output)
    if code == REFUSED:
        return next((s for s in SENTENCES if s in text), OFF)
    if code and "LIBUSB_ERROR_PIPE" in text and "status: LIBUSB_ERROR" not in text:
        return OLD_HOST
    return None


def value(status, name):
    """One number of `fogona-host status`, or None; what an app logs does not count."""
    for line in _text(status).split("--- open log ---", 1)[0].splitlines():
        words = line.split()
        if len(words) == 2 and words[0] == name:
            try:
                return int(words[1], 0)
            except ValueError:
                return None
    return None


def needed(status, glass=False):
    """What has to be done on the phone before a computer may use it (`glass`: before it may
    see or touch the screen), from its status. None: nothing, or an image from before this."""
    access, test = value(status, "usb_access"), value(status, "usb_test_image")
    if access is None or (access and test):
        return None
    if access != 1:
        return LOCKED if access == 2 else OFF
    return PRIVATE if glass and value(status, "usb_private") else None


def needed_by_word(word):
    """The same from Display's own word (Moto G Pure, request 0x46)."""
    if word & 0xFFFFFF00 != TAG or word & (ON | UNLOCKED) == ON | UNLOCKED:
        return None
    return LOCKED if word & ON else OFF
