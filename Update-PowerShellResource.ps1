[CmdletBinding()]
param (
    [Parameter()]
    # To exclude modules from the update process
    [String[]]$ExcludedModules,
    # To include only these modules for the update process
    [String[]]$IncludedModules,
    [switch]$SkipPublisherCheck,
    [switch]$SimulationMode,
    # Number of concurrent PowerShell Gallery lookups. Only the lookups are parallelized:
    # install / update / uninstall stay sequential because PSResourceGet is not thread-safe.
    # Set to 1 to disable parallelism.
    [ValidateRange(1, 20)]
    [int]$ThrottleLimit = 5
)
<#
/!\/!\/!\ PLEASE READ /!\/!\/!\

/!\     If you look for a quick way to update, please keep in mind Microsoft has a built-in CMDlet to update ALL the PowerShell modules installed:
/!\     Update-PSResource [-Verbose]

/!\     This script is intended as a replacement of the Update-PSResource:
/!\     - to provide more human readable output than the -Verbose option of Update-PSResource
/!\     - to force install with -SkipPublisherCheck (Authenticode change) because Update-PSResource has not this option
/!\     - to exclude some modules from the update process
/!\     - to remove older versions because Update-PSResource does not remove older versions (it only installs a new version in the $env:PSModulePath\<moduleName> and keep the old module)
/!\     - to provide a simulation mode (no install / uninstall / update, only display what would be done)
/!\     - update module AND scrip
/!\     - works ONLY with Powershell 7.0+

This script provides informations about the module version (current and the latest available on PowerShell Gallery) and update to the latest version
If you have a module with two or more versions, the script delete them and reinstall only the latest.

#>

#Requires -Version 7.0

Write-Host -ForegroundColor cyan 'Define PowerShell to add TLS1.2 in this session, needed since 1st April 2020 (https://devblogs.microsoft.com/powershell/powershell-gallery-tls-support/)'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

# if needed, register PSGallery
# Register PSGallery PSprovider and set as Trusted source
# Register-PSRepository -Default -ErrorAction SilentlyContinue
# Set-PSRepository -Name PSGallery -InstallationPolicy trusted -ErrorAction SilentlyContinue

if ($SimulationMode) {
    Write-Host -ForegroundColor yellow 'Simulation mode is ON, nothing will be installed / removed / updated'
}

# Uninstall-PSResource failed with 'Access to the path is denied' on redirected folders (OneDrive)
# until this fix: https://github.com/PowerShell/PSResourceGet/pull/1860 (milestone 1.2.0-preview4).
$requiredPSResourceGetVersion = [version]'1.2.0'

# The already imported module wins, otherwise take the highest one available.
$psResourceGetModule = Get-Module -Name 'Microsoft.PowerShell.PSResourceGet'

if ($null -eq $psResourceGetModule) {
    $psResourceGetModule = Get-Module -Name 'Microsoft.PowerShell.PSResourceGet' -ListAvailable | Sort-Object -Property Version -Descending | Select-Object -First 1
}

if ($null -eq $psResourceGetModule) {
    throw 'Microsoft.PowerShell.PSResourceGet is not installed. Run `Install-Module -Name Microsoft.PowerShell.PSResourceGet -Force` and start this script again.'
}

$psResourceGetVersion = [version]$psResourceGetModule.Version
$psResourceGetIsSupported = $psResourceGetVersion -ge $requiredPSResourceGetVersion

if ($psResourceGetIsSupported) {
    Write-Host -ForegroundColor Green "Microsoft.PowerShell.PSResourceGet $psResourceGetVersion detected"
}
else {
    Write-Error "Microsoft.PowerShell.PSResourceGet $psResourceGetVersion is too old: version $requiredPSResourceGetVersion or later is required, otherwise ``Uninstall-PSResource`` fails with 'Access to the path is denied' on redirected folders (OneDrive). Run ``Update-PSResource -Name Microsoft.PowerShell.PSResourceGet -Force`` to fix it. The script keeps going and falls back to ``Remove-Item -Recurse -Force`` when needed. See https://github.com/PowerShell/PSResourceGet/issues/1793"
}

function Get-ExclusionMatch {
    <#
        Returns the first exclusion pattern matching the resource name, or $null.
        Patterns must be evaluated one at a time: "$Pattern" would join the array with $OFS
        and build a wildcard matching nothing, e.g. 'Az.* Microsoft.Graph.*'.
    #>
    param (
        [Parameter(Mandatory = $true)]
        [string]$Name,
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [AllowNull()]
        [string[]]$Pattern
    )

    # -eq first: it also covers names holding wildcard characters ([ ] * ?) that -like would interpret.
    return $Pattern | Where-Object { $Name -eq $_ -or $Name -like $_ } | Select-Object -First 1
}

function Get-PSResourceFullVersion {
    <#
        PSResourceGet stores the version (3.1.0) and the prerelease label (preview05) in two
        properties. Returns the full version string, e.g. '3.1.0-preview05'.
    #>
    param (
        [Parameter(Mandatory = $true)]
        [AllowNull()]
        [System.Object]$Version,
        [AllowNull()]
        [AllowEmptyString()]
        [string]$Prerelease
    )

    if ([string]::IsNullOrWhiteSpace($Prerelease)) {
        return "$Version"
    }

    return "$Version-$Prerelease"
}

function Compare-PSResourceVersion {
    <#
        Semantic comparison of two PSResourceGet versions. Returns -1, 0 or 1.
        - [version] first (supports the 4-part versions [semver] rejects, e.g. 1.0.0.1)
        - same [version]: a stable beats any prerelease
        - two prereleases: labels compared with the SemVer rules of [semver] (preview06 > preview05)
    #>
    param (
        [Parameter(Mandatory = $true)]
        [version]$ReferenceVersion,
        [AllowNull()]
        [AllowEmptyString()]
        [string]$ReferencePrerelease,
        [Parameter(Mandatory = $true)]
        [version]$DifferenceVersion,
        [AllowNull()]
        [AllowEmptyString()]
        [string]$DifferencePrerelease
    )

    # 3.1 and 3.1.0.0 are the same version: [version] sees the missing parts as -1, so normalize them
    $referenceNormalized = [version]::new($ReferenceVersion.Major, $ReferenceVersion.Minor, [Math]::Max($ReferenceVersion.Build, 0), [Math]::Max($ReferenceVersion.Revision, 0))
    $differenceNormalized = [version]::new($DifferenceVersion.Major, $DifferenceVersion.Minor, [Math]::Max($DifferenceVersion.Build, 0), [Math]::Max($DifferenceVersion.Revision, 0))

    $versionComparison = $referenceNormalized.CompareTo($differenceNormalized)

    if ($versionComparison -ne 0) {
        return [Math]::Sign($versionComparison)
    }

    $referenceIsPrerelease = -not [string]::IsNullOrWhiteSpace($ReferencePrerelease)
    $differenceIsPrerelease = -not [string]::IsNullOrWhiteSpace($DifferencePrerelease)

    if (-not $referenceIsPrerelease -and -not $differenceIsPrerelease) {
        return 0
    }

    if (-not $referenceIsPrerelease) {
        return 1
    }

    if (-not $differenceIsPrerelease) {
        return -1
    }

    try {
        # Same base version for both: only the prerelease labels drive the comparison
        $referenceSemver = [System.Management.Automation.SemanticVersion]::new(0, 0, 0, $ReferencePrerelease)
        $differenceSemver = [System.Management.Automation.SemanticVersion]::new(0, 0, 0, $DifferencePrerelease)
        $labelComparison = $referenceSemver.CompareTo($differenceSemver)
    }
    catch {
        # Label not valid for SemVer: fall back to an ordinal comparison
        $labelComparison = [string]::CompareOrdinal($ReferencePrerelease, $DifferencePrerelease)
    }

    return [Math]::Sign($labelComparison)
}

function Resolve-GalleryResource {
    <#
        Queries the PowerShell Gallery for every requested name, in parallel, and returns a
        hashtable keyed by resource name. Each value holds the gallery object or the error
        message, so the sequential loops below can consume it without any network call.
        Names listed in PrereleaseName are looked up with -Prerelease (newest version including prereleases).
    #>
    param (
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [AllowNull()]
        [string[]]$Name,
        [AllowEmptyCollection()]
        [AllowNull()]
        [string[]]$PrereleaseName = @(),
        [Parameter(Mandatory = $true)]
        [int]$ThrottleLimit
    )

    $cache = @{}

    # `@($resources.Name)` yields a single empty string when no resource was found, so drop the blanks.
    $uniqueNames = @($Name | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)

    if ($uniqueNames.Count -eq 0) {
        Write-Host -ForegroundColor Yellow 'No resource to look up in the PowerShell Gallery'
        return $cache
    }

    Write-Host -ForegroundColor Cyan "Query the PowerShell Gallery for $($uniqueNames.Count) resource(s) with a throttle limit of $ThrottleLimit"

    $prereleaseNames = @($PrereleaseName)

    $lookups = $uniqueNames | ForEach-Object -ThrottleLimit $ThrottleLimit -Parallel {
        try {
            $findParams = @{
                Name        = $_
                ErrorAction = 'Stop'
            }

            if ($using:prereleaseNames -contains $_) {
                $findParams.Prerelease = $true
            }

            # Select-Object -First 1: a resource registered in several repositories returns
            # more than one object, which breaks the [version] casts done by the callers.
            $found = Find-PSResource @findParams | Select-Object -First 1
            [PSCustomObject]@{ Name = $_; Info = $found; Error = $null }
        }
        catch {
            [PSCustomObject]@{ Name = $_; Info = $null; Error = $_.Exception.Message }
        }
    }

    foreach ($lookup in $lookups) {
        $cache[$lookup.Name] = $lookup
    }

    return $cache
}

function Remove-LegacyPSResource {
    param (
        [Parameter(Mandatory = $true)]  
        [System.Object]$Resource,
        [Parameter(Mandatory = $true)]
        [string]$GalleryVersion
    )
    
    try {
        # $GalleryVersion is the full version string, e.g. '3.1.0' or '3.1.0-preview06'
        $galleryBaseVersion = [version](($GalleryVersion -split '-', 2)[0])

        foreach ($oldVersion in $Resource) {
            $oldFullVersion = Get-PSResourceFullVersion -Version $oldVersion.Version -Prerelease $oldVersion.Prerelease

            if ($oldFullVersion -eq $GalleryVersion) {
                continue
            }

            # A prerelease and the target share the folder <name>\<version> (3.1.0-preview05 and 3.1.0-preview06 are both in 3.1.0):
            # the install replaces it, and uninstalling the old one would delete the new one.
            if ([version]$oldVersion.Version -eq $galleryBaseVersion) {
                Write-Host -ForegroundColor Cyan "$($Resource.Name) - Previous version $oldFullVersion is replaced in place by $GalleryVersion (same folder $($oldVersion.Version)), nothing to uninstall"
                continue
            }

            Write-Host -ForegroundColor Cyan "$($Resource.Name) - Uninstall previous version" -NoNewline
            Write-Host -ForegroundColor White " ($oldFullVersion)"
            if (-not($SimulationMode)) {
                try {
                    $uninstallParams = @{
                        Name        = $Resource.Name
                        Version     = $oldFullVersion
                        ErrorAction = 'Stop'
                    }

                    if (-not [string]::IsNullOrWhiteSpace($oldVersion.Prerelease)) {
                        $uninstallParams.Prerelease = $true
                    }

                    if ($Resource.InstalledLocation -notlike "$env:programfiles\*") {
                        # module installed in current user location
                        $uninstallParams.Scope = 'CurrentUser'
                    }

                    Uninstall-PSResource @uninstallParams
                }
                catch {
                    $installedLocation = Join-Path -Path $oldVersion.InstalledLocation -ChildPath "$($Resource.Name)\$($oldVersion.Version)"

                    if ($psResourceGetIsSupported) {
                        # Not the known OneDrive bug: surface it instead of hiding it behind the fallback.
                        Write-Warning "$($Resource.Name) - ``Uninstall-PSResource`` failed on PSResourceGet $psResourceGetVersion, which is not the expected behaviour: $($_.Exception.Message)"
                    }
                    else {
                        Write-Host -ForegroundColor Magenta "$($Resource.Name) - ``Uninstall-PSResource`` failed as expected on PSResourceGet $psResourceGetVersion (< $requiredPSResourceGetVersion): $($_.Exception.Message)"
                    }

                    Write-Host -ForegroundColor Magenta "$($Resource.Name) - falling back to ``Remove-Item -Recurse -Force``"

                    if (Test-Path -Path $installedLocation) {
                        Write-Host -ForegroundColor Cyan "$($Resource.Name) - Remove the folder $installedLocation"
                        Remove-Item -Path $installedLocation -Recurse -Force -ErrorAction Stop -ProgressAction SilentlyContinue
                    }
                    else {
                        Write-Warning "$($Resource.Name) - The folder $installedLocation does not exist, so cannot be removed"
                    }
                }
            }
        }
    }
    catch {
        Write-Warning "$($Resource.Name) - $($_.Exception.Message)"
    }
}

if ($IncludedModules) {
    Write-Host -ForegroundColor Cyan "Get PowerShell modules like $IncludedModules"
    $modules = Get-PSResource | Where-Object { $_.Name -like $IncludedModules -and $_.Type -ne 'Script' }
}
else {
    Write-Host -ForegroundColor Cyan 'Get all PowerShell modules'
    $modules = Get-PSResource | Where-Object { $_.Type -ne 'Script' }
}

if ($ExcludedModules) {
    # Filter before the gallery lookup, otherwise excluded modules still cost a network call.
    $modules = $modules | Where-Object {
        $matchedPattern = Get-ExclusionMatch -Name $_.Name -Pattern $ExcludedModules

        if ($matchedPattern) {
            Write-Host -ForegroundColor Yellow "Module $($_.Name) is excluded from the update process (match '$matchedPattern')"
            return $false
        }

        return $true
    }
}

function Get-PrereleaseResourceName {
    <#
        Returns the names whose latest installed version is a prerelease. Only these are compared
        with the newest gallery version including prereleases: a stable install stays on stables.
    #>
    param (
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [AllowNull()]
        [System.Object[]]$Resource
    )

    $names = @()

    foreach ($group in ($Resource | Where-Object { $_ } | Group-Object -Property Name)) {
        $latest = $null

        foreach ($item in $group.Group) {
            if ($null -eq $latest -or (Compare-PSResourceVersion -ReferenceVersion $item.Version -ReferencePrerelease $item.Prerelease -DifferenceVersion $latest.Version -DifferencePrerelease $latest.Prerelease) -gt 0) {
                $latest = $item
            }
        }

        if (-not [string]::IsNullOrWhiteSpace($latest.Prerelease)) {
            $names += $group.Name
        }
    }

    return $names
}

$prereleaseModuleNames = @(Get-PrereleaseResourceName -Resource @($modules))

$moduleGalleryCache = Resolve-GalleryResource -Name @($modules.Name) -PrereleaseName $prereleaseModuleNames -ThrottleLimit $ThrottleLimit

foreach ($module in $modules) {
    $moduleName = $module.Name

    $currentVersion = $null
	
    try {
        $currentVersion = $module.Version
    }
    catch {
        Write-Warning "$moduleName - $($_.Exception.Message)"
        continue
    }
	
    $moduleLookup = $moduleGalleryCache[$moduleName]

    if ($null -eq $moduleLookup -or $null -eq $moduleLookup.Info) {
        Write-Warning "$moduleName not found in the PowerShell Gallery. $($moduleLookup.Error)"
        continue
    }

    $moduleGalleryInfo = $moduleLookup.Info
    $moduleGalleryVersion = $moduleGalleryInfo.Version
    $moduleGalleryFullVersion = Get-PSResourceFullVersion -Version $moduleGalleryInfo.Version -Prerelease $moduleGalleryInfo.Prerelease
    $currentFullVersion = Get-PSResourceFullVersion -Version $currentVersion -Prerelease $module.Prerelease

    # Pinned version for Install/Update-PSResource: needed to reach a prerelease, and to leave one for the stable of the same version
    $moduleVersionParams = @{}

    if ($prereleaseModuleNames -contains $moduleName) {
        Write-Host -ForegroundColor Magenta "$moduleName - prerelease installed: " -NoNewline
        Write-Host -ForegroundColor White "$currentFullVersion" -NoNewline
        Write-Host -ForegroundColor Magenta ' - compared with the newest PowerShell Gallery version including prereleases:' -NoNewline
        Write-Host -ForegroundColor White " $moduleGalleryFullVersion"

        $moduleVersionParams = @{
            Version    = $moduleGalleryFullVersion
            Prerelease = $true
        }
    }

    $versionComparison = $null

    if ($null -ne $currentVersion) {
        $versionComparison = Compare-PSResourceVersion -ReferenceVersion $currentVersion -ReferencePrerelease $module.Prerelease -DifferenceVersion $moduleGalleryInfo.Version -DifferencePrerelease $moduleGalleryInfo.Prerelease
    }

    # Convert published date to YYYY/MM/DD HH:MM:SS format
    $publishedDate = [datetime]$moduleGalleryInfo.PublishedDate
    $publishedDate = $publishedDate.ToString('yyyy/MM/dd HH:mm:ss')

    if ($null -eq $currentVersion) {
        Write-Host -ForegroundColor Cyan "$moduleName - Install from PowerShellGallery version $moduleGalleryFullVersion - Release date: $publishedDate"

        if (-not($SimulationMode)) {
            try {
                if ($module.InstalledLocation -like "$env:programfiles\*") {
                    Install-PSResource -Name $moduleName @moduleVersionParams -Force -ErrorAction Stop
                }
                else {
                    Write-Host -ForegroundColor Cyan "Install $moduleName in CurrentUser scope because the module is installed in $($module.InstalledLocation)"
                    Install-PSResource -Name $moduleName @moduleVersionParams -Scope CurrentUser -Force -ErrorAction Stop
                }
            }
            catch {
                Write-Warning "$moduleName - $($_.Exception.Message)"
            }
        }
    }
    elseif ($versionComparison -eq 0) {
        Write-Host -ForegroundColor Green "$moduleName - already in latest version: " -NoNewline
        Write-Host -ForegroundColor White "$currentFullVersion" -NoNewline
        Write-Host -ForegroundColor Green ' - Release date:' -NoNewline
        Write-Host -ForegroundColor White " $publishedDate"
    }
    elseif ($currentVersion.count -gt 1) {
        Write-Host -ForegroundColor Yellow "$moduleName is installed in $($currentVersion.count) versions:" -NoNewline
        Write-Host -ForegroundColor White " $($currentVersion -join ' | ')"
        Write-Host -ForegroundColor Cyan "$moduleName - Uninstall previous $moduleName version(s) below the latest version" -NoNewline
        Write-Host -ForegroundColor White " ($moduleGalleryFullVersion)"

        Remove-LegacyPSResource -Resource $module -GalleryVersion $moduleGalleryFullVersion

        # Check again the current Version as we uninstalled some old versions
        $currentVersion = (Get-PSResource -Name $moduleName).Version

        if ($moduleGalleryVersion -ne $currentVersion) {
            Write-Host -ForegroundColor Cyan "$moduleName - Install from PowerShellGallery version" -NoNewline
            Write-Host -ForegroundColor White " $moduleGalleryFullVersion" -NoNewline
            Write-Host -ForegroundColor Cyan ' - Release date:' -NoNewline
            Write-Host -ForegroundColor White " $publishedDate"

            if (-not($SimulationMode)) {
                try {
                    if ($module.InstalledLocation -like "$env:programfiles\*") {
                        Install-PSResource -Name $moduleName @moduleVersionParams -Force -ErrorAction Stop
                    }
                    else {
                        Write-Host -ForegroundColor Cyan "Install $moduleName in CurrentUser scope because the module is installed in $($module.InstalledLocation)"
                        Install-PSResource -Name $moduleName @moduleVersionParams -Scope CurrentUser -Force -ErrorAction Stop
                    }

                    Remove-LegacyPSResource -Resource $module -GalleryVersion $moduleGalleryFullVersion
                }
                catch {
                    Write-Warning "$moduleName - $($_.Exception.Message)"
                }
            }
        }
    }
    # https://invoke-thebrain.com/2018/12/comparing-version-numbers-powershell/
    elseif ($versionComparison -gt 0) {
        Write-Host -ForegroundColor Yellow "$moduleName - the current version $currentFullVersion is newer than the version available on PowerShell Gallery $moduleGalleryFullVersion (Release date: $publishedDate). Sometimes happens when you install a module from another repository or via .exe/.msi or if you change the version number manually."
    }
    elseif ($versionComparison -lt 0) {
        Write-Host -ForegroundColor Cyan "$moduleName - Update from PowerShellGallery version" -NoNewline
        Write-Host -ForegroundColor White " $currentFullVersion -> $moduleGalleryFullVersion" -NoNewline
        Write-Host -ForegroundColor Cyan ' - Release date:' -NoNewline
        Write-Host -ForegroundColor White " $publishedDate"
        
        if (-not($SimulationMode)) {
            try {
                Update-PSResource -Name $moduleName @moduleVersionParams -Force -ErrorAction Stop
                Remove-LegacyPSResource -Resource $module -GalleryVersion $moduleGalleryFullVersion
            }
            catch {
                if ($_.Exception.Message -match 'Authenticode') {
                    Write-Host -ForegroundColor Yellow "$moduleName - The module certificate used by the creator is either changed since the last module install or the module sign status has changed."

                    if ($SkipPublisherCheck.IsPresent) {
                        Write-Host -ForegroundColor Cyan "$moduleName - SkipPublisherCheck Parameter is present, so install will run without Authenticode check"
                        Write-Host -ForegroundColor Cyan "$moduleName - Install from PowerShellGallery version $moduleGalleryFullVersion - Release date: $publishedDate"
                        try {
                            if ($module.InstalledLocation -like "$env:programfiles\*") {
                                Install-PSResource -Name $moduleName @moduleVersionParams -Force -SkipPublisherCheck -ErrorAction Stop
                            }
                            else {
                                Write-Host -ForegroundColor Cyan "Install $moduleName in CurrentUser scope because the module is installed in $($module.InstalledLocation)"
                                Install-PSResource -Name $moduleName @moduleVersionParams -Scope CurrentUser -Force -SkipPublisherCheck -ErrorAction Stop
                            }
                        }
                        catch {
                            Write-Warning "$module - $($_.Exception.Message)"
                        }
                    
                        Remove-LegacyPSResource -Resource $module -GalleryVersion $moduleGalleryFullVersion
                    }
                    else {
                        Write-Warning "$moduleName - If you want to update this module, run again with -SkipPublisherCheck switch, but please keep in mind the security risk"
                    }
                }
                else {
                    Write-Warning "$moduleName - $($_.Exception.Message)"
                }
            }
        }
    }
}

if ($IncludedModules) {
    Write-Host -ForegroundColor Cyan "Get PowerShell script modules like $IncludedModules"
    $scripts = Get-PSResource | Where-Object { $_.Name -like $IncludedModules -and $_.Type -eq 'Script' }
}
else {
    Write-Host -ForegroundColor Cyan 'Get all PowerShell script modules'
    $scripts = Get-PSResource | Where-Object Type -eq 'Script'
}

$prereleaseScriptNames = @(Get-PrereleaseResourceName -Resource @($scripts))

$scriptGalleryCache = Resolve-GalleryResource -Name @($scripts.Name) -PrereleaseName $prereleaseScriptNames -ThrottleLimit $ThrottleLimit

foreach ($script in $scripts) {
    $scriptLookup = $scriptGalleryCache[$script.Name]

    if ($null -eq $scriptLookup -or $null -eq $scriptLookup.Info) {
        Write-Warning "$($script.Name) is not available in the PowerShell Gallery, so it is excluded from the update process"
        continue
    }

    $scriptCurrentVersion = $scriptLookup.Info
    $scriptGalleryFullVersion = Get-PSResourceFullVersion -Version $scriptCurrentVersion.Version -Prerelease $scriptCurrentVersion.Prerelease
    $scriptInstalledFullVersion = Get-PSResourceFullVersion -Version $script.Version -Prerelease $script.Prerelease

    $scriptUpdateParams = @{
        Name  = $script.Name
        Force = $true
    }

    if ($prereleaseScriptNames -contains $script.Name) {
        Write-Host -ForegroundColor Magenta "(script) $($script.Name) - prerelease installed: " -NoNewline
        Write-Host -ForegroundColor White "$scriptInstalledFullVersion" -NoNewline
        Write-Host -ForegroundColor Magenta ' - compared with the newest PowerShell Gallery version including prereleases:' -NoNewline
        Write-Host -ForegroundColor White " $scriptGalleryFullVersion"

        $scriptUpdateParams.Version = $scriptGalleryFullVersion
        $scriptUpdateParams.Prerelease = $true
    }

    $scriptComparison = Compare-PSResourceVersion -ReferenceVersion $script.Version -ReferencePrerelease $script.Prerelease -DifferenceVersion $scriptCurrentVersion.Version -DifferencePrerelease $scriptCurrentVersion.Prerelease

    if ($scriptComparison -ne 0) {
        if ($script.InstalledLocation -like "$env:programfiles\*") {
            Write-Host -ForegroundColor Cyan "(script) $($script.Name) - Update from PowerShellGallery version with AllUsers scope" -NoNewline
        }
        else {
            Write-Host -ForegroundColor Cyan "(script) $($script.Name) - Update from PowerShellGallery version with CurrentUser scope" -NoNewline
            $scriptUpdateParams.Scope = 'CurrentUser'
        }

        Write-Host -ForegroundColor White " $scriptInstalledFullVersion -> $scriptGalleryFullVersion"

        if (-not($SimulationMode)) {
            Update-PSResource @scriptUpdateParams
        }
    }
    else {
        Write-Host -ForegroundColor Green "(script) $($script.Name) - already in latest version: " -NoNewline
        Write-Host -ForegroundColor White "$scriptInstalledFullVersion" -NoNewline
        Write-Host -ForegroundColor Green ' - Release date:' -NoNewline
        $scriptPublishedDate = [datetime]$scriptCurrentVersion.PublishedDate
        $scriptPublishedDate = $scriptPublishedDate.ToString('yyyy/MM/dd HH:mm:ss')
        Write-Host -ForegroundColor White " $scriptPublishedDate"
    }
}
