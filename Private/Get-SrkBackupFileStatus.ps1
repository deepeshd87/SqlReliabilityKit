function Get-SrkBackupFileStatus {
    <#
    .SYNOPSIS
        Works out whether the files of a restore chain still exist.

    .DESCRIPTION
        Internal helper for Test-SqlRestoreChain -VerifyFiles. Takes the chain's backups in
        restore order (from Resolve-SrkRestoreChain), their msdb.dbo.backupmediafamily rows, and
        a map of disk path -> exists. A backup is usable when every media family (stripe) has at
        least one existing file (any mirror copy will do).

        Only disk files (device_type 2, or 102 for a permanent backup device) can be checked.
        URL, tape and virtual-device backups (for example third-party backup tools) are counted
        as not checked.

        Returns Status (Verified, PartlyVerified, NotChecked or Missing), MissingFiles, the
        index in the chain of the first backup with a missing file (FirstMissingIndex, or -1),
        and that backup (FirstMissing).
    #>
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param (
        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]]$ChainBackup,

        [AllowNull()]
        [AllowEmptyCollection()]
        [object[]]$MediaFile,

        [hashtable]$PathExists = @{}
    )

    $diskDeviceTypes = @(2, 102)
    $missingFiles = [System.Collections.Generic.List[string]]::new()
    $firstMissingIndex = -1
    $checked = 0
    $notChecked = 0

    $chain = @($ChainBackup | Where-Object { $_ })
    for ($i = 0; $i -lt $chain.Count; $i++) {
        $backup = $chain[$i]
        $files = @($MediaFile | Where-Object { $_ -and "$($_.BackupSetId)" -eq "$($backup.BackupSetId)" })
        if ($files.Count -eq 0) { $notChecked++; continue }

        $backupMissing = $false
        foreach ($family in @($files | Group-Object -Property { "$($_.FamilySequence)" })) {
            $diskFiles = @($family.Group | Where-Object { [int]$_.DeviceType -in $diskDeviceTypes -and "$($_.PhysicalPath)" })
            if ($diskFiles.Count -eq 0) { $notChecked++; continue }

            $checked++
            $anyCopyExists = @($diskFiles | Where-Object { $PathExists["$($_.PhysicalPath)"] -eq $true }).Count -gt 0
            if (-not $anyCopyExists) {
                $backupMissing = $true
                foreach ($f in $diskFiles) { $missingFiles.Add("$($f.PhysicalPath)") }
            }
        }

        if ($backupMissing -and $firstMissingIndex -lt 0) { $firstMissingIndex = $i }
    }

    $status = if ($missingFiles.Count -gt 0) { 'Missing' }
              elseif ($checked -eq 0) { 'NotChecked' }
              elseif ($notChecked -gt 0) { 'PartlyVerified' }
              else { 'Verified' }

    [PSCustomObject]@{
        Status            = $status
        MissingFiles      = $missingFiles.ToArray()
        FirstMissingIndex = $firstMissingIndex
        FirstMissing      = if ($firstMissingIndex -ge 0) { $chain[$firstMissingIndex] } else { $null }
    }
}
