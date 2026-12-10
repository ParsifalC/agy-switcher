param(
    [string]$ArchivePath = "dist/agy-switcher-windows-x86_64.zip"
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest
Set-Location (Join-Path $PSScriptRoot "..")

$resolvedArchive = (Resolve-Path $ArchivePath).Path
$stage = Join-Path ([IO.Path]::GetTempPath()) ("agy-smoke-" + [guid]::NewGuid())
$extractRoot = Join-Path $stage "extract"
$fakeDesktop = Join-Path $stage "Antigravity"
$fakeLocalAppData = Join-Path $stage "LocalAppData"
$exportFile = Join-Path $stage "accounts.agy"

New-Item -ItemType Directory -Path $extractRoot, (Join-Path $fakeDesktop "resources/bin"), $fakeLocalAppData -Force | Out-Null

Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;

public static class WinCredSmokeHelper {
    private const uint CRED_TYPE_GENERIC = 1;
    private const uint CRED_PERSIST_LOCAL_MACHINE = 2;

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct CREDENTIAL {
        public uint Flags;
        public uint Type;
        public string TargetName;
        public string Comment;
        public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
        public uint CredentialBlobSize;
        public IntPtr CredentialBlob;
        public uint Persist;
        public uint AttributeCount;
        public IntPtr Attributes;
        public string TargetAlias;
        public string UserName;
    }

    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool CredWriteW(ref CREDENTIAL userCredential, uint flags);

    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool CredDeleteW(string target, uint type, uint flags);

    public static void WriteGeneric(string target, string userName, byte[] blob) {
        IntPtr ptr = Marshal.AllocHGlobal(blob.Length);
        try {
            Marshal.Copy(blob, 0, ptr, blob.Length);
            var cred = new CREDENTIAL {
                Type = CRED_TYPE_GENERIC,
                TargetName = target,
                UserName = userName,
                CredentialBlobSize = (uint)blob.Length,
                CredentialBlob = ptr,
                Persist = CRED_PERSIST_LOCAL_MACHINE
            };
            if (!CredWriteW(ref cred, 0)) {
                throw new InvalidOperationException("CredWriteW failed with Win32 error " + Marshal.GetLastWin32Error());
            }
        } finally {
            Marshal.FreeHGlobal(ptr);
        }
    }

    public static void DeleteGeneric(string target) {
        CredDeleteW(target, CRED_TYPE_GENERIC, 0);
    }
}
"@

function Write-FakeAsar {
    param([string]$Path, [string]$Version)
    $pkg = [Text.Encoding]::UTF8.GetBytes("{`"version`":`"$Version`"}")
    $headerJson = [Text.Encoding]::UTF8.GetBytes("{`"files`":{`"package.json`":{`"offset`":`"0`",`"size`":$($pkg.Length)}}}")
    $paddedJsonLen = ($headerJson.Length + 3) -band (-bnot 3)
    $headerSize = $paddedJsonLen + 8
    $stream = New-Object IO.MemoryStream
    $writer = New-Object IO.BinaryWriter($stream)
    $writer.Write([UInt32]4)
    $writer.Write([UInt32]$headerSize)
    $writer.Write([UInt32]($headerSize - 4))
    $writer.Write([UInt32]$headerJson.Length)
    $writer.Write($headerJson)
    for ($i = $headerJson.Length; $i -lt $paddedJsonLen; $i++) { $writer.Write([Byte]0) }
    $writer.Write($pkg)
    [IO.File]::WriteAllBytes($Path, $stream.ToArray())
    $writer.Dispose()
    $stream.Dispose()
}

function Invoke-PackagedCLI {
    param(
        [string]$ExePath,
        [string[]]$Arguments,
        [string]$StdinText = $null
    )
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $ExePath
    $psi.WorkingDirectory = Split-Path -Parent $ExePath
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = ($null -ne $StdinText)
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    foreach ($arg in $Arguments) { [void]$psi.ArgumentList.Add($arg) }
    $psi.Environment["PATH"] = "$env:SystemRoot\System32;$env:SystemRoot"
    $psi.Environment["AGY_DESKTOP_PATH"] = $fakeDesktop
    $psi.Environment["LOCALAPPDATA"] = $fakeLocalAppData

    $proc = [Diagnostics.Process]::Start($psi)
    if ($null -ne $StdinText) {
        $utf8NoBom = New-Object Text.UTF8Encoding($false)
        $sw = New-Object IO.StreamWriter($proc.StandardInput.BaseStream, $utf8NoBom)
        $sw.Write($StdinText)
        $sw.Flush()
        $sw.Close()
    }
    $stdout = $proc.StandardOutput.ReadToEnd()
    $stderr = $proc.StandardError.ReadToEnd()
    $proc.WaitForExit()
    return [PSCustomObject]@{
        ExitCode = $proc.ExitCode
        StdOut   = $stdout
        StdErr   = $stderr
    }
}

$credWritten = $false
try {
    # 1. Extract release archive exactly like an end user.
    Expand-Archive -Path $resolvedArchive -DestinationPath $extractRoot -Force
    $exe = Join-Path $extractRoot "agy-switcher-windows-x86_64/agy-switcher.exe"
    if (!(Test-Path $exe -PathType Leaf)) { throw "Missing agy-switcher.exe in release archive." }

    # 2. Build a minimal Antigravity Desktop 2.x fixture.
    [IO.File]::WriteAllText((Join-Path $fakeDesktop "Antigravity.exe"), "fixture")
    [IO.File]::WriteAllText((Join-Path $fakeDesktop "resources/bin/language_server.exe"), "fixture")
    Write-FakeAsar -Path (Join-Path $fakeDesktop "resources/app.asar") -Version "2.35.2"

    # 3. Verify --help runs cleanly with UTF-8 Chinese text under System32-only PATH.
    $help = Invoke-PackagedCLI -ExePath $exe -Arguments @("--help")
    if ($help.ExitCode -ne 0 -or $help.StdOut -notmatch "切换本机 Antigravity 账号") {
        throw "Help smoke check failed (exit $($help.ExitCode)): $($help.StdOut) $($help.StdErr)"
    }

    # 4. Seed a synthetic OAuth JSON credential in real Windows Credential Manager.
    $payload = '{"token":{"access_token":"smoke-access","refresh_token":"smoke-refresh-alpha","token_type":"Bearer","expiry":"2099-01-01T00:00:00Z"},"id_token_email":"smoke@example.com"}'
    [WinCredSmokeHelper]::WriteGeneric("gemini:antigravity", "antigravity", [Text.Encoding]::UTF8.GetBytes($payload))
    $credWritten = $true

    # 5. Exercise save -> list -> rename (Chinese UTF-8) -> export -> remove -> import -> list.
    $save = Invoke-PackagedCLI -ExePath $exe -Arguments @("save", "Personal")
    if ($save.ExitCode -ne 0) { throw "save failed: $($save.StdOut) $($save.StdErr)" }

    $vaultPath = Join-Path $fakeLocalAppData "Agy Switcher/vault-v1.dpapi"
    if (!(Test-Path $vaultPath -PathType Leaf)) { throw "DPAPI vault was not created at $vaultPath" }

    $rename = Invoke-PackagedCLI -ExePath $exe -Arguments @("rename", "Personal", "主号")
    if ($rename.ExitCode -ne 0 -or $rename.StdOut -notmatch "主号") {
        throw "rename failed: $($rename.StdOut) $($rename.StdErr)"
    }

    $list = Invoke-PackagedCLI -ExePath $exe -Arguments @("list")
    if ($list.ExitCode -ne 0 -or $list.StdOut -notmatch "1\. 主号") {
        throw "list failed: $($list.StdOut) $($list.StdErr)"
    }

    $exp = Invoke-PackagedCLI -ExePath $exe -Arguments @("export", $exportFile) -StdinText "smoke-passphrase-123`nsmoke-passphrase-123`n"
    if ($exp.ExitCode -ne 0 -or !(Test-Path $exportFile -PathType Leaf)) {
        throw "export failed: $($exp.StdOut) $($exp.StdErr)"
    }

    $rm = Invoke-PackagedCLI -ExePath $exe -Arguments @("remove", "主号")
    if ($rm.ExitCode -ne 0) { throw "remove failed: $($rm.StdOut) $($rm.StdErr)" }

    $imp = Invoke-PackagedCLI -ExePath $exe -Arguments @("import", $exportFile) -StdinText "smoke-passphrase-123`n"
    if ($imp.ExitCode -ne 0 -or $imp.StdOut -notmatch "主号") {
        throw "import failed: $($imp.StdOut) $($imp.StdErr)"
    }

    Write-Host "Windows packaged end-to-end smoke test PASSED (help, save, DPAPI vault, UTF-8 rename/list, encrypted export/remove/import)."
} finally {
    if ($credWritten) {
        [WinCredSmokeHelper]::DeleteGeneric("gemini:antigravity")
    }
    if (Test-Path $stage) {
        Remove-Item -LiteralPath $stage -Recurse -Force
    }
}
