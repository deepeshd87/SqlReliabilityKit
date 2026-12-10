function Find-SqlQueryStoreRegression {
    <#
    .SYNOPSIS
        Detects query performance regressions in SQL Server using Query Store runtime statistics.

    .DESCRIPTION
        Reads sys.query_store_runtime_stats and identifies queries whose recent performance
        has regressed against a historical baseline.

        Rather than a naive "yesterday vs today average" comparison, this command uses an
        execution-weighted baseline: each plan's historical duration is weighted by execution
        count, and low-frequency / low-total-impact queries are filtered out so that genuine
        regressions surface instead of noise from a handful of slow one-off executions.

        The command is read-only. It queries Query Store DMVs and returns objects; it does not
        force plans, change configuration, or modify any data.

        Requires Query Store to be enabled on the target database(s) (SQL Server 2016+).
        Before analyzing, the command checks each database's Query Store state and warns when it
        is not READ_WRITE: when Query Store is OFF or has switched to READ_ONLY (for example
        after reaching its size limit), recent executions are not captured, so an empty result
        does not mean there are no regressions.

    .PARAMETER SqlInstance
        The target SQL Server instance or instances.

    .PARAMETER SqlCredential
        Login to the target instance using alternative credentials (SQL auth). Accepts a
        PSCredential object (Get-Credential). If omitted, Windows Authentication is used.

    .PARAMETER Database
        The database(s) to analyze. If unspecified, an error is thrown - Query Store is a
        per-database feature, so a database must be named.

    .PARAMETER BaselineStart
        Start of the historical baseline window, expressed as a number of WindowUnit (days or
        hours) before now. Default: 7.

    .PARAMETER BaselineEnd
        End of the historical baseline window, in WindowUnit before now. Default: 1. The
        baseline window is BaselineStart..BaselineEnd, and the current window is BaselineEnd..now.
        (Default: baseline = 7 days ago through 1 day ago; current = the last 1 day.)

    .PARAMETER WindowUnit
        The unit for BaselineStart and BaselineEnd: 'Day' (default), 'Hour', or 'Minute'. Use
        'Hour' or 'Minute' for short-window analysis - catching a regression that started earlier
        today, or validating against freshly generated Query Store data.

    .PARAMETER SlowdownThreshold
        Minimum ratio of current duration to baseline duration for a query to be flagged.
        Default: 1.5 (50% slower). A value of 2.0 flags only queries that doubled.

    .PARAMETER MinExecutionCount
        Minimum number of executions in the current window for a query to be considered
        (inclusive: a query that ran exactly this many times is included). Filters out
        infrequently-run queries. Default: 20.

    .PARAMETER MinBaselineExecutionCount
        Minimum number of executions in the baseline window for a query to be considered
        (inclusive). A baseline built from only a few executions is not a reliable comparison,
        so this filters those queries out. Default: 20.

    .PARAMETER MinTotalDurationMs
        Minimum total current duration (milliseconds, summed across executions) for a query
        to be considered (inclusive). Filters out queries that are individually slow but negligible to the
        overall workload. Default: 100 (i.e. 100 ms = 100000 microseconds).

    .PARAMETER GroupBy
        How executions are grouped before comparing windows. 'QueryId' (default) compares each
        Query Store query on its own. 'QueryHash' combines every query with the same
        sys.query_store_query.query_hash - useful for ad-hoc or non-parameterized SQL, where the
        same logical query is stored under many query_ids and a regression is spread so thin
        that each one falls below the execution-count filters. With 'QueryHash', a plan change
        is detected by query_plan_hash, the output has QueryHash and QueryCount (how many
        query_ids were combined) in place of QueryId, and the filters apply to the combined
        totals.

    .PARAMETER TrustServerCertificate
        Bypasses the certificate chain validation when connecting. Use this when the target
        instance presents a self-signed certificate (a common cause of "the certificate chain
        was issued by an authority that is not trusted" errors). Passed through to dbatools.

    .PARAMETER EnableException
        By default this command catches and translates errors into friendly warnings. Use this
        switch to turn that off and surface raw exceptions for your own try/catch handling.

    .EXAMPLE
        PS C:\> Find-SqlQueryStoreRegression -SqlInstance sql01 -Database AdventureWorks

        Finds queries in AdventureWorks on sql01 that ran at least 50% slower in the last day
        versus the prior 7-to-1-day baseline, considering only queries run 20+ times.

    .EXAMPLE
        PS C:\> Find-SqlQueryStoreRegression -SqlInstance sql01 -Database Sales -SlowdownThreshold 2.0 -MinExecutionCount 50

        Only flags queries in Sales that at least doubled in duration and ran 50+ times.

    .EXAMPLE
        PS C:\> Find-SqlQueryStoreRegression -SqlInstance sql01 -Database Sales -GroupBy QueryHash

        Finds regressions in Sales with ad-hoc queries that differ only in their literal values
        combined into one result per query_hash.

    .EXAMPLE
        PS C:\> Find-SqlQueryStoreRegression -SqlInstance sql01 -Database Sales |
                Sort-Object SlowdownFactor -Descending | Select-Object -First 10

        Returns the ten worst regressions by slowdown factor.

    .NOTES
        Author: Deepesh Dhake
        Underlying technique described at:
        https://dzone.com/articles/sql-server-query-store-regression

        Requires the dbatools module (Invoke-DbaQuery) for connectivity.
    #>
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param (
        [Parameter(Mandatory, ValueFromPipeline)]
        [object[]]$SqlInstance,

        [pscredential]$SqlCredential,

        [Parameter(Mandatory)]
        [string[]]$Database,

        [ValidateRange(1, 3650)]
        [int]$BaselineStart = 7,

        [ValidateRange(0, 3649)]
        [int]$BaselineEnd = 1,

        [ValidateSet('Day', 'Hour', 'Minute')]
        [string]$WindowUnit = 'Day',

        [ValidateSet('Duration', 'CpuTime', 'LogicalReads')]
        [string]$Metric = 'Duration',

        [ValidateRange(1.0, 1000.0)]
        [double]$SlowdownThreshold = 1.5,

        [ValidateRange(1, [int]::MaxValue)]
        [int]$MinExecutionCount = 20,

        [ValidateRange(1, [int]::MaxValue)]
        [int]$MinBaselineExecutionCount = 20,

        [ValidateRange(0, [long]::MaxValue)]
        [long]$MinTotalDurationMs = 100,

        [ValidateSet('QueryId', 'QueryHash')]
        [string]$GroupBy = 'QueryId',

        [switch]$TrustServerCertificate,

        # Attach a per-query wait-category breakdown (from sys.query_store_wait_stats) to each
        # regression, showing what the query waited ON in the current window - a strong hint at
        # WHY it slowed (I/O, memory grant, locking, CPU). Requires SQL Server 2017+; on 2016
        # the DMV does not exist, so the switch is ignored with a warning and regressions are
        # still returned. Wait category indicates what a query waited on, not a proven cause.
        [switch]$IncludeWaitStats,

        [switch]$EnableException
    )

    begin {
        if ($BaselineEnd -ge $BaselineStart) {
            $msg = "BaselineEnd ($BaselineEnd) must be smaller than BaselineStart ($BaselineStart). The baseline is the OLDER window."
            if ($EnableException) { throw $msg } else { Write-Warning $msg; return }
        }

        # Query Store stores durations in microseconds. Convert the ms floor to us.
        $minTotalDurationUs = $MinTotalDurationMs * 1000

        # Map the chosen metric to its Query Store column, its unit, the divisor that turns
        # the raw stored value into the reported unit, and the output-column suffix. Duration
        # and CPU are stored in microseconds (report as ms, divide by 1000); logical reads is
        # a page COUNT (no unit conversion - divide by 1). Getting this right matters: dividing
        # a read count by 1000 would silently report nonsense.
        $metricMap = @{
            'Duration'     = @{ Column = 'avg_duration';         Divisor = 1000.0; Suffix = 'Ms';    TotalFloorColumn = $true }
            'CpuTime'      = @{ Column = 'avg_cpu_time';         Divisor = 1000.0; Suffix = 'Ms';    TotalFloorColumn = $false }
            'LogicalReads' = @{ Column = 'avg_logical_io_reads'; Divisor = 1.0;    Suffix = 'Reads'; TotalFloorColumn = $false }
        }
        $m           = $metricMap[$Metric]
        $metricCol   = $m.Column
        $metricDiv   = $m.Divisor
        $metricSuffix = $m.Suffix

        # The MinTotalDurationMs floor is a duration concept (total microseconds of runtime).
        # It only makes sense when the metric IS Duration; for CPU or reads, a microsecond floor
        # against a different unit would be nonsense, so we omit the clause entirely for those.
        # This keeps v1 unambiguous - the total-impact filter applies to Duration only.
        if ($m.TotalFloorColumn) {
            $totalFloorClause = '  AND c.current_total_metric >= @minTotalDurationUs'
        } else {
            $totalFloorClause = ''
        }

        # Grouping (#8). With QueryHash, queries that differ only in literals are combined, and
        # plans are compared by query_plan_hash: each of those query_ids has its own plan_ids,
        # so comparing plan_ids would report a "new plan" for every new literal.
        if ($GroupBy -eq 'QueryHash') {
            $groupKey  = 'q.query_hash'
            $planKey   = 'p.query_plan_hash'
            $keySelect = 'CONVERT(varchar(18), c.group_key, 1) AS QueryHash'
        }
        else {
            $groupKey  = 'q.query_id'
            $planKey   = 'rs.plan_id'
            $keySelect = 'c.group_key AS QueryId'
        }

        # DATEADD unit: 'day', 'hour', or 'minute' depending on WindowUnit.
        $dateUnit = switch ($WindowUnit) {
            'Hour'   { 'hour' }
            'Minute' { 'minute' }
            default  { 'day' }
        }

        # Query Store state for the database (#6). readonly_reason is a bit mask.
        $stateSql = @"
SELECT actual_state_desc  AS ActualState,
       desired_state_desc AS DesiredState,
       readonly_reason    AS ReadOnlyReason
FROM sys.database_query_store_options;
"@

        # Parameterized T-SQL. Windows are computed server-side from the offsets.
        # Regression is measured at the QUERY level: each query's executions are aggregated
        # across ALL its plans within a window (weighted by execution count). This catches
        # plan-flip regressions - the common case where a query's performance degrades because
        # the optimizer switched to a worse plan - which a plan-level comparison would miss.
        $sql = @"
DECLARE @BaselineStart datetimeoffset = DATEADD($dateUnit, -@BaselineStartOffset, SYSDATETIMEOFFSET());
DECLARE @BaselineEnd   datetimeoffset = DATEADD($dateUnit, -@BaselineEndOffset,   SYSDATETIMEOFFSET());
DECLARE @CurrentStart  datetimeoffset = @BaselineEnd;

WITH baseline AS (
    SELECT
        $groupKey AS group_key,
        SUM(rs.$metricCol * rs.count_executions) * 1.0
            / NULLIF(SUM(rs.count_executions), 0) AS baseline_metric,
        SUM(rs.count_executions)                  AS baseline_exec_count
    FROM sys.query_store_runtime_stats rs
    JOIN sys.query_store_plan  p ON rs.plan_id  = p.plan_id
    JOIN sys.query_store_query q ON p.query_id  = q.query_id
    WHERE rs.last_execution_time >= @BaselineStart
      AND rs.last_execution_time <  @BaselineEnd
    GROUP BY $groupKey
),
current_perf AS (
    SELECT
        $groupKey AS group_key,
        COUNT(DISTINCT q.query_id)                AS query_count,
        SUM(rs.$metricCol * rs.count_executions) * 1.0
            / NULLIF(SUM(rs.count_executions), 0) AS current_metric,
        SUM(rs.count_executions)                  AS current_exec_count,
        SUM(rs.$metricCol * rs.count_executions)  AS current_total_metric
    FROM sys.query_store_runtime_stats rs
    JOIN sys.query_store_plan  p ON rs.plan_id  = p.plan_id
    JOIN sys.query_store_query q ON p.query_id  = q.query_id
    WHERE rs.last_execution_time >= @CurrentStart
    GROUP BY $groupKey
),
-- Distinct plan_ids actually executed in each window.
baseline_plans AS (
    SELECT DISTINCT $groupKey AS group_key, $planKey AS plan_key
    FROM sys.query_store_runtime_stats rs
    JOIN sys.query_store_plan  p ON rs.plan_id  = p.plan_id
    JOIN sys.query_store_query q ON p.query_id  = q.query_id
    WHERE rs.last_execution_time >= @BaselineStart
      AND rs.last_execution_time <  @BaselineEnd
),
current_plans AS (
    SELECT DISTINCT $groupKey AS group_key, $planKey AS plan_key
    FROM sys.query_store_runtime_stats rs
    JOIN sys.query_store_plan  p ON rs.plan_id  = p.plan_id
    JOIN sys.query_store_query q ON p.query_id  = q.query_id
    WHERE rs.last_execution_time >= @CurrentStart
),
-- A real plan change: a plan_id running NOW that was NOT running in the baseline.
-- Count-of-plans is not enough (a query may always run under several stable plans);
-- what signals a change is a genuinely new plan appearing in the current window.
new_plans AS (
    SELECT cp.group_key, COUNT(*) AS new_plan_count
    FROM current_plans cp
    WHERE NOT EXISTS (
        SELECT 1 FROM baseline_plans bp
        WHERE bp.group_key = cp.group_key
          AND bp.plan_key  = cp.plan_key
    )
    GROUP BY cp.group_key
)
SELECT
    $keySelect,
    c.query_count                                                 AS QueryCount,
    CAST(b.baseline_metric / $metricDiv AS DECIMAL(18,2))         AS Baseline$metricSuffix,
    CAST(c.current_metric  / $metricDiv AS DECIMAL(18,2))         AS Current$metricSuffix,
    CAST(c.current_metric * 1.0
        / NULLIF(b.baseline_metric, 0) AS DECIMAL(10,2))          AS SlowdownFactor,
    b.baseline_exec_count                                         AS BaselineExecCount,
    c.current_exec_count                                          AS CurrentExecCount,
    CASE WHEN np.new_plan_count > 0
         THEN CAST(1 AS bit) ELSE CAST(0 AS bit) END              AS PlanChanged
FROM current_perf c
JOIN baseline b
    ON c.group_key = b.group_key
LEFT JOIN new_plans np
    ON np.group_key = c.group_key
WHERE c.current_metric        > b.baseline_metric * @SlowdownThreshold
  AND c.current_exec_count    >= @MinExecutionCount
  AND b.baseline_exec_count   >= @MinBaselineExecutionCount
$totalFloorClause
ORDER BY SlowdownFactor DESC;
"@
    }

    process {
        foreach ($instance in $SqlInstance) {
            # Establish the connection once per instance. Trust settings (for self-signed
            # certificates) are applied here, at connection time, then the connection is
            # reused for each database query.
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

            foreach ($db in $Database) {
                Write-Verbose "Analyzing Query Store on [$instance].[$db]"

                # Warn when Query Store is not capturing data, so an empty result is not read
                # as "no regressions" (#6). Analysis still runs: the data it already holds can
                # still be read.
                try {
                    $state = Invoke-DbaQuery -SqlInstance $server -Database $db -Query $stateSql -EnableException |
                        Select-Object -First 1
                    $stateWarning = Get-SrkQueryStoreStateWarning -State $state
                    if ($stateWarning) { Write-Warning "[$instance].[$db]: $stateWarning" }
                }
                catch {
                    Write-Warning "[$instance].[$db]: could not read the Query Store state ($($_.Exception.Message))."
                }

                $params = @{
                    SqlInstance = $server
                    Database    = $db
                    Query       = $sql
                    SqlParameter = @{
                        BaselineStartOffset = $BaselineStart
                        BaselineEndOffset   = $BaselineEnd
                        SlowdownThreshold        = $SlowdownThreshold
                        MinExecutionCount        = $MinExecutionCount
                        MinBaselineExecutionCount = $MinBaselineExecutionCount
                        minTotalDurationUs       = $minTotalDurationUs
                    }
                    EnableException = $true
                }

                try {
                    $rows = Invoke-DbaQuery @params
                }
                catch {
                    $msg = "Failed to analyze Query Store on [$instance].[$db]: $($_.Exception.Message)"
                    if ($EnableException) { throw } else { Write-Warning $msg; continue }
                }

                # -----------------------------------------------------------------------------
                # Optional wait-category breakdown (SQL Server 2017+ only).
                # sys.query_store_wait_stats does not exist on 2016, so we gate on version:
                # on 2016 we warn once and skip, still returning the regressions themselves.
                # We fetch waits in ONE query for all regressed query_ids in this database,
                # then group them in PowerShell - keeping the proven regression SQL untouched.
                # $waitsByQuery maps query_id -> array of [category, wait_ms] for attaching below.
                # -----------------------------------------------------------------------------
                $waitsByQuery = @{}
                $keyProp = if ($GroupBy -eq 'QueryHash') { 'QueryHash' } else { 'QueryId' }
                if ($IncludeWaitStats -and $rows) {
                    # $server.VersionMajor: 13 = 2016, 14 = 2017, 15 = 2019, 16 = 2022.
                    if ($server.VersionMajor -lt 14) {
                        Write-Warning "[$instance].[$db]: -IncludeWaitStats requires SQL Server 2017+ (this is major version $($server.VersionMajor)). Returning regressions without wait breakdown."
                    }
                    elseif (-not (@($rows | ForEach-Object { "$($_.$keyProp)" }) -match '^(\d+|0x[0-9A-Fa-f]+)$')) {
                        Write-Warning "[$instance].[$db]: no valid query keys for the wait-stats query; returning regressions without wait breakdown."
                    }
                    else {
                        # Keys go into the query text (an IN list), so accept only integers or
                        # hex hash literals.
                        $keyList = (@($rows | ForEach-Object { "$($_.$keyProp)" } |
                                Where-Object { $_ -match '^(\d+|0x[0-9A-Fa-f]+)$' }) -join ',')
                        $waitKeySelect = if ($GroupBy -eq 'QueryHash') { "CONVERT(varchar(18), $groupKey, 1)" } else { $groupKey }
                        # wait_category_desc is provided by the DMV, so no manual enum mapping is
                        # needed. Sum per query+category over the current window; drop zero rows.
                        $waitSql = @"
DECLARE @CurrentStart datetimeoffset = DATEADD($dateUnit, -@CurrentOffset, SYSDATETIMEOFFSET());
-- query_store_wait_stats has no last_execution_time column; the current window is expressed
-- by joining the runtime-stats interval table and filtering on its start_time. total_query_wait_time_ms
-- is the DMV's own total, so no manual avg * count arithmetic is needed.
SELECT
    $waitKeySelect AS GroupKey,
    ws.wait_category_desc                             AS WaitCategory,
    CAST(SUM(ws.total_query_wait_time_ms) AS DECIMAL(18,2)) AS TotalWaitMs
FROM sys.query_store_wait_stats ws
JOIN sys.query_store_plan p ON ws.plan_id = p.plan_id
JOIN sys.query_store_query q ON p.query_id = q.query_id
JOIN sys.query_store_runtime_stats_interval rsi ON ws.runtime_stats_interval_id = rsi.runtime_stats_interval_id
WHERE rsi.start_time >= @CurrentStart
  AND $groupKey IN ($keyList)
GROUP BY $groupKey, ws.wait_category_desc
HAVING SUM(ws.total_query_wait_time_ms) > 0
ORDER BY GroupKey, TotalWaitMs DESC;
"@
                        $waitParams = @{
                            SqlInstance  = $server
                            Database     = $db
                            Query        = $waitSql
                            SqlParameter = @{ CurrentOffset = $BaselineEnd }
                            EnableException = $true
                        }
                        try {
                            $waitRows = Invoke-DbaQuery @waitParams
                            foreach ($wr in $waitRows) {
                                $qid = "$($wr.GroupKey)"
                                if (-not $waitsByQuery.ContainsKey($qid)) { $waitsByQuery[$qid] = [System.Collections.Generic.List[object]]::new() }
                                $waitsByQuery[$qid].Add([PSCustomObject]@{
                                    Category = $wr.WaitCategory
                                    WaitMs   = $wr.TotalWaitMs
                                })
                            }
                        }
                        catch {
                            # Wait-stats is supplementary; never let its failure lose the regressions.
                            Write-Warning "[$instance].[$db]: wait-stats query failed ($($_.Exception.Message)); returning regressions without wait breakdown."
                        }
                    }
                }

                # Output columns carry a metric-specific suffix in SQL (Baseline$metricSuffix),
                # but we surface STABLE property names so a pipeline consuming this doesn't break
                # when -Metric changes. The Metric and Unit columns say which metric these numbers
                # describe. 'Ms' -> milliseconds; 'Reads' -> logical page reads.
                $baselineProp = "Baseline$metricSuffix"
                $currentProp  = "Current$metricSuffix"
                $unit = if ($metricSuffix -eq 'Ms') { 'ms' } else { 'reads' }

                foreach ($row in $rows) {
                    $out = [ordered]@{
                        SqlInstance       = "$instance"
                        Database          = $db
                    }
                    if ($GroupBy -eq 'QueryHash') {
                        $out.QueryHash  = $row.QueryHash
                        $out.QueryCount = $row.QueryCount
                    }
                    else {
                        $out.QueryId = $row.QueryId
                    }
                    # Added one by one: "+" on two ordered dictionaries returns an unordered hashtable.
                    $out.Metric            = $Metric
                    $out.Unit              = $unit
                    $out.BaselineValue     = $row.$baselineProp
                    $out.CurrentValue      = $row.$currentProp
                    $out.SlowdownFactor    = $row.SlowdownFactor
                    $out.PlanChanged       = [bool]$row.PlanChanged
                    $out.BaselineExecCount = $row.BaselineExecCount
                    $out.CurrentExecCount  = $row.CurrentExecCount

                    # Backward compatibility: prior versions exposed BaselineDurationMs /
                    # CurrentDurationMs. Those names were duration-specific, so we keep emitting
                    # them ONLY for -Metric Duration, alongside the new metric-agnostic columns.
                    # Scripts and docs written against the old names keep working; CpuTime and
                    # LogicalReads runs don't carry them (they never applied to those metrics).
                    if ($Metric -eq 'Duration') {
                        $out.BaselineDurationMs = $row.$baselineProp
                        $out.CurrentDurationMs  = $row.$currentProp
                    }

                    # When wait-stats were requested, attach the per-category breakdown for this
                    # query as a nested WaitStats collection (empty array if the query had no
                    # recorded waits, or if wait-stats were skipped/failed). Only present when the
                    # switch is used, so default output shape is unchanged.
                    if ($IncludeWaitStats) {
                        $qid = "$($row.$keyProp)"
                        # Assigned directly: "$x = if (...) { @() }" would turn the empty array into $null.
                        $waits = @()
                        if ($waitsByQuery.ContainsKey($qid)) { $waits = $waitsByQuery[$qid].ToArray() }
                        $out.WaitStats = $waits
                    }

                    [PSCustomObject]$out
                }
            }
        }
    }
}