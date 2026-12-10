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

        The logical check walks the chain by LSN: the DIFFERENTIAL must be based on the most
        recent FULL (differential_base_lsn = the FULL's checkpoint_lsn), and each LOG backup
        must start where the previous one ended (first_lsn = previous last_lsn). Copy-only
        backups are ignored, and history is matched on the database's family_guid, so renamed
        databases keep their history and dropped-and-recreated databases do not inherit it.
        It also reports when log backups cannot run because the log chain was reset (for
        example by switching to SIMPLE recovery and back).

        Limits of the logical check: it does not verify that the backup files still exist,
        and on Availability Group databases backups taken on another replica are not visible
        in this instance's msdb. Use -Physical for proof that the backups actually restore.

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

    .PARAMETER VerifyFiles
        Also checks that the backup files the restore chain needs still exist, so a chain whose
        files were removed by a cleanup job is not reported as healthy. Files are checked from
        the SQL Server service account's point of view (dbatools Test-DbaPath), using the paths
        recorded in msdb.dbo.backupmediafamily. A file that was moved or copied elsewhere and
        removed from that path counts as missing. Only disk backups can be checked; URL, tape
        and virtual-device backups (for example third-party backup tools) are reported as not
        checked. The BackupFiles output column shows the result: Verified, PartlyVerified,
        NotChecked or Missing. When a file is missing, LastRestorable and the RPO gap are set
        to the last point that can still be restored.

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
        PS C:\> Test-SqlRestoreChain -SqlInstance sql01 -VerifyFiles

        Also confirms that every backup file the restore chain needs still exists.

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

        [switch]$VerifyFiles,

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

        # Backup history per database, read from msdb.
        # - History is matched on family_guid, which survives renames and restores but changes
        #   when a database is dropped and recreated. If two databases on the instance share a
        #   family_guid (for example a copy restored under another name), the name must match too.
        # - Copy-only backups are excluded: they are not part of the regular restore chain.
        # - Returns the most recent FULL backup and every DIFFERENTIAL and LOG backup after it
        #   (one row per backup), so the chain can be walked by LSN. A database with no FULL
        #   backup returns a single row with empty backup columns.
        # - LSNs are cast to text because numeric(25,0) does not fit [long] or [double].
        $historySql = @"
;WITH db AS (
    SELECT d.name,
           d.recovery_model_desc,
           drs.family_guid,
           CAST(drs.last_log_backup_lsn AS varchar(32))       AS last_log_backup_lsn,
           COUNT(*) OVER (PARTITION BY drs.family_guid)        AS family_count
    FROM sys.databases d
    JOIN sys.database_recovery_status drs ON drs.database_id = d.database_id
    WHERE d.database_id > 4                -- user databases only
      AND d.state_desc = 'ONLINE'
      AND d.source_database_id IS NULL     -- exclude snapshots
),
hist AS (
    SELECT db.name AS db_name,
           bs.backup_set_id,
           bs.type,
           bs.backup_finish_date,
           bs.first_lsn,
           bs.last_lsn,
           bs.checkpoint_lsn,
           bs.differential_base_lsn
    FROM db
    JOIN msdb.dbo.backupset bs
      ON bs.family_guid = db.family_guid
     AND (db.family_count = 1 OR bs.database_name = db.name)
     AND bs.is_copy_only = 0
     AND bs.type IN ('D', 'I', 'L')
),
base AS (
    SELECT db.name,
           f.first_lsn AS full_first_lsn
    FROM db
    OUTER APPLY (
        SELECT TOP (1) h.first_lsn
        FROM hist h
        WHERE h.db_name = db.name AND h.type = 'D'
        ORDER BY h.backup_finish_date DESC
    ) f
)
SELECT
    db.name                                     AS DatabaseName,
    db.recovery_model_desc                      AS RecoveryModel,
    db.last_log_backup_lsn                      AS NextLogBackupLsn,
    (SELECT MAX(l.backup_finish_date)
     FROM hist l
     WHERE l.db_name = db.name AND l.type = 'L') AS LastLogEver,
    h.backup_set_id                             AS BackupSetId,
    h.type                                      AS BackupType,
    h.backup_finish_date                        AS FinishDate,
    CAST(h.first_lsn AS varchar(32))            AS FirstLsn,
    CAST(h.last_lsn AS varchar(32))             AS LastLsn,
    CAST(h.checkpoint_lsn AS varchar(32))       AS CheckpointLsn,
    CAST(h.differential_base_lsn AS varchar(32)) AS DifferentialBaseLsn,
    GETDATE()                                   AS ServerNow  -- same clock as msdb backup dates
FROM db
JOIN base ON base.name = db.name
LEFT JOIN hist h
       ON h.db_name = db.name
      AND h.last_lsn >= base.full_first_lsn
ORDER BY db.name, h.first_lsn, h.backup_finish_date;
"@

        # Backup files (one row per file; striped backups have several families, mirrored
        # backups several copies of each family). The backup_set_id list is built from integers.
        $mediaSqlTemplate = @"
SELECT bs.backup_set_id            AS BackupSetId,
       bmf.family_sequence_number  AS FamilySequence,
       bmf.mirror                  AS Mirror,
       bmf.device_type             AS DeviceType,
       bmf.physical_device_name    AS PhysicalPath
FROM msdb.dbo.backupset bs
JOIN msdb.dbo.backupmediafamily bmf ON bmf.media_set_id = bs.media_set_id
WHERE bs.backup_set_id IN ({0});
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
                As              = 'PSObject'   # DBNull values become $null
                EnableException = $true
            }

            try {
                $rows = Invoke-DbaQuery @qParams
            }
            catch {
                $msg = "Failed to read backup history from [$instance]: $($_.Exception.Message)"
                if ($EnableException) { throw } else { Write-Warning $msg; continue }
            }

            foreach ($group in @($rows | Group-Object -Property DatabaseName)) {
                $dbName = $group.Name
                $first  = $group.Group[0]

                if ($Database -and $dbName -notin $Database) { continue }
                if ($ExcludeDatabase -and $dbName -in $ExcludeDatabase) { continue }

                $recovery = $first.RecoveryModel
                # msdb backup dates use the server's local time, so compare them with the
                # server's clock rather than this machine's (which may be in another time zone).
                $serverNow = $first.ServerNow -as [datetime]
                if (-not $serverNow) { $serverNow = Get-Date }

                # 1-2. Walk the restore chain by LSN: base FULL, matching DIFFERENTIAL, LOG chain.
                $chainParams = @{
                    Backup           = $group.Group
                    RecoveryModel    = $recovery
                    NextLogBackupLsn = $first.NextLogBackupLsn
                    LastLogEver      = $first.LastLogEver
                    ServerNow        = $serverNow
                    MaxLogGapMinutes = $MaxLogGapMinutes
                }
                $chain = Resolve-SrkRestoreChain @chainParams

                $lastFull       = $chain.LastFull
                $lastDiff       = $chain.LastDiff
                $lastLog        = $chain.LastLog
                $lastRestorable = $chain.LastRestorable
                $issues = [System.Collections.Generic.List[string]]::new()
                foreach ($issue in @($chain.Issues)) { if ($issue) { $issues.Add($issue) } }

                # Optional: do the chain's backup files still exist? (#2)
                $backupFiles = $null
                $chainBackups = @($chain.ChainBackups | Where-Object { $_ })
                if ($VerifyFiles -and $chainBackups.Count -gt 0) {
                    try {
                        $ids = @($chainBackups | ForEach-Object { [long]$_.BackupSetId })
                        $mediaParams = @{
                            SqlInstance     = $server
                            Query           = ($mediaSqlTemplate -f ($ids -join ','))
                            As              = 'PSObject'
                            EnableException = $true
                        }
                        $mediaRows = @(Invoke-DbaQuery @mediaParams)

                        $diskPaths = @($mediaRows |
                                Where-Object { [int]$_.DeviceType -in @(2, 102) -and "$($_.PhysicalPath)" } |
                                ForEach-Object { "$($_.PhysicalPath)" } | Select-Object -Unique)
                        $pathExists = @{}
                        if ($diskPaths.Count -gt 0) {
                            # Test-DbaPath returns a plain boolean for a single path and
                            # objects (FilePath, FileExists) for several.
                            foreach ($pathResult in @(Test-DbaPath -SqlInstance $server -Path $diskPaths -EnableException)) {
                                if ($pathResult -is [bool]) {
                                    if ($diskPaths.Count -eq 1) { $pathExists[$diskPaths[0]] = $pathResult }
                                }
                                else {
                                    $pathExists["$($pathResult.FilePath)"] = [bool]$pathResult.FileExists
                                }
                            }
                        }

                        $fileStatus = Get-SrkBackupFileStatus -ChainBackup $chainBackups -MediaFile $mediaRows -PathExists $pathExists
                        $backupFiles = $fileStatus.Status

                        if ($fileStatus.FirstMissingIndex -ge 0) {
                            $missingBackup = $fileStatus.FirstMissing
                            $kind = switch ("$($missingBackup.BackupType)") { 'D' { 'FULL' } 'I' { 'DIFFERENTIAL' } default { 'LOG' } }
                            $fileList = @($fileStatus.MissingFiles)
                            $shown = ($fileList | Select-Object -First 3) -join ', '
                            if ($fileList.Count -gt 3) { $shown += " and $($fileList.Count - 3) more" }

                            if ($fileStatus.FirstMissingIndex -eq 0) {
                                $lastRestorable = $null
                                $issues.Add("Backup files are missing: $shown. The FULL backup (finished $($missingBackup.FinishDate)) cannot be restored, so this chain cannot be restored at all.")
                            }
                            elseif ($kind -eq 'DIFFERENTIAL') {
                                $lastRestorable = $chainBackups[0].FinishDate -as [datetime]
                                $issues.Add("Backup files are missing: $shown. The DIFFERENTIAL backup (finished $($missingBackup.FinishDate)) cannot be restored, so the database can only be restored to the FULL backup ($lastRestorable). LOG backups taken between the FULL and the DIFFERENTIAL might bridge the gap; this check does not follow that path.")
                            }
                            else {
                                $lastRestorable = $chainBackups[$fileStatus.FirstMissingIndex - 1].FinishDate -as [datetime]
                                $issues.Add("Backup files are missing: $shown. The $kind backup (finished $($missingBackup.FinishDate)) cannot be restored, so the database can only be restored to $lastRestorable.")
                            }
                        }
                    }
                    catch {
                        $backupFiles = 'Error'
                        $issues.Add("Could not verify backup files: $($_.Exception.Message)")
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
                    BackupFiles     = $backupFiles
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