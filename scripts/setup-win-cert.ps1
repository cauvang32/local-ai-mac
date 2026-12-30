<#
.SYNOPSIS
Creates a persistent Authenticode code-signing certificate for Local AI Windows builds
and optionally uploads it to GitHub Actions secrets (WINDOWS_CERT_PFX & WINDOWS_CERT_PASSWORD).
#>
[CmdletBinding()]
param(
    [string]$Subject = "CN=Local AI Release Signer",
    [string]$OutPfx = "$env:TEMP\localai-win-signer.pfx",
    [switch]$UploadToGitHub
)

$ErrorActionPreference = "Stop"

$bytes = New-Object byte[] 24
[System.Security.Cryptography.RandomNumberGenerator]::Fill($bytes)
$password = [Convert]::ToHexString($bytes).ToLowerInvariant()
$secPass = ConvertTo-SecureString -String $password -Force -AsPlainText

Write-Host "Creating self-signed Authenticode certificate ($Subject)..." -ForegroundColor Cyan
$cert = New-SelfSignedCertificate `
    -Type CodeSigningCert `
    -Subject $Subject `
    -KeyAlgorithm RSA `
    -KeyLength 3072 `
    -HashAlgorithm SHA256 `
    -NotAfter (Get-Date).AddYears(5) `
    -CertStoreLocation "Cert:\CurrentUser\My"

Export-PfxCertificate -Cert $cert -FilePath $OutPfx -Password $secPass | Out-Null
Write-Host "Exported PFX to $OutPfx (Thumbprint: $($cert.Thumbprint))" -ForegroundColor Green

if ($UploadToGitHub) {
    $b64 = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($OutPfx))
    $b64 | gh secret set WINDOWS_CERT_PFX
    $password | gh secret set WINDOWS_CERT_PASSWORD
    Remove-Item $OutPfx -Force
    Write-Host "Uploaded WINDOWS_CERT_PFX and WINDOWS_CERT_PASSWORD to GitHub Actions secrets and deleted temp PFX." -ForegroundColor Green
} else {
    Write-Host "Run with -UploadToGitHub to store secrets directly in GitHub Actions."
}
