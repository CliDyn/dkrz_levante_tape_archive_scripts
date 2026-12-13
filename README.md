# DKRZ Levante Tape Archive Scripts

Scripts to archive data to the DKRZ tape archive (Versity) on Levante and get it back. The archive is accessed with `atlas` (`module load tape`); `packems` only plans how files are split into tar balls.

## Scripts

### `archive.sh`
Archives one directory:
- Plans the tar balls: by default ~190 GB tar balls with `packems -N`, or per variable for AWI-ESM3 experiments (`--mode awiesm3`, see below)
- Packs one tar ball at a time on scratch and checks the `tar` exit code
- Optionally compresses each tar ball with zstd (`--zstd`, writes `.tar.zst`); `--mode awiesm3` decides per tar ball
- Uploads each tar ball with `atlas cp --checksum md5` while the next one is packed
- Optionally compares a local `md5sum` with the md5 stored in the archive (`--md5`)
- Optionally compares each tar ball against the source files with `tar --compare` (`--compare`)
- Optionally removes each tar ball from scratch once its checks passed (`--delete-scratch`), so scratch only holds a few tar balls at a time
- Sets the group of every archived file and of the folders it creates (`--group`, default the project in DEST), because `atlas cp` always uses your primary group
- Uploads `INDEX.txt` (which file is in which tar ball) and `<name>_meta.tar` (plan, logs, checksums)
- Never modifies the source

The first real run copies the scripts to `<state>/tool/` (with the git commit in `tool/VERSION`). Follow-up jobs run that copy, and starting the same command from the repository again hands over to it, so changes to the repository never reach an archive in progress; `--update-tool` replaces the copy. A job runs for at most 2 days. When fewer than `--margin-hours` (default 4) are left, it starts no new tar ball, waits for the running uploads and submits itself again. Resubmitting the same command by hand also resumes after a failure; finished tar balls are skipped. When the run used `--md5` and `--compare` and every tar ball passed all checks, it writes `delete_source.sh` to the state directory. Deleting the source is left to you.

### `--mode awiesm3` (`plan_awiesm3.py`)
For an AWI-ESM3 experiment folder, so that single variables can be retrieved, e.g. to cmorize them again, without the whole experiment:
- **Output** (`outdata/oifs`, `outdata/fesom`, `outdata/lpj_guess`): one variable per tar ball. If all years of a variable fit below `--max-gb` (default 300 GB on tape), they go into one tar ball; otherwise the years are split into chunks of 1, 2, 5, 10, 20, 25, 50 or 100 years, aligned to the calendar. Variables smaller than `--min-gb` (default 10 GB) are bundled per component and output stream (e.g. `oifs/atmos_mon_bundle_1850-1999.tar`).
- **Restarts**: one tar ball per restart date with all components (`restart/restart_18511231.tar.zst`); restart files without a date go into `restart/restart_common.tar`.
- **Logs and config**: `log/`, `config/`, `scripts/`, `bin/`, `.venv*` and the rest of the folder go into `logs_config.tar.zst`. From `run_*/work` only small logs that exist nowhere else are taken (`debug.root.03`+, `*.log`, `*.clock`, ...); the rest of `work/` holds copies of output, restarts and of the logs in `log/`.
- **Not archived**: `input/`, `run_*/input`, `run_*/bin`, `outdata/fesom/regridded`, `outdata/fesom_damaged_links`, links named `outdata/*/*.damaged`.
- **Rerun years**: a year that was run again keeps each version with the run dates appended (`x_2044-2044.nc_20420101-20431231`), and a link with the plain name points to the version in use. That version goes with its variable; versions no link points to go into `<component>/superseded_<years>.tar`.
- Files whose names match none of the known patterns are packed by folder into `other/` and listed in the dry run.
- Compression is measured on a sample of each variable; a tar ball is compressed only if zstd shrinks it by 1.2x or more. Model output in netCDF without internal compression usually does not compress, LPJ-GUESS text output and restarts do.

The years are read from the file names (`<stream>_<var>_YYYY-YYYY.nc`, `<var>.fesom[.gr].YYYY.nc`, `lpj_guess/YYYYMMDD-YYYYMMDD/`), so any start year and run length works. Run `--dry-run` first: it lists every tar ball with its estimated size on tape, what is left out, and files that matched no pattern.

#### Part of a run that is still going (`--years Y0-Y1`)
Only output, restarts, run folders and the logs, configs and scripts with run dates in their names (`..._18500101-18511231...`) of those years are packed. Restarts from before the first output year (e.g. `lpjg_state_1850`) count as the initial state and go with the part that holds that year. Files without a year (`bin/`, `src/`, `.venv*`, the experiment log, job logs named by Slurm id, restart grids) go into `logs_config_undated.tar`, `restart/restart_common.tar` and `other/` as a snapshot. These tar balls are marked `keep` in `plan/tars.tsv`. The running model may change their files while they are packed, which is tolerated, and `delete_source.sh` never deletes them.

Each part gets its own name (`<experiment>_1850-2049`), and so its own state and staging folders. Give it its own archive folder too, e.g. `/hsm/arch/<project>/<user>/<experiment>/1850-2049`: `archive.sh` refuses a folder that already holds an `INDEX.txt`.

### `delete_source.py`
Called through the `delete_source.sh` that `archive.sh` writes. Dry run by default. It refuses to delete until every tar ball is written to tape (flag `a` in `atlas ls -l`), and only removes files whose type, size and mtime still match what was packed. Files that were never packed are listed and kept, and so are the files of `keep` tar balls from a `--years` archive. Afterwards it removes every folder under the source that is empty, including folders that were empty from the start (those are not in the archive), and then the source folder itself if nothing is left in it. Deleted files are listed in `deleted_<date>.log` in the state directory. File checks and deletions run in parallel (`--jobs N`, default 32).

### `retrieve.sh`
Gets files back from an archive folder written by `archive.sh` or by `packems -a`:
- Reads `INDEX.txt` and selects files (`--match REGEX` on the original path, default all)
- Stages only the tar balls that hold them from tape, then downloads them to scratch a few at a time
- Checks the md5 against the archive where one is stored
- Unpacks below `--to DIR` as `<source folder name>/...`, or to the original paths with `--restore`
- Never overwrites existing files, and removes each downloaded tar ball once unpacked

Resubmitting the same command resumes; unpacked tar balls are skipped.

## Quick Start

```bash
# 1. Log in to the archive (valid for 30 days)
module load tape
atlas login

# 2. Preview the plan
./archive.sh --dry-run /work/<project>/<user>/<experiment> /hsm/arch/<project>/<user>/<experiment>

# 3. Archive (the state directory must exist for the Slurm log)
ST=/work/<project>/<user>/archive_state/<experiment>
mkdir -p $ST
sbatch -o $ST/archive_%j.log archive.sh --md5 --compare --delete-scratch --zstd \
    /work/<project>/<user>/<experiment> /hsm/arch/<project>/<user>/<experiment>

#    For an AWI-ESM3 experiment, add --mode awiesm3 (no --zstd needed)
./archive.sh --mode awiesm3 --dry-run /work/<project>/<user>/runtime/<experiment> /hsm/arch/<project>/<user>/<experiment>

# 4. Later, once the tar balls are on tape
$ST/delete_source.sh        # dry run
$ST/delete_source.sh --yes  # delete

# 5. Get files back
./retrieve.sh --dry-run --match '/restart/' /hsm/arch/<project>/<user>/<experiment>
sbatch retrieve.sh --match '/restart/' --to /work/<project>/<user>/restored \
    /hsm/arch/<project>/<user>/<experiment>

# With --mode awiesm3, one variable for some years only stages the tar balls holding it
./retrieve.sh --dry-run --match 'outdata/oifs/atmos_day_ml_pfull_19[0-4]' /hsm/arch/<project>/<user>/<experiment>
```

Change `#SBATCH --account` in both scripts to the project that should be charged. Without `-o`, the Slurm log is written to the directory you submit from.

## Options

### `archive.sh`

| Option | Description |
|--------|-------------|
| `--mode MODE` | `generic` (default, packems) or `awiesm3` (per-variable tar balls) |
| `--md5` | Compare `md5sum` of each local tar ball with the md5 stored in the archive |
| `--compare` | Compare each tar ball against the source files (`tar --compare`); when it finds differences it compares once more, because a brief read error on /work looks like one |
| `--delete-scratch` | Remove each tar ball from scratch once all enabled checks passed (needs `--md5`) |
| `--zstd` | generic: compress tar balls with zstd, using all CPUs of the job (awiesm3 decides per tar ball) |
| `--zstd-level N` | zstd level, default 3 (implies `--zstd`) |
| `--window N` | Max tar balls on scratch, being packed or waiting for upload; default 3 with one packer, 2×packers+1 with more |
| `--packers N` | Pack N tar balls at the same time; default 2 in awiesm3, 1 in generic. Reading the source limits the speed: one packer gets about 18–29 TB/day from /work, two got 39–50 TB/day (piControl, December 2026). zstd threads are split between the packers |
| `--target-gb N` / `--max-gb N` | generic: tar ball size before compression, default 190 / 200 GB |
| `--min-gb N` / `--max-gb N` | awiesm3: tar ball size on tape, default 10 / 300 GB |
| `--years Y0-Y1` | awiesm3: only these model years, for a run that is still going (see above) |
| `--exclude GLOB` | awiesm3: leave out files and folders whose path below SOURCE matches (repeatable, e.g. `'outdata_*_crash*'`), for files that are not readable or not wanted. They stay in the source, `delete_source.sh` lists them as never packed, and the plan lists them under "Not archived" |
| `--group NAME` | Group of the archived files and of folders the run creates, default the project in DEST |
| `--staging DIR` | Tar balls, default `/scratch/<u>/<user>/archive_staging/<name>` |
| `--state DIR` | Plan, logs, checksums, `delete_source.sh`, default `/work/<project>/<user>/archive_state/<name>` |
| `--margin-hours N` | Start no new tar ball when fewer than N hours of the job are left, default 4 |
| `--no-resubmit` | Do not submit a follow-up job when the time limit stops this one |
| `--update-tool` | Replace the copy of the scripts in `<state>/tool` with the version you start |
| `-n, --dry-run` | Only create and show the packing plan |

### `retrieve.sh`

| Option | Description |
|--------|-------------|
| `--match REGEX` | Only files whose original path matches (Python regex, repeatable) |
| `--to DIR` | Unpack below DIR, default `/scratch/<u>/<user>/retrieve/<name>` |
| `--restore` | Unpack to the original paths instead |
| `--staging DIR` | Downloaded tar balls, default `/scratch/<u>/<user>/retrieve_staging/<name>` |
| `--window N` | Tar balls downloaded ahead of unpacking, default 3 |
| `--keep-tars` | Keep the downloaded tar balls |
| `-n, --dry-run` | Only show which files and tar balls would be fetched |

## Archive locations

| Path | Copies | Kept until |
|------|--------|------------|
| `/hsm/arch/<project>` | Hamburg only | project end + 1 year |
| `/hsm/double/<project>` | Hamburg and Garching | project end + 1 year |
| `/hsm/doku/<project>` | Hamburg and Garching | project end + 10 years, curated by DKRZ (Archive Long-Term quota) |

`/hsm/doku` cannot be written by users; ask support@dkrz.de to take data over from `/hsm/arch`.

## Notes

- Every archived file is accounted as at least 1 GB, which is why small files are packed
- Quota counts the size on tape, and tar alone does not compress; use `--zstd` for model output
- `atlas cp` gives new files your primary group, ignoring the source file and the destination folder; `archive.sh` fixes this with `atlas chown`
- An upload first lands in the archive's disk cache (flag `-o--v`); DKRZ writes it to tape later (flag `a`)
- Files on tape only must be staged (`atlas stage`) before `atlas cp` can read them; a tape recall takes minutes even for small files
- Files in folders starting with `.` and Slurm output files are not written to tape when archived unpacked; inside a tar ball they are safe
- On the `shared` partition Slurm assigns one CPU per ~0.9 GB of `--mem`, and CPUs are what is charged
- Documentation: https://docs.dkrz.de/doc/datastorage/versity/index.html

## License

GPL-3.0
