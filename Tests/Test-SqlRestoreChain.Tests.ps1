#requires -Module Pester

# Behavioral tests for Test-SqlRestoreChain (logical mode). dbatools is never loaded:
# Connect-DbaInstance and Invoke-DbaQuery are replaced by stubs and Pester mocks that return
# simulated msdb backup history (one row per backup, as the real query returns), so these tests
# run without a SQL Server.

BeforeAll {
    $script:ModuleRoot = Split-Path $PSScriptRoot -Parent

    # Stubs so the function's dbatools calls resolve without importing dbatools.
    function Connect-DbaInstance {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stub replaced by a Pester mock')]
        param($SqlInstance, [pscredential]$SqlCredential, [switch]$TrustServerCertificate)
    }
    function Invoke-DbaQuery {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stub replaced by a Pester mock')]
        param($SqlInstance, $Query, $As, [switch]$EnableException)
    }
    function Test-DbaPath {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stub replaced by a Pester mock')]
        param($SqlInstance, $Path, [switch]$EnableException)
    }

    . (Join-Path $script:ModuleRoot 'Private/Resolve-SrkRestoreChain.ps1')
    . (Join-Path $script:ModuleRoot 'Private/Get-SrkBackupFileStatus.ps1')
    . (Join-Path $script:ModuleRoot 'Public/Test-SqlRestoreChain.ps1')

    # A fixed server time, deliberately far from the real clock, so any use of the
    # client's clock instead of the server's shows up as a wrong RPO.
    $script:ServerNow = [datetime]'2026-01-15 12:00:00'

    # Realistic LSNs are 20+ digits: too large for [long] or exact [double] arithmetic.
    $script:LsnBase = [decimal]'1000000000000000000000'
    function Get-Lsn {
        param([long]$Offset)
        ($script:LsnBase + $Offset).ToString([System.Globalization.CultureInfo]::InvariantCulture)
    }

    # Builds the rows the history query returns for one database.
    # Each -Backup entry: @{ Type = 'D'|'I'|'L'; MinutesAgo; First; Last; Checkpoint; DiffBase }
    # (LSNs given as offsets from $script:LsnBase). Backups get backup_set_id 101, 102, ... in
    # the order given.
    function Get-DatabaseHistory {
        param(
            [string]$RecoveryModel = 'FULL',
            [hashtable[]]$Backup = @(),
            [AllowNull()]$LastLogEverMinutesAgo,
            [switch]$LogChainNotStarted
        )

        $logAges = @($Backup | Where-Object { $_.Type -eq 'L' } | ForEach-Object { $_.MinutesAgo })
        if ($null -eq $LastLogEverMinutesAgo -and $logAges.Count -gt 0) {
            $LastLogEverMinutesAgo = ($logAges | Measure-Object -Minimum).Minimum
        }

        $common = @{
            DatabaseName     = 'Sales'
            RecoveryModel    = $RecoveryModel
            NextLogBackupLsn = if ($LogChainNotStarted -or $RecoveryModel -eq 'SIMPLE') { $null } else { Get-Lsn 999999 }
            LastLogEver      = if ($null -ne $LastLogEverMinutesAgo) { $script:ServerNow.AddMinutes(-$LastLogEverMinutesAgo) } else { $null }
            ServerNow        = $script:ServerNow
        }

        if ($Backup.Count -eq 0) {
            return [PSCustomObject]($common + @{
                    BackupType = $null; FinishDate = $null; FirstLsn = $null; LastLsn = $null
                    CheckpointLsn = $null; DifferentialBaseLsn = $null
                })
        }

        $setId = 100
        foreach ($b in $Backup) {
            $setId++
            [PSCustomObject]($common + @{
                    BackupSetId         = $setId
                    BackupType          = $b.Type
                    FinishDate          = $script:ServerNow.AddMinutes(-$b.MinutesAgo)
                    FirstLsn            = Get-Lsn $b.First
                    LastLsn             = Get-Lsn $b.Last
                    CheckpointLsn       = if ($b.ContainsKey('Checkpoint')) { Get-Lsn $b.Checkpoint } else { $null }
                    DifferentialBaseLsn = if ($b.ContainsKey('DiffBase')) { Get-Lsn $b.DiffBase } else { $null }
                })
        }
    }

    # One msdb.dbo.backupmediafamily row.
    function Get-MediaRow {
        param([int]$SetId, [string]$Path, [int]$DeviceType = 2, [int]$Family = 1, [int]$Mirror = 0)
        [PSCustomObject]@{ BackupSetId = $SetId; FamilySequence = $Family; Mirror = $Mirror; DeviceType = $DeviceType; PhysicalPath = $Path }
    }

    function Get-Ago { param([int]$Minutes) $script:ServerNow.AddMinutes(-$Minutes) }
}

Describe 'Test-SqlRestoreChain (logical mode)' {
    BeforeEach {
        $script:CapturedQuery = $null
        Mock Connect-DbaInstance { 'server' }
        Mock Invoke-DbaQuery {
            $script:CapturedQuery = $Query
            $script:Rows
        }
    }

    Context 'No LOG backup since the most recent FULL (#5)' {
        It 'is healthy and restorable to the full when MaxLogGapMinutes is not set' {
            $script:Rows = Get-DatabaseHistory -LastLogEverMinutesAgo 30 -Backup @(
                @{ Type = 'D'; MinutesAgo = 10; First = 100; Last = 200; Checkpoint = 150 }
            )

            $r = Test-SqlRestoreChain -SqlInstance 'sql01'

            $r.ChainHealthy   | Should -BeTrue
            $r.Issues         | Should -BeNullOrEmpty
            $r.LastRestorable | Should -Be (Get-Ago 10)
        }

        It 'is healthy while still within MaxLogGapMinutes' {
            $script:Rows = Get-DatabaseHistory -LastLogEverMinutesAgo 45 -Backup @(
                @{ Type = 'D'; MinutesAgo = 30; First = 100; Last = 200; Checkpoint = 150 }
            )

            $r = Test-SqlRestoreChain -SqlInstance 'sql01' -MaxLogGapMinutes 60

            $r.ChainHealthy | Should -BeTrue
        }

        It 'is reported once MaxLogGapMinutes is exceeded' {
            $script:Rows = Get-DatabaseHistory -LastLogEverMinutesAgo 120 -Backup @(
                @{ Type = 'D'; MinutesAgo = 90; First = 100; Last = 200; Checkpoint = 150 }
            )

            $r = Test-SqlRestoreChain -SqlInstance 'sql01' -MaxLogGapMinutes 60

            $r.ChainHealthy | Should -BeFalse
            $r.Issues       | Should -Match 'No LOG backup since the most recent FULL \(90 minutes ago\)'
        }

        It 'uses a differential based on the full as the restorable point' {
            $script:Rows = Get-DatabaseHistory -LastLogEverMinutesAgo 1500 -Backup @(
                @{ Type = 'D'; MinutesAgo = 1440; First = 100; Last = 200; Checkpoint = 150 },
                @{ Type = 'I'; MinutesAgo = 5; First = 600; Last = 700; Checkpoint = 650; DiffBase = 150 }
            )

            $r = Test-SqlRestoreChain -SqlInstance 'sql01'

            $r.ChainHealthy   | Should -BeTrue
            $r.LastDiff       | Should -Be (Get-Ago 5)
            $r.LastRestorable | Should -Be (Get-Ago 5)
        }
    }

    Context 'LSN continuity of the log chain (#1)' {
        It 'is healthy when every LOG backup starts where the previous one ended' {
            $script:Rows = Get-DatabaseHistory -Backup @(
                @{ Type = 'D'; MinutesAgo = 300; First = 100; Last = 200; Checkpoint = 150 },
                @{ Type = 'L'; MinutesAgo = 240; First = 50; Last = 300 },
                @{ Type = 'L'; MinutesAgo = 180; First = 300; Last = 400 },
                @{ Type = 'L'; MinutesAgo = 120; First = 400; Last = 500 }
            )

            $r = Test-SqlRestoreChain -SqlInstance 'sql01'

            $r.ChainHealthy   | Should -BeTrue
            $r.LastRestorable | Should -Be (Get-Ago 120)
        }

        It 'reports a missing LOG backup in the middle of the chain' {
            $script:Rows = Get-DatabaseHistory -Backup @(
                @{ Type = 'D'; MinutesAgo = 300; First = 100; Last = 200; Checkpoint = 150 },
                @{ Type = 'L'; MinutesAgo = 240; First = 50; Last = 300 },
                @{ Type = 'L'; MinutesAgo = 180; First = 300; Last = 400 },
                # The log covering 400-450 is missing.
                @{ Type = 'L'; MinutesAgo = 60; First = 450; Last = 500 }
            )

            $r = Test-SqlRestoreChain -SqlInstance 'sql01'

            $r.ChainHealthy   | Should -BeFalse
            $r.Issues         | Should -Match 'Log chain is broken'
            $r.LastRestorable | Should -Be (Get-Ago 180)
        }

        It 'reports a gap between the full and the first LOG backup' {
            $script:Rows = Get-DatabaseHistory -Backup @(
                @{ Type = 'D'; MinutesAgo = 300; First = 100; Last = 200; Checkpoint = 150 },
                @{ Type = 'L'; MinutesAgo = 120; First = 250; Last = 400 }
            )

            $r = Test-SqlRestoreChain -SqlInstance 'sql01'

            $r.ChainHealthy   | Should -BeFalse
            $r.Issues         | Should -Match 'Log chain is broken'
            $r.LastRestorable | Should -Be (Get-Ago 300)
        }

        It 'detects a gap of a single LSN in realistically large LSN values' {
            $script:Rows = Get-DatabaseHistory -Backup @(
                @{ Type = 'D'; MinutesAgo = 300; First = 100; Last = 200; Checkpoint = 150 },
                @{ Type = 'L'; MinutesAgo = 240; First = 50; Last = 300 },
                @{ Type = 'L'; MinutesAgo = 180; First = 301; Last = 400 }
            )

            $r = Test-SqlRestoreChain -SqlInstance 'sql01'

            $r.ChainHealthy | Should -BeFalse
            $r.Issues       | Should -Match 'Log chain is broken'
        }

        It 'continues the log chain from a differential based on the full' {
            $script:Rows = Get-DatabaseHistory -Backup @(
                @{ Type = 'D'; MinutesAgo = 1440; First = 100; Last = 200; Checkpoint = 150 },
                @{ Type = 'I'; MinutesAgo = 120; First = 600; Last = 700; Checkpoint = 650; DiffBase = 150 },
                @{ Type = 'L'; MinutesAgo = 60; First = 650; Last = 800 },
                @{ Type = 'L'; MinutesAgo = 30; First = 800; Last = 900 }
            )

            $r = Test-SqlRestoreChain -SqlInstance 'sql01'

            $r.ChainHealthy   | Should -BeTrue
            $r.LastDiff       | Should -Be (Get-Ago 120)
            $r.LastRestorable | Should -Be (Get-Ago 30)
        }

        It 'reports a differential that is not based on the most recent full' {
            $script:Rows = Get-DatabaseHistory -LastLogEverMinutesAgo 2000 -Backup @(
                @{ Type = 'D'; MinutesAgo = 1440; First = 100; Last = 200; Checkpoint = 150 },
                @{ Type = 'I'; MinutesAgo = 120; First = 600; Last = 700; Checkpoint = 650; DiffBase = 999 }
            )

            $r = Test-SqlRestoreChain -SqlInstance 'sql01'

            $r.ChainHealthy   | Should -BeFalse
            $r.Issues         | Should -Match 'not based on the most recent FULL'
            $r.LastRestorable | Should -Be (Get-Ago 1440)
        }

        It 'reports when log backups cannot run because the log chain was reset' {
            $script:Rows = Get-DatabaseHistory -LogChainNotStarted -Backup @(
                @{ Type = 'D'; MinutesAgo = 300; First = 100; Last = 200; Checkpoint = 150 },
                @{ Type = 'L'; MinutesAgo = 240; First = 50; Last = 300 }
            )

            $r = Test-SqlRestoreChain -SqlInstance 'sql01'

            $r.ChainHealthy | Should -BeFalse
            $r.Issues       | Should -Match 'Log backups cannot run'
        }
    }

    Context 'Other recovery situations' {
        It 'still reports a FULL recovery database that has no LOG backups at all' {
            $script:Rows = Get-DatabaseHistory -Backup @(
                @{ Type = 'D'; MinutesAgo = 60; First = 100; Last = 200; Checkpoint = 150 }
            )

            $r = Test-SqlRestoreChain -SqlInstance 'sql01'

            $r.ChainHealthy | Should -BeFalse
            $r.Issues       | Should -Match 'no LOG backup exists'
        }

        It 'does not require LOG backups for SIMPLE recovery' {
            $script:Rows = Get-DatabaseHistory -RecoveryModel 'SIMPLE' -Backup @(
                @{ Type = 'D'; MinutesAgo = 60; First = 100; Last = 200; Checkpoint = 150 }
            )

            $r = Test-SqlRestoreChain -SqlInstance 'sql01' -MaxLogGapMinutes 30

            $r.ChainHealthy | Should -BeTrue
        }

        It 'reports a database with no FULL backup' {
            $script:Rows = Get-DatabaseHistory -RecoveryModel 'SIMPLE'

            $r = Test-SqlRestoreChain -SqlInstance 'sql01'

            $r.ChainHealthy | Should -BeFalse
            $r.Issues       | Should -Match 'No FULL backup found'
        }
    }

    Context 'Backup history selection (#2)' {
        It 'matches history on family_guid and excludes copy-only backups' {
            $script:Rows = Get-DatabaseHistory -RecoveryModel 'SIMPLE' -Backup @(
                @{ Type = 'D'; MinutesAgo = 60; First = 100; Last = 200; Checkpoint = 150 }
            )

            $null = Test-SqlRestoreChain -SqlInstance 'sql01'

            $script:CapturedQuery | Should -Match 'bs\.family_guid\s*=\s*db\.family_guid'
            $script:CapturedQuery | Should -Match 'bs\.is_copy_only\s*=\s*0'
        }
    }

    Context 'Backup file verification with -VerifyFiles (#2)' {
        BeforeEach {
            $script:MissingPaths = @()
            # Full + three logs, one file each: D:\Backup\101.bak ... 104.bak
            $script:Rows = Get-DatabaseHistory -Backup @(
                @{ Type = 'D'; MinutesAgo = 300; First = 100; Last = 200; Checkpoint = 150 },
                @{ Type = 'L'; MinutesAgo = 240; First = 50;  Last = 300 },
                @{ Type = 'L'; MinutesAgo = 180; First = 300; Last = 400 },
                @{ Type = 'L'; MinutesAgo = 120; First = 400; Last = 500 }
            )
            $script:MediaRows = 101..104 | ForEach-Object { Get-MediaRow -SetId $_ -Path "D:\Backup\$_.bak" }
            Mock Invoke-DbaQuery { $script:MediaRows } -ParameterFilter { $Query -match 'backupmediafamily' }
            Mock Test-DbaPath {
                foreach ($p in @($Path)) { [PSCustomObject]@{ FilePath = $p; FileExists = ($p -notin $script:MissingPaths) } }
            }
        }

        It 'reports Verified when every file in the chain exists' {
            $r = Test-SqlRestoreChain -SqlInstance 'sql01' -VerifyFiles

            $r.BackupFiles    | Should -Be 'Verified'
            $r.ChainHealthy   | Should -BeTrue
            $r.LastRestorable | Should -Be (Get-Ago 120)
        }

        It 'stops the restorable point before a missing LOG backup file' {
            $script:MissingPaths = @('D:\Backup\103.bak')

            $r = Test-SqlRestoreChain -SqlInstance 'sql01' -VerifyFiles

            $r.BackupFiles    | Should -Be 'Missing'
            $r.ChainHealthy   | Should -BeFalse
            $r.LastRestorable | Should -Be (Get-Ago 240)
            $r.RpoGapHours    | Should -Be 4
            $r.Issues         | Should -Match ([regex]::Escape('D:\Backup\103.bak'))
        }

        It 'reports nothing restorable when the FULL backup file is missing' {
            $script:MissingPaths = @('D:\Backup\101.bak')

            $r = Test-SqlRestoreChain -SqlInstance 'sql01' -VerifyFiles

            $r.LastRestorable | Should -BeNullOrEmpty
            $r.RpoGapHours    | Should -BeNullOrEmpty
            $r.Issues         | Should -Match 'cannot be restored at all'
        }

        It 'falls back to the FULL backup when the DIFFERENTIAL file is missing' {
            $script:Rows = Get-DatabaseHistory -Backup @(
                @{ Type = 'D'; MinutesAgo = 300; First = 100; Last = 200; Checkpoint = 150 },
                @{ Type = 'I'; MinutesAgo = 200; First = 250; Last = 350; DiffBase = 150 },
                @{ Type = 'L'; MinutesAgo = 120; First = 300; Last = 450 }
            )
            $script:MediaRows = 101..103 | ForEach-Object { Get-MediaRow -SetId $_ -Path "D:\Backup\$_.bak" }
            $script:MissingPaths = @('D:\Backup\102.bak')

            $r = Test-SqlRestoreChain -SqlInstance 'sql01' -VerifyFiles

            $r.LastRestorable | Should -Be (Get-Ago 300)
            $r.Issues         | Should -Match 'DIFFERENTIAL backup .* cannot be restored'
        }

        It 'accepts a backup when one mirror copy of each stripe exists' {
            $script:MediaRows = @(
                Get-MediaRow -SetId 101 -Path 'D:\Backup\101a.bak' -Family 1 -Mirror 0
                Get-MediaRow -SetId 101 -Path 'E:\Mirror\101a.bak' -Family 1 -Mirror 1
                Get-MediaRow -SetId 101 -Path 'D:\Backup\101b.bak' -Family 2 -Mirror 0
                102..104 | ForEach-Object { Get-MediaRow -SetId $_ -Path "D:\Backup\$_.bak" }
            )
            $script:MissingPaths = @('D:\Backup\101a.bak')

            $r = Test-SqlRestoreChain -SqlInstance 'sql01' -VerifyFiles

            $r.BackupFiles  | Should -Be 'Verified'
            $r.ChainHealthy | Should -BeTrue
        }

        It 'reports a missing stripe even when the other stripes exist' {
            $script:MediaRows = @(
                Get-MediaRow -SetId 101 -Path 'D:\Backup\101a.bak' -Family 1
                Get-MediaRow -SetId 101 -Path 'D:\Backup\101b.bak' -Family 2
                102..104 | ForEach-Object { Get-MediaRow -SetId $_ -Path "D:\Backup\$_.bak" }
            )
            $script:MissingPaths = @('D:\Backup\101b.bak')

            $r = Test-SqlRestoreChain -SqlInstance 'sql01' -VerifyFiles

            $r.BackupFiles    | Should -Be 'Missing'
            $r.LastRestorable | Should -BeNullOrEmpty
        }

        It 'does not check URL or virtual-device backups' {
            $script:MediaRows = @(
                Get-MediaRow -SetId 101 -Path 'https://acct.blob.core.windows.net/bk/101.bak' -DeviceType 9
                102..104 | ForEach-Object { Get-MediaRow -SetId $_ -Path "{$([guid]::NewGuid())}" -DeviceType 7 }
            )

            $r = Test-SqlRestoreChain -SqlInstance 'sql01' -VerifyFiles

            $r.BackupFiles  | Should -Be 'NotChecked'
            $r.ChainHealthy | Should -BeTrue
            Should -Invoke Test-DbaPath -Times 0 -Exactly
        }

        It 'reports PartlyVerified when only some backups are on disk' {
            $script:MediaRows = @(
                101..103 | ForEach-Object { Get-MediaRow -SetId $_ -Path "D:\Backup\$_.bak" }
                Get-MediaRow -SetId 104 -Path 'https://acct.blob.core.windows.net/bk/104.trn' -DeviceType 9
            )

            $r = Test-SqlRestoreChain -SqlInstance 'sql01' -VerifyFiles

            $r.BackupFiles | Should -Be 'PartlyVerified'
        }

        It 'handles the plain boolean Test-DbaPath returns for a single path' {
            $script:Rows = Get-DatabaseHistory -RecoveryModel 'SIMPLE' -Backup @(
                @{ Type = 'D'; MinutesAgo = 60; First = 100; Last = 200; Checkpoint = 150 }
            )
            $script:MediaRows = @(Get-MediaRow -SetId 101 -Path 'D:\Backup\101.bak')
            Mock Test-DbaPath { $false }

            $r = Test-SqlRestoreChain -SqlInstance 'sql01' -VerifyFiles

            $r.BackupFiles | Should -Be 'Missing'
        }

        It 'reports an error instead of a healthy chain when the files cannot be checked' {
            Mock Test-DbaPath { throw 'xp_fileexist failed' }

            $r = Test-SqlRestoreChain -SqlInstance 'sql01' -VerifyFiles

            $r.BackupFiles  | Should -Be 'Error'
            $r.ChainHealthy | Should -BeFalse
            $r.Issues       | Should -Match 'Could not verify backup files'
        }

        It 'does not read file information without -VerifyFiles' {
            $r = Test-SqlRestoreChain -SqlInstance 'sql01'

            $r.BackupFiles | Should -BeNullOrEmpty
            Should -Invoke Invoke-DbaQuery -Times 0 -Exactly -ParameterFilter { $Query -match 'backupmediafamily' }
            Should -Invoke Test-DbaPath -Times 0 -Exactly
        }
    }

    Context 'RPO is measured with the server clock (#4)' {
        It 'calculates RpoGapHours from the server time, not the client time' {
            $script:Rows = Get-DatabaseHistory -RecoveryModel 'SIMPLE' -Backup @(
                @{ Type = 'D'; MinutesAgo = 120; First = 100; Last = 200; Checkpoint = 150 }
            )

            $r = Test-SqlRestoreChain -SqlInstance 'sql01'

            $r.RpoGapHours | Should -Be 2
        }

        It 'applies MaxRpoHours against the server time' {
            $script:Rows = Get-DatabaseHistory -RecoveryModel 'SIMPLE' -Backup @(
                @{ Type = 'D'; MinutesAgo = 300; First = 100; Last = 200; Checkpoint = 150 }
            )

            $r = Test-SqlRestoreChain -SqlInstance 'sql01' -MaxRpoHours 4

            $r.ChainHealthy | Should -BeFalse
            $r.Issues       | Should -Match 'exceeds MaxRpoHours'
        }
    }
}