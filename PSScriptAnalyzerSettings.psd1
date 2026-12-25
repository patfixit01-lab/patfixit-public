@{
    ExcludeRules = @(
        # These functions change objects in memory or belong to the window. Nobody runs them with -WhatIf.
        'PSUseShouldProcessForStateChangingFunctions'
        # Names such as Test-PowersOff and Save-Devices read better than their singular forms.
        'PSUseSingularNouns'
        # Short internal helpers such as Set-Phase and Set-Color are easier to read without parameter names.
        'PSAvoidUsingPositionalParameters'
        # Its list wrongly names Write-Log, which is not a cmdlet in PowerShell 5.1 or 7.
        'PSAvoidOverwritingBuiltInCmdlets'
    )
}
