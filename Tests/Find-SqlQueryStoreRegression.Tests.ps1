#requires -Module Pester

# Behavioral tests for Find-SqlQueryStoreRegression. dbatools is never loaded:
# Connect-DbaInstance and Invoke-DbaQuery are replaced by stubs and Pester mocks. The regression
# filtering happens in T-SQL, so these tests check the query text and parameters sent to SQL Server.

BeforeAll {
    $script:ModuleRoot = Split-Path $PSScriptRoot -Parent

    # Stubs so the function's dbatools calls resolve without importing dbatools.
    function Connect-DbaInstance {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stub replaced by a Pester mock')]
        param($SqlInstance, [pscredential]$SqlCredential, [switch]$TrustServerCertificate)
    }
    function Invoke-DbaQuery {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stub replaced by a Pester mock')]
        param($SqlInstance, $Database, $Query, $SqlParameter, [switch]$EnableException)
    }

    . (Join-Path $script:ModuleRoot 'Private/Get-SrkQueryStoreStateWarning.ps1')
    . (Join-Path $script:ModuleRoot 'Public/Find-SqlQueryStoreRegression.ps1')

    function Get-QueryStoreState {
        param([string]$Actual = 'READ_WRITE', $ReadOnlyReason = 0)
        [PSCustomObject]@{ ActualState = $Actual; DesiredState = 'READ_WRITE'; ReadOnlyReason = $ReadOnlyReason }
    }
}

Describe 'Find-SqlQueryStoreRegression query filters' {
    BeforeEach {
        $script:CapturedQuery = $null
        $script:CapturedParameters = $null
        Mock Connect-DbaInstance { 'server' }
        Mock Invoke-DbaQuery { Get-QueryStoreState } -ParameterFilter { $Query -match 'database_query_store_options' }
        Mock Invoke-DbaQuery {
            $script:CapturedQuery = $Query
            $script:CapturedParameters = $SqlParameter
        }
    }

    It 'defaults SlowdownThreshold to 1.5 in the query parameters' {
        Find-SqlQueryStoreRegression -SqlInstance 'sql01' -Database 'Sales'

        $script:CapturedParameters.SlowdownThreshold | Should -Be 1.5
    }

    It 'flags only queries strictly slower than the threshold (>, not >=)' {
        Find-SqlQueryStoreRegression -SqlInstance 'sql01' -Database 'Sales' -SlowdownThreshold 2.0

        $script:CapturedQuery | Should -Match 'c\.current_metric\s+>\s+b\.baseline_metric\s+\*\s+@SlowdownThreshold'
        $script:CapturedParameters.SlowdownThreshold | Should -Be 2.0
    }

    It 'includes queries that ran exactly MinExecutionCount times (>=, not >)' {
        Find-SqlQueryStoreRegression -SqlInstance 'sql01' -Database 'Sales'

        $script:CapturedQuery | Should -Match 'current_exec_count\s+>=\s+@MinExecutionCount'
    }

    It 'includes baselines with exactly MinBaselineExecutionCount executions (>=, not >)' {
        Find-SqlQueryStoreRegression -SqlInstance 'sql01' -Database 'Sales'

        $script:CapturedQuery | Should -Match 'baseline_exec_count\s+>=\s+@MinBaselineExecutionCount'
    }

    It 'applies MinTotalDurationMs inclusively for the Duration metric' {
        Find-SqlQueryStoreRegression -SqlInstance 'sql01' -Database 'Sales'

        $script:CapturedQuery | Should -Match 'current_total_metric\s+>=\s+@minTotalDurationUs'
    }

    It 'passes the requested minimums to SQL Server unchanged' {
        Find-SqlQueryStoreRegression -SqlInstance 'sql01' -Database 'Sales' -MinExecutionCount 50 -MinBaselineExecutionCount 30

        $script:CapturedParameters.MinExecutionCount         | Should -Be 50
        $script:CapturedParameters.MinBaselineExecutionCount | Should -Be 30
    }

    It 'documents MinBaselineExecutionCount in its help' {
        (Get-Help Find-SqlQueryStoreRegression -Parameter MinBaselineExecutionCount).Description.Text |
            Should -Match 'baseline'
    }
}

Describe 'Find-SqlQueryStoreRegression metrics and units (#10)' {
    BeforeEach {
        $script:CapturedQuery = $null
        Mock Connect-DbaInstance { 'server' }
        Mock Invoke-DbaQuery { Get-QueryStoreState } -ParameterFilter { $Query -match 'database_query_store_options' }
        Mock Invoke-DbaQuery {
            $script:CapturedQuery = $Query
            [PSCustomObject]@{
                QueryId = 42; QueryCount = 1; BaselineMs = 10; CurrentMs = 30; BaselineReads = 100; CurrentReads = 300
                SlowdownFactor = 3; BaselineExecCount = 25; CurrentExecCount = 25; PlanChanged = $true
            }
        }
    }

    It 'converts Duration from microseconds to milliseconds' {
        $r = Find-SqlQueryStoreRegression -SqlInstance 'sql01' -Database 'Sales' -Metric Duration

        $script:CapturedQuery | Should -Match 'avg_duration'
        $script:CapturedQuery | Should -Match 'baseline_metric / 1000 AS'
        $r.Unit               | Should -Be 'ms'
        $r.BaselineValue      | Should -Be 10
        $r.BaselineDurationMs | Should -Be 10
    }

    It 'converts CpuTime from microseconds to milliseconds and drops the duration-only columns' {
        $r = Find-SqlQueryStoreRegression -SqlInstance 'sql01' -Database 'Sales' -Metric CpuTime

        $script:CapturedQuery | Should -Match 'avg_cpu_time'
        $script:CapturedQuery | Should -Match 'baseline_metric / 1000 AS'
        $script:CapturedQuery | Should -Not -Match 'current_total_metric\s+>='
        $r.Unit               | Should -Be 'ms'
        $r.PSObject.Properties.Name | Should -Not -Contain 'BaselineDurationMs'
    }

    It 'reports LogicalReads as a page count, without dividing by 1000' {
        $r = Find-SqlQueryStoreRegression -SqlInstance 'sql01' -Database 'Sales' -Metric LogicalReads

        $script:CapturedQuery | Should -Match 'avg_logical_io_reads'
        $script:CapturedQuery | Should -Match 'baseline_metric / 1 AS'
        $r.Unit               | Should -Be 'reads'
        $r.BaselineValue      | Should -Be 100
        $r.CurrentValue       | Should -Be 300
    }

    It 'skips the wait-stats breakdown on SQL Server 2016 but still returns the regressions' {
        Mock Connect-DbaInstance { [PSCustomObject]@{ Name = 'sql01'; VersionMajor = 13 } }

        $r = Find-SqlQueryStoreRegression -SqlInstance 'sql01' -Database 'Sales' -IncludeWaitStats -WarningVariable warnings -WarningAction SilentlyContinue

        $r.QueryId   | Should -Be 42
        @($r.WaitStats).Count | Should -Be 0
        $warnings    | Should -Match 'requires SQL Server 2017'
        Should -Invoke Invoke-DbaQuery -Times 0 -Exactly -ParameterFilter { $Query -match 'query_store_wait_stats' }
    }

    It 'attaches wait categories on SQL Server 2017 and later' {
        Mock Connect-DbaInstance { [PSCustomObject]@{ Name = 'sql01'; VersionMajor = 16 } }
        Mock Invoke-DbaQuery {
            [PSCustomObject]@{ GroupKey = 42; WaitCategory = 'Buffer IO'; TotalWaitMs = 1234 }
        } -ParameterFilter { $Query -match 'query_store_wait_stats' }

        $r = Find-SqlQueryStoreRegression -SqlInstance 'sql01' -Database 'Sales' -IncludeWaitStats

        $r.WaitStats.Category | Should -Be 'Buffer IO'
        $r.WaitStats.WaitMs   | Should -Be 1234
    }
}

Describe 'Find-SqlQueryStoreRegression Query Store state (#6)' {
    BeforeEach {
        Mock Connect-DbaInstance { 'server' }
        Mock Invoke-DbaQuery { }
    }

    It 'does not warn when Query Store is READ_WRITE' {
        Mock Invoke-DbaQuery { Get-QueryStoreState } -ParameterFilter { $Query -match 'database_query_store_options' }

        Find-SqlQueryStoreRegression -SqlInstance 'sql01' -Database 'Sales' -WarningVariable warnings -WarningAction SilentlyContinue

        $warnings | Should -BeNullOrEmpty
    }

    It 'warns when Query Store is OFF and still runs the analysis' {
        Mock Invoke-DbaQuery { Get-QueryStoreState -Actual 'OFF' } -ParameterFilter { $Query -match 'database_query_store_options' }

        Find-SqlQueryStoreRegression -SqlInstance 'sql01' -Database 'Sales' -WarningVariable warnings -WarningAction SilentlyContinue

        $warnings | Should -Match '\[sql01\]\.\[Sales\]: Query Store is OFF'
        Should -Invoke Invoke-DbaQuery -Times 1 -Exactly -ParameterFilter { $Query -match 'baseline_metric' }
    }

    It 'explains a READ_ONLY state caused by the size limit' {
        Mock Invoke-DbaQuery { Get-QueryStoreState -Actual 'READ_ONLY' -ReadOnlyReason 65536 } -ParameterFilter { $Query -match 'database_query_store_options' }

        Find-SqlQueryStoreRegression -SqlInstance 'sql01' -Database 'Sales' -WarningVariable warnings -WarningAction SilentlyContinue

        $warnings | Should -Match 'READ_ONLY because Query Store reached its MAX_STORAGE_SIZE_MB limit'
    }

    It 'names every reason in a combined readonly_reason bit mask' {
        $message = Get-SrkQueryStoreStateWarning -State (Get-QueryStoreState -Actual 'READ_ONLY' -ReadOnlyReason (1 + 65536))

        $message | Should -Match 'the database is read-only'
        $message | Should -Match 'MAX_STORAGE_SIZE_MB'
    }

    It 'shows an unknown readonly_reason as a number' {
        $message = Get-SrkQueryStoreStateWarning -State (Get-QueryStoreState -Actual 'READ_ONLY' -ReadOnlyReason 16)

        $message | Should -Match 'readonly_reason 16'
    }

    It 'warns but continues when the state cannot be read' {
        Mock Invoke-DbaQuery { throw 'permission denied' } -ParameterFilter { $Query -match 'database_query_store_options' }

        Find-SqlQueryStoreRegression -SqlInstance 'sql01' -Database 'Sales' -WarningVariable warnings -WarningAction SilentlyContinue

        $warnings | Should -Match 'could not read the Query Store state'
        Should -Invoke Invoke-DbaQuery -Times 1 -Exactly -ParameterFilter { $Query -match 'baseline_metric' }
    }
}

Describe 'Find-SqlQueryStoreRegression -GroupBy (#8)' {
    BeforeEach {
        $script:CapturedQuery = $null
        Mock Connect-DbaInstance { [PSCustomObject]@{ Name = 'sql01'; VersionMajor = 16 } }
        Mock Invoke-DbaQuery { Get-QueryStoreState } -ParameterFilter { $Query -match 'database_query_store_options' }
        Mock Invoke-DbaQuery {
            $script:CapturedQuery = $Query
            [PSCustomObject]@{
                QueryId = 42; QueryHash = '0x1A2B3C4D5E6F7081'; QueryCount = 12; BaselineMs = 10; CurrentMs = 30
                SlowdownFactor = 3; BaselineExecCount = 25; CurrentExecCount = 25; PlanChanged = $false
            }
        } -ParameterFilter { $Query -match 'baseline_metric' }
    }

    It 'groups by query_id and compares plan_ids by default' {
        $r = Find-SqlQueryStoreRegression -SqlInstance 'sql01' -Database 'Sales'

        $script:CapturedQuery | Should -Match 'GROUP BY q\.query_id'
        $script:CapturedQuery | Should -Match 'rs\.plan_id AS plan_key'
        $r.QueryId | Should -Be 42
        $r.PSObject.Properties.Name | Should -Not -Contain 'QueryHash'
    }

    It 'groups by query_hash and compares plans by query_plan_hash with -GroupBy QueryHash' {
        $r = Find-SqlQueryStoreRegression -SqlInstance 'sql01' -Database 'Sales' -GroupBy QueryHash

        $script:CapturedQuery | Should -Match 'GROUP BY q\.query_hash'
        $script:CapturedQuery | Should -Not -Match 'GROUP BY q\.query_id'
        $script:CapturedQuery | Should -Match 'p\.query_plan_hash AS plan_key'
        $script:CapturedQuery | Should -Match 'CONVERT\(varchar\(18\), c\.group_key, 1\) AS QueryHash'
        $r.QueryHash  | Should -Be '0x1A2B3C4D5E6F7081'
        $r.QueryCount | Should -Be 12
        $r.PSObject.Properties.Name | Should -Not -Contain 'QueryId'
    }

    It 'looks up wait stats by query_hash with -GroupBy QueryHash' {
        Mock Invoke-DbaQuery {
            $script:WaitQuery = $Query
            [PSCustomObject]@{ GroupKey = '0x1A2B3C4D5E6F7081'; WaitCategory = 'CPU'; TotalWaitMs = 50 }
        } -ParameterFilter { $Query -match 'query_store_wait_stats' }

        $r = Find-SqlQueryStoreRegression -SqlInstance 'sql01' -Database 'Sales' -GroupBy QueryHash -IncludeWaitStats

        $script:WaitQuery     | Should -Match 'q\.query_hash IN \(0x1A2B3C4D5E6F7081\)'
        $r.WaitStats.Category | Should -Be 'CPU'
    }

    It 'keeps the output columns in a stable order' {
        $r = Find-SqlQueryStoreRegression -SqlInstance 'sql01' -Database 'Sales' -GroupBy QueryHash

        @($r.PSObject.Properties.Name)[0..4] | Should -Be @('SqlInstance', 'Database', 'QueryHash', 'QueryCount', 'Metric')
    }
}