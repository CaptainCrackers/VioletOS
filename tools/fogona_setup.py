"""Guided new-stock conversion. Every invocation advances at most one checkpoint.

Stock on the pinned release takes B's firmware from the factory ZIP. With --avbtool,
stock on the June 2025 U1TF34.100-35-14 build keeps B blank until Violet has started
twice from A, then fills B from this phone's own A with fogona_recover.
"""
import argparse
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
OWN_STEPS = ('plan', 'check-volume', 'trial', 'install-a', 'restart-a',
             'plan-b', 'fill-b', 'install-b', 'restart-b', 'check', 'acceptance')
GUIDE = 'docs/fogona-factory-and-repair.md#new-dedicated-units'
OWN_GUIDE = 'docs/fogona-factory-and-repair.md#unused-stock-on-the-june-2025-build'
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
B_RISK = ('If B later fails before its own bootloader runs, no automatic way back is known and the phone '
          'may need a factory service tool. ')
OWN_HELP = dict(HELP, **{
    'trial': 'STOP for TWO owner decisions before the claim. 1. The separate v2 claim destroys Android user data. '
             '2. The first start of B. ' + B_RISK + 'Without both, leave Android in place. '
             'After the claim, stay out of Android and return to bootloader Fastboot for the signed RAM trial.',
    'plan-b': 'Confirm the second A boot passed. Read-only plan to fill blank B from this phone\'s own A.',
    'fill-b': 'Have someone review plan.json. Writes B, Violet first and abl last, without selecting it. '
              'If it stops, repeat plan-b.',
    'install-b': B_RISK + 'With the owner\'s decision, add --accept-first-boot-risk. Selects B once and restarts.',
    'restart-b': 'Confirm the first stored B boot passed. Verify both marks and reboot normally. If the phone '
                 'never left Fastboot after install-b, repeat install-b. It does not select B again.',
})


def register(commands):
    parser = commands.add_parser('setup', help='guided two-slot install for unused stock XT2413-2 RETUS',
                                 description=__doc__, epilog='See ' + GUIDE + '. Populated phones require docs/fogona-recover.md.')
    parser.add_argument('--serial', required=True, help='exact bootloader serial')
    parser.add_argument('--firmware', required=True, type=Path, help='pinned RETUS -21 ZIP')
    parser.add_argument('--release-bundle', required=True, type=Path, help='official signed Fogona .vota')
    parser.add_argument('--out', required=True, type=Path, help='private directory reused for this one phone')
    parser.add_argument('--avbtool', type=Path,
                        help='pinned AOSP avbtool.py, only for stock on U1TF34.100-35-14. Pass it on every call')
    parser.add_argument('--step', choices=STEPS[:-1] + ('plan-b', 'fill-b'), help='default previews a new phone or shows the next step')
    parser.add_argument('--apply', action='store_true', help='authorize the requested populate, fill or install step')
    parser.add_argument('--boot-passed', action='store_true',
                        help='person observed Home, physical touch and storage on the preceding boot')
    parser.add_argument('--accept-first-boot-risk', action='store_true',
                        help='the owner accepts the first start of B, only for install-b with --avbtool')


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
          after_write=False, switching=False, resuming=None, own=False, blank=False):
    """Recheck the entire stock cohort, fallback and destination in one RAM session.

    own means images are this phone's saved A, so the modem, DSP and other copies are
    compared too. blank means that nothing may have reached B yet."""
    parts = recover.COPIED if own else repair.AUXILIARY
    ranges = {part + '_' + slot: images[part] for slot in 'ab' for part in parts}
    if blank:
        ranges.update({part + '_b': bytes(recover.BLOCKS[part] * 4096) for part in (*parts, 'boot')})
    if resuming is None or resuming[0] != 'a':
        ranges['boot_a'] = boot_a
    if boot_b is not None:
        ranges['boot_b'] = boot_b
    report = repair.probe(api, serial, out, images, ranges=ranges, verify_slots=('a',) if blank else ('a', 'b'),
                          blank_b=not own and boot_b is None and (resuming is None or resuming[0] == 'a'), slot_map=switching,
                          backup_names=(factory.PEERS if switching else ())
                          + (('boot_' + resuming[0],) if resuming else ()), b_may_close=blank)
    if own and any(p['blocks'] != recover.BLOCKS[p['name'][:-2]] for p in report['parts'] + report['extras']):
        raise repair.RepairError('Unexpected partition sizes.')
    if blank and factory.report_flags(report) not in (recover.NEVER, recover.CLOSED):
        raise repair.RepairError('B was written since the plan. Keep A active and stop.')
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
            or set(report.get('firmware_verified', [])) != ({'a'} if blank else {'a', 'b'})):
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


def own_images(station, stock):
    """The exact A that plan saved and authenticated, in the shape of factory_images."""
    if set(stock['sha256']) != {part + '_a' for part in (*recover.COPIED, 'boot')}:
        raise repair.RepairError('Incomplete stock record in setup.json.')
    images = {}
    for name, digest in stock['sha256'].items():
        path = station / stock['evidence'] / 'before' / (name + '.before.bin')
        data = path.read_bytes()
        if len(data) != recover.BLOCKS[name[:-2]] * 4096 or recover.sha(data) != digest:
            raise repair.RepairError(f'The saved stock {name} changed. Stop for recovery review.')
        images[name[:-2]] = data
    return images


def plan_stock(args, out, image):
    """Authenticate an unused Android A and record exactly what was there."""
    if len(image) % 4096 or not recover.violet_boot(image):
        raise repair.RepairError('This release cannot be copied to B.')
    plan = recover.plan(argparse.Namespace(serial=args.serial, firmware=args.firmware, avbtool=args.avbtool,
                                           out=out, step='plan', stock=True), image)
    if plan['blockers']:
        raise repair.RepairError('Not an unused stock phone. ' + ', '.join(plan['blockers']))
    report = json.loads((out / 'before' / 'report.json').read_text())
    factory.require_june_copies(plan['backup_sha256'])
    with repair.device_lock(args.serial):
        factory.check_capacity(repair.installer(), args.serial, report, len(image))
    return dict(evidence=out.name, build=repair.JUNE_BUILD,
                sha256={n: v for n, v in plan['backup_sha256'].items() if n.endswith('_a')})


def own_b_step(args, out, image, state, mark):
    """Fill and select B with recover, which takes the device lock itself."""
    serial, step = args.serial, args.step
    call = argparse.Namespace(serial=serial, firmware=args.firmware, avbtool=args.avbtool, out=out,
                              accept_first_boot_risk=args.accept_first_boot_risk, mark=lambda: mark('activating'))
    if step == 'plan-b':
        call.step = 'plan'
        plan = recover.plan(call, image)
        if plan['blockers']:
            raise repair.RepairError('B cannot be filled. ' + ', '.join(plan['blockers']))
        stock = state['stock']['sha256']
        changed = [part + '_a' for part in recover.COPIED
                   if plan['backup_sha256'][part + '_a'] != stock[part + '_a']]
        with (out / 'before' / 'boot_a.before.bin').open('rb') as stream:
            if stream.read(len(image)) != image:
                changed.append('boot_a')
        if changed:
            raise repair.RepairError('A changed since it was installed. ' + ', '.join(changed))
        print(out / 'plan.json', [write['partition'] for write in plan['writes']])
        return
    reviewed = args.out / state['reviewed']
    if step == 'fill-b':
        call.step, call.reviewed = 'write', reviewed / 'plan.json'
        recover.write(call, image)
        return
    call.reviewed = reviewed / 'after.json'
    attempted = (state.get('activating') or state['next'] == 'restart-b'
                 or repair.activation_record(serial).exists())
    call.step = 'verify' if attempted else 'activate'
    switched = (recover.verify if attempted else recover.activate)(call, image)
    # B is proven. If the restart below is lost, restart-b or a repeated install-b goes on.
    mark('restart-b')
    api = repair.installer()
    with repair.device_lock(serial):
        if repair.snapshot(api, serial) != switched or api.running_slot(serial) != ('_b/_b', '2'):
            raise repair.RepairError('Phone changed before reboot. Keep it in Fastboot for recovery review.')
        api.fastboot('-s', serial, 'reboot')


def boot_step(args, out, image, mark, resuming=None, stock=None):
    step, serial = args.step, args.serial
    images = own_images(args.out, stock) if stock else repair.factory_images(args.firmware, include_boot=True)
    scope = dict(own=bool(stock), blank=bool(stock) and step != 'restart-b')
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
                         else (step[-1], image) if resuming else None, **scope)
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
                                 release_size=len(image), after_write=slot == 'a', switching=slot == 'b', **scope)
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
    own = args.avbtool is not None
    if own and repair.digest_file(args.avbtool) != recover.AVBTOOL_SHA256:
        raise repair.RepairError('Unexpected avbtool.py. Use the pinned AOSP revision.')
    steps, texts = (OWN_STEPS, OWN_HELP) if own else (STEPS, HELP)
    identity = dict(serial=args.serial, release=receipt, firmware=repair.FACTORY_SHA256, schema=SCHEMA)
    if path.exists():
        state = json.loads(path.read_text())
        if any(state.get(k) != v for k, v in identity.items()):
            raise repair.RepairError('Setup belongs to another handset, release or tool version.')
        if bool(state.get('stock')) != own:
            raise repair.RepairError('Use --avbtool on every call for this phone, or on none, as in its plan.')
        # The marker and the record both precede the command. Even a RAM boot may be unsafe after it.
        attempted = state.get('activating') or (own and steps.index(state['next']) < steps.index('restart-b')
                                                and repair.activation_record(args.serial).exists())
        if attempted and args.step != 'install-b':
            raise repair.RepairError('B activation attempted. Never repeat it. '
                                     'Follow docs/fogona-recover.md#if-activation-stops.')
        if args.step is None:
            return prompt(state)
    else:
        state = dict(**identity, next='plan', history=[])
        args.step = args.step or 'plan'
    repeat = (args.step == 'plan' and state['next'] == steps[1]
              or args.step == 'plan-b' and state['next'] in ('fill-b', 'install-b')
              # Only the read-only proof and the restart, when that restart never reached the phone.
              or own and args.step == 'install-b' and state['next'] == 'restart-b')
    if args.step not in steps or args.step != state['next'] and not repeat:
        raise repair.RepairError('Expected ' + state['next'] + '. ' + texts[state['next']])
    if args.apply != (args.step in ('populate', 'install-a', 'fill-b', 'install-b')):
        raise repair.RepairError('Use --apply only for populate, install-a, fill-b and install-b.')
    if args.accept_first_boot_risk != (own and args.step == 'install-b'):
        raise repair.RepairError('--accept-first-boot-risk is required for install-b with --avbtool, after the '
                                 'owner\'s decision, and is refused elsewhere.')
    if args.boot_passed != (args.step in ('install-a', 'restart-a', 'plan-b', 'restart-b', 'check')
                            or args.step == 'install-b' and not own):
        raise repair.RepairError('Use --boot-passed only after verifying the preceding boot on the glass.')
    out = args.out / (args.step + '-' + secrets.token_hex(5))

    def mark(stage):
        if stage in steps:
            checkpoint(path, dict({k: v for k, v in state.items() if k not in ('writing', 'activating')}, next=stage))
        else:
            checkpoint(path, dict(state, **{stage: args.step}))
    if own and args.step == 'plan':
        state['stock'] = plan_stock(args, out, image)
        print(out / 'plan.json', 'A is authentic', repair.JUNE_BUILD, 'and B is blank.')
    elif args.step in ('plan', 'populate'):
        plan = factory.populate(args.serial, out, args.firmware, apply=args.apply,
                                approved=state.get('approved'), release_size=len(image))
        if args.apply and not (plan['applied'] and plan['readback_verified']):
            raise repair.RepairError('Missing firmware readback.')
        state['approved'] = plan['partitions']
        print(out / 'factory-plan.json', plan['partitions'])
    elif args.step == 'check':
        baseline = factory.verify_handoff(args.serial, out, args.firmware, args.release_bundle,
                                          args.release_bundle, expected_active='b', avbtool=args.avbtool)
        if baseline['release_bundles'] != {'a': receipt, 'b': receipt}:
            raise repair.RepairError('Baseline release changed during verification.')
        print('Baseline for acceptance:', out)
    elif own and args.step in ('plan-b', 'fill-b', 'install-b'):
        own_b_step(args, out, image, state, mark)
        if args.step != 'install-b':
            state['reviewed'] = out.name
        state.pop('activating', None)
    else:
        out.mkdir(mode=0o700)
        resuming = 'activating' if state.get('activating') else state.get('writing') == args.step
        boot_step(args, out, image, mark, resuming=resuming, stock=state.get('stock'))
        state.pop('writing', None)
        state.pop('activating', None)
    state['history'].append(dict(step=args.step, evidence=out.name, observed_boot=args.boot_passed))
    state['next'] = steps[steps.index(args.step) + 1]
    checkpoint(path, state)
    prompt(state)


def prompt(state):
    step = state['next']
    print('Next:', step, (OWN_HELP if state.get('stock') else HELP)[step])
    if step != 'acceptance':
        print('See', OWN_GUIDE if state.get('stock') else GUIDE)
