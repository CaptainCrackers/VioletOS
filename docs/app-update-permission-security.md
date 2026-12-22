# Security of permission continuity across application updates

VioletOS may carry a user's previous capability answers into an update from the same authenticated installation source. The Sentinel still decides whether a capability is declared and whether the user has approved it. The rule applies to applications installed through the built-in Store and paired Agent, including streamed app bundles.

## Trust boundary

- The Store derives an installation source from GitHub's repository and owner account IDs, confirms the identity again before publishing the download, and checks the release asset's SHA-256 when GitHub supplies one.
- The Agent derives its installation source from the peer's authenticated public key and the current pairing identity. An in-flight install is rejected if the pairing changes.
- The Open Runtime accepts source-aware install commands only from its authentic, built-in Store or Agent. An installed application cannot obtain the `system` capability, and granting `install-apps` does not authorize source-aware replacement commands.
- An unsigned development transfer, a changed source, a missing or damaged source record, or an uninstalled app requires new consent. The first update of an installation predating source tracking establishes its source and requires new consent.

The trusted Store or paired companion is an installation authority. A malicious or compromised publisher can deliver an update that uses capabilities the person has already granted to that publisher's app. These changes do not establish a universal app publisher-signature infrastructure. GitHub identity and transport authenticity are different guarantees from independently signed application artifacts.

## Implementation and abuse cases

| Case | Enforcement |
| --- | --- |
| Retain the old answer only for an unchanged capability | The old and new installed manifests are intersected. Allow and deny answers survive, a newly declared capability starts at Ask. |
| Remove and later reintroduce a capability | The removal discards its answer. Reintroducing it requests consent again. |
| Claim another installation source or use a colliding app name | Source-aware commands require an authentic boot-image installer, and the Sentinel-sealed source record binds the exact installed store digest, app name and source ID. |
| Use install permission to replace an occupied app | An ordinary installer cannot replace existing entries. A rejected attempt or identical retry cannot clear another app's permissions. |
| Forge or edit saved consent or source records | The runtime-owned `/data/.grants` and `/data/.u-NAME` files are outside application namespaces. The Sentinel authenticates the records before using them. |
| Interrupt an installation or removal after publication | The old answers are cleared and saved durably before publishing a new package. Failure to save prevents publication. A failed commit can restore answers only for the same authenticated installation source. |
| Bypass the rule using USB, raw or streamed bundle transfers | Direct USB and shared-memory installs clear grants before commit. Empty transfer chunks cannot commit a bundle through the ordinary chunk path. |
| Leave an old helper or fork alive after replacing an app | All processes owned by the app are reaped. The owner is checked again before reaping each slot, in case the shell has reused a slot. |
| Download a release bundle whose identity or digest differs | The upload is aborted before the source-aware commit. |

## Verification

Run `make test-unit` for the host integration suite and `make test-local` for the complete emulator loop. The integration scenarios cover retained answers, new and removed capabilities, source changes, a damaged source record, failed updates, process ownership and private permission storage. The Agent and Store tests exercise pairing identity, repository identity and release upload verification.

These are application-installation and developer-emulator checks. Review and physical-device validation are needed before releasing the feature on signed handset images.
