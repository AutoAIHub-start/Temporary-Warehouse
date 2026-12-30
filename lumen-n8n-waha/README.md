# Altare 单应用合并 n8n + WAHA（研究原型）

## 结论（2026-12-30 更新：v3 路线已实测可行）

用户确认 6 个工作流是在自己电脑 Docker 里用最新版 n8n 建的（大概率
3.x），导入 2.50.21 有兼容风险。因此新增 **v3 路线（路线 A，
`Dockerfile.v3`）为推荐**，原 npm 2.50.21 版（`Dockerfile`）保留为
回退。GitHub Actions 工作流默认构建 v3，可手动选择回退版。

### v3 路线 A：拷贝官方镜像应用树 + bookworm 重编原生模块

- WAHA 镜像（Debian bookworm/glibc、Node 24）保持原样作基础；
  n8n 应用树 `/usr/local/lib/node_modules/n8n` 从官方
  `n8nio/n8n:3.7.6`（Alpine/musl、Node 26.15.1）整树拷贝；
  另加 stock Node 26（`node:26.15.1-bookworm-slim`）到 `/opt/node26`
  与 WAHA 的 Node 24 并存，`start-combined.sh` 自动检测并用
  Node 26 启动 n8n（n8n 3.x engines 要求 `node>=26`，Node 24 会被
  bin 脚本直接拒绝）。
- 官方镜像里 musl-only 的原生模块只有 4 处，在 bookworm builder
  阶段按 n8n 官方 `native-builder` 的做法重编/替换：
  `sqlite3`（用树内补丁版源码编译）、`isolated-vm`（树内源码
  编译）、`@confluentinc/kafka-javascript`（对 bookworm
  librdkafka 编译，运行时 apt 装 `librdkafka1`）、
  `@napi-rs/canvas`/`image`（补 linux-x64-gnu 变体包）。
  其余原生（@sentry、oracledb、snowflake-sdk）自带 glibc 变体，
  `agent-browser` 是静态链接，均可直接用。最终镜像还 apt 装
  `graphicsmagick`（官方 n8n 基础镜像自带、WAHA 没有）。
- 构建末尾有原生模块冒烟检查（sqlite/isolated-vm 求值/canvas/
  image/kafka 全部 require 成功才通过），Actions 首次构建即验证。
- 本机实测（无 Docker，用 registry API 提取官方镜像层）：
  拷贝树 + glibc sqlite3/canvas/image + Node 26 启动，
  约 14–16 秒 `/healthz` 返回 ok、编辑器 HTTP 200、RSS 约
  500 MiB；`isolated-vm` 与补丁版 `sqlite3` 均已在本机用
  Node 26 从树内源码编译成功（各约 2 分钟，-j2），换入后
  再次启动健康。Kafka 编译因本机无 librdkafka-dev 未实测，
  靠构建冒烟检查在 Actions 验证。
- 镜像估算：WAHA 757 MB + n8n 应用树约 233 MB + Node 26 约
  35 MB + gm/librdkafka 约 10 MB，压缩约 **1.0–1.1 GB**，
  与 2.50 版相近（v3 应用树解压 1.3 GB，小于 npm 2.50 的
  2.6 GB）。Altare 资源建议不变：**3584 MiB / CPU 125% /
  磁盘 12 GiB**。Actions 冷构建估算 6–12 分钟（拉 3 个镜像 +
  3 个原生编译），有 gha 层缓存后更快。
- 升级 n8n 时改 `Dockerfile.v3` 的 `N8N_IMAGE`（和 Node 版本
  对齐官方镜像的 `NODE_VERSION`），并核对
  `NAPI_CANVAS_VERSION`/`NAPI_IMAGE_VERSION` 与树内
  `.pnpm/@napi-rs+canvas@*` 版本一致。

### 路线 B（源码构建）与 C（其他镜像）评估

- **B 源码构建：不推荐。** n8n 是 pnpm+Turbo monorepo，官方
  Dockerfile 只打包预编译的 `compiled/`，完整流程是
  `pnpm install --frozen-lockfile` + `pnpm build:docker`
  （含 build:deploy 生成 compiled）。在 Actions 上冷构建
  估算 20–45 分钟、需缓存 pnpm store 与 Turbo，compiled 树
  约 1.3 GB/11 万文件；每次升级都要重跑且易被上游构建脚本
  变化打断。路线 A 直接复用官方发布产物，风险和维护都小得多。
- **C 官方 `-debian` 标签：存在但不能直接拷贝。**
  `n8nio/n8n:3.7.6-debian` 是官方 glibc 预览变体（Debian
  trixie），但其 Node 二进制要求 GLIBC_2.39、sqlite3 与
  librdkafka 要求 GLIBC_2.38，高于 WAHA bookworm 的 2.36，
  整树拷贝进 WAHA 镜像会因 glibc 版本不足加载失败。它证明
  了「官方同版本 glibc 产物存在」，但 bookworm 重编（路线 A）
  才是与 WAHA 基础兼容的做法。注意 `latest-debian` 是 2023 年
  的旧标签（n8n 0.222），绝不能用。社区镜像来源与更新节奏
  不可控，不采用。
- v3 注意事项：Code 节点 JS 在 internal task runner 模式下
  可用（3.0 起 deprecated 但仍是默认）；Python Code 节点与
  官方单容器一样不可用（需 external runners sidecar，单应用
  名额下做不到）。官方 Node 带 V8 补丁后缀，stock Node 26
  实测可正常运行 n8n 3.7.6，但属非官方组合，升级时靠冒烟
  检查 + 部署后实测兜底。

### 若最终退回 2.50.21：工作流兼容性验证方法

1. 检查每个 JSON 的节点 `type` 与 `typeVersion`：与 2.50
   节点目录对比，v3 新增节点或更高 typeVersion 是风险信号；
   也可看 JSON 是否含 3.x 才有的字段（如新版 Code/AI 节点
   参数）。在用户电脑上用 `docker inspect` 或 n8n 设置页确认
   导出时的确切版本最直接。
2. 本地用已实装的 n8n 2.50.21 试导入：`n8n import:workflow
   --input=<file>` 或编辑器 Import，逐个打开检查节点是否
   报 unknown node / 参数丢失，再手动执行一次无副作用的
   分支。注意 JSON 可能含写死的 token，试导入只在本地做，
   不要上传到公开仓库。
3. 6 个全部导入无报错且关键节点可执行，才考虑 2.50 版；
   否则用 v3 版。

---

## 原 2.50 版结论（回退方案）

**可行，但有一个版本取舍必须先确认。**

- 推荐路线 **(b) WAHA 镜像为基础 + npm 安装 n8n**，多阶段构建，见 `Dockerfile`。
- npm 上的 n8n 是 **2.x 线**（研究时 latest = 2.50.21，engines `node>=24`）；
  n8n **3.x 不发布到 npm**，只有 Docker 镜像和源码。现有 `lumen-n8n`
  跑的是官方镜像 3.7.6，合并镜像里会变成 **2.50.21**。
- 因此前提是：6 个工作流 JSON 能在 n8n 2.50 里正常导入运行，且不在
  3.7.6 里先建好管理员/导入再迁移数据库（数据库不能降级）。
  目前工作流导入已暂停、数据目录基本是空的，正适合切换；切换后在
  2.50 里建管理员、导入 JSON。若工作流依赖 v3 节点，此方案不成立，
  需改走「拷贝 n8n 3.x compiled + glibc Node 26 + 重编原生模块」的
  高风险路线 (c)，或付费 Plus 双应用。

## 两条路线对比

### (a) node:24-bookworm-slim + 拷贝 WAHA /app + npm n8n —— 不推荐

- WAHA `gows` 镜像实测（registry manifest/config）：Debian bookworm、
  Node 24.22.3、压缩体积约 757 MB，其中 ffmpeg 层约 175 MB、
  libvips 层约 44 MB、`node_modules` 层约 403 MB、`dist`+dashboard
  约 31 MB、`gows` 二进制层约 22 MB。
- `gows` 是动态链接的 glibc ELF，依赖 `libvips.so.42`、glib 等
  （本机 `ldd` 实测）。只拷贝 `/app` 到 slim 基础会缺 ffmpeg/libvips
  等 apt 层，等于手工重建 WAHA 镜像，省不下多少体积，风险更高。

### (b) devlikeapro/waha:gows 为基础 + npm n8n —— 推荐

- WAHA 的 `/app`（dist、node_modules、dashboard、gows）、ffmpeg、
  libvips、tini、entrypoint 逻辑全部原样保留。
- WAHA 镜像 Node 24 与 n8n 2.50 的 `node>=24` 匹配。
- n8n 在同为 bookworm 的 builder 阶段 `npm install -g`，原生模块
  （sqlite3、isolated-vm 等）拿到 glibc 预编译或现场编译，再把
  `/opt/n8n` 拷进最终镜像，构建工具不进最终镜像。
- 反过来把 WAHA 拷进 n8n 官方 Alpine/musl 镜像不可行：gows 的
  glibc/libvips 动态链接在 musl 上无法运行。

版本固定：`devlikeapro/waha:gows-2026.10.1`（已确认 amd64 存在；
不要用 `latest`，那是带 Chromium 的 WEBJS 版）、`n8n@2.50.21`。
升级时改 Dockerfile 的两个 ARG 并重新构建。

## 镜像与内存估算

- WAHA gows 压缩约 757 MB；n8n 官方镜像压缩约 312 MB，npm 安装
  目录实测见报告。合并镜像压缩估算 **约 0.95–1.1 GB**，解压后
  约 2.5–3 GB。Altare 磁盘需给足：建议应用磁盘 **12 GiB**。
- 内存：n8n 空闲实测约 0.4–0.67 GiB；WAHA GOWS 单会话约
  0.2–0.5 GiB（Node + gows）。合计空闲约 0.8–1.2 GiB，工作流
  执行和媒体处理会冲高。团队池 4 GiB，建议应用分配
  **3584 MiB / CPU 125% / 磁盘 12 GiB**，留 512 MiB 余量。
- WAHA 镜像默认 `NODE_OPTIONS=--max-old-space-size=16384`，
  远超池子；启动脚本已给 WAHA 限 1024 MB、n8n 限 1536 MB
  （可用 `WAHA_MAX_OLD_SPACE_MB` / `N8N_MAX_OLD_SPACE_MB` 调整）。

## 数据持久化（单个 data folder = /data）

```
/data
├── n8n-home/
│   └── .n8n/            <- N8N_USER_FOLDER=/data/n8n-home 时 n8n 自建
│       ├── database.sqlite
│       ├── config       <- 加密密钥（或用 N8N_ENCRYPTION_KEY）
│       └── binaryData/
└── waha/
    ├── sessions/        <- WAHA_LOCAL_STORE_BASE_DIR
    └── media/           <- WHATSAPP_FILES_FOLDER
```

变量名核对：`N8N_USER_FOLDER` 是「在其下建 `.n8n` 的父目录」；
`WAHA_LOCAL_STORE_BASE_DIR`（默认 `/app/.sessions`）、
`WHATSAPP_FILES_FOLDER`（媒体目录）均为 WAHA 官方变量。
启动脚本含迁移垫片：若旧数据卷以 `/data/database.sqlite` 形式
出现，会自动移入新布局且不覆盖已有文件。

## 端口与域名

- 主端口 5678 → 现有域名 `https://lumen-n8n.go.altare.global/`。
- WAHA 3000 → Altare 额外端口分配（11.25 bolts 一次性 +
  0.25 bolts/天，余额 200 足够）+ 第二个子域名
  `lumen-waha.go.altare.global` 指向该端口（每应用最多 5 个域名）。
- 注意 WAHA 优先读 `PORT` 环境变量决定监听端口；Altare 可能注入
  主端口的 `PORT`，启动脚本已为 WAHA 进程固定 `PORT=3000`。
- n8n 调 WAHA 可走容器内 `http://127.0.0.1:3000`（带 `X-Api-Key`），
  不出公网；WAHA webhook 回调 n8n 用公网 webhook 地址，或同样走
  `http://127.0.0.1:5678/webhook/...`。WAHA 的 `WAHA_BASE_URL`
  设为其公网子域名，保证媒体 URL 可达。
- 单端口反向代理子路径（如 `/waha/*`）不推荐：WAHA dashboard、
  Swagger、媒体 URL、websocket 均假设根路径，`WAHA_BASE_URL`
  带子路径未经官方支持；n8n 虽有 `N8N_PATH`，但两边拼路径会让
  webhook/回调地址极易出错。额外端口只要约 7.5 bolts/月，远比
  维护反代规则便宜可靠。

## 迁移路径（现有 lumen-n8n → 合并镜像）

1. 先在 Altare 对现有应用拍快照；导出工作流 JSON 备份（已有 6 个）。
2. 把本目录文件放入 GitHub 仓库
   `AutoAIHub-start/Temporary-Warehouse` 的 `lumen-n8n-waha/`
   文件夹，workflow 文件放到仓库根 `.github/workflows/`，
   Actions 构建推送 GHCR
   （镜像名 `ghcr.io/autoaihub-start/lumen-n8n-waha`）；
   把 package 设为 **Public**（镜像内无秘密），或保持私有并在
   Altare 填 registry 登录（GitHub PAT，`read:packages`）。
3. Altare 应用资源扩到 3584 MiB / CPU 125% / 磁盘 12 GiB。
4. 设置 → 镜像：镜像改为
   `ghcr.io/<github-username>/lumen-n8n-waha:latest`，
   端口 5678，数据文件夹改为 `/data`，启动命令留空，
   自动更新关闭。
5. 环境变量按 `.env.example` 补齐 WAHA 部分；三个秘密变量
   （`WAHA_API_KEY`、`WAHA_DASHBOARD_PASSWORD`、
   `WHATSAPP_SWAGGER_PASSWORD`）由用户本人在控制台输入。
6. 重新部署，查日志：`[combined] starting WAHA/n8n`、n8n ready、
   WAHA 监听 3000。数据文件夹路径变更后旧数据是否被 Altare
   原样挂到 `/data` 未验证——启动脚本垫片覆盖了「原样挂载」
   的情况；若是全新空目录，则在 2.50 里重建管理员并导入 JSON，
   这正是当前暂停导入的原因。
7. 网络里新增端口分配指向 3000，添加子域名
   `lumen-waha.go.altare.global`；打开 WAHA dashboard 扫码登录
   WhatsApp，创建 session 时 webhook 指向 n8n。
8. n8n 里导入 6 个 JSON，逐个补凭证（WAHA 用
   `http://127.0.0.1:3000` + `X-Api-Key`），测试后启用。

## 回滚

- 设置 → 镜像改回 `n8nio/n8n:latest`，端口 5678，
  数据文件夹改回 `/home/node/.n8n`，资源改回 2 GiB/75%/7 GiB，
  重新部署。WAHA 环境变量留着无害，可删。
- 注意：合并镜像期间在 `/data/n8n-home/.n8n` 产生的数据，
  回滚后旧布局不一定能直接看到；回滚前先导出工作流 JSON，
  并保留快照。WAHA session 数据在 `/data/waha/sessions`，
  回滚不删数据卷时仍保留。

## 本机验证记录（2026-12-30）

- Registry API 实测镜像：WAHA `gows` amd64 压缩 756.9 MB、
  Debian bookworm、Node 24.22.3、`/app` 布局与 entrypoint
  （API key sha512 处理、`exec node dist/main`）已核对；
  `gows` 二进制动态链接 glibc + libvips（`ldd` 实测）。
  n8n 官方镜像 3.7.6 压缩 311.7 MB、Node 26、compiled 布局。
- npm 实测：`n8n` latest = 2.50.21，`n8n@3.7.6` 在 npm 不存在。
- 本机 Node 24.22.1 上 `npm install -g --prefix <dir> n8n@2.50.21`
  成功（2214 包，约 6 分钟，安装目录 2.6 GB），
  `n8n --version` = 2.50.21；以 `N8N_USER_FOLDER=<dir>/n8n-home`
  启动后约 12 秒 `/healthz` 返回 `{"status":"ok"}`，
  RSS 约 481 MiB，数据确认落在 `n8n-home/.n8n/`。
- 启动脚本 `bash -n` 语法通过；监督逻辑（首个子进程退出 →
  终止另一个 → 退出码透传）用模拟进程验证通过。
- workflow / compose YAML 解析通过。
- 未验证：Docker 实际构建（本机无 Docker）、WAHA 完整运行、
  Altare 控制台切换行为。

## 风险与未验证项

- **n8n 降级 3.7.6 → 2.50.21**：工作流 JSON 与 v2 的兼容性
  未验证（需用户 JSON 或在 2.50 里试导入一个）。
- 本机无 Docker，未能实际构建镜像；GHCR 构建是第一次真实验证，
  原生模块在 builder 里的编译/预编译结果待确认。
- WAHA 未在本机完整运行（缺 libvips、node_modules 层 403 MB
  未下载）；只核对了镜像配置、entrypoint、package.json 与
  gows 二进制依赖。
- Altare 更换镜像/数据文件夹时的数据卷语义、额外端口与第二
  子域名的实际开通流程、注入的 `PORT` 变量，均待控制台实测。
- 两进程同容器：任一崩溃整体重启（设计如此），WAHA session
  靠 `WHATSAPP_RESTART_ALL_SESSIONS=True` 恢复；n8n 执行中
  任务会中断。
- WAHA Core 的 GOWS 引擎功能限制（相对 Plus）未逐项核对。
- 镜像体积大，Altare 拉取/解压时间与磁盘下限待实测。
