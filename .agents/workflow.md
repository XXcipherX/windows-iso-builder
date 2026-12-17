# GitHub Actions Workflow

Workflow file: `.github/workflows/build.yml`

The workflows are the repository's only supported execution interface. PowerShell scripts are internal workers called by workflow steps.

## Trigger

The workflow is manually triggered with `workflow_dispatch`.

Main inputs:

- `architecture`: `x64` or `arm64`; default `x64`.
- `versions` defaults to `Windows 11 26H2`. The table below lists all Windows 11 targets.
- `edition`: `Pro` or `Home`; default `Pro`.
- `language`: one of the supported UI language labels; default `English (United States)`.
- `revision` accepts an exact build number such as `26340.9233` for 26H2 Experimental. Fixed branches also accept the suffix `9233`. Leave it blank for automatic selection on any branch.
- `esd`: request ESD compression; default `false`.
- `netfx3` requests .NET Framework 3.5 integration on builds below 27965. It defaults to `false`.
- `tiny11`: run Tiny11 optimization; default `true`.
- `upload_yandex_disk`: privately upload the final ISO and checksum to Yandex Disk application storage; default `false`.
- `test_iso`: after artifact upload, run a quick x64 ISO validation and boot Windows PE in QEMU; skipped when `test_install=true`; default `false`.
- `test_install`: after artifact upload, validate the x64 ISO structure, install Windows in QEMU/KVM, and audit first boot; default `false`.

## Windows targets

| Workflow version | UUP target | Base build | Accepted rings | targetRelease |
|---|---|---|---|---|
| Windows 11 26H2 | `win11-26h2` | 26300 | Retail, RP, ReleasePreview | Any |
| Windows 11 26H2 Beta | `win11-26h2-beta` | 26320 | WIS, Beta | 26200 |
| Windows 11 26H2 Experimental | `win11-26h2-experimental` | 26340 | WIF, Dev | 26200 |
| Windows 11 26H1 | `win11-26h1` | 28000 | Retail, RP, ReleasePreview | Any |
| Windows 11 26H1 Beta | `win11-26h1-beta` | 28020 | WIS, Beta | 28000 |
| Windows 11 26H1 Experimental | `win11-26h1-experimental` | 28120 | WIF, Dev | 28000 |
| Windows 11 25H2 | `win11-25h2` | 26200 | Retail, RP, ReleasePreview | Any |
| Windows 11 25H2 Beta | `win11-25h2-beta` | 26220 | WIS, Beta | 26200 |
| Windows 11 Future Platforms | `win11-future-platforms` | Varies | WIF, Dev, Canary | -1 |

26H2 Beta and 25H2 Beta share `targetRelease=26200`. The base build distinguishes them. Both 26H1 Insider branches use `targetRelease=28000`.

## Runner selection

The workflow chooses the runner from the architecture:

- `x64` -> `windows-2025-vs2026`
- `arm64` -> `windows-11-arm`

## Stages

1. Checkout the repository.
2. Map user-facing inputs to script values:
   - Language labels become UUP language codes such as `en-us` and `ru-ru`.
   - Version labels become `uup-dump-get-windows-iso.ps1` target names such as `win11-25h2`.
   - The UUP worker applies the build, ring and release filters in the Windows targets table.
   - UUP ESD compression is enabled only when `esd=true` and `tiny11=false`, because Tiny11 recompresses later when requested.
3. Free disk space on the runner.
4. Prepare Windows media through `uup-dump-get-windows-iso.ps1`. It prepares `autounattend.xml` for the selected architecture and edition, asks the downloaded converter to retain its completed media folder with `SkipISO=1`, and adds the answer file. Without Tiny11 it creates the final ISO with the converter's bundled `cdimage.exe`; with Tiny11 it exports the media directory without creating an intermediate ISO.
5. If `tiny11=true`, run `scripts/tiny11maker-headless.ps1` directly against that writable media directory, create the only ISO for the build, then move and rename it in the output directory and remove the consumed media directory.
6. Upload the ISO as a raw uncompressed GitHub artifact, use the action's SHA256 digest to generate verification instructions, and upload the checksum and instructions as a separate small artifact.
7. Write a GitHub step summary with build details, UUP converter version, NetFx3 status, checksum, raw artifact link, and UUP dump source link.
8. If `upload_yandex_disk=true`, start a separate Ubuntu job that gives Yandex Disk a temporary signed GitHub artifact URL, polls the server-side import, verifies the remote size and SHA256, and uploads the small `.sha256` sidecar. Imports targeting the same ISO name are serialized to avoid conflicting overwrites.
9. If `test_iso=true` and `test_install=false`, download the raw ISO artifact in a separate Ubuntu job, verify its boot files and WIM/ESD integrity, then wait up to 20 minutes for a Windows PE startup signal from QEMU and verify the marker returned on a raw FAT image after clean shutdown.
10. If `test_install=true` for x64, download the raw ISO artifact in a separate Ubuntu job, free unused runner SDKs, validate the ISO structure and WIM/ESD integrity, install Windows to a sparse QEMU/KVM disk with UEFI Secure Boot, Microsoft-enrolled OVMF keys, and a software TPM 2.0, run the guest audit after first logon, upload compact diagnostics, and delete the virtual disk.

## Existing ISO validation

Workflow file: `.github/workflows/test-iso-url.yml`

This separately triggered workflow accepts a direct HTTPS ISO URL, an optional SHA256, and `boot_test`, `install_test`, and `tiny11_audit` checkboxes. Structural validation always runs. The QEMU Windows PE boot check runs only when `boot_test=true` and `install_test=false`; a KVM installation and first-boot audit runs when `install_test=true`. The downloaded ISO is not uploaded again; only diagnostic files are retained as an artifact.

## Important behavior

- Capture the converter version from the ANSI-stripped `Running UUP Converter` banner. If missing, inspect the `uivr` assignment in the extracted `convert-UUP.cmd` before cleanup. Preserve version suffixes such as `v128m`. Both build paths read `uupDump.converterVersion` from the worker JSON. If neither source yields a version, warn and report `Unknown` without blocking ISO creation.
- Check NetFx3 against the selected numeric build before conversion. A request on 27965 or higher emits a warning and continues with `NetFx3=0`. Only a supported request sets `NetFx3=1`, validates that setting and adds the `.N` tag. The summary reads `netFx3Status` from the worker JSON and reports the conversion request without claiming that the feature was verified in the installed OS.
- `Resolve-RequestedBuild` expands a suffix on fixed branches. Treat `listid` as a substring search. Check architecture, branch and any exact build against the returned fields before calling `listlangs`. For example, `26300.1025` must never select `26300.10253`. Only blank revisions allow automatic selection.
- Preserve API order for both JSON shapes of `listid.response.builds`, an array or an object with numeric keys. Handle `SEARCH_NO_RESULTS` as an empty list. Skip standalone Quality Updates even if they list editions and languages. For example, only the Feature Update for `28120.3542` has the files needed for an ISO.
- Both ISO writers use `Get-IsoBootData` from `scripts/iso-boot.ps1`. They require `efi/microsoft/boot/efisys.bin` and include the legacy BIOS entry only for x64 media with `boot/etfsboot.com`. ARM64 always uses UEFI alone.
- The x64 writers and validator share `Get-X64BootFiles`. The UEFI loader, EFI BCD, boot SDI and boot WIM must be non-empty. If `boot/etfsboot.com` exists, check it, `bootmgr` and `boot/bcd` before writing the ISO and during validation. An external ISO can embed its EFI boot image outside the mounted file tree. Both QEMU tests boot via UEFI.
- Without Tiny11, the UUP stage writes `ISO_NAME` and `ISO_PATH` into `GITHUB_ENV`. With Tiny11, it writes `UUP_ISO_NAME` and `UUP_MEDIA_PATH`; the finalization step publishes the final `ISO_NAME` and `ISO_PATH`.
- UUP search skips standalone `.NET Framework` updates. When a target specifies `targetRelease`, an explicit value must match. If the field is absent, fixed branches still require their matching base build and ring.
- Future Platforms has no fixed base. Only archived Canary builds 29531–29648 qualify when `targetRelease` is absent. Check the [UUP dump Future Platforms catalog](https://uupdump.net/known.php?q=category:future) before revising this historical range. A missing field must allow Canary `29599.1000` and reject WIF `26340.9233`. Modern WIF entries such as `29728.1002` carry `targetRelease=-1`.
- Tiny11 assumes the UUP-generated media has a single image index and always processes image index 1.
- The Tiny11 output is staged through a temporary path before becoming the final ISO; no intermediate UUP ISO is created.
- Every workflow-built ISO contains a root `autounattend.xml`. Its temporary copy is adjusted for x64/ARM64 and Pro/Home, placed in the converter's completed media folder before ISO creation, and carried forward by Tiny11 when enabled.
- The workflow expects output artifacts under `c:/output`.
- The ISO artifact uses `actions/upload-artifact@v7` with `archive: false`; verification files are kept in a separate small artifact. The v8 download action used by the tests accepts the raw artifact.
- Yandex Disk import is opt-in and uses the `YANDEX_DISK_TOKEN` repository secret. The token should have only `cloud_api:disk.app_folder`; files remain private under `app:/` and replace same-named files. The separate import job passes Yandex a short-lived signed GitHub URL instead of relaying ISO bytes through the runner, verifies the result, and cannot delay or block sibling ISO tests.
- ISO testing supports x64 media only, uses KVM when the runner exposes `/dev/kvm`, and falls back to TCG software emulation otherwise.
- The quick Windows PE boot test uses a temporary raw FAT image instead of QEMU's experimental writable VVFAT backend. Windows PE writes the marker, signals completion over COM1, and shuts down before the runner mounts the FAT image read-only.
- Full installation testing includes structural ISO and WIM/ESD validation. If both test checkboxes are selected, the standalone Windows PE boot test is skipped rather than duplicating the ISO download and boot coverage.
- The full-install QEMU answer file and guest diagnostics use a temporary raw FAT image rather than QEMU's experimental writable VVFAT directory backend. It supplies the CI answer file and audit script and retains diagnostic logs, but it is not a result fallback: only a validated COM1 JSON payload can complete the audit. Once that result arrives, the host hides transient desktop UI, captures the success screenshot, and ends QEMU immediately. The tested ISO is not modified.
- The full installation test requires x64 KVM, UEFI Secure Boot with Microsoft-enrolled OVMF keys, a software TPM 2.0 provided by `swtpm`, image index 1, and at least 25 GiB free in the selected temporary work area. It derives a CI answer-file overlay from the ISO, sends boot keys only during a bounded window after OVMF starts the installation DVD, and requires the installed disk to reach Windows Boot Manager within 20 minutes. It automates only the ephemeral VM and never uploads the virtual disk.
- Tiny11 guest assertions cover setup-script completion, selected registry policy values, disabled services, removed Appx/capability/feature state, and removed Edge/OneDrive paths.

## Change checklist

When modifying workflow inputs or supported targets:

- Update `workflow_dispatch` inputs.
- Update the `Map inputs` step.
- Update documentation in `README.md` and `.agents/`.
- Check `uup-dump-get-windows-iso.ps1` target names and validation sets.

When modifying artifact names or locations:

- Update the upload artifact path list.
- Update checksum and verification instruction generation.
- Update `.gitignore` if new generated file patterns are introduced.
