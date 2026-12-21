# Rear torch on Fogona

Hold the round flashlight on the passcode screen for 480 ms. A short tap,
moving farther than 24 px on either axis, a second contact on a multitouch
report or leaving the lock screen cancels the hold. Double-press Power to
reach the Home sheet while unlocked. Tap Flashlight to switch it or hold
for 380 ms to inspect the level. Drag vertically from the key, including
down to off. The stops are 72 panel pixels apart with a 5 px dead band on
each side of a midpoint. Release has no momentum across brightness stops.

Power owns the output. Display owns the lock gesture and mediates Home
requests. Camera takes priority before starting a sensor. There is no
implicit restore when the camera closes, the phone cools or charge returns.
The minimum battery reading is 6 percent. An absent or failed battery
temperature reading on Fogona inhibits activation. The board supplies the
thermal threshold. The five-minute limit starts on first activation and
changing levels does not extend it. While lit, a CPU wake lock keeps the
safety checks running even with the display off.

## Hardware basis and open verification

On RETUS U1TFS34.100-35-14-1-21 the factory overlay identifies the rear
camera-flash GPIO as TLMM 85 and the PWM pin as PM6125 GPIO8, function 1,
VIN 0, no pull, drive strength 3. PWM channel zero is on SID 1 at 0xb300.
The low-current path in the factory camera.ko (cam_flash_low) holds the
flash-select pin low, clamps the request to 130 and scales the duty by
1/253 for a requested 50 microsecond period. The driver uses a 9-bit
counter at 19.2 MHz divided by two. Codes 48, 96, 144 and 192 are below
the factory low-mode maximum. Do not use the photographic flash path.
The code checks the live SPMI ownership table and declines an already
enabled generator. Readback verifies programming, not optical output.

The vendor code also pulses Linux GPIO number 396 for 5 to 6 ms. Its
mapping has not been confirmed. Do not drive a guessed pin. The optical
effect, actual current, temperature rise and motor feel need a supervised
handset run. Treat these levels as provisional until measured. A driver
failure initiates independent disconnect and disable writes. If darkness
cannot be confirmed, retry every 40 ms and keep the off action available.
Software cannot guarantee that a physically stuck circuit is dark.

## Checking changes

The QEMU power fixture in targets/qemu/power.rs reports the virtual lamp
in word 19 and the confirmation count in word 21. Host word 20 selects
normal operation (0), rejected on (1), rejected off (2), or missing
readback (3). Clear faults between cases. Test both surfaces, including
off after locking, and open /dev/violet/camera with the torch lit. The
first frame should arrive with the lamp dark and no extra pulse.

The [iPhone guide](https://support.apple.com/en-us/105001) and the
[recording](https://ios.gadgethacks.com/how-to/change-brightness-your-iphones-lock-screen-flashlight-0363976/)
inform the gestures and segmented meter. Durations, spring constants,
resistance and ERM pulse lengths are estimates. The recording does not
provide force, touch timestamps or accelerometer samples.
