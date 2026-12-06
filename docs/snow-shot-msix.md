# 将「小马哥截图」发布到 Microsoft Store

此仓库使用 x64 MSIX 发布 Windows 商店版。开始菜单和商店包的显示名称为「小马哥截图」，图标使用个人版的天蓝色 M。微软在商店认证通过后为分发的包签名。

## 首次配置商店产品

在 Partner Center 创建 **MSIX 或 PWA 应用**，预留名称 **小马哥截图**。在该产品的 **Product management → Product identity** 中逐项复制下面五个值，填入 `snow_shot/packaging/msix/store-identity.json`。首次签出时字段为空。也可使用相同结构的 JSON 文件并在打包时指定 `-IdentityPath`。若实际预留名不同，打包前需同步修改商店显示名称及对应的本地化资源。[微软产品标识说明](https://learn.microsoft.com/en-us/windows/apps/publish/view-app-identity-details)

| JSON 字段 | Partner Center 对应项 |
| --- | --- |
| `Name` | Package/Identity/Name |
| `Publisher` | Package/Identity/Publisher，保留完整的 `CN=…` |
| `PublisherDisplayName` | Package/Properties/PublisherDisplayName |
| `PackageFamilyName` | Package Family Name (PFN) |
| `StoreId` | Store ID，在商店链接一栏也可找到 |

后续更新沿用同一个产品身份。包系列名关系到开机启动、MCP 连接和用户已有的商店版数据。

Use PowerShell 7.2+, the repository's Windows build toolchain, static Qt and
vcpkg dependencies, and Windows SDK 10.0.26100.0 or newer with MakeAppx, MakePri
and SignTool.

If the dependency audit reports an outdated installation, stop builds using that
installation and refresh it through bootstrap:

```powershell
pwsh -File scripts/bootstrap.ps1 -Architecture x64 -Preset snow-shot-msvc-store-release -VcpkgVariants Static
```

Rebuild afterward without `-SkipBuild`.

送审时另需本项目已公开的 HTTPS 隐私政策网址。可在重新打包前设置环境变量 `XIAOMAGE_STORE_PRIVACY_URL`，将同一个网址用于应用的「关于」页和商店资料。未设置时，商店包的「关于」页会隐藏隐私政策链接。政策应说明本地截图、录屏、OCR，以及用户主动调用自定义翻译 API 时发送的数据。

## 构建送审包

After the default identity has been filled in, stable x64 release packaging through `scripts/package-snow-shot.ps1` (including
`stage-snow-shot-release.ps1` and the local release publisher) also builds the Store
preset and generates an unsigned MSIX. It reuses the verified x64 OCR runtime and
saves the package, SHA-256 sidecar and `store-packages.manifest.json` under
`artifacts/msix/<version>/`. With the empty template, standalone builds skip this extra packaging step. These files stay local for a later manual Store
submission; the publisher does not upload them to GitHub, Gitee or Microsoft Store.
ARM64 and preview releases keep their existing standalone outputs.

With `package-snow-shot.ps1 -SkipBuild`, both the standalone and Store build trees
must already contain the same release version. The Store build uses
`build/snow-shot-msvc-store-release` even when a custom standalone build directory
is selected. Staging-only operations do not generate another MSIX.

只构建商店版时，在仓库根目录执行以下命令。

```powershell
pwsh -File scripts/package-snow-shot-msix.ps1
```

脚本会在 `artifacts/msix/packages` 下生成送审用的 `XiaoMaGe-Screenshot-<version>-windows-x64.msix`、SHA-256 校验文件和 `store-packages.manifest.json`。包内含简体中文、繁体中文和英文资源，可将生成的未签名 MSIX 上传到 Partner Center。

| Package | Minimum Windows version |
| --- | --- |
| x64 MSIX | Windows 10, build 19041 |

The default architecture is x64; `-Architecture x64` also selects it explicitly.
After a successful Store build, `-SkipBuild` reuses it while still staging and
auditing the package:

```powershell
pwsh -File scripts/package-snow-shot-msix.ps1 -Architecture x64 -SkipBuild
```

The build tree is `build/snow-shot-msvc-store-release`. A standalone build cannot
be reused for Store packaging. Each packaging run replaces the evidence manifest
in its output folder; use separate folders when keeping results from separate runs.

The Store package includes the pinned OCR worker and Small model for offline use.
Other OCR models can be downloaded as data; executable updates come through Store.
If supplying a previously prepared OCR archive, use `-OcrRuntimeArchives` with an
`x64` entry in the architecture-to-path hashtable. It must match the trusted release
manifest; packaging does not replace its pins.

## Sign a local test package

The default package is an unsigned submission file. Microsoft Store signs it
before delivery; it cannot be installed directly from the output folder.
For local testing, create a separately signed copy and explicitly trust its test
certificate on the test PC.

In your normal PowerShell session at the repository root, create a short-lived
code-signing certificate with the matching Publisher. Its private key stays
nonexportable in your user certificate store; only the public `.cer` is exported:

```powershell
$identity = Get-Content snow_shot/packaging/msix/store-identity.json -Raw |
  ConvertFrom-Json
$testOutput = Join-Path $PWD 'artifacts/msix/local-test-x64'
$null = New-Item -ItemType Directory -Path $testOutput -Force
$certificate = New-SelfSignedCertificate -Type Custom -Subject $identity.Publisher `
  -CertStoreLocation Cert:\CurrentUser\My -KeyUsage DigitalSignature `
  -KeyAlgorithm RSA -KeyLength 2048 -HashAlgorithm SHA256 `
  -KeyExportPolicy NonExportable -NotAfter (Get-Date).AddDays(90) `
  -TextExtension @('2.5.29.37={text}1.3.6.1.5.5.7.3.3', '2.5.29.19={text}')
Export-Certificate -Cert $certificate `
  -FilePath (Join-Path $testOutput 'SnowShot-LocalTest.cer')
$certificate.Thumbprint
```

If you already have a suitable certificate, reuse it and export its public `.cer`
instead. Record its thumbprint. Do not export or distribute its private key.

An administrator must now import that public certificate into the test PC's
**Local Machine → Trusted People** store. Open an administrator PowerShell session
at the repository root, confirm the certificate's thumbprint, and run:

```powershell
Import-Certificate -FilePath .\artifacts\msix\local-test-x64\SnowShot-LocalTest.cer `
  -CertStoreLocation Cert:\LocalMachine\TrustedPeople
```

This is an explicit machine-wide trust decision. Importing into a current-user
trust store is insufficient for App Installer. If signing and testing use different
PCs, the signing PC also needs trust for the helper's verification step. See
Microsoft's [certificate trust guidance](https://learn.microsoft.com/en-us/windows/msix/app-installer/troubleshoot-appinstaller-issues#trusted-certificates).

Back in your original, normal-user PowerShell session, package and install the
test copy. Keep its output separate from the unsigned submission files:

```powershell
pwsh -File scripts/package-snow-shot-msix.ps1 -Architecture x64 -SkipBuild `
  -TestCertificateThumbprint $certificate.Thumbprint -OutputDirectory $testOutput
if ($LASTEXITCODE -ne 0) { throw 'Local test packaging failed.' }
$testEvidence = Get-Content (Join-Path $testOutput 'store-packages.manifest.json') -Raw |
  ConvertFrom-Json
$testPackage = $testEvidence.Packages[0].Path
Get-AuthenticodeSignature -FilePath $testPackage |
  Format-List Status, StatusMessage, SignerCertificate
Add-AppxPackage -Path $testPackage
```

The helper signs with SHA-256 and runs `signtool verify /pa /v`. It does not create
certificates, change trust or install packages. Run the install command only after
packaging and verification succeed; the signature status should be `Valid`.

`0x800B010A` means Windows could not build a trusted certificate chain. Check the
exact file with `Get-AuthenticodeSignature`: `NotSigned` is expected for submission
output, while a signed test copy needs the matching certificate trusted on that
PC. Trusting a certificate does not add a signature to an unsigned package.

After testing, an administrator can remove this temporary trust by substituting
the recorded test-certificate thumbprint below:

```powershell
Remove-Item 'Cert:\LocalMachine\TrustedPeople\YOUR_TEST_CERTIFICATE_THUMBPRINT'
```

Microsoft's [local signing guide](https://learn.microsoft.com/en-us/windows/msix/package/sign-msix-package-guide)
explains the same signing and trust sequence.

## Validate the release

Run the focused packaging checks:

```powershell
pwsh -File scripts/test-snow-shot-msix.ps1
pwsh -File scripts/test-snow-shot-msix.ps1 -SdkSmoke
pwsh -File scripts/test-snow-shot-package-dependencies.ps1
pwsh -File scripts/test-windows-release-workflow.ps1
```

The SDK fixture checks resource generation, packing and unpacking for x64 with
synthetic executables. A release also needs the
optimized production build and audited x64 package, followed by installation
tests on real systems.

The evidence manifest records `NativeValidationRequired=true` for a cross-built
architecture whose startup/OCR probes could not run on the build host. Complete
native validation before publishing it. A false value only means those build-time
probes ran; installed-package testing is still required.

Before submission:

- Test a signed installation on clean x64 systems, including Windows 10 build
  19041 and Windows 11. Check launch, all three languages, offline Small OCR,
  shortcuts, capture, annotation, pinning and recording.
- Check denied microphone/camera access, startup enable/disable, user-disabled and
  policy-disabled startup, and Explorer's Edit action. Right-click supported image
  and text files with another app set as their default and check the 小马哥截图 edit command
  in Windows 10's classic menu and Windows 11's modern menu and Show more options.
  Test multiple selections, Unicode paths and paths containing spaces; unsupported
  files and folders must not offer the command. Verify the MCP alias with a
  real stdin/stdout initialization handshake from two simultaneous clients.
- Test coexistence with a standalone installation. Upgrade from a lower package
  version and verify that Store settings/data are preserved. Check quiet restart
  and uninstall.
- Keep edited pins and a recording active during an update. Check deferred shutdown,
  cancellation and next-launch recovery after both successful and interrupted
  recording finalization. Apply the recovery limitations below when assessing results.
- Run [Windows App Certification Kit](https://learn.microsoft.com/en-us/windows/uwp/debug-test-perf/windows-app-certification-kit)
  against the real package in an active administrative user session. Retain its
  XML/HTML report, package hashes, OS/build/architecture and test results.

A successful MakeAppx run does not establish WACK certification. The packaging
scripts do not run WACK, upload to Partner Center or complete publisher review.

## Store behavior and recovery limits

Startup is initially disabled. Users can enable it in Settings, subject to Windows
policy. The package declares supported file types and an Explorer 小马哥截图 edit
command without changing the user's default file associations. The native
`SnowShotExplorerCommand.dll` implements `IExplorerCommand` and is registered by
the MSIX manifest for both classic menus and the Windows 11 modern menu. Windows
manages registration and removes it when the package is uninstalled. 小马哥截图
does not write runtime shell registrations. See Microsoft's
[packaged Explorer command guidance](https://learn.microsoft.com/en-us/windows/apps/desktop/modernize/integrate-packaged-app-with-file-explorer).
MCP uses the console alias
`xiaomage-screenshot-mcp.exe`.

The Store build uses separate default settings/data locations from the standalone
app. It omits administrator launch and runtime shell-registration controls.
Microphone and camera features remain subject to Windows privacy settings.

During an update, 小马哥截图 can defer cooperative shutdown while work is active.
When notified of forced shutdown, it attempts to preserve work for up to four
seconds. The most recent pin edit may still be lost. Recording recovery can reopen
a finalized `.snowrec` source or reveal retained files on the next launch.
Interrupted raw staging may require manual recovery; keeping it does not guarantee
that incomplete media can be played or exported.

## Submit and roll out updates

Follow Microsoft's [MSIX submission guide](https://learn.microsoft.com/en-us/windows/apps/publish/publish-your-app/create-app-submission?pivots=store-installer-msix):

1. Open the reserved 小马哥截图 product and verify its Product identity before
   uploading the x64 package. Check the processed OS, architecture and language
   information.
2. Increase the stable app version for every replacement release. `major.minor.patch`
   becomes `major.minor.patch.0`; major must be nonzero, each component must fit
   0–65535, and prereleases are rejected. The final component stays zero for Store.
   See the [package version requirements](https://learn.microsoft.com/en-us/windows/apps/publish/publish-your-app/app-package-requirements?pivots=store-installer-msix).
3. Complete availability, age ratings, listings/screenshots, support contacts and
   the published privacy-policy URL. Describe online AI recognition/translation and
   declare live generative AI under the [AI content policy](https://learn.microsoft.com/en-us/windows/apps/publish/store-policies#1116-live-generative-ai-content).
   Provide monitored contact routes for privacy requests, feedback and
   inappropriate-content reports in the listing.
4. Explain the restricted `runFullTrust` capability: native screen capture, global
   shortcuts, annotation/pinning windows, local OCR and recording. Explain microphone
   and webcam use for recording. Supply reviewer instructions for the personal
   edition's optional custom AI provider, then choose publication timing and submit after the
   release checks and publisher review are complete.

Suggested reviewer notes, to confirm against the submitted build:

> 小马哥截图 is a native desktop capture, annotation, pinning and recording
> app. Core capture and bundled Small OCR work offline without an account. Launch
> from Start, capture a region, annotate/save it and pin an image. Recording has
> microphone and camera controls and supports Windows permission denial. Explorer's
> edit action opens supported files. Optional AI translation calls the provider
> configured by the user. Settings can enable startup and authenticated local MCP
> through xiaomage-screenshot-mcp.exe. Microsoft Store manages updates.
> Administrator launch and runtime shell-registration controls are absent.

Test updates through a private package flight before expanding production
[gradual rollout](https://learn.microsoft.com/en-us/windows/apps/publish/gradual-package-rollout).
Monitor crash/recovery reports and increase delivery as appropriate. Halting a
rollout stops further delivery; it does not downgrade devices already updated.
Use a higher version to correct those installations, and finalize or halt a
rollout before starting the next submission.
