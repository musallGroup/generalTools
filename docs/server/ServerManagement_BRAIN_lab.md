---
tags:
  - Server
---
# Server Management - BRAIN lab

Tracking notes for the full data pipeline from acquisition setup to server to tape, and for confirming what's actually been safely archived vs. only staged. See also [[ServerManagement - IBI3]] for the Julich (IBI-3) server, which uses the same generalTools scripts but a different storage architecture.
## naskampa server partitions

`\\naskampa` has 3 partitions, each with its own independent TAPE_TRANSFER staging/manifest logic and a distinct intended purpose:
- **LTS** - large ephys data
- **LTS2** - imaging data
- **DATA** - SSD-backed, faster connection, but smaller; for dedicated projects needing heavy read/write, not general bulk storage

**In practice**, there's a group-level agreement that Musall group data should focus on LTS - this is why imaging data (nominally LTS2's purpose) also lives on LTS. So LTS is the practical default for this group despite the partition's nominal ephys-only purpose.

**Free space target**: LTS should ideally keep ~10TB free; should not be allowed to drop below 1TB free. As of 2026-08-05 (checked via `Y:` mapped drive): 3.08TB free of 75.18TB total (96% full) - below the 10TB target, needs active tape staging/archiving to bring back up.

**NAS-level recycle bin intercepts deletes (discovered 2026-08-07)**: naskampa has a Synology-style `@Recycle` folder at each share's root (e.g. `\\naskampa\lts\@Recycle\`), mirroring the original folder structure. A plain delete over SMB - even from a script (`os.unlink`/`Remove-Item`), not just Explorer - gets intercepted server-side and moved into `@Recycle` instead of actually freeing space. Confirmed directly: deleting 1121 hash-verified files (2758.34 GB) from `TAPE_TRANSFER\BpodBehavior` did not free that space on LTS - `@Recycle\TAPE_TRANSFER\BpodBehavior` grew to exactly 2758.34 GB, an exact match. **Any delete meant to reclaim real disk space must also purge `@Recycle` afterward** - deleting files already inside `@Recycle` is the standard way to permanently empty a NAS trash folder (doesn't re-intercept into another layer).

**Reliable free-space checking for naskampa UNC shares**: `fsutil volume diskfree \\share` and PowerShell's `(New-Object -ComObject Scripting.FileSystemObject).GetDrive(...)` are NOT reliable here - FSO returned an identical, bogus `4096.00 GB` TotalSize for both LTS (really ~75TB) and DATA (really ~21TB). Reliable method: map a fresh, previously-unused drive letter (`net use <letter>: \\naskampa.kampa-10g\<share> /persistent:no`), then `Get-PSDrive <letter> | Select Used, Free` - matched known-good historical figures exactly. Always `net use <letter>: /delete /y` afterward, and check `net use` first for stale/colliding mappings (an already-mapped letter silently returns wrong data instead of erroring).

## Workflow

Four scripts, all in the generalTools repo (`C:\Users\musall\Documents\GitHub\generalTools\`):

1. **Setup -> server**: `serverTransfer.py` (+ MATLAB wrapper `runServerTransfer.m`, which forwards all CLI flags via `system()`) copies data from an acquisition rig's local/USB drive to an explicit `--target-root`, e.g. `\\naskampa\lts\`. Default MOVE threshold 10GB; includes retry logic (10 retries, 10s delay by default) for transient USB-bridge failures.
   - e.g. `[st,out] = runServerTransfer('F:\BpodBehavior\427','\\naskampa\lts\', '--dry-run')`
   - `runServerTransfer.m` also has a `'SafeMove', true` option (added 2026-08-06, simplified 2026-08-09) that forces `--maxSize 0` and makes a single call - see "Safely moving" section below for details. Combines fine with `--move-ext`/`--move-keyword` now.
2. **Server -> tape**: `tapeTransfer.py` stages `\\naskampa\lts\<Category>\<id>` (e.g. `BpodBehavior\462`) into `\\naskampa\lts\TAPE_TRANSFER\<Category>\<id>`.
   - Default: COPY everything; MOVE only files >20GB (or matching `--move-ext`/`--move-keyword`), deleting the source once verified.
   - IT then archives the TAPE_TRANSFER folder to physical tape and clears it afterward.
3. **Cleanup**: `tapeTransferOrphanCleanup.py` (built 2026-08-05) finds source files that still exist locally, match a manifest entry, and qualify as "large" (MOVE-category), but whose TAPE_TRANSFER copy is already gone. Dry-run by default; `--delete` only removes candidates older than `--min-age-days` (default 30).

Both `serverTransfer.py` and `tapeTransfer.py` log every action (COPY/MOVE/DEL-SRC) to a manifest at `<source>\.tape_transfer\manifest.ndjson` - a separate manifest file per stage, at that stage's own source folder.

### Script versions (generalTools repo)
| Script | Version | Note |
|---|---|---|
| `tapeTransfer.py` | 1.0.3 | 1.0.2 UNC alias normalization; 1.0.3 ported `move_with_verify()` (single-pass safe move) |
| `serverTransfer.py` | 1.0.4 | 1.0.2 fixed empty target folders; 1.0.3 added `--target` (explicit destination, for renames); 1.0.4 added Windows long-path `\\?\` support + `move_with_verify()` |
| `tapeTransferOrphanCleanup.py` | 1.0.2 | UNC alias normalization added (imports `tapeTransfer.normalize_unc_root`) |

## Safely moving (not just copying) large datasets

**Current mechanism (2026-08-09): `move_with_verify()`, built directly into `serverTransfer.py`/`tapeTransfer.py`'s MOVE-category handling.** Single pass, no manual orchestration needed:
1. **Try `os.rename()` first.** Purely a directory-entry change - file content is never read or rewritten - atomic, no verification needed. This is the path taken every time for `tapeTransfer.py` (source and target are always same-volume by construction) and for any same-share `serverTransfer.py` move.
2. **On rename failure (cross-volume)**: copy (with existing retry-on-exception logic), then hash-verify (partial blake2b) against the source before deleting anything. A `copy2()` call completing without raising isn't on its own proof of a correct copy. On a verification mismatch, retries **once** (delete the bad copy, copy again, verify again) - a second consecutive mismatch is surfaced as an error with the source kept intact, not retried indefinitely.

This replaces the old two-pass pattern (manual Pass 1 copy-only + Pass 2 `--maxSize 0` verified-delete) that used to be needed because MOVE-category files with no pre-existing destination just called raw `shutil.move()` - copy then delete, no integrity check on that specific copy. Ported to both scripts identically; ~18 automated checks each (same-volume fast path, cross-volume success, persistent-mismatch gives up cleanly, transient-mismatch recovers) plus end-to-end smoke tests, run on a dev copy and swapped into production only after two live migrations both completed their (old-style) Pass 2 cleanly.

**`runServerTransfer.m` `SafeMove` option (added 2026-08-06, simplified 2026-08-09)**: now just forces `--maxSize 0` (stripping any user-supplied `--maxSize`, with a warning) and makes **one** call - `move_with_verify()` in the Python script handles the rest. The old multi-pass orchestration (Pass 1 dry-run check -> Pass 1 live copy -> Pass 2 live verified-delete, and the now-unused helper functions `hasFlag`/`removeFlag`/`parseTransferSummary`) was removed. Verified backward-compatible: every caller (`cc_afterExperimentScript_SM.m` and others) only ever consumes `[status, out]`, never the `cmd` output whose shape changed - confirmed via `checkcode` (clean) plus an end-to-end MATLAB smoke test.

**`--move-ext`/`--move-keyword` now combine fine with `SafeMove`** - the old incompatibility (Pass 1's "must be 0% MOVE" check aborting when those flags forced some files to MOVE) no longer applies, since there's no separate COPY-only pass to protect.

**Windows long-path support (`serverTransfer.py` 1.0.4)**: confirmed via direct test that `os.makedirs()`/`shutil.copy2()` raise `WinError 206` on naskampa shares well under 300 chars (PowerShell/Explorer tolerate much longer paths on the same shares - the old 240-char guard was a real necessity, not excess caution). Fix: all file I/O now goes through `lp_*()`/`long_path()` helpers that prefix paths with `\\?\` (`\\?\UNC\` for UNC), bypassing MAX_PATH per-process, no admin/registry change needed. Surfaced by the PNPdata migration, where ~2401 files (SpikeInterface/OpenEphys/phy outputs, not all disposable cache) were being silently skipped.

**Gotcha: git object files are read-only, block plain delete.** A migrated tree containing a `.git` repo will have `.git\objects\*` blobs marked read-only (git's own protection for its object database) - a verified-delete will hash-match fine but the `unlink()` itself fails with `WinError 5: Access is denied`. Not data loss (source correctly kept, both copies verified identical) - just needs the read-only attribute cleared before the delete can succeed. Found on the PNPdata migration (60 files under `Other\Bristol\flexProbe\.git\`).

## Practical example: cc_afterExperimentScript_SM.m
`C:\Users\musall\Documents\GitHub\cortexCam\PlayGround\Simon\cc_afterExperimentScript_SM.m` - real-world usage of stage 1 (setup -> server). Loops over a list of animal IDs, runs dim reduction (`cc_bpodDimReduction`), then per animal branches on a `moveAll` toggle:

```matlab
if moveAll   % clearing an external HDD - safe move everything
    [status, out] = runServerTransfer(src, serverRoot, 'SafeMove', true);
else         % routine incremental copy
    [status, out] = runServerTransfer(src, serverRoot, ...
        '--move-keyword uint16.dat --move-ext .avi .mp4 .mkv');
end
if status ~= 0
    error('Transfer failed for animal %s (external -> server). Exit code: %d', ids{i}, status);
end
```

In the non-`moveAll` branch, raw binary/video files (`uint16.dat`, `.avi`/`.mp4`/`.mkv`/`.tif`) are forced to MOVE via `--move-keyword`/`--move-ext`; everything else defaults to COPY - this now also benefits from `move_with_verify()`'s hash-verified delete for those forced-MOVE files (previously an unverified `shutil.move()`), with no script changes needed. Has a commented-out final block calling `checkServerDataConsistency_SM.m` for a source-vs-server consistency check (not yet reviewed in detail).

## Important caveat

**The manifest is a historical log, not a live state.** A `DEL-SRC`/`MOVE` entry only means "at that timestamp, this action happened" - it says nothing about whether the file currently exists in source, in TAPE_TRANSFER, or on tape. Files have been seen to reappear in source after being moved out (re-verified and re-deleted safely when caught).

Neither script can independently confirm a file actually made it onto physical tape. An empty/missing TAPE_TRANSFER subfolder is the *expected* state after successful archiving, but is not proof of it.

## UNC host alias fix (2026-08-05)

`\\naskampa` is reachable under two different UNC paths depending on connection: `\\naskampa.kampa-10g\lts\...` on 10G-connected PCs, `\\naskampa\lts\...` otherwise - both point to the identical physical share. Share-name casing has also varied in practice (`lts` vs `LTS`).

- **Not actually broken**: `tapeTransfer.py`'s manifest matching keys only on relpath+size+mtime (never the source/target root string), and reading `<source>\.tape_transfer\manifest.ndjson` via either alias hits the same physical file over SMB. Only symptom was cosmetic - the `source_root`/`target_root` strings *logged inside* manifest records varied by whichever alias was typed that day (confirmed in animal 426's manifest history).
- **Actually broken**: `serverTransfer.py`'s `validate_source_target_relationship()` safety check (guards against target==source, target-inside-source, source-inside-target) does a string prefix comparison that does NOT canonicalize hostnames. If `--source` and `--target-root` were given via different aliases for the same physical share, the overlap could go undetected.
- **Fix**: added `normalize_unc_root()` to all three scripts (canonicalizes the naskampa host alias + lowercases the share name), applied to `--source`/`--target-root` before any path computation. Verified end-to-end against 462 using the `.kampa-10g`/uppercase alias - correctly normalized in logs, identical result to the standard alias.

## 10G routing issue - summary for IT (updated 2026-09-15, still unresolved)

**Problem**: on this machine (musall), traffic to `naskampa.kampa-10g` (10.3.2.103) goes out over the 1G network adapter instead of the 10G one - despite both the 10G adapter and the DNS alias being set up correctly. No error, just quietly slow (measured ~40 MB/s, i.e. 1G-adapter speed, instead of the ~390 MB/s the 10G link is capable of).

**Cause**: a network route pushed to this machine (likely via DHCP) sends all traffic for `10.3.2.0/24` - the subnet naskampa is on - through the 1G adapter via a gateway, even though this machine has its own direct 10G connection to that same subnet. That route has a very low priority number, so it always wins over the correct direct 10G path.

**Status**: The issue is not tied to restarting the machine - it reappears on its own, most likely every time the 10G adapter renews its network lease (roughly every 2 hours), so it comes back continuously, not just after a reboot.

**Impact when fixed**: temporarily removing the bad route (requires admin rights) restored full 10G speed immediately - file transfer went from ~13-15 MB/s to ~389 MB/s, a ~26-30x improvement. So the 10G hardware and cabling are fine; this is purely a routing/network-configuration issue.

**Ask for IT**: please either (a) fix the routing so this machine's traffic to `10.3.2.0/24` always prefers its own direct 10G connection over the 1G fallback route, or (b) let us know if that low-priority route is deliberate (e.g. for monitoring/security reasons) so we understand the constraint.

**Current update**: The best fix is to disable the 1G connection in the network settings to force usage of the 10G network.

## removeEmptyFolders.py (built 2026-08-06)

Finds folders with no files anywhere below them - a side effect of `serverTransfer.py` pre-1.0.2 eagerly mirroring empty directories onto the target (fixed in 1.0.2, see version table above). Default dry-run; `--delete` removes them; `--move-to <path>` relocates them instead (mirroring their relative path) so you can visually confirm the moved tree is 0 files/0 bytes before deleting it yourself.

Post-order recursive scan (not `os.walk(topdown=False)`, which can't see same-pass sibling removals) so multi-level empty trees cascade correctly in one run. Two bugs fixed during first real use: (1) `all(gen(...))` short-circuits and skips scanning later siblings - needed a list comprehension to force full evaluation; (2) a folder containing an identically-named empty subfolder (e.g. `alignMultiROI\alignMultiROI`) crashed `--move-to` via a `shutil.move` destination collision - fixed by `rmdir`-ing the source shell instead when the destination already exists as a directory.

## Findings log

**2026-08-05**
- `TAPE_TRANSFER\BpodBehavior\` currently has subfolders for 458, 460, 461, 462 (still staged, not yet cleared by IT).
- Animal 426: `TAPE_TRANSFER\BpodBehavior\426` no longer exists. Manifest shows 83 MOVE + 7 DEL-SRC entries (6 distinct large PuffyPenguin `.dat` files, ~54-113GB each, dated 2026-01-25 to 2026-06-16), now absent from both source and target. Presumed archived to tape, unconfirmed.
- 462 fully transferred live: 995 copied, 38 moved, 0 errors.
- 461 running; 2986, 2985, 2984 queued.

**2026-08-06**
- Used `removeEmptyFolders.py --move-to \\naskampa\lts\emptyFolders` on `2p_PuffyPenguin` (animals 479-482): 453 + 373 folders moved, verified 0 files/0 bytes at destination. Awaiting manual delete once visually confirmed.
- Started an IT-approved exception move: `TAPE_TRANSFER\BpodBehavior` LTS -> DATA partition, to regain LTS space. Using the two-pass SafeMove pattern manually (Pass 1 copy launched live in background, ~2991 files). Pass 2 (verified delete) not yet run - still needs to happen once Pass 1 finishes.

**2026-08-07**
- Pass 1 copy crashed after 1121/2991 files (2758.34 GB) with `OSError: No space left on device` - turned out to be LTS itself (the source) hitting 0.00 GB free mid-job (its own log/manifest writes need tiny headroom), not the DATA target as first suspected - see the reliable free-space-checking note above.
- Built `verifiedDeleteExisting.py` (generalTools) as a scoped companion: walks only the DESTINATION tree (so it can never touch not-yet-copied source files) and hash-verifies each file against its LTS source before deleting the source copy. Live run: 1121/1121 verified and deleted, 1 harmless mismatch (the transfer's own in-progress log file), 0 errors.
- Discovered the deletes didn't actually free space - see `@Recycle` note above. 2758.34 GB confirmed sitting in `@Recycle\TAPE_TRANSFER\BpodBehavior`, exact match to what was "deleted". User purged it manually, confirmed LTS free space rose from 0.00 GB to 2164.50 GB.
- Resumed Pass 1 for the remaining 1870 files (background run, started 00:06, finished 08:33): 1870/1870 copied, 0 errors. Combined with round 1, all 2991 files now exist on both LTS and DATA.
- Ran Pass 2 (`--maxSize 0`) dry-run then live: 1867/1870 verified-deleted, 0 errors; 3 files skipped (all 0-byte - `should_move()`'s strict `size > max_bytes` never treats a 0-byte file as MOVE-category even at `--maxSize 0`, so they fall through to ordinary manifest-skip logic; harmless, both copies intact).
- **Migration complete**: 2988/2991 `BpodBehavior` TAPE_TRANSFER files verified byte-identical on DATA and removed from LTS; 3 negligible 0-byte files remain untouched on LTS. `@Recycle` again holds ~5032 GB from this round pending a manual purge to actually reclaim the space.

**2026-08-08/09**
- Migrated `2P_PuffyPenguin\missingBehavior` (LTS `Projects` -> LTS `TAPE_TRANSFER` -> DATA): 438/438 at each stage, 0 errors.
- Staged 6 more BpodBehavior animals (2972-2977, ~4.4TB) LTS -> LTS `TAPE_TRANSFER` via `tapeTransfer.py` default `--maxSize 20`: 0 errors across all 6.
- Migrated `invivo_ephys\PNPdata` LTS -> DATA `Projects\PNPanalysis\PNPdata` (using the new `--target` explicit-path flag, since destination doesn't mirror source's relative path) - surfaced both the long-path bug (fixed in 1.0.4) and the git-read-only gotcha (both described above). Final: all ~24,987 real files verified migrated, 0 errors after manually clearing read-only + deleting the 60 git object files.
- Second `TAPE_TRANSFER\BpodBehavior` batch (LTS -> DATA, the 6 newly-staged animals): 2002/2002 copied, 2000/2002 verified-deleted (2 pre-existing 0-byte skips), 0 errors.
- Built, tested (18/18 checks + smoke tests each), and swapped in `move_with_verify()` for both scripts, then simplified `runServerTransfer.m`'s `SafeMove` - see "Safely moving" section above for the full mechanism.

## Open follow-up

- [ ] Ask IT whether they can provide a tape-inventory manifest (files confirmed written to tape, ideally with source path) to cross-reference against the local manifest.
- [ ] Once available, extend the orphan-cleanup check (or build a new one) to flag MOVE/DEL-SRC entries not covered by IT's tape inventory - i.e. genuinely missing data vs. staged-and-cleared.
- [ ] Send the 10G routing issue above to IT (still unresolved as of 2026-09-15, over a month after first found) - ask whether the low-priority route to `10.3.2.0/24` serves a purpose beyond fallback-for-non-10G-machines, and if not, get it fixed for 10G-connected workstations.
- [ ] Check for leftover empty folders on the LTS side of the now-migrated trees with `removeEmptyFolders.py`.
- [x] Consider asking IT whether `@Recycle` retention can be shortened/disabled for `TAPE_TRANSFER` staging areas specifically, since files there are already hash-verified elsewhere before deletion and don't need NAS-level trash protection.