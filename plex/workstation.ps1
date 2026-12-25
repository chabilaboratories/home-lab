$workstationPage = 'https://support.broadcom.com/group/ecx/productdownloads?subfamily=VMware%20Workstation%20Pro&freeDownloads=true'

function Find-Workstation {
    $folders = foreach ($root in 'HKLM:\SOFTWARE', 'HKLM:\SOFTWARE\WOW6432Node') {
        # Uninstalling Workstation can leave a licence key without InstallPath.
        $key = Get-Item -LiteralPath "$root\VMware, Inc.\VMware Workstation" -ErrorAction Ignore
        if ($key) { $key.GetValue('InstallPath') }
    }
    $usual = foreach ($root in $env:ProgramFiles, ${env:ProgramFiles(x86)}) {
        if ($root) { "$root\VMware\VMware Workstation" }
    }
    foreach ($folder in @($folders) + @($usual)) {
        if ($folder -and (Test-Path -LiteralPath "$folder\vmrun.exe" -PathType Leaf) -and
            (Test-Path -LiteralPath "$folder\vmware-vdiskmanager.exe" -PathType Leaf)) {
            return $folder
        }
    }
}
