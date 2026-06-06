# Tailscale DERP 自建中继服务器 Docker 部署指南

本仓库提供了一套基于 Docker 的 Tailscale DERP (Designated Encrypted Relay for Packets) 自建中继服务器部署方案。

DERP 是 Tailscale 的私有中继协议，用于在无法建立直接连接（P2P 直连）的情况下，通过中继服务器中转两端之间的加密通信流量。自建 DERP 服务可以大幅降低由于网络环境复杂导致的连接延迟，并显著提升打洞失败时的传输速度。

---

## 目录结构

```text
d:\Develop\ag\derper\
├── Dockerfile          # 多阶段构建 Dockerfile
├── entrypoint.sh       # 容器启动入口脚本（支持自动生成自签证书）
├── docker-compose.yml  # Docker Compose 配置文件模板
└── README.md           # 部署使用指南（本文档）
```

---

## 快速部署模式

根据你的服务器网络环境，选择以下其中一种模式进行部署：

### 模式 A：独立直连部署（自动申请 Let's Encrypt 证书）

适用于你的 DERP 服务器拥有公网 IP，且 **80 和 443 端口均未被占用**，可以直接供 DERP 独占的情况。

1. **修改 `docker-compose.yml`**：
   确保你的环境变量配置如下：
   ```yaml
   environment:
     - DERP_HOSTNAME=derp.yourdomain.com  # 替换为你的真实公网域名
     - DERP_CERTMODE=letsencrypt          # 自动向 Let's Encrypt 申请证书
     - DERP_ADDR=:443
     - DERP_HTTP_PORT=80                  # 必须为 80，用于 Let's Encrypt 的 HTTP-01 验证
     - DERP_STUN_PORT=3478
     - DERP_VERIFY_CLIENTS=false
   ```
2. **开放防火墙端口**：
   - `443/TCP` (DERP 流量)
   - `80/TCP` (证书验证流量)
   - `3478/UDP` (STUN 服务，用于 NAT 探测，**极其重要，必须开放**)
3. **启动容器**：
   ```bash
   docker compose up -d --build
   ```

---

### 模式 B：配合反向代理部署（推荐，防端口冲突）

如果你的服务器 80/443 端口已被 Nginx、Caddy 或 Traefik 等反向代理程序占用，建议将 DERP 放在反向代理后面。

#### 1. 工作原理
由于 Tailscale 客户端与 DERP 通信时会校验 TLS 握手，而 DERP 的自定义二进制协议是在 TLS 握手内部进行协议切换的。因此，**反向代理通常需要对 DERP 所在的端口进行 TLS 转发，或者反代到启用 TLS（可自签）的 DERP 上**。

本仓库的 `entrypoint.sh` 实现了**自动自签证书生成**逻辑：如果 `DERP_CERTMODE=manual` 且证书目录中没有证书文件，它会自动为你的域名生成一个有效期 10 年的自签证书。这样，反向代理就可以通过**忽略证书校验（Insecure Skip Verify）**的方式安全地反向代理到 DERP 的 TLS 端口上。

#### 2. 修改 `docker-compose.yml`
配置内网监听端口（如 `8443`），并开启 `manual` 证书模式：
```yaml
services:
  derper:
    build: .
    container_name: tailscale-derper
    restart: always
    ports:
      - "8443:443/tcp"    # 映射外部 8443 到容器 443 (TLS 端口)
      - "3478:3478/udp"   # STUN UDP 端口必须直接映射！不能通过普通 HTTP 反代
    environment:
      - DERP_HOSTNAME=derp.yourdomain.com  # 替换为你的域名
      - DERP_CERTMODE=manual               # 手动/自签模式
      - DERP_ADDR=:443
      - DERP_HTTP_PORT=-1                  # 禁用容器内的普通 HTTP 服务
      - DERP_STUN_PORT=3478
      - DERP_VERIFY_CLIENTS=false
    volumes:
      - derp-certs:/var/lib/derper/certs
```

#### 3. 配置反向代理

##### 方案一：使用 Caddy 反代（最简便）
Caddy 会自动帮你向 Let's Encrypt 申请公网证书。你的 `Caddyfile` 只需配置如下：
```caddy
derp.yourdomain.com {
    reverse_proxy https://127.0.0.1:8443 {
        transport http {
            tls_insecure_skip_verify
        }
    }
}
```

##### 方案二：使用 Nginx 反代
假设 Nginx 已经配置好了该域名的 SSL 证书，可以通过以下配置进行反向代理（由于 DERP 连接是长连接且会发生协议切换，因此需要支持 `Upgrade` 协议头）：
```nginx
server {
    listen 443 ssl;
    server_name derp.yourdomain.com;

    ssl_certificate /path/to/fullchain.pem;
    ssl_certificate_key /path/to/privkey.pem;

    location / {
        proxy_pass https://127.0.0.1:8443;
        
        # 协议切换与长连接支持
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        
        # 禁用后端 TLS 校验（因为容器内是自签证书）
        proxy_ssl_verify off;
        proxy_ssl_server_name on;
        
        # 其他基础 Header
        proxy_set_header Host $http_host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        
        # 延长超时时间，防止 DERP 链接断开
        proxy_read_timeout 86400s;
        proxy_send_timeout 86400s;
    }
}
```

---

### 模式 C：防白嫖部署（客户端鉴权）

默认情况下，任何人只要知道了你的 DERP 地址，都可以在其 Tailscale 配置中添加你的 DERP 节点进行蹭网。如果你想限制**仅允许你自己的 Tailnet（尾网）设备**使用该服务器，需要开启客户端鉴权功能。

> [!IMPORTANT]
> 开启此功能的前提是：部署 DERP 容器的这台宿主机，本身必须运行着已登录你 Tailscale 账号的 `tailscaled` 守护进程。因为 DERP 需要读取本地套接字向 Tailscale 验证客户端身份。

1. **修改 `docker-compose.yml`**：
   - 挂载宿主机的 Tailscale 套接字。
   - 将 `DERP_VERIFY_CLIENTS` 设置为 `true`。
   ```yaml
   environment:
     - DERP_VERIFY_CLIENTS=true
     # ... 其他参数保持不变 ...
   volumes:
     - derp-certs:/var/lib/derper/certs
     # 挂载宿主机套接字以进行鉴权
     - /var/run/tailscale/tailscaled.sock:/var/run/tailscale/tailscaled.sock:ro
   ```
2. **注意事项**：
   为了防止鉴权失效，容器内的 `derper` 版本和宿主机的 `tailscaled` 版本最好相匹配。在构建时，可以通过构建参数指定版本：
   ```bash
   # 查看宿主机 tailscale 版本，并在构建时通过 TAILSCALE_VERSION 参数传入相同的版本 tag
   docker compose build --build-arg TAILSCALE_VERSION=v1.66.4
   ```

---

### 模式 D：使用纯公网 IP 部署（自签 IP 证书）

适用于**没有域名**，但拥有 DERP 服务器的固定公网 IP 的情况。

#### 1. 工作原理
由于 Tailscale 协议强制要求 TLS 握手，如果使用 IP 访问，也必须提供对应 IP 的 SSL 证书。公网受信任的证书颁发机构（如 Let's Encrypt）通常不为普通公网 IP 签发免费证书，因此必须使用**自签 IP 证书**。

自签 IP 证书包含 IP 的 SAN（Subject Alternative Name）扩展（形如 `subjectAltName = IP:123.45.67.89`）。当客户端连接时，它会检测到证书是自签的而拒绝连接。为了解决此问题，我们需要在 Tailscale 控制台配置 `derpMap` 时，明确指定该证书的 **SHA-256 签名指纹（Fingerprint）**。Tailscale 客户端在收到指纹比对一致后，会予以信任并建立安全通道。

本仓库的 `entrypoint.sh` 会在检测到 `DERP_HOSTNAME` 为 IP 地址时，**自动为其生成正确的自签 IP 证书**，并在日志中打印出对应的 `sha256-raw:<fingerprint>`，方便你直接复制配置。

#### 2. 修改 `docker-compose.yml`
```yaml
services:
  derper:
    build: .
    container_name: tailscale-derper
    restart: always
    ports:
      - "443:443/tcp"
      - "3478:3478/udp"
    environment:
      - DERP_HOSTNAME=123.45.67.89        # 替换为你的服务器公网 IP
      - DERP_CERTMODE=manual               # 手动/自签模式
      - DERP_ADDR=:443
      - DERP_HTTP_PORT=-1                  # 禁用容器内的普通 HTTP 服务
      - DERP_STUN_PORT=3478
      - DERP_VERIFY_CLIENTS=false
    volumes:
      - derp-certs:/var/lib/derper/certs
```

#### 3. 运行并获取证书指纹
启动容器后，通过以下命令查看容器日志：
```bash
docker compose logs derper
```
你将会在日志中看到如下输出：
```text
==================================================================
Warning: Certificate or key not found in manual cert mode.
Generating self-signed certificate for 123.45.67.89...
==================================================================
Self-signed certificate generated successfully!
Your certificate SHA256 fingerprint is: sha256-raw:38cb38778e208445160bcb3edcacecff5310b6d77fdfcb71232904ac31b09821
Please configure this fingerprint in your Tailscale ACL 'derpMap' as: 'CertName': 'sha256-raw:38cb38778e208445160bcb3edcacecff5310b6d77fdfcb71232904ac31b09821'
==================================================================
```
请将这一行 `sha256-raw:...` 记录下来，并在下一步配置中使用。

---

## 整合到 Tailscale (ACL 配置)

部署完成后，你需要让你的 Tailscale 设备知道这个自定义 DERP 节点的存在。

1. 登录到 [Tailscale 控制台 (Admin Console)](https://login.tailscale.com/admin/acls)。
2. 点击 **Access Control**，编辑你的 ACL JSON 配置文件。
3. 在 JSON 的最外层或合适的位置，配置你的 `derpMap`：

### 示例 1：域名方式配置（对应模式 A 和模式 B）
```json
"derpMap": {
  "OmitDefaultRegions": false, // 是否禁用 Tailscale 官方的所有默认中继节点（建议设为 false）
  "Regions": {
    "901": { // 自定义 Region ID，从 900 开始，不要与官方冲突
      "RegionID": 901,
      "RegionCode": "custom-derp",
      "RegionName": "My Custom DERP Server",
      "Nodes": [
        {
          "Name": "901a",
          "RegionID": 901,
          "HostName": "derp.yourdomain.com", // 你的 DERP 服务器域名
          "DERPPort": 443,                   // 外部可访问的 TLS 端口
          "STUNPort": 3478                   // STUN 端口
        }
      ]
    }
  }
}
```

> [!TIP]
> 如果你在 **模式 B** 中修改了外部映射的 HTTPS 端口（比如配置为 8443 且不通过反代，而是直接暴露给客户端），你需要将配置中的 `"DERPPort": 443` 修改为相应的外部端口，例如 `"DERPPort": 8443`。

### 示例 2：自签 IP 方式配置（对应模式 D）
对于无域名的纯公网 IP 自签证书，必须在 `CertName` 字段中配置你在容器启动日志中获取的 **证书指纹**，并在 `IPv4` 和 `HostName` 中都填写该 IP 地址，否则客户端将无法成功建立 TLS 握手：
```json
"derpMap": {
  "OmitDefaultRegions": false,
  "Regions": {
    "901": {
      "RegionID": 901,
      "RegionCode": "ip-derp",
      "RegionName": "My IP DERP Server",
      "Nodes": [
        {
          "Name": "901a",
          "RegionID": 901,
          "IPv4": "123.45.67.89",           // 你的服务器公网 IP
          "HostName": "123.45.67.89",       // 必须与证书 CommonName/SAN 相同（此处为 IP 地址）
          "DERPPort": 443,
          "STUNPort": 3478,
          // 指定自签证书的 SHA-256 指纹（请替换为你在容器日志中获取的具体值）
          "CertName": "sha256-raw:38cb38778e208445160bcb3edcacecff5310b6d77fdfcb71232904ac31b09821"
        }
      ]
    }
  }
}
```

---

## 验证与排错

### 1. 验证 HTTP/HTTPS 服务
在你的电脑浏览器或终端中访问：
`https://derp.yourdomain.com`

若部署成功，页面会显示：
> **DERP**
>
> This is a Tailscale DERP server.

### 2. 检查 NAT 中继延迟（netcheck）
在任何已经连接了 Tailscale 的客户端设备上，打开终端并运行：
```bash
tailscale netcheck
```
你将在输出的 `Report:` 列表中看到你的自定义 DERP 节点名（如 `custom-derp`），并显示其延迟：
```text
Report:
	* UDP: true
	* IPv4: yes, 198.51.100.42:61922
	* IPv6: no
	* MappingVariesByDestIP: no
	* Hairpinning: yes
	* PortMapping: UPnP
	* Nearest DERP: My Custom DERP Server
	* DERP latency:
		- custom-derp: 12.4ms  (My Custom DERP Server)
		- hkg: 54.2ms          (Hong Kong)
		- tpe: 68.1ms          (Taipei)
```

### 3. 排排错指南

*   **问题 1：在 netcheck 中没有看到自建节点，或者延迟显示为 `idle` 或 无法连通。**
    - **检查 3478 UDP 端口**：STUN 使用的是 UDP 协议。很多防火墙只默认开启 TCP 端口，你需要使用命令确认宿主机上的 `3478/UDP` 端口在公网是连通的（可使用网络检测工具如 `nc -uzv <IP> 3478` 探测）。
    - **证书不匹配**：如果通过 `https://derp.yourdomain.com` 访问会报证书错误，Tailscale 客户端也会拒绝建立连接。请确保域名解析正确且证书有效。

*   **问题 2：如果启用了 `DERP_VERIFY_CLIENTS` 但设备无法连通。**
    - 检查宿主机上的 `tailscaled` 服务是否正常运行，且通过 `/var/run/tailscale/tailscaled.sock` 挂载进了容器，且容器内拥有读取该 sock 文件的权限（可检查容器日志 `docker compose logs`）。
