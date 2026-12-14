# simple-backup

Copies source folders to 1-3 target folders each, using `robocopy` (built into Windows).
Files already in a target with the same name, size and modified time are skipped.

## Setup

1. Copy `backup.conf.example` to `backup.conf` and edit it.
2. Dry run first: `backup.cmd -DryRun`
3. Real run: double-click `backup.cmd`, or run it from a terminal.

## Config (`backup.conf`)

```
# source ; target1 [; target2 [; target3]]
%USERPROFILE%\Documents ; E:\Backup\Documents ; \\nas\backup\Documents
D:\Odd;name | E:\Backup\Odd;name
```

- 1 to 3 targets per line. Separator `;`, or `|` on lines where a path contains `;`.
- Absolute paths only. `%ENV%` variables and surrounding quotes are allowed. `#` starts a comment.
- Save the file as UTF-8 (Notepad default) so umlauts in paths work.
- The whole config is checked before anything is copied. These are errors: a wrong number of
  targets, empty fields, relative paths, duplicate targets, and a target that equals or is
  nested inside its source (or the other way round).

## Options

| Option | Effect |
|---|---|
| `-DryRun` | Only list what would be copied or deleted (`robocopy /L`). |
| `-Mirror` | Also delete target files that no longer exist in the source (`robocopy /MIR`). Refuses an empty source and drive-root targets. |
| `-ConfigFile <path>` | Default: `backup.conf` next to the script. |
| `-LogDir <path>` | Default: `logs\` next to the script. One log per run; logs older than 90 days are deleted. |

## Behaviour

- Copies recursively, including empty folders, plus attributes and timestamps. NTFS
  permissions are not copied, so no admin rights are needed.
- Skips junctions and symlinks, `$RECYCLE.BIN`, `System Volume Information`, `Thumbs.db`,
  Office lock files (`~$*`) and `*.tmp`.
- Retries a failing file twice with a 5 s wait. Robocopy's default is 1,000,000 retries.
- `/FFT` allows 2 s of timestamp difference, so FAT/exFAT USB drives don't re-copy everything.
- A missing source or an unplugged target drive fails only that job; the other jobs still run.
- Exit code 0 means everything succeeded. 1 means a config error or at least one failed job.
  Details are in the log.

## Scheduled run

Task Scheduler, action "Start a program":
- Program: `C:\path\to\simple-backup\backup.cmd`
- "Last Run Result" shows `0x0` on success and `0x1` on errors.

## Tests

```
powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-Backup.ps1
```

This builds a throwaway tree under `%TEMP%`. It uses `subst` for a fake drive letter.

## Not included

- Versioning (keeping old file versions)
- Copying locked/open files (would need `/B` + VSS and admin rights)
- Notifications
