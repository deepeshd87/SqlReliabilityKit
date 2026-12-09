# Changelog

All notable changes to SqlReliabilityKit are documented here.
The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the
project uses [Semantic Versioning](https://semver.org/).

## [Unreleased]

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
- `Test-SqlRestoreChain` no longer reports a database as unhealthy in the normal period
  between a full backup and the next log backup; it is restorable to that full. (#5)
- `Test-SqlRestoreChain` calculates the RPO gap with the SQL Server's clock instead of the
  client's, so results are correct across time zones and on Azure SQL Managed Instance. (#4)
- `Find-SqlQueryStoreRegression`: `-MinExecutionCount`, `-MinBaselineExecutionCount` and
  `-MinTotalDurationMs` are now inclusive minimums, as documented (`>=` instead of `>`). (#7)
- Module manifest description now lists only features that ship, and `ReleaseNotes` points
  to this file. (#9)

### Known issues
- `Test-SqlRestoreChain` (logical mode) checks backup dates, not LSN continuity, so a broken
  log chain can still be reported as healthy (#1). It matches history by database name and
  counts copy-only backups (#2), and can report false positives on Availability Group
  databases (#3).

## [0.8.0] - 2026-09-26

### Added
- `Find-SqlQueryStoreRegression`: `-Metric` parameter (`Duration`, `CpuTime`, `LogicalReads`).
- `Find-SqlQueryStoreRegression`: `-IncludeWaitStats` switch for a wait-category breakdown of
  regressed queries (SQL Server 2017+).

## Earlier releases

Versions 0.2.0 (first release, 2026-08-18) through 0.7.x are not itemized here. See the
[PowerShell Gallery version history](https://www.powershellgallery.com/packages/SqlReliabilityKit)
and the Git commit history.
