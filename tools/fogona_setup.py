"""Guided new-stock conversion. Every invocation advances at most one checkpoint."""
import fcntl
import hashlib
import json
import os
from pathlib import Path
import secrets

import fogona_factory as factory
import fogona_recover as recover
import fogona_repair as repair

STEPS = ('plan', 'populate', 'check-volume', 'trial', 'install-a', 'restart-a',
         'install-b', 'restart-b', 'check', 'acceptance')
GUIDE = 'docs/fogona-factory-and-repair.md#new-dedicated-units'
SCHEMA = 2  # 1 left B's modem, DSP and other slotted partitions blank
HELP = {
    'plan': 'Start with unlocked stock Android A in bootloader Fastboot. Read-only preview.',
    'populate': 'Review factory-plan.json. Writes only verified blank B firmware.',
    'check-volume': 'Inspect both Android lpdump layouts. Allocate and verify violetdata ONLY. '
                    'Return to bootloader Fastboot before claiming userdata.',
    'trial': 'STOP for owner authorization. The separate v2 claim destroys Android user data. '
             'After the claim, stay out of Android and return to bootloader Fastboot for the signed RAM trial.',
    'install-a': 'Confirm RAM trial passed. This replaces Android boot_a with the verified signed release.',
    'restart-a': 'Confirm the first stored A boot passed. Verify A and reboot normally.',
    'install-b': 'Confirm the second A boot passed. Install the same release into blank boot_b and select B once.',
    'restart-b': 'Confirm the first stored B boot passed. Verify both marks and reboot normally.',
    'check': 'Confirm the second B boot passed. Verify both installed images and successful marks.',
    'acceptance': 'HOLD for signed Settings updates both ways and operator evidence. See docs/fogona-acceptance.md.',
}


def register(commands):
    parser = commands.add_parser('setup', help='guided two-slot install for unused stock XT2413-2 RETUS',
                                 description=__doc__, epilog='See ' + GUIDE + '. Populated phones require docs/fogona-recover.md.')
    parser.add_argument('--serial', required=True, help='exact bootloader serial')
    parser.add_argument('--firmware', required=True, type=Path, help='pinned RETUS -21 ZIP')
    parser.add_argument('--release-bundle', required=True, type=Path, help='official signed Fogona .vota')
    parser.add_argument('--out', required=True, type=Path, help='private directory reused for this one phone')
    parser.add_argument('--step', choices=STEPS[:-1], help='default previews a new phone or shows the next step')
    parser.add_argument('--apply', action='store_true', help='authorize the requested populate or install step')
    parser.add_argument('--boot-passed', action='store_true',
                        help='person observed Home, physical touch and storage on the preceding boot')


def checkpoint(path, state):
    tmp = path.with_name('.checkpoint-' + secrets.token_hex(8))
    with tmp.open('x') as stream:
        json.dump(state, stream, indent=2)
        stream.flush()
        os.fsync(stream.fileno())
    tmp.replace(path)
    fd = os.open(path.parent, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def audit(api, serial, out, images, boot_a, boot_b=None, *, release_size, active='a', volume=False,
          after_write=False, switching=False, resuming=None):
    """Recheck the entire stock cohort, fallback and destination in one RAM session."""
    ranges = {part + '_' + slot: images[part] for slot in 'ab' for part in repair.AUXILIARY}
    if resuming is None or resuming[0] != 'a':
        ranges['boot_a'] = boot_a
    if boot_b is not None:
        ranges['boot_b'] = boot_b
    report = repair.probe(api, serial, out, images, ranges=ranges, verify_slots=('a', 'b'),
                          blank_b=boot_b is None and (resuming is None or resuming[0] == 'a'), slot_map=switching,
                          backup_names=(factory.PEERS if switching else ())
                          + (('boot_' + resuming[0],) if resuming else ()))
    if switching:
        factory.require_switchable(report)
        factory.require_peers(Path(out), report)
    factory.check_capacity(api, serial, report, release_size)
    expected = set(ranges) | {'boot_a', 'boot_b'}
    if resuming is not None:
        # A cut install leaves each block old, blank or from the approved release.
        slot, *allowed = resuming
        data = (Path(out) / f'boot_{slot}.before.bin').read_bytes()
        allowed = [bytes(len(data))] + [image.ljust(len(data), b'\0') for image in allowed]
        if any(data[i:i + 4096] not in [image[i:i + 4096] for image in allowed] for i in range(0, len(data), 4096)):
            raise repair.RepairError(f'boot_{slot} holds something other than the approved release.')
        expected.remove('boot_' + slot)
    if (report.get('serial') != serial or not expected <= set(report.get('verified_ranges', []))
            or set(report.get('firmware_verified', [])) != {'a', 'b'}):
        raise repair.RepairError('Incomplete setup readback. Preserve the fallback.')
    if volume:
        if report.get('storage') != 'legacy' or report.get('ownership') != 'unclaimed':
            raise repair.RepairError('Expected a new logical volume without a prior userdata claim.')
    elif report.get('storage') != 'dedicated' or report.get('ownership') != 'violet':
        raise repair.RepairError('Dedicated v2 storage required. Never repeat a claim to fix this.')
    state = report['fastboot']
    if state['current-slot'] != active or state['slot-unbootable:a'] != 'no':
        raise repair.RepairError('Unexpected active slot or unusable A. Stop for recovery review.')
    if not after_write and resuming is None and state['slot-successful:a'] != 'yes':
        raise repair.RepairError('A has no successful mark.')
    if active == 'b':
        if state['slot-successful:b'] != 'yes' or state['slot-unbootable:b'] != 'no':
            raise repair.RepairError('Stored B boot not proven. Do not retry activation.')
    elif state['slot-successful:b'] != 'no':
        raise repair.RepairError('Expected unused B without a success mark.')
    return state, report.get('slot_map')


def boot_step(args, out, image, mark, resuming=None):
    step, serial = args.step, args.serial
    images = repair.factory_images(args.firmware, include_boot=True)
    api = repair.installer()
    with repair.device_lock(serial):
        stock_a = step in ('check-volume', 'trial', 'install-a')
        if resuming == 'activating':
            # Only the read-only proof may be repeated, and only from B's own bootloader.
            if api.running_slot(serial) != ('_b/_b', '2'):
                raise repair.RepairError('B activation attempted. Follow docs/fogona-recover.md#if-activation-stops.')
            state = recover.prove_switch(api, serial, out / 'switched', json.loads((args.out / 'before-switch.json').read_text()))
            mark('restart-b')
            api.fastboot('-s', serial, 'reboot')
            return
        state, _ = audit(api, serial, out / 'before', images, images['boot'] if stock_a else image,
                         image if step == 'restart-b' else None, release_size=len(image),
                         active='b' if step == 'restart-b' else 'a', volume=step == 'check-volume',
                         switching=step == 'install-b',
                         resuming=(step[-1], image, images['boot']) if resuming and step == 'install-a'
                         else (step[-1], image) if resuming else None)
        if step == 'check-volume':
            return
        if step in ('trial', 'install-a', 'install-b'):
            path = out / 'release.img'
            path.write_bytes(image)
            if repair.digest_file(path) != hashlib.sha256(image).hexdigest():
                raise repair.RepairError('Staged release changed.')
            if repair.snapshot(api, serial) != state:
                raise repair.RepairError('Phone changed before setup operation.')
            if step == 'trial':
                api.fastboot('-s', serial, 'boot', str(path), timeout=180)
                return
            slot = step[-1]
            if slot == 'b':
                repair.require_unattempted(serial)
            mark('writing')
            api.flash_partition(serial, 'boot_' + slot, path)
            state, table = audit(api, serial, out / 'after', images, image, image if slot == 'b' else None,
                                 release_size=len(image), after_write=slot == 'a', switching=slot == 'b')
            if slot == 'b':
                # A lost response must never turn a retry into Motorola's forced activation.
                if repair.snapshot(api, serial) != state:
                    raise repair.RepairError('Phone changed before B activation.')
                checkpoint(args.out / 'before-switch.json', table)

                def record():
                    mark('activating')
                    repair.record_activation(serial, out)
                api.activate_slot_b(serial, record)
                state = recover.prove_switch(api, serial, out / 'switched', table)
                # B is proven. A lost reply to the restart below must not strand setup.
                mark('restart-b')
        if repair.snapshot(api, serial) != state:
            raise repair.RepairError('Phone changed before reboot.')
        api.fastboot('-s', serial, 'reboot')


def run(args):
    if args.step is None and (args.apply or args.boot_passed):
        raise repair.RepairError('Specify the exact --step before authorizing anything.')
    args.out.mkdir(parents=True, exist_ok=True, mode=0o700)
    if args.out.is_symlink() or args.out.stat().st_mode & 0o077:
        raise repair.RepairError('Use a private setup directory (mode 0700).')
    with (args.out / '.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        advance(args)


def advance(args):
    path = args.out / 'setup.json'
    image, receipt = factory.release_image(args.release_bundle)
    if int.from_bytes(image[12:16], 'little'):
        raise repair.RepairError('A separate boot ramdisk conflicts with stock init_boot. Stop before setup.')
    identity = dict(serial=args.serial, release=receipt, firmware=repair.FACTORY_SHA256, schema=SCHEMA)
    if path.exists():
        state = json.loads(path.read_text())
        if any(state.get(k) != v for k, v in identity.items()):
            raise repair.RepairError('Setup belongs to another handset, release or tool version.')
        if state.get('activating') and args.step != 'install-b':
            raise repair.RepairError('B activation attempted. Never repeat it. '
                                     'Follow docs/fogona-recover.md#if-activation-stops.')
        if args.step is None:
            return prompt(state)
    else:
        state = dict(**identity, next='plan', history=[])
        args.step = args.step or 'plan'
    replan = args.step == 'plan' and state['next'] == 'populate'
    if args.step != state['next'] and not replan:
        raise repair.RepairError('Expected ' + state['next'] + '. ' + HELP[state['next']])
    if args.apply != (args.step in ('populate', 'install-a', 'install-b')):
        raise repair.RepairError('Use --apply only for populate, install-a and install-b.')
    if args.boot_passed != (args.step in ('install-a', 'restart-a', 'install-b', 'restart-b', 'check')):
        raise repair.RepairError('Use --boot-passed only after verifying the preceding boot on the glass.')
    out = args.out / (args.step + '-' + secrets.token_hex(5))
    if args.step in ('plan', 'populate'):
        plan = factory.populate(args.serial, out, args.firmware, apply=args.apply,
                                approved=state.get('approved'), release_size=len(image))
        if args.apply and not (plan['applied'] and plan['readback_verified']):
            raise repair.RepairError('Missing firmware readback.')
        state['approved'] = plan['partitions']
        print(out / 'factory-plan.json', plan['partitions'])
    elif args.step == 'check':
        baseline = factory.verify_handoff(args.serial, out, args.firmware, args.release_bundle,
                                          args.release_bundle, expected_active='b')
        if baseline['release_bundles'] != {'a': receipt, 'b': receipt}:
            raise repair.RepairError('Baseline release changed during verification.')
        print('Baseline for acceptance:', out)
    else:
        out.mkdir(mode=0o700)
        def mark(stage):
            if stage in STEPS:
                checkpoint(path, dict({k: v for k, v in state.items() if k not in ('writing', 'activating')}, next=stage))
            else:
                checkpoint(path, dict(state, **{stage: args.step}))
        resuming = 'activating' if state.get('activating') else state.get('writing') == args.step
        boot_step(args, out, image, mark, resuming=resuming)
        state.pop('writing', None)
        state.pop('activating', None)
    state['history'].append(dict(step=args.step, evidence=out.name, observed_boot=args.boot_passed))
    state['next'] = STEPS[STEPS.index(args.step) + 1]
    checkpoint(path, state)
    prompt(state)


def prompt(state):
    step = state['next']
    print('Next:', step, HELP[step])
    if step != 'acceptance':
        print('See', GUIDE)
