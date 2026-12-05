# Windows 公开发行签名

本项目的 Windows 独立安装包使用 Authenticode 签名。发布脚本会验证签名和发布者，然后为最终文件计算 SHA-256。以下命令在仓库根目录的 PowerShell 7 中运行。

## 选择代码签名证书

个人开发者可申请公开受信任的个人代码签名证书（Individual / IV Code Signing）。公司可申请组织验证代码签名证书（OV Code Signing）。申请时使用希望显示在 Windows「已验证的发布者」中的法定姓名或组织名。个人通常要提供有效身份证件，组织按签发机构要求准备登记资料和经办人的授权。选购前请向签发机构确认其产品支持以下两项。[微软签名要求](https://learn.microsoft.com/en-us/windows/apps/develop/smart-app-control/code-signing-for-smart-app-control) · [个人开发者证书示例](https://www.ssl.com/products/software-integrity/code-signing/iv/)

- 证书链受 Windows 信任，用途含 Code Signing，支持用 Windows SDK SignTool 为 EXE 和 DLL 签名。
- 安装供应商的驱动并登录后，证书及关联私钥可通过当前 Windows 用户的 `Cert:\CurrentUser\My` 调用。USB 令牌或提供兼容 Windows 密钥提供程序的 HSM 均可。私钥和 PIN 留在自己的签名设备上。

## 配置签名机

安装 Windows SDK 的 **Signing Tools for Desktop Apps**。插入令牌或登录密钥提供程序，列出可用证书，从输出中选择自己的发布证书。

```powershell
Get-ChildItem Cert:\CurrentUser\My -CodeSigningCert |
    Select-Object Subject, Thumbprint, NotAfter, HasPrivateKey

$env:SNOW_SIGN_CERT_SHA1 = '替换为证书的 40 位 Thumbprint'
$env:SNOW_SIGN_TIMESTAMP_URL = '替换为签发机构提供的 RFC 3161 时间戳地址'
```

`HasPrivateKey` 应为 `True`。指纹只用来选证书，文件签名和时间戳摘要均采用 SHA-256。脚本自动查找 Windows SDK，使用自定义安装位置时可将 `SNOW_SIGNTOOL_PATH` 设为 `signtool.exe` 的绝对路径。[微软 SignTool 使用说明](https://learn.microsoft.com/en-us/windows/win32/seccrypto/using-signtool-to-sign-a-file)

## 首次准备此分支的签名 OCR 工作程序

当前 x64 发行版引用上游未签名的 OCR 1.2.2。OCR 工作程序既可以随离线版安装，也可以由在线版按需下载，两者校验同一份清单。每个 OCR 版本和架构只需准备一次。以下以当前 x64 版本为例。

1. 构建并签名 OCR 工作程序。脚本验证签名、生成运行时 ZIP 和新清单，再将它们一起保存到独立目录。

   ```powershell
   ./scripts/prepare-snow-shot-ocr-runtime.ps1 -Architecture x64
   $ocrDir = 'build/snow-shot-msvc-release/personal-ocr-v1.2.2-windows-x64'
   $ocrZip = Join-Path $ocrDir 'snow-ocr-runtime-1.2.2-windows-x64.zip'
   ```

2. 在本仓库创建标签为 `personal-ocr-v1.2.2` 的 GitHub Release，上传上述 ZIP，保持文件名一致。ZIP 的下载地址须与生成清单中的 `runtime.archive.url` 一致。将新清单纳入这次应用版本的源码提交。

   ```powershell
   Copy-Item -LiteralPath (Join-Path $ocrDir 'snow-shot-ocr-asset-manifest-windows-x64.json') `
       -Destination 'snow_shot/packaging/snow-shot-ocr-asset-manifest.json'
   ```

3. 以后发布应用时复用这份已签名的 ZIP。RFC 3161 时间戳会让重新签名后的文件具有不同的哈希。已经发布到该标签的文件应保持原样。

## 打包并验签

```powershell
./scripts/package-snow-shot.ps1 -Architecture x64 -SkipAdditionalPackages
```

脚本根据源码中的清单获取并验证 OCR 包。首次发布前要用本地已签名 ZIP 试打包，可在上面的命令后加 `-OcrRuntimeArchive $ocrZip`，此时也要先复制新清单。`-SkipAdditionalPackages` 用于仅打包个人版的 Full 版本，跳过附加的 Mini 与 Store 包。

用以下命令核对当前版本的发行文件、发布者和时间戳。`Status` 应为 `Valid`，`SignerCertificate` 应显示自己的发布证书。

```powershell
$installer = 'build/snow-shot-msvc-release/XiaoMaGe-Screenshot-1.5.4-windows-x64-offline.exe'
Get-AuthenticodeSignature -LiteralPath $installer |
    Format-List Status, SignerCertificate, TimeStamperCertificate
Get-FileHash -Algorithm SHA256 -LiteralPath $installer
```

在新的应用 Release 上传安装器及此次打包生成的 `.sha256` 和 `.manifest.json`。需要在开发机测试无证书的构建时，显式传 `-AllowUnsigned`。
