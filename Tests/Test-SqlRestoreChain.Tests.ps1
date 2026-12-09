#requires -Module Pester

# Behavioral tests for Test-SqlRestoreChain (logical mode). dbatools is never loaded:
# Connect-DbaInstance and Invoke-DbaQuery are replaced by stubs and Pester mocks that return
# simulated msdb backup history, so these tests run without a SQL Server.

BeforeAll {
    $script:ModuleRoot = Split-Path $PSScriptRoot -Parent

    # Stubs so the function's dbatools calls resolve without importing dbatools.
    function Connect-DbaInstance {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stub replaced by a Pester mock')]
        param($SqlInstance, [pscredential]$SqlCredential, [switch]$TrustServerCertificate)
    }
    function Invoke-DbaQuery {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stub replaced by a Pester mock')]
        param($SqlInstance, $Query, [switch]$EnableException)
    }

    . (Join-Path $script:ModuleRoot 'Public/Test-SqlRestoreChain.ps1')

    # A fixed server time, deliberately far from the real clock, so any use of the
    # client's clock instead of the server's shows up as a wrong RPO.
    $script:ServerNow = [datetime]'2026-01-15 12:00:00'

    function Get-HistoryRow {
        param(
            [string]$RecoveryModel = 'FULL',
            $LastFull,
            $LastDiff,
            $LastLog
        )
        [PSCustomObject]@{
            DatabaseName  = 'Sales'
            RecoveryModel = $RecoveryModel
            LastFullDate  = $LastFull
            LastDiffDate  = $LastDiff
            LastLogDate   = $LastLog
            ServerNow     = $script:ServerNow
        }
    }
}

Describe 'Test-SqlRestoreChain (logical mode)' {
    BeforeEach {
        Mock Connect-DbaInstance { 'server' }
        Mock Invoke-DbaQuery { $script:Rows }
    }

    Context 'Most recent LOG backup finished before the most recent FULL' {
        It 'is healthy and restorable to the full when MaxLogGapMinutes is not set' {
            $full = $script:ServerNow.AddMinutes(-10)
            $script:Rows = Get-HistoryRow -LastFull $full -LastLog $script:ServerNow.AddMinutes(-30)

            $r = Test-SqlRestoreChain -SqlInstance 'sql01'

            $r.ChainHealthy   | Should -BeTrue
            $r.Issues         | Should -BeNullOrEmpty
            $r.LastRestorable | Should -Be $full
        }

        It 'is healthy while still within MaxLogGapMinutes' {
            $script:Rows = Get-HistoryRow -LastFull $script:ServerNow.AddMinutes(-30) -LastLog $script:ServerNow.AddMinutes(-45)

            $r = Test-SqlRestoreChain -SqlInstance 'sql01' -MaxLogGapMinutes 60

            $r.ChainHealthy | Should -BeTrue
        }

        It 'is reported once MaxLogGapMinutes is exceeded' {
            $script:Rows = Get-HistoryRow -LastFull $script:ServerNow.AddMinutes(-90) -LastLog $script:ServerNow.AddMinutes(-120)

            $r = Test-SqlRestoreChain -SqlInstance 'sql01' -MaxLogGapMinutes 60

            $r.ChainHealthy | Should -BeFalse
            $r.Issues       | Should -Match 'No LOG backup since the most recent FULL \(90 minutes ago\)'
        }

        It 'uses a differential newer than the full as the restorable point' {
            $diff = $script:ServerNow.AddMinutes(-5)
            $script:Rows = Get-HistoryRow -LastFull $script:ServerNow.AddHours(-24) -LastDiff $diff -LastLog $script:ServerNow.AddHours(-25)

            $r = Test-SqlRestoreChain -SqlInstance 'sql01'

            $r.LastRestorable | Should -Be $diff
        }
    }

    Context 'Other recovery situations' {
        It 'uses the latest LOG backup as the restorable point when it follows the full' {
            $log = $script:ServerNow.AddMinutes(-10)
            $script:Rows = Get-HistoryRow -LastFull $script:ServerNow.AddHours(-5) -LastLog $log

            $r = Test-SqlRestoreChain -SqlInstance 'sql01' -MaxLogGapMinutes 60

            $r.ChainHealthy   | Should -BeTrue
            $r.LastRestorable | Should -Be $log
        }

        It 'still reports a FULL recovery database that has no LOG backups at all' {
            $script:Rows = Get-HistoryRow -LastFull $script:ServerNow.AddHours(-1)

            $r = Test-SqlRestoreChain -SqlInstance 'sql01'

            $r.ChainHealthy | Should -BeFalse
            $r.Issues       | Should -Match 'no LOG backup exists'
        }

        It 'does not require LOG backups for SIMPLE recovery' {
            $script:Rows = Get-HistoryRow -RecoveryModel 'SIMPLE' -LastFull $script:ServerNow.AddHours(-1)

            $r = Test-SqlRestoreChain -SqlInstance 'sql01' -MaxLogGapMinutes 30

            $r.ChainHealthy | Should -BeTrue
        }

        It 'reports a database with no FULL backup' {
            $script:Rows = Get-HistoryRow -RecoveryModel 'SIMPLE'

            $r = Test-SqlRestoreChain -SqlInstance 'sql01'

            $r.ChainHealthy | Should -BeFalse
            $r.Issues       | Should -Match 'No FULL backup found'
        }
    }

    Context 'RPO is measured with the server clock' {
        It 'calculates RpoGapHours from the server time, not the client time' {
            $script:Rows = Get-HistoryRow -RecoveryModel 'SIMPLE' -LastFull $script:ServerNow.AddHours(-2)

            $r = Test-SqlRestoreChain -SqlInstance 'sql01'

            $r.RpoGapHours | Should -Be 2
        }

        It 'applies MaxRpoHours against the server time' {
            $script:Rows = Get-HistoryRow -RecoveryModel 'SIMPLE' -LastFull $script:ServerNow.AddHours(-5)

            $r = Test-SqlRestoreChain -SqlInstance 'sql01' -MaxRpoHours 4

            $r.ChainHealthy | Should -BeFalse
            $r.Issues       | Should -Match 'exceeds MaxRpoHours'
        }
    }
}