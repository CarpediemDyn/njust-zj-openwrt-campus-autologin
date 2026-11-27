# 校园认证 HTTPS 核验与添加

> 说明：`0.1.0-r4` 已按实际门户现状默认启用受限 HTTP 认证模式（`auth_mode='http_campus'`，对应 `http://172.25.255.6:80/801`）。本文保留用于校方未来启用正式 HTTPS 认证后切换至 `auth_mode='https'` 严格模式时的核验流程。

## 当前实测

GL.iNet「以太网 1」对应 OpenWrt `wan / eth0`。无线校园网对应 `wwan / apclii0`。2026 年 11 月 28 日升级后，有线判为 `ONLINE`，无线判为 `PORTAL_REQUIRED / secure_profile_missing`。从两个设备分别连接 `172.25.255.6` 的 443 和 802，四次标准 HTTPS 证书验证均失败，报告自签名证书。先前读取的证书主题为 `demotest.doctorcom.com`，页面配置返回 `enable_https=0`。

## 向校方获取资料

可联系学校信息化建设管理科（校方通讯录 025-85786233）或校园中国移动受理点。请说明使用的是哪一个校区，并询问**有线和无线校园网的 Dr.COM 上网认证**是否提供 HTTPS。需要以下信息。

- 完整 HTTPS 登录页面 URL、认证 API 域名和端口。若页面与 API 分属不同域名，请分别提供。
- 证书链采用公共 CA 还是校园专用 CA。若使用校园 CA，从学校控制的渠道获取 PEM CA 文件，并独立确认其指纹。
- 可选的独立证据包括校方公布的 TLS 公钥 SPKI 指纹，或经正式渠道提供的服务端证书及更换策略。

[学校联系电话](https://zj.njust.edu.cn/6910/list.htm) · [学校校园网服务](https://zj.njust.edu.cn/6909/list.htm)

## 在路由器上做无凭据验证

把下面的域名、端口和路径换成学校确认的实际值。示例绑定 `eth0`，验证无线时改用 `apclii0`。如果学校确认官方域名确实应映射到 `172.25.255.6`，可加 `--resolve "$host:$port:172.25.255.6"`，保留域名、SNI 与主机名校验。采用专用 CA 时加 `--cacert /path/to/official-campus-ca.pem`，该 CA 仅用于此请求。

```sh
host='portal.example.edu.cn'
port='443'
page='/a79.htm'
curl -q --noproxy '*' --interface 'if!eth0' --ipv4 --proto '=https' \
  --max-time 8 --silent --show-error --output /dev/null \
  --write-out 'HTTP %{http_code} TLS %{ssl_verify_result}\n' \
  "https://$host:$port$page"
```

成功完成 TLS 需要 curl 返回 0 且 `TLS 0`。还要核对页面响应和浏览器跳转，确认**提交凭据的 API**同样通过验证，且不会切换到 HTTP。用独立取得的官方叶证书计算 SPKI 时，输出中的 `sha256//` 加 Base64 值供 curl 使用。也可对已通过正式域名与信任链校验的实时叶证书提取公钥，并和校方公布值核对。

```sh
printf 'sha256//'
openssl x509 -in official-portal-leaf.pem -pubkey -noout \
  | openssl pkey -pubin -outform DER \
  | openssl dgst -sha256 -binary \
  | openssl base64 -A
printf '\n'
```

重新运行无凭据 curl 检查，可加 `--pinnedpubkey 'sha256//……'` 做双重确认。[curl 证书验证说明](https://curl.se/docs/sslcerts.html) · [curl 公钥固定参数](https://curl.se/docs/manpage.html#--pinnedpubkey)

## 发布到服务

此版本从 root 管理的文件读取信任配置。无线目录为 `/etc/campus-autologin/trust`，有线目录为 `/etc/campus-autologin/trust-wired`。目录应为 root 所有，权限 `0700`，配置文件为 `0600`。

| 文件 | 内容 |
| --- | --- |
| `hostname` | 核验后的门户域名 |
| `spki` | 核验后的公钥固定值，格式为 `sha256//...` |
| `bootstrap_sha256` | 通过已核验 HTTPS 下载并复核过的 `a41.js` SHA-256。有 gzip 封装时对解压后计算。 |
| `ssid` | 无线配置使用 `xx-xxx-5G`。 |
| `device` | 有线配置使用 `eth0`。 |
| `basip` | 有线真实未认证跳转中的接入服务器地址，需与现场样本一致。 |
| `ca.pem` | 可选的校方专用 CA。使用公共 CA 时用系统证书库。 |

当前适配器固定验证 `172.25.255.6` 上的 HTTPS 443 和 802、两处相同 SPKI、原有 Dr.COM 页面模板和认证参数。校方确认的端口、域名结构、模板或字段发生变化时，先更新并实测适配器，再发布配置。配置加入后先用无凭据方式复核两个出口。确认认证请求后，再通过已核验的路由器 HTTPS 管理页保存校园凭据并进行一次真实认证。

`172.25.255.6` 的 HTTP 白名单用于识别跳转。它提供的演示证书无法单独作为身份佐证。如果校方确认当前门户只提供 HTTP，本实现会继续显示门户待认证。

