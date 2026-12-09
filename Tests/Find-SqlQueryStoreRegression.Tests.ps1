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

    . (Join-Path $script:ModuleRoot 'Public/Find-SqlQueryStoreRegression.ps1')
}

Describe 'Find-SqlQueryStoreRegression query filters' {
    BeforeEach {
        $script:CapturedQuery = $null
        $script:CapturedParameters = $null
        Mock Connect-DbaInstance { 'server' }
        Mock Invoke-DbaQuery {
            $script:CapturedQuery = $Query
            $script:CapturedParameters = $SqlParameter
        }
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
