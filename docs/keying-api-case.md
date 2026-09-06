# keying_api TypePHP（AOT）编译适配台账

> **本文是实战案例**，通用规则见仓库根目录 `SKILL.md`——
> 代码红线、机制冲突解法、yml 组织规则、迁移 checklist、排障技巧、编译器 bug 台账都在那里。
> 本文件只记 keying_api 项目自身的适配状态，作为 SKILL.md 各条规则的落地参照。

## 构建

- 一键编译组包：`./build-dist.sh`（参数透传 tpc.php，如 `./build-dist.sh -O3 --lto`），产物 `build/dist/` 拷走 `./start.sh` 即跑
- 工具链自动跟随当前 php 版本（`~/.typephp/php{ver}` 等，可用环境变量覆盖，详见脚本头部注释）
- 编译器仓库 `~/www/typephp/swoole-typephp` 在官方 master，无本地补丁
- `swoole/phpx` 需 ≥ 2.6.13（编译器 master 的 trait 元数据特性依赖其运行时函数），用 `-DCMAKE_CXX_FLAGS=-fpermissive` 重建（ondrej 源 PHP 8.4.24 的 php_hash.h 在 C++ 下 void*→char* 不兼容），产物同步到 `~/.typephp/phpx{ver}/`（历史备份：phpx{84,85}.bak-pre2611、phpx{84,85}.bak-pre2613）
- **双版本工具链要同步重建**（2026-09-04 踩过）：只重建 phpx84 没管 phpx85，切 php 8.5 编译时头文件声明在、`.so` 符号缺失 → 链接报 `undefined reference to typephp_register_trait_metadata`。升级 phpx 后每个在用的 `phpx{ver}` 都要重建
- 代码需兼容 PHP 8.5：8.5 起 `imagedestroy()` 标记废弃（8.0 起即空操作），已清理（ClickCaptcha、WordFile 共 5 处）
- 网络注意：本机到 api.github.com 有 HTTP/2 断流，composer 下载 zipball 会失败；用 `curl --http1.1` 手动下载 zipball 解到 vendor 即可（lock 会先更新成功）

## 全静态编译（--full-static，2026-09-04 打通）

- 用法：`./build-dist.sh --full-static -O2`，产物二进制 `statically linked`（`ldd` 报 not a dynamic executable），零依赖可分发到任意 Linux x64
- **SDK**：需 `~/.typephp/phpx{ver}/full-static/sdk`（libphp.a 308M + libphpx.a + musl 启动文件 + 全套头文件），84/85 各放有一份。
  当前 SDK 内核是 PHP 8.4.25（swoole-cli v6.2.2 构建），归 84 名下；85 那份是借用，以后出 8.5 版 SDK 单独替换 85 的。
  本机 SDK 为自建：swoole-cli v6.2.2（PHP 8.4.25 内核，musl/alpine 容器）→ `all-library` → `libphp` → `phpx` → `sdk`，
  源码与缓存包在 `~/www/typephp/swoole-cli/`（`pool/` 是源码包缓存、容器 `swoole-cli-builder` 保留可增量重编，成品备份 `sdk/*.tar.xz` 62M）
- **宿主机需装 clang**（gcc 无法 `--target=x86_64-unknown-linux-musl`）
- **必须带 php.ini**：SDK 内 swoole 6.2.2 的 `use_shortname` 默认 On（动态工具链 6.2.0 默认 Off），
  该配置是 PHP_INI_SYSTEM 运行时改不了。build-dist.sh 已自动生成 `dist/php.ini`（Off）+ start.sh 里 `export PHPRC`
- 全静态产物里 PHP 内核版本 = SDK 的 8.4.25，与宿主机 php 版本无关；扩展集是 swoole-cli 固定那套
  （本项目依赖的 pdo_mysql / gd / redis / mbstring / intl 已实测可用）
- 全静态模式自动跳过 typephp-lib 复制（省 ~100M），dist 245M（其中二进制 155M、vendor 88M）
- 已验证：验证码（GD）、登录、用户/岗位/机构/菜单/附件接口全通（含 alpine 空容器分发实测）
- **空容器分发实测抓出两个宿主机测不出的问题**（2026-09-04）：
  1. 编译进二进制的代码里 `__DIR__` 会被固化成开发机绝对路径——运行期资源定位必须用 `BASE_PATH`（ClickCaptcha 字体/底图踩雷，验证码 500）
  2. 非 PHP 运行期资源（字体/图片等）不在 ignore 清单、不会自动进 dist，build-dist.sh 需显式复制（Captcha 的 font/image）
  3. 附带：精简镜像（alpine）的 lsof `-i:端口` 不过滤、输出全量 fd 表，start.sh 端口占用检测已加 `grep -xE '[0-9]+'` 只认纯数字行

## 代理接管（#[Inject]）现状

- 13 个含 `#[Inject]` 的文件由 build-dist.sh 动态清单自动接管（代理进 sources、原类进 ignore、不进 dist）
- `core/Common/Redis.php`、`app/Service/UserService.php` 刻意保留构造函数注入写法（无 `#[Inject]`）直接编译，作为「按是否生成代理自动分桶」的长期对照组——两种写法可共存
- vendor 的 `#[Inject]`：Qbhy `AuthMiddleware` 已在自有 fork（github.com/xiaoyin199/hyperf-auth）改为构造函数经 ApplicationContext 解析

## fork 与 PR 状态

| 包 | 状态 | 退出条件 |
|---|---|---|
| `hyperf/database` → `xiaoyin199/hyperf-database`（`fix/has-attributes-func-get-args`，基于 v3.2.3 backport，composer 以 `dev-... as 3.2.3` 顶替） | hyperf/hyperf#7803 已合并进 master（576e321c），但 split 仓最新 tag v3.2.3 不含修复 | 官方发版 ≥ v3.2.4 后：composer.json 改回 `~3.2.0`、删 fork 仓库条目 |
| `96qbhy/hyperf-auth` → `xiaoyin199/hyperf-auth`（改 `#[Inject]` 为构造函数注入） | 长期使用 | 无（作者未合并同类改动） |

注意：composer.json 里两个 repositories 目前指向本地路径（`~/www/hyperf-auth`、`~/www/hyperf-database`），因本机到 api.github.com 的 HTTP/2 断流；网络恢复后可改回 https URL（锁文件需重新 update）。

## ignore 全景（25 个 + 动态代理清单）

- 22 个 config（官方设计如此，随包运行时加载）
- 2 个 composer `autoload.files` 函数文件（机制冲突）
- `MakeCrudCommand`（symfony 属性遮蔽）——开发期脚手架，全项目无引用，不复制进 dist
- 动态清单：13 个代理接管原类（yml 标记区由 build-dist.sh 维护，不要手改）

Model 层 13 个已全部编译。typephp#75/#76 已由官方修复（d39bd7fd + 59ef0885，2026-09-03），`app/Model/Branch.php` 的 SoftDeletes 兜底已拆除并实测验证（删除走 UPDATE deleted_at、列表全局过滤正常）；新增 `use SoftDeletes` 的 Model 直接写原版即可（旧编译器的兜底模板见 skill 2.4 节）。

## 运行时注意

- `runtime/` 不随 dist 分发（框架自建）；**换二进制部署时要删 `runtime/container/` 重建缓存**（AOT 类无文件 mtime，scan.cache 不自动失效）
- dist 的 .env 由构建脚本强制 `SERVER_DAEMONIZE=true`；端口走 `HTTP_PORT`
- **日志落点**：守护模式下看 `runtime/logs/`，别看终端——业务异常在 `app-error-日期.log`、系统异常在 `app-alert-日期.log`、PHP stdout 在 `stdout.log`（start.sh 启动前 shell 重定向）、`swoole.log` 只收 Swoole 内核日志（通常为空）。原因：PHP 层 StdoutLogger 的流在启动早期绑定启动终端的 fd 副本，daemonize 的 fd 1/2 重定向影响不到它
- `.env` 加 `E2E_TEST=true` 后登录接口用 `token=e2e-test-token` 跳过验证码，便于 curl 测鉴权接口

## 压测记录（同机顺序请求，各 50 次取 p50）

| 轮次 | user/list 编译版 | user/list 源码版 | position/list 编译版 | position/list 源码版 |
|---|---|---|---|---|
| 2026-08-31 旧编译器 | 405ms | ~330ms | 265ms | ~195ms |
| 2026-08-31 新 phpx | 385ms | — | 256ms | — |
| 2026-08-31 O3+LTO | 397ms | — | 253ms | — |
| 2026-09-02 属性缓存优化（master ec56c9f4 + phpx 2.6.11，-O2） | 343ms | 287ms | 213ms | 165ms |

结论：v0.6.8 的「Zend 集成属性访问缓存」（7768ce17）带来 13%~19% 提升，编译版与源码版差距收窄到 ~17%。typephp 对本项目的核心价值是分发 + 闭源，不是性能。

## 官方 issue 状态（本项目提了的）

- ~~swoole/typephp#75 — trait 方法覆盖父类继承方法丢失~~：**官方已修复**（d39bd7fd，2026-09-03）
- ~~swoole/typephp#76 — 编译时保留 trait 关系到类元数据~~：**官方已实现**（59ef0885，2026-09-03）

另观察：2026-09-03 遇到过一次并行编译（pcntl）偶发失败、串行（--job=1）与再次并行均成功的案例，未复现，暂不追究；若再出现需抓「Compilation failed: <文件>」行定位。
