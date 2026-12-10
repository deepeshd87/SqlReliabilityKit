function Resolve-SrkRestoreChain {
    <#
    .SYNOPSIS
        Works out how far one database can be restored from its msdb backup history.

    .DESCRIPTION
        Internal helper for Test-SqlRestoreChain. Takes the backup history rows for a single
        database (the most recent non-copy-only FULL backup and every DIFFERENTIAL and LOG
        backup after it) and walks the restore chain by LSN:

        1. Base: the most recent FULL backup, plus the most recent DIFFERENTIAL whose
           differential_base_lsn matches that FULL's checkpoint_lsn (if any).
        2. Log chain (FULL and BULK_LOGGED recovery): the first LOG backup must start at or
           before the base's last_lsn and end after it; each following LOG backup must start
           exactly where the previous one ended (first_lsn = previous last_lsn).

        It returns the last point the chain can be restored to, the backups that make up that
        chain in restore order (ChainBackups), and any problems found. It does not check that
        backup files still exist; Test-SqlRestoreChain -VerifyFiles does that using ChainBackups.
    #>
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param (
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]]$Backup,

        [string]$RecoveryModel,

        [AllowNull()]
        [object]$NextLogBackupLsn,

        [AllowNull()]
        [object]$LastLogEver,

        [datetime]$ServerNow,

        [int]$MaxLogGapMinutes = 0
    )

    # LSNs are numeric(25,0), which overflows [long]/[double]; [decimal] holds them exactly.
    # Values arrive as strings (the query casts them) and may be $null or DBNull.
    $toLsn = {
        param($Value)
        $text = "$Value"
        if ([string]::IsNullOrWhiteSpace($text)) { return $null }
        [decimal]::Parse($text, [System.Globalization.CultureInfo]::InvariantCulture)
    }

    $issues = [System.Collections.Generic.List[string]]::new()
    $result = [ordered]@{
        LastFull       = $null
        LastDiff       = $null
        LastLog        = ($LastLogEver -as [datetime])
        LastRestorable = $null
        ChainBackups   = @()
        Issues         = $null
    }

    $rows  = @($Backup | Where-Object { $_ -and -not [string]::IsNullOrWhiteSpace("$($_.BackupType)") })
    $fulls = @($rows | Where-Object { "$($_.BackupType)" -eq 'D' } | Sort-Object { $_.FinishDate -as [datetime] } -Descending)

    # 1. Base FULL backup.
    if ($fulls.Count -eq 0) {
        $issues.Add('No FULL backup found - chain has no base.')
        $result.Issues = $issues.ToArray()
        return [PSCustomObject]$result
    }

    # The backups a restore to LastRestorable would use, in restore order.
    $chainBackups = [System.Collections.Generic.List[object]]::new()

    $full           = $fulls[0]
    $fullFinish     = $full.FinishDate -as [datetime]
    $fullCheckpoint = & $toLsn $full.CheckpointLsn
    $result.LastFull = $fullFinish

    # 2. Most recent DIFFERENTIAL based on that FULL.
    $diffs = @($rows | Where-Object { "$($_.BackupType)" -eq 'I' } | Sort-Object { $_.FinishDate -as [datetime] } -Descending)
    $diff  = $null
    foreach ($candidate in $diffs) {
        $candidateBase = & $toLsn $candidate.DifferentialBaseLsn
        if ($null -ne $candidateBase -and $candidateBase -eq $fullCheckpoint) {
            if (-not $diff) { $diff = $candidate }
        }
        elseif (($candidate.FinishDate -as [datetime]) -gt $fullFinish) {
            $issues.Add("A DIFFERENTIAL backup (finished $($candidate.FinishDate)) is not based on the most recent FULL backup (finished $fullFinish), so it cannot be restored on top of it.")
        }
    }

    $base     = $full
    $baseKind = 'FULL'
    $chainBackups.Add($full)
    if ($diff) {
        $chainBackups.Add($diff)
        $base     = $diff
        $baseKind = 'DIFFERENTIAL'
        $result.LastDiff = $diff.FinishDate -as [datetime]
    }
    $baseFinish  = $base.FinishDate -as [datetime]
    $baseLastLsn = & $toLsn $base.LastLsn
    $result.LastRestorable = $baseFinish

    # 3. LOG chain, for recovery models that support it.
    if ($RecoveryModel -in @('FULL', 'BULK_LOGGED')) {

        if ([string]::IsNullOrWhiteSpace("$NextLogBackupLsn")) {
            $issues.Add('Log backups cannot run: the log chain was reset (for example by switching to SIMPLE recovery and back) and no FULL or DIFFERENTIAL backup has been taken since.')
        }

        $logs = @(
            $rows |
                Where-Object { "$($_.BackupType)" -eq 'L' } |
                Where-Object { $l = & $toLsn $_.LastLsn; $null -ne $l -and $l -gt $baseLastLsn } |
                Sort-Object { & $toLsn $_.FirstLsn }
        )

        if ($logs.Count -eq 0) {
            if (-not ($LastLogEver -as [datetime])) {
                $issues.Add("Recovery model is $RecoveryModel but no LOG backup exists - point-in-time recovery is not possible.")
            }
            else {
                # Normal right after a FULL/DIFFERENTIAL: restorable to the base until the next
                # log backup runs. Only report it once the expected log interval has passed.
                $minutesSinceBase = (New-TimeSpan -Start $baseFinish -End $ServerNow).TotalMinutes
                if ($MaxLogGapMinutes -gt 0 -and $minutesSinceBase -gt $MaxLogGapMinutes) {
                    $issues.Add("No LOG backup since the most recent $baseKind ($([math]::Round($minutesSinceBase)) minutes ago) - exceeds MaxLogGapMinutes $MaxLogGapMinutes.")
                }
            }
        }
        else {
            $previousEnd    = $baseLastLsn
            $previousFinish = $baseFinish
            $previousKind   = $baseKind
            foreach ($log in $logs) {
                $logFirst = & $toLsn $log.FirstLsn
                $logLast  = & $toLsn $log.LastLsn

                # The first log may start before the base ends (it was running during the
                # backup); after that, each log must start exactly where the previous ended.
                $connects = if ($previousKind -eq 'LOG') { $logFirst -eq $previousEnd } else { $logFirst -le $previousEnd }

                if (-not $connects) {
                    if ($logFirst -lt $previousEnd) { continue }   # overlapping duplicate; skip it
                    $issues.Add("Log chain is broken: no LOG backup covers LSN $previousEnd to $logFirst (between the $previousKind backup that finished $previousFinish and the LOG backup that finished $($log.FinishDate)). The database can only be restored to $previousFinish.")
                    break
                }

                $previousEnd    = $logLast
                $previousFinish = $log.FinishDate -as [datetime]
                $previousKind   = 'LOG'
                $result.LastRestorable = $previousFinish
                $chainBackups.Add($log)
            }
        }
    }

    $result.ChainBackups = $chainBackups.ToArray()
    $result.Issues = $issues.ToArray()
    [PSCustomObject]$result
}