function Get-SrkQueryStoreStateWarning {
    <#
    .SYNOPSIS
        Turns a row from sys.database_query_store_options into a warning message.

    .DESCRIPTION
        Internal helper for Find-SqlQueryStoreRegression. Returns $null when Query Store is
        READ_WRITE (capturing normally), otherwise a message explaining why recent regressions
        may be missing from the results. readonly_reason is a bit mask; known bits are named.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param (
        [AllowNull()]
        [object]$State
    )

    if ($null -eq $State) {
        return 'Query Store state could not be read; results may be incomplete.'
    }

    $actual = "$($State.ActualState)"
    switch ($actual) {
        'READ_WRITE' { return $null }

        'OFF' {
            return 'Query Store is OFF, so no recent executions are captured. An empty result does not mean there are no regressions.'
        }

        'READ_ONLY' {
            $reasonCode = 0L
            if ($null -ne $State.ReadOnlyReason -and "$($State.ReadOnlyReason)" -ne '') {
                $reasonCode = [long]$State.ReadOnlyReason
            }
            # Pairs rather than a dictionary: an ordered dictionary indexed with an integer
            # returns the entry at that POSITION, not the entry with that key.
            $knownReasons = @(
                @(1,      'the database is read-only'),
                @(2,      'the database is in single-user mode'),
                @(4,      'the database is in emergency mode'),
                @(8,      'the database is a secondary replica'),
                @(65536,  'Query Store reached its MAX_STORAGE_SIZE_MB limit'),
                @(131072, 'the number of different statements reached the internal memory limit'),
                @(262144, 'in-memory items waiting to be persisted reached the internal memory limit'),
                @(524288, 'the database reached its disk size limit')
            )
            $reasons = foreach ($pair in $knownReasons) {
                if ($reasonCode -band [long]$pair[0]) { $pair[1] }
            }
            $why = if ($reasons) { " because $(@($reasons) -join ', ')" }
                   elseif ($reasonCode -ne 0) { " (readonly_reason $reasonCode)" }
                   else { '' }
            return "Query Store is READ_ONLY$why, so new executions are not captured. Recent regressions may be missing from the results."
        }

        default {
            return "Query Store state is $actual (desired $($State.DesiredState)), so recent executions may not be captured. Results may be incomplete."
        }
    }
}
