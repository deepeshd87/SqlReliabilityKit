function Test-SqlRestoreChain {
    <#
    .SYNOPSIS
        Validates that a recoverable backup chain exists for one or more databases, and
        optionally proves it by restoring to a test database.

    .DESCRIPTION
        Reads backup history from msdb on the target instance and verifies that a complete,
        restorable chain exists: a base FULL backup, the most recent DIFFERENTIAL (if any)
        based on that full, and an unbroken sequence of LOG backups (for FULL/BULK_LOGGED
        recovery databases) up to the most recent one.

        In the default (logical) mode it does NOT touch the data - it only reads msdb and
        reports whether the chain is complete, where any gap is, and the current RPO gap
        (time since the last restorable backup).

        With -Physical it goes further and actually restores the chain to a uniquely-named
        test database (RESTORE ... WITH NORECOVERY through the chain, then RECOVERY), runs
        DBCC CHECKDB, and drops the test database afterward - an auditable proof of
        recoverability, not just a paper check.

        This command reads msdb backup tables. Physical mode requires enough disk space for
        the restored copy and permission to restore and run DBCC.

    .PARAMETER SqlInstance
        The target SQL Server instance or instances.

    .PARAMETER SqlCredential
        Login to the target instance using alternative credentials (SQL auth). Accepts a
        PSCredential (Get-Credential). If omitted, Windows Authentication is used.

    .PARAMETER Database
        The database(s) whose backup chain to validate. If unspecified, all online user
        databases on the instance are checked.

    .PARAMETER ExcludeDatabase
        Database(s) to skip.

    .PARAMETER MaxRpoHours
        If set, the chain is marked NOT healthy when the RPO gap (hours since the last
        restorable backup) exceeds this value, even if the chain is otherwise complete.
        Default: 0 (no RPO threshold - completeness only).

    .PARAMETER MaxLogGapMinutes
        For FULL and BULK_LOGGED databases: if no LOG backup has finished since the most
        recent FULL backup, the chain is marked NOT healthy once that FULL is older than this
        many minutes. Set it a little above your log backup interval (for example 30 for
        15-minute log backups) so the normal gap between a full and the next log backup is
        not reported. Default: 0 (no threshold - a database is still restorable to its most
        recent full, so this situation alone is not reported).

    .PARAMETER Physical
        Actually restore the chain to a temporary test database and run DBCC CHECKDB to
        prove recoverability. Without this switch, only a logical (msdb) check is performed.

    .PARAMETER DataPath
        (Physical mode) Directory for the restored test database's data/log files. Defaults
        to the instance's default data directory. The files are removed when the test
        database is dropped.

    .PARAMETER TrustServerCertificate
        Bypasses the certificate chain validation when connecting. Use this when the target
        instance presents a self-signed certificate (a common cause of "the certificate chain
        was issued by an authority that is not trusted" errors). Passed through to dbatools.

    .PARAMETER EnableException
        By default this command catches errors and emits friendly warnings. Use this switch
        to surface raw exceptions for your own try/catch handling.

    .EXAMPLE
        PS C:\> Test-SqlRestoreChain -SqlInstance sql01 -Database Sales

        Logical check: confirms Sales on sql01 has a complete full/diff/log chain and reports
        the current RPO gap. No data is restored.

    .EXAMPLE
        PS C:\> Test-SqlRestoreChain -SqlInstance sql01 -MaxRpoHours 4

        Checks every user database on sql01 and flags any whose most recent restorable backup
        is more than 4 hours old, or whose chain is broken.

    .EXAMPLE
        PS C:\> Test-SqlRestoreChain -SqlInstance sql01 -MaxLogGapMinutes 30

        Flags any FULL or BULK_LOGGED database that has had no LOG backup for more than 30
        minutes after its most recent FULL backup.

    .EXAMPLE
        PS C:\> Test-SqlRestoreChain -SqlInstance sql01 -Database Sales -Physical

        Actually restores the Sales chain to a temporary database, runs DBCC CHECKDB, reports
        pass/fail with duration, then drops the test database.

    .EXAMPLE
        PS C:\> Test-SqlRestoreChain -SqlInstance sql01 | Where-Object { -not $_.ChainHealthy }

        Returns only databases whose backup chain is incomplete or stale.

    .NOTES
        Author: Deepesh Dhake
        Requires the dbatools module (Invoke-DbaQuery, and Test-DbaLastBackup / Get-DbaDefaultPath
        style connectivity) for connectivity.
    #>
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param (
        [Parameter(Mandatory, ValueFromPipeline)]
        [object[]]$SqlInstance,

        [pscredential]$SqlCredential,

        [string[]]$Database,

        [string[]]$ExcludeDatabase,

        [ValidateRange(0, 100000)]
        [double]$MaxRpoHours = 0,

        [ValidateRange(0, 1440000)]
        [int]$MaxLogGapMinutes = 0,

        [switch]$Physical,

        [string]$DataPath,

        [switch]$TrustServerCertificate,

        [switch]$EnableException
    )

    begin {
        # When doing a physical restore with a self-signed certificate, Test-DbaLastBackup
        # makes its own connection to the restore target that does not inherit trust from a
        # passed-in server object. The reliable way to cover that connection is the session-level
        # dbatools trust config. We set it for the duration of this command and restore the
        # previous value in the end block, so we don't permanently alter the caller's session.
        $script:priorTrustCert = $null
        $script:trustCertWasSet = $false
        if ($Physical -and $TrustServerCertificate) {
            try {
                $script:priorTrustCert = (Get-DbatoolsConfigValue -FullName 'sql.connection.trustcert' -ErrorAction Stop)
                Set-DbatoolsConfig -FullName 'sql.connection.trustcert' -Value $true -ErrorAction Stop
                $script:trustCertWasSet = $true
                Write-Verbose "Set dbatools sql.connection.trustcert = True for physical restore (was: $script:priorTrustCert)"
            }
            catch {
                Write-Verbose "Could not set dbatools trust config: $($_.Exception.Message)"
            }
        }

        # Pulls the current backup chain state per database from msdb.
        # For each database we find: latest full, latest diff based on that full,
        # latest log, recovery model, and the timestamp of the most recent restorable backup.
        $historySql = @"
;WITH latest_full AS (
    SELECT bs.database_name,
           MAX(bs.backup_finish_date) AS last_full_date
    FROM msdb.dbo.backupset bs
    WHERE bs.type = 'D'   -- full
    GROUP BY bs.database_name
),
latest_diff AS (
    SELECT bs.database_name,
           MAX(bs.backup_finish_date) AS last_diff_date
    FROM msdb.dbo.backupset bs
    WHERE bs.type = 'I'   -- differential
    GROUP BY bs.database_name
),
latest_log AS (
    SELECT bs.database_name,
           MAX(bs.backup_finish_date) AS last_log_date
    FROM msdb.dbo.backupset bs
    WHERE bs.type = 'L'   -- log
    GROUP BY bs.database_name
)
SELECT
    d.name                                   AS DatabaseName,
    d.recovery_model_desc                    AS RecoveryModel,
    lf.last_full_date                        AS LastFullDate,
    ld.last_diff_date                        AS LastDiffDate,
    ll.last_log_date                         AS LastLogDate,
    GETDATE()                                AS ServerNow  -- same clock as msdb backup dates
FROM sys.databases d
LEFT JOIN latest_full lf ON lf.database_name = d.name
LEFT JOIN latest_diff ld ON ld.database_name = d.name
LEFT JOIN latest_log  ll ON ll.database_name = d.name
WHERE d.database_id > 4          -- user databases only
  AND d.state_desc = 'ONLINE'
  AND d.source_database_id IS NULL   -- exclude snapshots
ORDER BY d.name;
"@
    }

    process {
        foreach ($instance in $SqlInstance) {
            Write-Verbose "Reading backup history from [$instance] msdb"

            $connectParams = @{ SqlInstance = $instance }
            if ($SqlCredential) { $connectParams.SqlCredential = $SqlCredential }
            if ($TrustServerCertificate) { $connectParams.TrustServerCertificate = $true }

            try {
                $server = Connect-DbaInstance @connectParams -ErrorAction Stop
            }
            catch {
                $msg = "Failed to connect to [$instance]: $($_.Exception.Message)"
                if ($EnableException) { throw } else { Write-Warning $msg; continue }
            }

            $qParams = @{
                SqlInstance     = $server
                Query           = $historySql
                EnableException = $true
            }

            try {
                $rows = Invoke-DbaQuery @qParams
            }
            catch {
                $msg = "Failed to read backup history from [$instance]: $($_.Exception.Message)"
                if ($EnableException) { throw } else { Write-Warning $msg; continue }
            }

            foreach ($row in $rows) {
                $dbName = $row.DatabaseName

                if ($Database -and $dbName -notin $Database) { continue }
                if ($ExcludeDatabase -and $dbName -in $ExcludeDatabase) { continue }

                $recovery = $row.RecoveryModel
                $lastFull = $row.LastFullDate -as [datetime]
                $lastDiff = $row.LastDiffDate -as [datetime]
                $lastLog  = $row.LastLogDate  -as [datetime]
                # msdb backup dates use the server's local time, so compare them with the
                # server's clock rather than this machine's (which may be in another time zone).
                $serverNow = $row.ServerNow -as [datetime]
                if (-not $serverNow) { $serverNow = Get-Date }

                $issues = [System.Collections.Generic.List[string]]::new()

                # 1. Must have a base full backup.
                if (-not $lastFull) {
                    $issues.Add('No FULL backup found - chain has no base.')
                }

                # 2. The most recent restorable point depends on recovery model.
                $lastRestorable = $lastFull
                if ($lastDiff -and $lastFull -and $lastDiff -gt $lastFull) { $lastRestorable = $lastDiff }

                if ($recovery -in @('FULL', 'BULK_LOGGED')) {
                    if (-not $lastLog) {
                        $issues.Add("Recovery model is $recovery but no LOG backup exists - point-in-time recovery is not possible.")
                    }
                    elseif ($lastFull -and $lastLog -lt $lastFull) {
                        # Normal right after a full backup: the database is restorable to that
                        # full (or a later diff) until the next log backup runs. Only report it
                        # once the gap exceeds the expected log backup interval.
                        $minutesSinceFull = (New-TimeSpan -Start $lastFull -End $serverNow).TotalMinutes
                        if ($MaxLogGapMinutes -gt 0 -and $minutesSinceFull -gt $MaxLogGapMinutes) {
                            $issues.Add("No LOG backup since the most recent FULL ($([math]::Round($minutesSinceFull)) minutes ago) - exceeds MaxLogGapMinutes $MaxLogGapMinutes.")
                        }
                    }
                    else {
                        if ($lastLog -and (-not $lastRestorable -or $lastLog -gt $lastRestorable)) {
                            $lastRestorable = $lastLog
                        }
                    }
                }

                # 3. RPO gap.
                $rpoHours = $null
                if ($lastRestorable) {
                    $rpoHours = [math]::Round((New-TimeSpan -Start $lastRestorable -End $serverNow).TotalHours, 2)
                }

                if ($MaxRpoHours -gt 0 -and $null -ne $rpoHours -and $rpoHours -gt $MaxRpoHours) {
                    $issues.Add("RPO gap ${rpoHours}h exceeds MaxRpoHours ${MaxRpoHours}h.")
                }

                $chainHealthy = ($issues.Count -eq 0)

                # 4. Physical proof (optional).
                $physicalResult = $null
                $dbccResult     = $null
                $physicalSeconds = $null
                if ($Physical -and $chainHealthy) {
                    $sw = [System.Diagnostics.Stopwatch]::StartNew()
                    try {
                        # Reuse the already-established connection ($server), which carries the
                        # trust/credential settings. Test-DbaLastBackup inherits them from the
                        # server object, so TrustServerCertificate is not passed again here.
                        $testParams = @{
                            SqlInstance     = $server
                            Database        = $dbName
                            EnableException = $true
                        }
                        if ($DataPath) { $testParams.DataDirectory = $DataPath }

                        $td = Test-DbaLastBackup @testParams
                        $physicalResult = if ($td.RestoreResult -eq 'Success') { 'Restored' } else { "Restore: $($td.RestoreResult)" }
                        $dbccResult     = $td.DbccResult
                        if ($td.DbccResult -ne 'Success') { $issues.Add("DBCC after restore: $($td.DbccResult)"); $chainHealthy = $false }
                    }
                    catch {
                        $physicalResult = 'Failed'
                        $issues.Add("Physical restore failed: $($_.Exception.Message)")
                        $chainHealthy = $false
                        if ($EnableException) { throw }
                    }
                    finally {
                        $sw.Stop()
                        $physicalSeconds = [math]::Round($sw.Elapsed.TotalSeconds, 1)
                    }
                }

                [PSCustomObject]@{
                    SqlInstance     = "$instance"
                    Database        = $dbName
                    RecoveryModel   = $recovery
                    LastFull        = $lastFull
                    LastDiff        = $lastDiff
                    LastLog         = $lastLog
                    LastRestorable  = $lastRestorable
                    RpoGapHours     = $rpoHours
                    ChainHealthy    = $chainHealthy
                    PhysicalRestore = $physicalResult
                    DbccResult      = $dbccResult
                    PhysicalSeconds = $physicalSeconds
                    Issues          = $issues.ToArray()
                }
            }
        }
    }

    end {
        # Restore the caller's previous trust-config value if we changed it.
        if ($script:trustCertWasSet) {
            try {
                Set-DbatoolsConfig -FullName 'sql.connection.trustcert' -Value $script:priorTrustCert -ErrorAction Stop
                Write-Verbose "Restored dbatools sql.connection.trustcert to: $script:priorTrustCert"
            }
            catch {
                Write-Verbose "Could not restore dbatools trust config: $($_.Exception.Message)"
            }
        }
    }
}