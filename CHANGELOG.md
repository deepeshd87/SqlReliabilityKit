# Changelog

All notable changes to SqlReliabilityKit are documented here.
The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the
project uses [Semantic Versioning](https://semver.org/).

## [Unreleased]

## [0.10.0] - 2026-12-10

### Added
- `Test-SqlRestoreChain`: `-VerifyFiles` switch. Checks that the backup files the restore
  chain needs still exist (striped and mirrored backups supported) and moves
  `LastRestorable` back when one is missing. New `BackupFiles` output column. (#2)
- `Find-SqlQueryStoreRegression`: warns when Query Store is not `READ_WRITE` (OFF,
  READ_ONLY with the reason, or ERROR), so an empty result is not read as "no regressions". (#6)
- `Find-SqlQueryStoreRegression`: `-GroupBy QueryId|QueryHash`. `QueryHash` combines queries
  that differ only in literal values and detects plan changes by `query_plan_hash`. (#8)
- Behavioral tests for metric selection and unit conversion, the slowdown threshold, and
  wait statistics on SQL Server 2016; the `SlowdownThreshold` default is now actually
  asserted. (#10)

### Fixed
- `Find-SqlQueryStoreRegression -IncludeWaitStats`: `WaitStats` is now an empty list, not
  `$null`, for a query with no recorded waits (and on SQL Server 2016, where wait statistics
  are skipped).

### Known issues
- `Test-SqlRestoreChain` (logical mode) only sees backups taken on the instance it queries,
  so on Availability Group databases whose backups run on another replica it can report
  false positives (#3).

## [0.9.0] - 2026-12-09

### Added
- `Test-SqlRestoreChain`: `-MaxLogGapMinutes` parameter. Reports a FULL/BULK_LOGGED database
  when no log backup has followed its most recent full backup within the given interval. (#5)
- Continuous integration (GitHub Actions): manifest validation, Pester tests and
  PSScriptAnalyzer on Windows PowerShell 5.1 and PowerShell 7. (#11)
- Behavioral Pester tests for `Test-SqlRestoreChain` and `Find-SqlQueryStoreRegression`,
  using mocked dbatools calls (no SQL Server needed).
- Help text for `Find-SqlQueryStoreRegression -MinBaselineExecutionCount`.
- This changelog. (#9)

### Fixed
- `Test-SqlRestoreChain` (logical mode) now validates the restore chain by LSN instead of
  comparing the latest backup dates: the differential must be based on the most recent full,
  and each log backup must start where the previous one ended. A broken log chain is reported
  with the LSN range that is missing and the last point the database can be restored to. (#1)
- `Test-SqlRestoreChain` ignores copy-only backups and matches backup history on the
  database's `family_guid` (with the name as a tiebreaker when two databases share it), so
  renamed databases keep their history and dropped-and-recreated databases do not inherit
  the old one. (#2)
- `Test-SqlRestoreChain` reports when log backups cannot run because the log chain was reset,
  for example by switching to SIMPLE recovery and back without a new full backup.
- `Test-SqlRestoreChain` no longer reports a database as unhealthy in the normal period
  between a full backup and the next log backup; it is restorable to that full. (#5)
- `Test-SqlRestoreChain` calculates the RPO gap with the SQL Server's clock instead of the
  client's, so results are correct across time zones and on Azure SQL Managed Instance. (#4)
- `Find-SqlQueryStoreRegression`: `-MinExecutionCount`, `-MinBaselineExecutionCount` and
  `-MinTotalDurationMs` are now inclusive minimums, as documented (`>=` instead of `>`). (#7)
- Module manifest description now lists only features that ship, and `ReleaseNotes` points
  to this file. (#9)

### Known issues
- `Test-SqlRestoreChain` (logical mode) does not check that backup files still exist (#2),
  and on Availability Group databases it only sees backups taken on the instance it queries,
  so it can report false positives there (#3).

## [0.8.0] - 2026-09-26

### Added
- `Find-SqlQueryStoreRegression`: `-Metric` parameter (`Duration`, `CpuTime`, `LogicalReads`).
- `Find-SqlQueryStoreRegression`: `-IncludeWaitStats` switch for a wait-category breakdown of
  regressed queries (SQL Server 2017+).

## Earlier releases

Versions 0.2.0 (first release, 2026-08-18) through 0.7.x are not itemized here. See the
[PowerShell Gallery version history](https://www.powershellgallery.com/packages/SqlReliabilityKit)
and the Git commit history.