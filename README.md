# 南京理工大学紫金学院校园网在 OpenWrt 上的自动登录脚本

> `luci-app-campus-autologin` (`v0.1.0-r9`)

适用环境：GL.iNet GL-MT3600BE（OpenWrt 25.12-SNAPSHOT，apk 3，无架构依赖 `noarch`），针对南京理工大学紫金学院 Dr.COM 校园网门户（`172.25.255.6/a79.htm`）实现。当前版本为 `0.1.0-r9`。

## 功能特性

- **双公网端点联网探测**：通过接口绑定独立探测外部 `204` 端点，准确区分「已联网」「DNS 异常」「门户拦截」与「链路未连接」。
- **有线优先 & 无线可选**：默认监测有线 `wan / eth0`，无线中继（如 `xx-xxx-5G`）可按需在 LuCI 中启用或停用，双链路共享认证互斥锁。
- **双模式安全校验**：
  - 默认 `http_campus`（校内受限 HTTP `172.25.255.6:80/801`）：强制绑定出口网卡直连白名单 IP，提交前校验接口 IP/MAC、`basip`、`a41.js` 与 `loadConfig` 动态参数，协议漂移即中止。
  - 可选 `https`（严格证书固定）：需预置校方官方域名、SPKI 公钥固定值及资源哈希。
- **支持 4 种运营商后缀**：中国移动（`@cmcc`）、中国电信（`@telecom`）、中国联通（`@unicom`）、校园网（无后缀）。
- **设备上限顶下后自动二次认证**：首次登录被门户接受但公网仍被拦截时，自动立即执行二次登录清理残留会话并复验公网；支持指数退避重试与账号错误停机保护。
- **凭据最小权限保护**：账号密码仅在 HTTPS 管理页提交，保存于 root 独占的 `/etc/campus-autologin/credentials.json`（`0600`），提交时经 `curl` 文件读取，不进入进程参数或日志。
- **每周静默与来网检测**：按星期设置多组静默时段，支持跨午夜。可运行最长 24 小时的检测，并将结果保存为自定义规则。
- **原生 LuCI 中文界面**：提供实时状态面板、参数配置、立即检测/手动认证/启停控制、凭据保存与 RAM 运行日志查看。

## 快速开始

### 1. 安装 / 升级

将本仓库中的 `dist/`、`install.sh` 和 `uninstall.sh` 上传到路由器同一目录，以 `root` 执行：

```sh
sh install.sh
```

脚本会先执行 SHA-256 校验、APK 公钥验签、模拟依赖检查，再通过 `sysupgrade -b` 自动备份配置并完成安装或原地升级。

### 2. 配置与保存凭据

1. 使用浏览器打开路由器 HTTPS LuCI 管理页：  
   `https://192.168.8.1/cgi-bin/luci/admin/services/campus-autologin`
2. 在 **基本设置** 中确认 **运营商**（默认 `@cmcc`）、**认证传输模式**（默认受限 HTTP）与 **接入服务器 IP（basip）**（`172.25.255.12`）。如需使用无线中继，将「无线校园网上游接口」改为 `wwan` 并填写 SSID 白名单。
3. 在 **校园网凭据** 中填写原始账号（无需手动加后缀）和密码并点击 **保存凭据**。
4. 先点击 **手动认证** 验证一次；确认状态变为「公网已验证」后，再勾选 **启用自动认证** 并保存应用。

> 注意：受限 HTTP 模式与在电脑/手机浏览器直接打开 `http://172.25.255.6/a79.htm` 登录一致，凭据在校园接入网段以 HTTP 明文传输。若校方日后提供正式 HTTPS 证书，请按《[HTTPS核验.md](./HTTPS核验.md)》核验并切换至 `https` 模式。

### 3. 设置静默时段与自动检测

在 **定时断网静默时段** 中填写分组名称、开始星期和两个 24 小时时间。选择周日并设置 23:30 至 06:00 时，静默持续到周一 06:00。重叠时段合并，来网时间到点自动恢复检测。手动认证可绕过静默。新装默认没有静默规则。

展开 **自动检测断网与来网时间（24h）** 后开始检测。插件优先采样有线，停用有线监测时使用无线。检测期间约每 60 秒探测一次，连续离线至少 3 分钟才记录首次掉线时间。重新验证公网后，可选星期并保存到同名或新建分组。自动认证继续遵循基本设置和硬错误停机保护。完成结果跨重启保留，进行中的任务会随重启中断。

### 4. 常用命令 & 卸载

```sh
/etc/init.d/campus-autologin start|stop|restart
ubus call campus status
ubus call campus learn_status
ubus call campus action '{"name":"check"}'
ubus call campus action '{"name":"auth"}'
ubus call campus log
/usr/libexec/campus-autologin/monitor probe wan
```

卸载执行 `sh uninstall.sh`（停止服务并卸载包，保留 `/etc/campus-autologin` 内管理员保存的凭据与信任文件）。

> 兼容性说明：部分 GL.iNet 固件默认将 `/ubus/` 重定向至厂商首页导致原版 LuCI 界面异常。若遇到页面一直加载，可将 `luci.main.ubuspath` 设为 `/cgi-bin/luci/admin/ubus`（本插件视图代码本身已内置自动兼容跳转）。

## 本地开发、测试与构建

在 Linux / WSL 环境（需 `apk-tools 3.x` 与 `openssl`）下运行：

```sh
# 1. 运行全部本地回归测试
sh tests/probe-fixtures.sh
sh tests/site-auth-fixtures.sh
sh tests/monitor-fixtures.sh
sh tests/schedule-fixtures.sh

# 2. 重新构建签名 APK（持续发布请用 SIGN_KEY 指定自行保管的私钥）
sh build.sh
```

## 隐私与安全说明

- 仓库中不包含任何真实个人账号、密码、SSH 凭据、个人无线 SSID、个人 MAC/IP 或路由器备份文件；配置中的无线示例名称 `xx-xxx-5G` 与文档中的 `xx` 地址均为脱敏占位符。
- 诊断参考：`DISCONNECTED` 检查网线/中继；`NO_IP` 检查 DHCP；`PORTAL_REQUIRED / credentials_missing` 需先保存凭据；`PORTAL_REQUIRED / profile_mismatch` 检查 `basip`、服务器白名单或门户参数变更；`AUTH_FAILED` 检查账号、密码、运营商、验证码或设备数限制。

## 相关文档 & 开源协议

- 协议抓取与逆向分析：《[协议分析.md](./协议分析.md)》
- 实机测试与版本演进记录：《[测试报告.md](./测试报告.md)》
- 正式 HTTPS 证书核验指南：《[HTTPS核验.md](./HTTPS核验.md)》
- 开源协议：[MIT License](./LICENSE)
