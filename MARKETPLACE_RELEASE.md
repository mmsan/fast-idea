# 三个插件统一发布到官方商店

入口位于 `fast-idea` 仓库. 默认从同级目录找到 `fast-visual-studio` 和 `fast-vscode`, 使用 PowerShell 7、JDK 17、Visual Studio SDK、Node.js/npm 和各仓库现有构建工具.

## 第一次配置

默认发布使用 JetBrains Marketplace Token 和 GitHub CLI 登录。

- JetBrains 插件 ID 为 `35046` / `com.mirror.ideafocusbridge`。从 [My Tokens](https://plugins.jetbrains.com/author/me/tokens) 获取 Marketplace Token
- Microsoft 使用 `mmsan/fast-idea` 的 `publish-microsoft-marketplace.yml` 和 `microsoft-marketplace` 环境。GitHub 环境只允许 `master` 分支部署。发布者 `mmsan` 的 Trusted Publishing 策略需要匹配仓库、工作流文件名、环境名。使用有仓库写入权限的账号运行 `gh auth login`。参见 [Microsoft 可信发布文档](https://code.visualstudio.com/api/working-with-extensions/publishing-extension#publish-with-github-actions-and-trusted-publishing)

在本机终端配置 JetBrains Token，输入不回显。

```bat
publish-marketplace.cmd -ConfigureCredentials -JetBrainsOnly
```

凭据通过 Windows DPAPI 加密保存到 `%LOCALAPPDATA%\FastGoTo\marketplace-credentials.xml`，由同一 Windows 用户在本机使用。自动化环境可设置 `JETBRAINS_MARKETPLACE_TOKEN`。Microsoft 工作流向商店换取短期凭据。

## 日常发布

```bat
publish-marketplace.cmd
```

流程如下:

1. 检查发布凭据和工具, 取三个插件当前最高版本, 补丁号加一.
2. 同步 IDEA `gradle.properties`、VS manifest/AssemblyInfo、VS Code package/package-lock 的根版本.
3. 构建 IDEA 并运行结构及完整 Plugin Verifier, 构建 VS 官方渠道 VSIX, 检查 VS Code 语法/依赖并打包.
4. 从实际 ZIP/VSIX 校验稳定插件 ID、发布者及一致版本. 三个包全部成功后才上传.
5. 将安装包和 VS 商店 README 快照保存在 `.marketplace-release/<版本>/`，记录 SHA-256。按 JetBrains → Visual Studio → VS Code 顺序提交现有条目的新版本
6. Microsoft 安装包和发布清单暂存在同版本的未公开 GitHub Release 草稿中。GitHub Actions 下载后再次核对哈希和包身份，使用官方发布工具提交，并将运行编号写回本地发布记录

不卸载或重建商店条目, 不安装本机插件, 不更改本地更新源, 不自动提交 Git. 构建失败时恢复原始版本文件; 开始上传后保留版本和安装包用于续传. 成功提示表示商店接受上传, 不代表平台校验或人工审核已经完成.

## 预览、分步执行和续传

```bat
rem 只显示版本计划, 不修改或上传
publish-marketplace.cmd -Plan

rem 指定一个高于三个当前版本的新版本
publish-marketplace.cmd -Version 0.2.0

rem 同步版本并完成全部构建校验, 暂不上传, 不要求 Token
publish-marketplace.cmd -PrepareOnly

rem 使用已经准备好的安装包续传, 不重新构建或提升版本
publish-marketplace.cmd -Resume

rem 使用已生成的包验证 GitHub 与 Microsoft 授权，不上传到商店
publish-marketplace.cmd -Resume -VerifyMicrosoftTrust

rem 临时改用旧 PAT 路径，适用于仍有有效凭据的情况
publish-marketplace.cmd -MicrosoftPat
```

旧路径读取 `VS_MARKETPLACE_TOKEN`、`VSCE_PAT` 或完整 `-ConfigureCredentials` 保存的 Microsoft 凭据。Visual Studio 的旧版发布器通过进程参数接收 PAT。Microsoft 公告的全局 PAT 退役日期为 2027 年 1 月 27 日。参见 [Microsoft 发布文档](https://code.visualstudio.com/api/working-with-extensions/publishing-extension#publish-an-extension-using-personal-access-tokens-not-recommended)。

上传进度在 `.marketplace-release/latest.json`, 已确认提交成功的平台会跳过. 续传前重新校验全部文件哈希, 文件变化即停止. 不要将该目录加入 Git, 也不要在发布完成前删除它. 有未完成发布时, 新发布会被阻止.

如果上传报错或进程中断, 该平台保持 `Uploading`, 表示远端结果不确定. **先到商店确认相同版本是否已收到**, 防止重复上传:

```bat
rem 仅在已确认 JetBrains 收到该版本后执行
publish-marketplace.cmd -Resume -ConfirmSubmitted JetBrains
```

平台名称可为 `JetBrains`、`VisualStudio`、`VSCode`. 如果确认远端没有收到, 在 `latest.json` 将该平台的 `status` 从 `Uploading` 改回 `Pending`, 然后执行 `-Resume`. 三个商店不支持跨平台原子发布, 某一平台失败不能撤回其他平台已经接受的更新.

仓库不在同级目录时可传 `-VisualStudioRoot` 和 `-VSCodeRoot`. IDEA 构建沿用 `build-plugin.ps1` 的 JDK/Gradle 配置, 并将 `HTTPS_PROXY` 的代理主机和端口传给 Gradle.

## 单独发布 IDEA

先用项目构建和 Plugin Verifier 检查 IDEA 的安装 ZIP。首次配置或需要更新令牌时，从 [JetBrains Marketplace My Tokens](https://plugins.jetbrains.com/author/me/tokens) 生成发布令牌，再在本机终端的隐藏输入提示中粘贴。只保存 JetBrains 凭据，已有的 Microsoft 凭据会保留。

```bat
publish-marketplace.cmd -ConfigureCredentials -JetBrainsOnly
publish-marketplace.cmd -JetBrainsOnly -IdeaPackage "<已验证的 IDEA ZIP 路径>" -Plan
publish-marketplace.cmd -JetBrainsOnly -IdeaPackage "<已验证的 IDEA ZIP 路径>"
```

单独发布会从 ZIP 读取插件 ID 和版本，向 JetBrains Marketplace 的 Stable 渠道提交。提交记录在 `.marketplace-release/jetbrains-<版本>.json`。遇到结果不明确的 `Uploading` 状态，先到 Marketplace 核实该版本是否已收到。确认未收到后，将该记录移出原位置，再用同一个 ZIP 重试。

## 官方接口

- [JetBrains plugin upload API](https://plugins.jetbrains.com/docs/marketplace/plugin-upload.html)
- [Visual Studio VsixPublisher](https://learn.microsoft.com/en-us/visualstudio/extensibility/walkthrough-publishing-a-visual-studio-extension-via-command-line?view=vs-2022)
- [VS Code vsce](https://code.visualstudio.com/api/working-with-extensions/publishing-extension)
