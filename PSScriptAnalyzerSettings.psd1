# PSScriptAnalyzer settings used by CI (.github/workflows/ci.yml).
# CI fails on any Error- or Warning-severity finding.
# To exclude a rule, add it to ExcludeRules with a comment explaining why.
@{
    Severity     = @('Error', 'Warning')
    ExcludeRules = @()
}